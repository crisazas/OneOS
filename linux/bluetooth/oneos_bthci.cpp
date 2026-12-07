// oneos_bthci: Android AIDL IBluetoothHci/default <-> H4 Unix socket bridge.
//
// Lets standard Linux BlueZ (via bthci-pty + btattach -P h4 -> kernel hci0)
// drive Qualcomm/Samsung Bluetooth controllers (e.g. Galaxy S25 bt_kiwi / WCN7850)
// through the vendor's already-running android.hardware.bluetooth.IBluetoothHci
// AIDL HAL, so power sequencing (/dev/btpower), signed firmware/NVM download,
// factory EFS BD_ADDR, QUP UART baud rate, and IBS sleep/wake stay 100% native
// and return cleanly to One UI on close().
//
// Build (Android NDK API 31+):
//   aarch64-linux-android31-clang++ -O2 -Wall -Wextra -std=c++17 -static-libstdc++ \
//     -o oneos_bthci oneos_bthci.cpp -lbinder_ndk -llog -ldl
//
// Usage:
//   oneos_bthci --probe                 Initialize HAL, send HCI_Reset + Read_BD_ADDR, close
//   oneos_bthci --socket /path/to.sock  Serve H4 stream over Unix socket until SIGTERM
#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <android/log.h>
#include <dlfcn.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <vector>

namespace {

constexpr const char* kTag = "OneOSBtHci";
constexpr const char* kServiceName = "android.hardware.bluetooth.IBluetoothHci/default";
constexpr const char* kHciDesc = "android.hardware.bluetooth.IBluetoothHci";
constexpr const char* kCbDesc = "android.hardware.bluetooth.IBluetoothHciCallbacks";
constexpr int32_t kInterfaceVersion = 1;
constexpr const char* kInterfaceHash = "f0eb2eb6d3b970cef8fb1b6e22c4ec39a4da5119";

// Verified against /vendor/lib64/android.hardware.bluetooth-V1-ndk.so (AIDL V1):
constexpr transaction_code_t kHciClose          = FIRST_CALL_TRANSACTION + 0; // 1
constexpr transaction_code_t kHciInitialize     = FIRST_CALL_TRANSACTION + 1; // 2
constexpr transaction_code_t kHciSendAcl        = FIRST_CALL_TRANSACTION + 2; // 3
constexpr transaction_code_t kHciSendCmd        = FIRST_CALL_TRANSACTION + 3; // 4
constexpr transaction_code_t kHciSendIso        = FIRST_CALL_TRANSACTION + 4; // 5
constexpr transaction_code_t kHciSendSco        = FIRST_CALL_TRANSACTION + 5; // 6

constexpr transaction_code_t kCbAclReceived     = FIRST_CALL_TRANSACTION + 0; // 1
constexpr transaction_code_t kCbEventReceived   = FIRST_CALL_TRANSACTION + 1; // 2
constexpr transaction_code_t kCbInitComplete    = FIRST_CALL_TRANSACTION + 2; // 3
constexpr transaction_code_t kCbIsoReceived     = FIRST_CALL_TRANSACTION + 3; // 4
constexpr transaction_code_t kCbScoReceived     = FIRST_CALL_TRANSACTION + 4; // 5

constexpr transaction_code_t kGetInterfaceVersion = FIRST_CALL_TRANSACTION + 16777214;
constexpr transaction_code_t kGetInterfaceHash    = FIRST_CALL_TRANSACTION + 16777213;

constexpr uint8_t kH4Cmd   = 0x01;
constexpr uint8_t kH4Acl   = 0x02;
constexpr uint8_t kH4Sco   = 0x03;
constexpr uint8_t kH4Event = 0x04;
constexpr uint8_t kH4Iso   = 0x05;

std::atomic<bool> gStop{false};

void onSignal(int) { gStop = true; }

void logf(const char* fmt, ...) {
    va_list a, b;
    va_start(a, fmt);
    va_copy(b, a);
    __android_log_vprint(ANDROID_LOG_INFO, kTag, fmt, a);
    vfprintf(stderr, fmt, b);
    fputc('\n', stderr);
    fflush(stderr);
    va_end(b);
    va_end(a);
}

struct Platform {
    AIBinder* (*checkService)(const char*) = nullptr;
    void (*markVintf)(AIBinder*) = nullptr;
    bool (*setThreads)(uint32_t) = nullptr;
    void (*startPool)() = nullptr;
    bool load() {
        void* h = dlopen("libbinder_ndk.so", RTLD_NOW);
        if (!h) {
            logf("dlopen libbinder_ndk.so failed: %s", dlerror());
            return false;
        }
        checkService = reinterpret_cast<decltype(checkService)>(dlsym(h, "AServiceManager_checkService"));
        markVintf    = reinterpret_cast<decltype(markVintf)>(dlsym(h, "AIBinder_markVintfStability"));
        setThreads   = reinterpret_cast<decltype(setThreads)>(dlsym(h, "ABinderProcess_setThreadPoolMaxThreadCount"));
        startPool    = reinterpret_cast<decltype(startPool)>(dlsym(h, "ABinderProcess_startThreadPool"));
        return checkService && markVintf && setThreads && startPool;
    }
} P;

binder_status_t writeOkStatus(AParcel* out) {
    AStatus* ok = AStatus_newOk();
    binder_status_t st = AParcel_writeStatusHeader(out, ok);
    AStatus_delete(ok);
    return st;
}

bool byteVecAllocator(void* arrayData, int32_t length, int8_t** outBuffer) {
    auto* v = static_cast<std::vector<uint8_t>*>(arrayData);
    if (length < 0) return false;
    v->resize(static_cast<size_t>(length));
    *outBuffer = length > 0 ? reinterpret_cast<int8_t*>(v->data()) : nullptr;
    return true;
}

bool writeAll(int fd, const uint8_t* buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += static_cast<size_t>(n);
    }
    return true;
}

// Wait with poll so SIGTERM interrupts cleanly even while blocked on client read.
int readExact(int fd, uint8_t* buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        if (gStop) return -2;
        struct pollfd pf = { fd, POLLIN, 0 };
        int pr = poll(&pf, 1, 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (pr == 0) continue;
        if (pf.revents & (POLLERR | POLLNVAL)) return -1;
        ssize_t n = recv(fd, buf + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return -1;
        }
        if (n == 0) return 0; // EOF
        off += static_cast<size_t>(n);
    }
    return 1;
}

struct BridgeState {
    std::mutex initMu;
    std::condition_variable initCv;
    bool initDone = false;
    int32_t initStatus = -1;

    std::mutex writeMu;
    int clientFd = -1;

    // For --probe mode
    bool probeMode = false;
    std::mutex probeMu;
    std::condition_variable probeCv;
    std::vector<std::vector<uint8_t>> probeEvents;

    void resetInit() {
        std::lock_guard<std::mutex> lk(initMu);
        initDone = false;
        initStatus = -1;
    }

    bool waitInit(int timeoutMs, int32_t* outStatus) {
        std::unique_lock<std::mutex> lk(initMu);
        bool ok = initCv.wait_for(lk, std::chrono::milliseconds(timeoutMs), [&] { return initDone || gStop.load(); });
        if (outStatus) *outStatus = initStatus;
        return ok && initDone;
    }

    void sendH4ToClient(uint8_t type, const std::vector<uint8_t>& payload) {
        if (probeMode) {
            std::vector<uint8_t> pkt;
            pkt.reserve(1 + payload.size());
            pkt.push_back(type);
            pkt.insert(pkt.end(), payload.begin(), payload.end());
            {
                std::lock_guard<std::mutex> lk(probeMu);
                probeEvents.push_back(std::move(pkt));
            }
            probeCv.notify_all();
            return;
        }
        std::lock_guard<std::mutex> lk(writeMu);
        if (clientFd < 0) return;
        // Single send via stack/heap buffer to avoid split writes on small packets
        uint8_t stackBuf[1040];
        size_t total = 1 + payload.size();
        if (total <= sizeof(stackBuf)) {
            stackBuf[0] = type;
            if (!payload.empty()) memcpy(stackBuf + 1, payload.data(), payload.size());
            if (!writeAll(clientFd, stackBuf, total)) {
                // Main loop will notice socket error/EOF and tear down cleanly
            }
        } else {
            std::vector<uint8_t> tmp(total);
            tmp[0] = type;
            memcpy(tmp.data() + 1, payload.data(), payload.size());
            (void)writeAll(clientFd, tmp.data(), total);
        }
    }
};

void* cbOnCreate(void* args) { return args; }
void cbOnDestroy(void*) {}

binder_status_t cbOnTransact(AIBinder* binder, transaction_code_t code,
                             const AParcel* in, AParcel* out) {
    auto* st = static_cast<BridgeState*>(AIBinder_getUserData(binder));
    if (!st) return STATUS_UNKNOWN_ERROR;

    switch (code) {
        case kCbInitComplete: {
            int32_t status = -1;
            binder_status_t r = AParcel_readInt32(in, &status);
            if (r != STATUS_OK) return r;
            logf("initializationComplete(status=%d)", status);
            {
                std::lock_guard<std::mutex> lk(st->initMu);
                st->initStatus = status;
                st->initDone = true;
            }
            st->initCv.notify_all();
            return writeOkStatus(out);
        }
        case kCbEventReceived:
        case kCbAclReceived:
        case kCbScoReceived:
        case kCbIsoReceived: {
            std::vector<uint8_t> data;
            binder_status_t r = AParcel_readByteArray(in, &data, byteVecAllocator);
            if (r != STATUS_OK) return r;
            // Qualcomm WCN/Kiwi firmware emits proprietary controller diagnostic logs
            // over ACL handle 0x0EDC; drop them so Linux hci_core doesn't spam
            // "ACL packet for unknown connection handle 3804".
            if (code == kCbAclReceived && data.size() >= 2) {
                uint16_t handle = static_cast<uint16_t>(data[0]) |
                                  (static_cast<uint16_t>(data[1] & 0x0fU) << 8);
                if (handle == 0x0edcU)
                    return writeOkStatus(out);
            }
            uint8_t h4 = kH4Event;
            if (code == kCbAclReceived) h4 = kH4Acl;
            else if (code == kCbScoReceived) h4 = kH4Sco;
            else if (code == kCbIsoReceived) h4 = kH4Iso;
            st->sendH4ToClient(h4, data);
            return writeOkStatus(out);
        }
        case kGetInterfaceVersion: {
            binder_status_t r = writeOkStatus(out);
            if (r != STATUS_OK) return r;
            return AParcel_writeInt32(out, kInterfaceVersion);
        }
        case kGetInterfaceHash: {
            binder_status_t r = writeOkStatus(out);
            if (r != STATUS_OK) return r;
            return AParcel_writeString(out, kInterfaceHash, static_cast<int32_t>(strlen(kInterfaceHash)));
        }
        default:
            return STATUS_UNKNOWN_TRANSACTION;
    }
}

binder_status_t hciClose(AIBinder* hci) {
    AParcel* in = nullptr;
    AParcel* out = nullptr;
    binder_status_t r = AIBinder_prepareTransaction(hci, &in);
    if (r != STATUS_OK) return r;
    r = AIBinder_transact(hci, kHciClose, &in, &out, 0);
    if (r == STATUS_OK && out) {
        AStatus* status = nullptr;
        if (AParcel_readStatusHeader(out, &status) == STATUS_OK && status) {
            if (!AStatus_isOk(status)) r = AStatus_getStatus(status);
            AStatus_delete(status);
        }
    }
    if (out) AParcel_delete(out);
    return r;
}

binder_status_t hciInitialize(AIBinder* hci, AIBinder* cb) {
    AParcel* in = nullptr;
    AParcel* out = nullptr;
    binder_status_t r = AIBinder_prepareTransaction(hci, &in);
    if (r != STATUS_OK) return r;
    r = AParcel_writeStrongBinder(in, cb);
    if (r != STATUS_OK) { AParcel_delete(in); return r; }
    r = AIBinder_transact(hci, kHciInitialize, &in, &out, 0);
    if (r == STATUS_OK && out) {
        AStatus* status = nullptr;
        if (AParcel_readStatusHeader(out, &status) == STATUS_OK && status) {
            if (!AStatus_isOk(status)) {
                logf("initialize() remote status=%d exc=%d msg=%s",
                     AStatus_getStatus(status), AStatus_getExceptionCode(status),
                     AStatus_getMessage(status) ? AStatus_getMessage(status) : "");
                r = AStatus_getStatus(status);
                if (r == STATUS_OK) r = STATUS_UNKNOWN_ERROR;
            }
            AStatus_delete(status);
        }
    }
    if (out) AParcel_delete(out);
    return r;
}

binder_status_t hciSendPacket(AIBinder* hci, transaction_code_t code, const uint8_t* data, size_t len) {
    AParcel* in = nullptr;
    AParcel* out = nullptr;
    binder_status_t r = AIBinder_prepareTransaction(hci, &in);
    if (r != STATUS_OK) return r;
    r = AParcel_writeByteArray(in, reinterpret_cast<const int8_t*>(data), static_cast<int32_t>(len));
    if (r != STATUS_OK) { AParcel_delete(in); return r; }
    r = AIBinder_transact(hci, code, &in, &out, 0);
    if (r == STATUS_OK && out) {
        AStatus* status = nullptr;
        if (AParcel_readStatusHeader(out, &status) == STATUS_OK && status) {
            if (!AStatus_isOk(status)) r = AStatus_getStatus(status);
            AStatus_delete(status);
        }
    }
    if (out) AParcel_delete(out);
    return r;
}

bool initHal(AIBinder* hci, AIBinder_Class* cbCls, BridgeState* st, AIBinder** outCb) {
    // Best-effort close in case a previous dead client left HAL initialized
    (void)hciClose(hci);
    st->resetInit();

    AIBinder* cb = AIBinder_new(cbCls, st);
    if (!cb) {
        logf("AIBinder_new(cb) failed");
        return false;
    }
    P.markVintf(cb);

    binder_status_t r = hciInitialize(hci, cb);
    if (r != STATUS_OK) {
        logf("IBluetoothHci::initialize() failed: %d", r);
        AIBinder_decStrong(cb);
        return false;
    }
    int32_t initSt = -1;
    if (!st->waitInit(6000, &initSt) || initSt != 0) {
        logf("initializationComplete failed or timed out (status=%d)", initSt);
        (void)hciClose(hci);
        AIBinder_decStrong(cb);
        return false;
    }
    *outCb = cb;
    return true;
}

void printHex(const char* prefix, const std::vector<uint8_t>& v) {
    fprintf(stdout, "%s (%zu bytes):", prefix, v.size());
    for (uint8_t b : v) fprintf(stdout, " %02x", b);
    fputc('\n', stdout);
    fflush(stdout);
}

int runProbe(AIBinder* hci, AIBinder_Class* cbCls) {
    BridgeState st;
    st.probeMode = true;
    AIBinder* cb = nullptr;
    if (!initHal(hci, cbCls, &st, &cb)) return 1;

    // 1. HCI_Reset (OGF=0x03 OCF=0x0003 -> 0x0c03)
    const uint8_t resetCmd[] = { 0x03, 0x0c, 0x00 };
    binder_status_t r = hciSendPacket(hci, kHciSendCmd, resetCmd, sizeof(resetCmd));
    logf("sendHciCommand(HCI_Reset) -> %d", r);

    // 2. Wait briefly for Command Complete of Reset
    {
        std::unique_lock<std::mutex> lk(st.probeMu);
        st.probeCv.wait_for(lk, std::chrono::milliseconds(1500), [&] { return !st.probeEvents.empty(); });
        for (const auto& ev : st.probeEvents) printHex("RX", ev);
        st.probeEvents.clear();
    }

    // 3. HCI_Read_BD_ADDR (OGF=0x04 OCF=0x0009 -> 0x1009)
    const uint8_t bdaddrCmd[] = { 0x09, 0x10, 0x00 };
    r = hciSendPacket(hci, kHciSendCmd, bdaddrCmd, sizeof(bdaddrCmd));
    logf("sendHciCommand(HCI_Read_BD_ADDR) -> %d", r);
    {
        auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(2000);
        bool gotBdaddr = false;
        while (!gotBdaddr) {
            std::unique_lock<std::mutex> lk(st.probeMu);
            if (!st.probeCv.wait_until(lk, deadline, [&] { return !st.probeEvents.empty(); }))
                break;
            auto evs = std::move(st.probeEvents);
            st.probeEvents.clear();
            lk.unlock();
            for (const auto& ev : evs) {
                printHex("RX", ev);
                if (ev.size() >= 13 && ev[0] == 0x04 && ev[1] == 0x0e &&
                    ev[4] == 0x09 && ev[5] == 0x10 && ev[6] == 0x00) {
                    printf("BD_ADDR: %02X:%02X:%02X:%02X:%02X:%02X\n",
                           ev[12], ev[11], ev[10], ev[9], ev[8], ev[7]);
                    fflush(stdout);
                    gotBdaddr = true;
                }
            }
        }
    }

    binder_status_t cr = hciClose(hci);
    logf("IBluetoothHci::close() -> %d", cr);
    AIBinder_decStrong(cb);
    return (r == STATUS_OK && cr == STATUS_OK) ? 0 : 1;
}

int runSocket(AIBinder* hci, AIBinder_Class* cbCls, const char* sockPath) {
    unlink(sockPath);
    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (srv < 0) {
        logf("socket() failed: %s", strerror(errno));
        return 1;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sockPath) >= sizeof(addr.sun_path)) {
        logf("socket path too long: %s", sockPath);
        close(srv);
        return 1;
    }
    strcpy(addr.sun_path, sockPath);
    if (bind(srv, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) < 0) {
        logf("bind(%s) failed: %s", sockPath, strerror(errno));
        close(srv);
        return 1;
    }
    chmod(sockPath, 0600);
    if (listen(srv, 1) < 0) {
        logf("listen() failed: %s", strerror(errno));
        close(srv);
        unlink(sockPath);
        return 1;
    }
    logf("listening on %s", sockPath);

    BridgeState st;
    std::vector<uint8_t> pkt;
    pkt.reserve(4096);

    while (!gStop) {
        struct pollfd pf = { srv, POLLIN, 0 };
        int pr = poll(&pf, 1, 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        int cfd = accept4(srv, nullptr, nullptr, SOCK_CLOEXEC);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            continue;
        }
        logf("client connected (fd=%d), initializing IBluetoothHci", cfd);

        {
            std::lock_guard<std::mutex> lk(st.writeMu);
            st.clientFd = cfd;
        }

        AIBinder* cb = nullptr;
        if (!initHal(hci, cbCls, &st, &cb)) {
            {
                std::lock_guard<std::mutex> lk(st.writeMu);
                st.clientFd = -1;
            }
            close(cfd);
            continue;
        }
        logf("IBluetoothHci initialized; relaying H4 packets");

        // Parse H4 stream from client and dispatch complete packets over AIDL
        while (!gStop) {
            uint8_t h4Type = 0;
            int rr = readExact(cfd, &h4Type, 1);
            if (rr <= 0) break;

            size_t hdrLen = 0;
            transaction_code_t txCode = 0;
            if (h4Type == kH4Cmd) { hdrLen = 3; txCode = kHciSendCmd; }
            else if (h4Type == kH4Acl) { hdrLen = 4; txCode = kHciSendAcl; }
            else if (h4Type == kH4Sco) { hdrLen = 3; txCode = kHciSendSco; }
            else if (h4Type == kH4Iso) { hdrLen = 4; txCode = kHciSendIso; }
            else {
                logf("unexpected H4 packet type 0x%02x from host; dropping connection", h4Type);
                break;
            }

            uint8_t hdr[4];
            rr = readExact(cfd, hdr, hdrLen);
            if (rr <= 0) break;

            size_t bodyLen = 0;
            if (h4Type == kH4Cmd || h4Type == kH4Sco) bodyLen = hdr[2];
            else if (h4Type == kH4Acl) bodyLen = static_cast<size_t>(hdr[2]) | (static_cast<size_t>(hdr[3]) << 8);
            else if (h4Type == kH4Iso) bodyLen = static_cast<size_t>(hdr[2]) | ((static_cast<size_t>(hdr[3]) & 0x3fU) << 8);

            pkt.resize(hdrLen + bodyLen);
            memcpy(pkt.data(), hdr, hdrLen);
            if (bodyLen > 0) {
                rr = readExact(cfd, pkt.data() + hdrLen, bodyLen);
                if (rr <= 0) break;
            }

            binder_status_t tr = hciSendPacket(hci, txCode, pkt.data(), pkt.size());
            if (tr != STATUS_OK) {
                logf("hciSendPacket(type=0x%02x, len=%zu) failed: %d", h4Type, pkt.size(), tr);
                break;
            }
        }

        logf("client disconnected / stopping; closing IBluetoothHci");
        {
            std::lock_guard<std::mutex> lk(st.writeMu);
            st.clientFd = -1;
        }
        close(cfd);
        binder_status_t cr = hciClose(hci);
        logf("IBluetoothHci::close() -> %d", cr);
        AIBinder_decStrong(cb);
    }

    close(srv);
    unlink(sockPath);
    logf("exiting cleanly");
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    signal(SIGTERM, onSignal);
    signal(SIGINT, onSignal);
    signal(SIGPIPE, SIG_IGN);

    bool probe = false;
    const char* sockPath = nullptr;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--probe") == 0) probe = true;
        else if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) sockPath = argv[++i];
        else {
            fprintf(stderr, "Usage: %s --probe | --socket <path>\n", argv[0]);
            return 2;
        }
    }
    if (!probe && !sockPath) {
        fprintf(stderr, "Usage: %s --probe | --socket <path>\n", argv[0]);
        return 2;
    }

    if (!P.load()) return 1;
    P.setThreads(4);
    P.startPool();

    AIBinder* hci = nullptr;
    for (int i = 0; i < 30 && !gStop; i++) {
        hci = P.checkService(kServiceName);
        if (hci) break;
        usleep(100000);
    }
    if (!hci) {
        logf("service %s not found", kServiceName);
        return 1;
    }

    AIBinder_Class* hciCls = AIBinder_Class_define(kHciDesc, cbOnCreate, cbOnDestroy, cbOnTransact);
    if (!AIBinder_associateClass(hci, hciCls)) {
        logf("AIBinder_associateClass(%s) failed", kHciDesc);
        AIBinder_decStrong(hci);
        return 1;
    }

    AIBinder_Class* cbCls = AIBinder_Class_define(kCbDesc, cbOnCreate, cbOnDestroy, cbOnTransact);

    int rc = probe ? runProbe(hci, cbCls) : runSocket(hci, cbCls, sockPath);
    AIBinder_decStrong(hci);
    return rc;
}
