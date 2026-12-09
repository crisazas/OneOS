// OneOS Linux: Android AIDL V3 Radio HAL bridge (SIM + eSIM) for Linux ModemManager.
// Connects directly to rild's live android.hardware.radio.{modem,sim,network,data,messaging}
// services for slot1 (physical SIM) and slot2 (eSIM) via libbinder_ndk.so.
//
// Modes:
//   oneos_ril --probe                     Query both slots and print live JSON status
//   oneos_ril --test-data <slot> <apn>    Test setupDataCall + print IP/DNS + deactivateDataCall
//   oneos_ril --socket <path> [--pidfile <path>]   Run JSON-lines server for guest oneos-mm
//
// Build: linux/cellular/build.sh (Android NDK API 31+, C++17, -lbinder_ndk -llog -ldl)

#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <android/log.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/system_properties.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

static constexpr const char *LOG_TAG = "oneos_ril";
static constexpr int kNumSlots = 2;

static constexpr uint32_t kTxGetInterfaceVersion = 0x00ffffffu;
static constexpr uint32_t kTxGetInterfaceHash    = 0x00fffffeu;
static constexpr int32_t  kRadioVersion          = 3;

// Verified transaction codes & interface hashes from Galaxy S25 android.hardware.radio.*-V3-ndk.so
struct RadioAbi {
    static constexpr const char *kModemDesc     = "android.hardware.radio.modem.IRadioModem";
    static constexpr const char *kModemRespDesc = "android.hardware.radio.modem.IRadioModemResponse";
    static constexpr const char *kModemIndDesc  = "android.hardware.radio.modem.IRadioModemIndication";
    static constexpr const char *kModemHash     = "8586a5528f0085c15cff4b6628f1b8153aca29ad";
    static constexpr uint32_t kModemSetPower    = 16;
    static constexpr uint32_t kModemSetResp     = 17;
    static constexpr uint32_t kModemGetImei     = 18;
    static constexpr uint32_t kModemGetDevId    = 3;
    static constexpr uint32_t kModemRespGetImei = 17;
    static constexpr uint32_t kModemRespDevId   = 4;
    static constexpr uint32_t kModemIndState    = 4;

    static constexpr const char *kSimDesc       = "android.hardware.radio.sim.IRadioSim";
    static constexpr const char *kSimRespDesc   = "android.hardware.radio.sim.IRadioSimResponse";
    static constexpr const char *kSimIndDesc    = "android.hardware.radio.sim.IRadioSimIndication";
    static constexpr const char *kSimHash       = "ea7be3035be8d4869237a6478d2e0bb0efcc1e87";
    static constexpr uint32_t kSimSetResp       = 28;
    static constexpr uint32_t kSimGetStatus     = 9;
    static constexpr uint32_t kSimGetImsi       = 10;
    static constexpr uint32_t kSimAuth          = 19; // requestIccSimAuthentication
    static constexpr uint32_t kSimRespStatus    = 10;
    static constexpr uint32_t kSimRespImsi      = 11;
    static constexpr uint32_t kSimRespAuth      = 20; // requestIccSimAuthenticationResponse

    static constexpr const char *kNetDesc       = "android.hardware.radio.network.IRadioNetwork";
    static constexpr const char *kNetRespDesc   = "android.hardware.radio.network.IRadioNetworkResponse";
    static constexpr const char *kNetIndDesc    = "android.hardware.radio.network.IRadioNetworkIndication";
    static constexpr const char *kNetHash       = "c45c122528c07c449ea08f6eacaace17bb7abc38";
    static constexpr uint32_t kNetSetResp       = 28;
    static constexpr uint32_t kNetGetOp         = 10;
    static constexpr uint32_t kNetGetSig        = 11;
    static constexpr uint32_t kNetGetDataReg    = 7;
    static constexpr uint32_t kNetGetVoiceReg   = 14;
    static constexpr uint32_t kNetRespOp        = 11;
    static constexpr uint32_t kNetRespSig       = 12;
    static constexpr uint32_t kNetRespDataReg   = 8;
    static constexpr uint32_t kNetRespVoiceReg  = 15;
    static constexpr uint32_t kNetIndSig        = 6;
    static constexpr uint32_t kNetIndState      = 9;

    static constexpr const char *kDataDesc      = "android.hardware.radio.data.IRadioData";
    static constexpr const char *kDataRespDesc  = "android.hardware.radio.data.IRadioDataResponse";
    static constexpr const char *kDataIndDesc   = "android.hardware.radio.data.IRadioDataIndication";
    static constexpr const char *kDataHash      = "cd8913a3f9d39f1cc0a5fcf9e90257be94ec38df";
    static constexpr uint32_t kDataSetResp      = 12;
    static constexpr uint32_t kDataSetAllowed   = 8;
    static constexpr uint32_t kDataSetupCall    = 13;
    static constexpr uint32_t kDataDeactCall    = 3;
    static constexpr uint32_t kDataGetList      = 4;
    static constexpr uint32_t kDataRespSetup    = 12;
    static constexpr uint32_t kDataRespDeact    = 4;
    static constexpr uint32_t kDataRespList     = 5;
    static constexpr uint32_t kDataIndList      = 1;

    static constexpr const char *kMsgDesc       = "android.hardware.radio.messaging.IRadioMessaging";
    static constexpr const char *kMsgRespDesc   = "android.hardware.radio.messaging.IRadioMessagingResponse";
    static constexpr const char *kMsgIndDesc    = "android.hardware.radio.messaging.IRadioMessagingIndication";
    static constexpr const char *kMsgHash       = "30b0bc0e84679bc3b5ccb3a52da34c47cda6b7eb";
    static constexpr uint32_t kMsgSetResp       = 20;
    static constexpr uint32_t kMsgGetSmsc       = 8;
    static constexpr uint32_t kMsgSendSms       = 14;
    static constexpr uint32_t kMsgAckSms        = 3;
    static constexpr uint32_t kMsgRespGetSmsc   = 9;
    static constexpr uint32_t kMsgRespSendImsSms= 13;
    static constexpr uint32_t kMsgRespSendSms   = 15;
    static constexpr uint32_t kMsgIndNewSms     = 4;

    static constexpr const char *kVoiceDesc     = "android.hardware.radio.voice.IRadioVoice";
    static constexpr const char *kVoiceRespDesc = "android.hardware.radio.voice.IRadioVoiceResponse";
    static constexpr const char *kVoiceIndDesc  = "android.hardware.radio.voice.IRadioVoiceIndication";
    static constexpr const char *kVoiceHash     = "78fb79bcb32590a868b3eb7affb39ab90e4ca782";
    static constexpr uint32_t kVoiceSetResp     = 34;
    static constexpr uint32_t kVoiceAccept      = 1;
    static constexpr uint32_t kVoiceDial        = 4;
    static constexpr uint32_t kVoiceGetCalls    = 12;
    static constexpr uint32_t kVoiceHangup      = 18;
    static constexpr uint32_t kVoiceReject      = 22;
    static constexpr uint32_t kVoiceDtmf        = 26;
    static constexpr uint32_t kVoiceRespAccept  = 1;
    static constexpr uint32_t kVoiceRespDial    = 5;
    static constexpr uint32_t kVoiceRespCalls   = 13;
    static constexpr uint32_t kVoiceRespHangup  = 19;
    static constexpr uint32_t kVoiceIndRing     = 1;
    static constexpr uint32_t kVoiceIndState    = 2;
};

using fn_checkService = AIBinder *(*)(const char *);
using fn_markVintf    = void (*)(AIBinder *);
using fn_setMaxTh     = bool (*)(uint32_t);
using fn_startPool    = void (*)();

static fn_checkService p_checkService = nullptr;
static fn_markVintf    p_markVintf    = nullptr;
static fn_setMaxTh     p_setMaxTh     = nullptr;
static fn_startPool    p_startPool    = nullptr;

static std::atomic<bool> g_stop{false};
static std::atomic<int32_t> g_serial{100};

static void logi(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[oneos_ril] %s\n", buf);
    fflush(stderr);
    __android_log_write(ANDROID_LOG_INFO, LOG_TAG, buf);
}

static bool init_binder_syms() {
    p_checkService = reinterpret_cast<fn_checkService>(dlsym(RTLD_DEFAULT, "AServiceManager_checkService"));
    p_markVintf    = reinterpret_cast<fn_markVintf>(dlsym(RTLD_DEFAULT, "AIBinder_markVintfStability"));
    p_setMaxTh     = reinterpret_cast<fn_setMaxTh>(dlsym(RTLD_DEFAULT, "ABinderProcess_setThreadPoolMaxThreadCount"));
    p_startPool    = reinterpret_cast<fn_startPool>(dlsym(RTLD_DEFAULT, "ABinderProcess_startThreadPool"));
    if (!p_checkService || !p_setMaxTh || !p_startPool) {
        logi("FATAL: missing libbinder_ndk symbols");
        return false;
    }
    p_setMaxTh(8);
    p_startPool();
    return true;
}

// ---- AParcel helpers ----
static bool str_alloc(void *data, int32_t len, char **out) {
    auto *s = static_cast<std::string *>(data);
    if (len < 0) { s->clear(); *out = nullptr; return true; }
    s->assign(static_cast<size_t>(len), '\0');
    *out = s->data();
    return true;
}

static bool read_string(const AParcel *p, std::string &out) {
    out.clear();
    if (AParcel_readString(p, &out, str_alloc) != STATUS_OK) return false;
    if (!out.empty() && out.back() == '\0') out.pop_back();
    return true;
}

static bool write_string(AParcel *p, const std::string &s) {
    return AParcel_writeString(p, s.c_str(), static_cast<int32_t>(s.size())) == STATUS_OK;
}

static bool read_string_vec(const AParcel *p, std::vector<std::string> &vec) {
    vec.clear();
    int32_t n = 0;
    if (AParcel_readInt32(p, &n) != STATUS_OK) return false;
    if (n <= 0 || n > 64) return true;
    vec.reserve(static_cast<size_t>(n));
    for (int32_t i = 0; i < n; i++) {
        std::string s;
        if (!read_string(p, s)) return false;
        vec.push_back(std::move(s));
    }
    return true;
}

static bool read_byte_vec(const AParcel *p, std::vector<uint8_t> &vec) {
    vec.clear();
    int32_t n = 0;
    if (AParcel_readInt32(p, &n) != STATUS_OK) return false;
    if (n <= 0 || n > 4096) return true;
    vec.resize(static_cast<size_t>(n));
    for (int32_t i = 0; i < n; i++) {
        int8_t b = 0;
        if (AParcel_readByte(p, &b) != STATUS_OK) return false;
        vec[static_cast<size_t>(i)] = static_cast<uint8_t>(b);
    }
    return true;
}

struct ParcelableGuard {
    const AParcel *p;
    int32_t end_pos = -1;
    bool valid = false;

    explicit ParcelableGuard(const AParcel *parcel, bool has_nonnull_prefix = true) : p(parcel) {
        if (has_nonnull_prefix) {
            int32_t nonNull = 0;
            if (AParcel_readInt32(p, &nonNull) != STATUS_OK || nonNull == 0) return;
        }
        int32_t start = AParcel_getDataPosition(p);
        int32_t sz = 0;
        if (AParcel_readInt32(p, &sz) != STATUS_OK || sz < 4) return;
        end_pos = start + sz;
        valid = true;
    }
    bool has_more() const { return valid && AParcel_getDataPosition(p) < end_pos; }
    ~ParcelableGuard() {
        if (valid && end_pos >= 0) AParcel_setDataPosition(p, end_pos);
    }
};

struct RadioRespInfo {
    int32_t type = 0;
    int32_t serial = 0;
    int32_t error = -1;
};

static bool read_resp_info(const AParcel *p, RadioRespInfo &info) {
    ParcelableGuard g(p, true);
    if (!g.valid) return false;
    AParcel_readInt32(p, &info.type);
    AParcel_readInt32(p, &info.serial);
    AParcel_readInt32(p, &info.error);
    return true;
}

static std::string json_escape(const std::string &s) {
    std::string o;
    o.reserve(s.size() + 4);
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') { o.push_back('\\'); o.push_back(static_cast<char>(c)); }
        else if (c < 0x20) { char b[8]; snprintf(b, sizeof(b), "\\u%04x", c); o += b; }
        else o.push_back(static_cast<char>(c));
    }
    return o;
}

static std::string hex_encode(const std::vector<uint8_t> &v) {
    static const char *H = "0123456789ABCDEF";
    std::string s;
    s.reserve(v.size() * 2);
    for (uint8_t b : v) {
        s.push_back(H[b >> 4]);
        s.push_back(H[b & 0xf]);
    }
    return s;
}

// ---- Per-slot cellular state ----
struct DataCallInfo {
    int32_t cause = -1;
    int32_t cid = -1;
    int32_t active = 0;
    int32_t proto = 2;
    std::string ifname;
    std::vector<std::string> addresses;
    std::vector<std::string> dnses;
    std::vector<std::string> gateways;
    std::vector<std::string> pcscf;
    int32_t mtu_v4 = 1500;
    int32_t mtu_v6 = 1500;
};

struct VoiceCallInfo {
    int32_t index = 0;
    int32_t state = 0; // 0=ACTIVE,1=HOLDING,2=DIALING,3=ALERTING,4=INCOMING,5=WAITING
    bool is_mt = false;
    std::string number;
};

struct SlotState {
    int slot = 0; // 0=slot1 (SIM), 1=slot2 (eSIM)

    AIBinder *modem_svc = nullptr;
    AIBinder *sim_svc   = nullptr;
    AIBinder *net_svc   = nullptr;
    AIBinder *data_svc  = nullptr;
    AIBinder *msg_svc   = nullptr;
    AIBinder *voice_svc = nullptr;

    AIBinder *modem_resp = nullptr, *modem_ind = nullptr;
    AIBinder *sim_resp   = nullptr, *sim_ind   = nullptr;
    AIBinder *net_resp   = nullptr, *net_ind   = nullptr;
    AIBinder *data_resp  = nullptr, *data_ind  = nullptr;
    AIBinder *msg_resp   = nullptr, *msg_ind   = nullptr;
    AIBinder *voice_resp = nullptr, *voice_ind = nullptr;

    std::mutex mtx;
    std::condition_variable cv;

    int32_t radio_state = 1; // 0=OFF, 1=UNAVAILABLE, 10=ON
    std::string imei;
    int32_t card_state = 0;  // 0=ABSENT, 1=PRESENT
    std::string iccid;
    std::string eid;
    std::string aid;
    std::string isim_aid;
    std::string imsi;
    std::string op_long;
    std::string op_short;
    std::string op_numeric;
    int32_t data_reg_state = 0; // 1=HOME, 5=ROAMING
    int32_t data_rat = 0;       // 14=LTE, 20=NR
    int32_t voice_reg_state = 0;
    int32_t voice_rat = 0;
    int32_t signal_pct = 0;
    int32_t rsrp_dbm = 0;

    bool has_data_call = false;
    DataCallInfo data_call;
    bool has_ims_call = false;
    DataCallInfo ims_call;
    bool pending_is_ims = false;
    std::vector<int32_t> owned_cids;

    // Pending synchronous wait state
    int32_t last_data_serial = 0;
    int32_t last_data_error = -1;
    bool    last_data_done = false;

    int32_t last_auth_serial = 0;
    int32_t last_auth_error = -1;
    int32_t last_auth_sw1 = 0;
    int32_t last_auth_sw2 = 0;
    std::string last_auth_resp;
    bool    last_auth_done = false;

    int32_t last_sms_serial = 0;
    int32_t last_sms_error = -1;
    int32_t last_sms_ref = -1;
    bool    last_sms_done = false;
    std::string smsc;
    int32_t last_smsc_serial = 0;
    bool    last_smsc_done = false;

    std::vector<VoiceCallInfo> calls;
    int32_t last_voice_serial = 0;
    int32_t last_voice_error = -1;
    bool    last_voice_done = false;

    std::atomic<int> info_updates{0};
};

static SlotState g_slots[kNumSlots];

// Broadcast unsolicited JSON events to connected guest clients
static std::mutex g_clients_mtx;
static std::vector<int> g_client_fds;

static void send_line(int fd, const std::string &line) {
    std::string msg = line + "\n";
    const char *p = msg.data();
    size_t n = msg.size();
    while (n > 0) {
        ssize_t r = ::send(fd, p, n, MSG_NOSIGNAL);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        p += r;
        n -= static_cast<size_t>(r);
    }
}

static void broadcast_event(const std::string &json) {
    std::lock_guard<std::mutex> lk(g_clients_mtx);
    for (int fd : g_client_fds) send_line(fd, json);
}

// ---- Parcelable parsers ----
static bool parse_data_call_result(const AParcel *p, DataCallInfo &dc, bool has_nonnull_prefix = true) {
    ParcelableGuard g(p, has_nonnull_prefix);
    if (!g.valid) return false;
    int64_t retry = 0;
    AParcel_readInt32(p, &dc.cause);
    AParcel_readInt64(p, &retry);
    AParcel_readInt32(p, &dc.cid);
    AParcel_readInt32(p, &dc.active);
    AParcel_readInt32(p, &dc.proto);
    read_string(p, dc.ifname);

    // LinkAddress[]
    dc.addresses.clear();
    int32_t naddr = 0;
    if (AParcel_readInt32(p, &naddr) == STATUS_OK && naddr > 0 && naddr <= 32) {
        for (int32_t i = 0; i < naddr; i++) {
            ParcelableGuard ag(p, true);
            if (!ag.valid) continue;
            std::string addr;
            if (read_string(p, addr) && !addr.empty()) dc.addresses.push_back(addr);
        }
    }
    read_string_vec(p, dc.dnses);
    read_string_vec(p, dc.gateways);
    read_string_vec(p, dc.pcscf);
    if (g.has_more()) AParcel_readInt32(p, &dc.mtu_v4);
    if (g.has_more()) AParcel_readInt32(p, &dc.mtu_v6);
    return true;
}

static int rsrp_to_pct(int32_t rsrp_raw) {
    // Android reports RSRP as positive magnitude (e.g. 95 meaning -95 dBm) or negative (-95).
    if (rsrp_raw == 0 || rsrp_raw == 2147483647 || rsrp_raw == -2147483648) return -1;
    int dbm = (rsrp_raw > 0) ? -rsrp_raw : rsrp_raw;
    if (dbm < -140 || dbm > -40) return -1;
    int pct = (dbm + 120) * 100 / 50; // -120 dBm = 0%, -70 dBm = 100%
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    return pct;
}

static void parse_signal_strength(const AParcel *p, int32_t &out_pct, int32_t &out_rsrp) {
    ParcelableGuard g(p, true);
    if (!g.valid) return;
    int best_pct = -1;
    int best_rsrp = 0;

    // 1. GsmSignalStrength
    {
        ParcelableGuard sub(p, true);
        if (sub.valid) {
            int32_t asu = 99;
            AParcel_readInt32(p, &asu);
            if (asu >= 0 && asu <= 31) best_pct = asu * 100 / 31;
        }
    }
    // 2. CdmaSignalStrength
    { ParcelableGuard sub(p, true); }
    // 3. EvdoSignalStrength
    { ParcelableGuard sub(p, true); }
    // 4. LteSignalStrength (signalStrength, rsrp, rsrq, rssnr, cqi, timingAdvance, cqiTableIndex)
    {
        ParcelableGuard sub(p, true);
        if (sub.valid) {
            int32_t ss = 99, rsrp = 2147483647;
            AParcel_readInt32(p, &ss);
            AParcel_readInt32(p, &rsrp);
            int pct = rsrp_to_pct(rsrp);
            if (pct >= 0) {
                best_pct = pct;
                best_rsrp = (rsrp > 0) ? -rsrp : rsrp;
            }
        }
    }
    // 5. TdscdmaSignalStrength
    { ParcelableGuard sub(p, true); }
    // 6. WcdmaSignalStrength
    {
        ParcelableGuard sub(p, true);
        if (sub.valid && best_pct < 0) {
            int32_t ss = 99, ber = 99, rscp = 2147483647;
            AParcel_readInt32(p, &ss);
            AParcel_readInt32(p, &ber);
            AParcel_readInt32(p, &rscp);
            if (ss >= 0 && ss <= 31) best_pct = ss * 100 / 31;
        }
    }
    // 7. NrSignalStrength (ssRsrp, ssRsrq, ssSinr, csiRsrp, ...)
    if (g.has_more()) {
        ParcelableGuard sub(p, true);
        if (sub.valid) {
            int32_t ss_rsrp = 2147483647;
            AParcel_readInt32(p, &ss_rsrp);
            int pct = rsrp_to_pct(ss_rsrp);
            if (pct >= 0) {
                best_pct = pct;
                best_rsrp = (ss_rsrp > 0) ? -ss_rsrp : ss_rsrp;
            }
        }
    }

    if (best_pct >= 0) {
        out_pct = best_pct;
        out_rsrp = best_rsrp;
    }
}

// ---- Callback context & generic meta transaction handler ----
struct CbCtx {
    SlotState *s;
    const char *hash;
    bool is_ind;
};

static bool handle_meta_tx(transaction_code_t code, AParcel *out, const char *hash) {
    if (code == kTxGetInterfaceVersion) {
        AParcel_writeInt32(out, 0);
        AParcel_writeInt32(out, kRadioVersion);
        return true;
    }
    if (code == kTxGetInterfaceHash) {
        AParcel_writeInt32(out, 0);
        AParcel_writeString(out, hash, static_cast<int32_t>(strlen(hash)));
        return true;
    }
    return false;
}

static void *cb_onCreate(void *args) { return args; }
static void cb_onDestroy(void *ud) { delete static_cast<CbCtx *>(ud); }

// ---- Binder callback dispatchers ----
static binder_status_t on_modem_tx(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out) {
    auto *ctx = static_cast<CbCtx *>(AIBinder_getUserData(b));
    if (handle_meta_tx(code, out, ctx->hash)) return STATUS_OK;
    SlotState *s = ctx->s;

    if (ctx->is_ind) {
        if (code == RadioAbi::kModemIndState) {
            int32_t itype = 0, rstate = 0;
            AParcel_readInt32(in, &itype);
            AParcel_readInt32(in, &rstate);
            std::lock_guard<std::mutex> lk(s->mtx);
            s->radio_state = rstate;
        }
        return STATUS_OK;
    }

    RadioRespInfo ri;
    if (!read_resp_info(in, ri)) return STATUS_OK;
    if (code == RadioAbi::kModemRespGetImei && ri.error == 0) {
        ParcelableGuard g(in, true);
        if (g.valid) {
            int32_t type = 0;
            std::string imei;
            AParcel_readInt32(in, &type);
            if (read_string(in, imei) && !imei.empty()) {
                std::lock_guard<std::mutex> lk(s->mtx);
                s->imei = imei;
                s->info_updates++;
                s->cv.notify_all();
            }
        }
    } else if (code == RadioAbi::kModemRespDevId && ri.error == 0) {
        std::string imei;
        if (read_string(in, imei) && !imei.empty()) {
            std::lock_guard<std::mutex> lk(s->mtx);
            if (s->imei.empty()) s->imei = imei;
            s->info_updates++;
            s->cv.notify_all();
        }
    }
    return STATUS_OK;
}

static void sim_request_imsi(SlotState *s, const std::string &aid);

static binder_status_t on_sim_tx(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out) {
    auto *ctx = static_cast<CbCtx *>(AIBinder_getUserData(b));
    if (handle_meta_tx(code, out, ctx->hash)) return STATUS_OK;
    SlotState *s = ctx->s;
    if (ctx->is_ind) return STATUS_OK;

    RadioRespInfo ri;
    if (!read_resp_info(in, ri)) return STATUS_OK;
    if (code == RadioAbi::kSimRespStatus && ri.error == 0) {
        ParcelableGuard g(in, true);
        if (g.valid) {
            int32_t cstate = 0, pin = 0, gsmIdx = -1, cdmaIdx = -1, imsIdx = -1;
            AParcel_readInt32(in, &cstate);
            AParcel_readInt32(in, &pin);
            AParcel_readInt32(in, &gsmIdx);
            AParcel_readInt32(in, &cdmaIdx);
            AParcel_readInt32(in, &imsIdx);

            std::string chosen_aid, chosen_isim_aid;
            int32_t napps = 0;
            if (AParcel_readInt32(in, &napps) == STATUS_OK && napps > 0 && napps <= 32) {
                for (int32_t i = 0; i < napps; i++) {
                    ParcelableGuard ag(in, true);
                    if (!ag.valid) continue;
                    int32_t appType = 0, appState = 0, perso = 0;
                    std::string aid;
                    AParcel_readInt32(in, &appType);
                    AParcel_readInt32(in, &appState);
                    AParcel_readInt32(in, &perso);
                    read_string(in, aid);
                    if (i == gsmIdx || (chosen_aid.empty() && !aid.empty() && (appType == 1 || appType == 2)))
                        chosen_aid = aid;
                    if (i == imsIdx || (chosen_isim_aid.empty() && !aid.empty() && appType == 5))
                        chosen_isim_aid = aid;
                }
            }
            std::string atr, iccid, eid;
            if (g.has_more()) read_string(in, atr);
            if (g.has_more()) read_string(in, iccid);
            if (g.has_more()) read_string(in, eid);

            {
                std::lock_guard<std::mutex> lk(s->mtx);
                s->card_state = cstate;
                s->iccid = iccid;
                s->eid = eid;
                s->aid = chosen_aid;
                s->isim_aid = chosen_isim_aid;
                s->info_updates++;
                s->cv.notify_all();
            }
            if (cstate == 1 && !chosen_aid.empty())
                sim_request_imsi(s, chosen_aid);
        }
    } else if (code == RadioAbi::kSimRespImsi && ri.error == 0) {
        std::string imsi;
        if (read_string(in, imsi)) {
            std::lock_guard<std::mutex> lk(s->mtx);
            s->imsi = imsi;
            s->info_updates++;
            s->cv.notify_all();
        }
    } else if (code == RadioAbi::kSimRespAuth) {
        int32_t sw1 = 0, sw2 = 0;
        std::string sim_resp;
        if (ri.error == 0) {
            ParcelableGuard ig(in, true);
            if (ig.valid) {
                AParcel_readInt32(in, &sw1);
                AParcel_readInt32(in, &sw2);
                read_string(in, sim_resp);
            }
        }
        std::lock_guard<std::mutex> lk(s->mtx);
        if (ri.serial == s->last_auth_serial) {
            s->last_auth_error = ri.error;
            s->last_auth_sw1 = sw1;
            s->last_auth_sw2 = sw2;
            s->last_auth_resp = sim_resp;
            s->last_auth_done = true;
            s->cv.notify_all();
        }
        logi("slot%d simAuth resp serial=%d err=%d sw=%02x%02x len=%zu",
             s->slot + 1, ri.serial, ri.error, sw1 & 0xff, sw2 & 0xff, sim_resp.size());
    }
    return STATUS_OK;
}

static binder_status_t on_net_tx(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out) {
    auto *ctx = static_cast<CbCtx *>(AIBinder_getUserData(b));
    if (handle_meta_tx(code, out, ctx->hash)) return STATUS_OK;
    SlotState *s = ctx->s;

    if (ctx->is_ind) {
        if (code == RadioAbi::kNetIndSig) {
            int32_t itype = 0;
            AParcel_readInt32(in, &itype);
            int32_t pct = -1, rsrp = 0;
            parse_signal_strength(in, pct, rsrp);
            if (pct >= 0) {
                {
                    std::lock_guard<std::mutex> lk(s->mtx);
                    s->signal_pct = pct;
                    s->rsrp_dbm = rsrp;
                }
                char j[160];
                snprintf(j, sizeof(j), "{\"event\":\"signal\",\"slot\":%d,\"signal_pct\":%d,\"rsrp\":%d}",
                         s->slot, pct, rsrp);
                broadcast_event(j);
            }
        } else if (code == RadioAbi::kNetIndState) {
            char j[96];
            snprintf(j, sizeof(j), "{\"event\":\"network_changed\",\"slot\":%d}", s->slot);
            broadcast_event(j);
        }
        return STATUS_OK;
    }

    RadioRespInfo ri;
    if (!read_resp_info(in, ri)) return STATUS_OK;
    if (code == RadioAbi::kNetRespOp && ri.error == 0) {
        std::string lo, sh, num;
        read_string(in, lo);
        read_string(in, sh);
        read_string(in, num);
        std::lock_guard<std::mutex> lk(s->mtx);
        s->op_long = lo;
        s->op_short = sh;
        s->op_numeric = num;
        s->info_updates++;
        s->cv.notify_all();
    } else if (code == RadioAbi::kNetRespSig && ri.error == 0) {
        int32_t pct = -1, rsrp = 0;
        parse_signal_strength(in, pct, rsrp);
        if (pct >= 0) {
            std::lock_guard<std::mutex> lk(s->mtx);
            s->signal_pct = pct;
            s->rsrp_dbm = rsrp;
            s->info_updates++;
            s->cv.notify_all();
        }
    } else if ((code == RadioAbi::kNetRespDataReg || code == RadioAbi::kNetRespVoiceReg) && ri.error == 0) {
        ParcelableGuard g(in, true);
        if (g.valid) {
            int32_t regState = 0, rat = 0;
            AParcel_readInt32(in, &regState);
            AParcel_readInt32(in, &rat);
            std::lock_guard<std::mutex> lk(s->mtx);
            if (code == RadioAbi::kNetRespDataReg) {
                s->data_reg_state = regState;
                s->data_rat = rat;
            } else {
                s->voice_reg_state = regState;
                s->voice_rat = rat;
            }
            s->info_updates++;
            s->cv.notify_all();
        }
    }
    return STATUS_OK;
}

static binder_status_t on_data_tx(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out) {
    auto *ctx = static_cast<CbCtx *>(AIBinder_getUserData(b));
    if (handle_meta_tx(code, out, ctx->hash)) return STATUS_OK;
    SlotState *s = ctx->s;

    if (ctx->is_ind) {
        if (code == RadioAbi::kDataIndList) {
            int32_t itype = 0, n = 0;
            AParcel_readInt32(in, &itype);
            AParcel_readInt32(in, &n);
            bool found_net = false, found_ims = false;
            DataCallInfo best_net, best_ims;
            for (int32_t i = 0; i < n && i < 16; i++) {
                DataCallInfo dc;
                if (parse_data_call_result(in, dc, true) && dc.active > 0 && !dc.ifname.empty()) {
                    bool is_ims = !dc.pcscf.empty() || (s->has_ims_call && dc.cid == s->ims_call.cid);
                    if (is_ims) { best_ims = dc; found_ims = true; }
                    else { best_net = dc; found_net = true; }
                }
            }
            {
                std::lock_guard<std::mutex> lk(s->mtx);
                s->has_data_call = found_net;
                if (found_net) s->data_call = best_net;
                else s->data_call = DataCallInfo{};
                s->has_ims_call = found_ims;
                if (found_ims) s->ims_call = best_ims;
                else s->ims_call = DataCallInfo{};
            }
            char j[160];
            snprintf(j, sizeof(j), "{\"event\":\"data_changed\",\"slot\":%d,\"active\":%s,\"ifname\":\"%s\"}",
                     s->slot, found_net ? "true" : "false", json_escape(found_net ? best_net.ifname : "").c_str());
            broadcast_event(j);
        }
        return STATUS_OK;
    }

    RadioRespInfo ri;
    if (!read_resp_info(in, ri)) return STATUS_OK;

    if (code == RadioAbi::kDataRespSetup) {
        DataCallInfo dc;
        if (ri.error == 0) parse_data_call_result(in, dc, true);
        std::lock_guard<std::mutex> lk(s->mtx);
        bool is_ims = s->pending_is_ims || !dc.pcscf.empty();
        if (ri.error == 0 && dc.cause == 0 && !dc.ifname.empty()) {
            if (is_ims) {
                s->has_ims_call = true;
                s->ims_call = dc;
            } else {
                s->has_data_call = true;
                s->data_call = dc;
            }
            if (dc.cid >= 0) s->owned_cids.push_back(dc.cid);
        }
        if (ri.serial == s->last_data_serial) {
            s->last_data_error = (ri.error != 0) ? ri.error : dc.cause;
            s->last_data_done = true;
            s->pending_is_ims = false;
            s->cv.notify_all();
        }
        logi("slot%d setupDataCallResponse(%s) serial=%d err=%d cause=%d cid=%d active=%d if=%s naddr=%zu npcscf=%zu",
             s->slot + 1, is_ims ? "ims" : "net", ri.serial, ri.error, dc.cause, dc.cid, dc.active,
             dc.ifname.c_str(), dc.addresses.size(), dc.pcscf.size());
    } else if (code == RadioAbi::kDataRespDeact) {
        std::lock_guard<std::mutex> lk(s->mtx);
        if (s->pending_is_ims) {
            s->has_ims_call = false;
            s->ims_call = DataCallInfo{};
        } else {
            s->has_data_call = false;
            s->data_call = DataCallInfo{};
        }
        if (ri.serial == s->last_data_serial) {
            s->last_data_error = ri.error;
            s->last_data_done = true;
            s->pending_is_ims = false;
            s->cv.notify_all();
        }
    } else if (code == RadioAbi::kDataRespList && ri.error == 0) {
        int32_t n = 0;
        AParcel_readInt32(in, &n);
        bool found_net = false, found_ims = false;
        DataCallInfo best_net, best_ims;
        for (int32_t i = 0; i < n && i < 16; i++) {
            DataCallInfo dc;
            if (parse_data_call_result(in, dc, true) && dc.active > 0 && !dc.ifname.empty()) {
                bool is_ims = !dc.pcscf.empty() || (s->has_ims_call && dc.cid == s->ims_call.cid);
                if (is_ims) { best_ims = dc; found_ims = true; }
                else { best_net = dc; found_net = true; }
            }
        }
        std::lock_guard<std::mutex> lk(s->mtx);
        s->has_data_call = found_net;
        if (found_net) s->data_call = best_net;
        if (found_ims) { s->has_ims_call = true; s->ims_call = best_ims; }
        s->info_updates++;
        s->cv.notify_all();
    }
    return STATUS_OK;
}

static void msg_ack_sms(SlotState *s, bool ok);

static binder_status_t on_msg_tx(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out) {
    auto *ctx = static_cast<CbCtx *>(AIBinder_getUserData(b));
    if (handle_meta_tx(code, out, ctx->hash)) return STATUS_OK;
    SlotState *s = ctx->s;

    if (ctx->is_ind) {
        if (code == RadioAbi::kMsgIndNewSms) {
            int32_t itype = 0;
            AParcel_readInt32(in, &itype);
            std::vector<uint8_t> pdu;
            if (read_byte_vec(in, pdu) && !pdu.empty()) {
                std::string hex = hex_encode(pdu);
                logi("slot%d inbound SMS (%zu bytes)", s->slot + 1, pdu.size());
                msg_ack_sms(s, true);
                broadcast_event("{\"event\":\"sms\",\"slot\":" + std::to_string(s->slot) +
                                ",\"pdu\":\"" + hex + "\"}");
            }
        }
        return STATUS_OK;
    }

    RadioRespInfo ri;
    if (!read_resp_info(in, ri)) return STATUS_OK;
    if (code == RadioAbi::kMsgRespSendSms || code == RadioAbi::kMsgRespSendImsSms) {
        int32_t msgRef = -1, errCode = -1;
        if (ri.error == 0) {
            ParcelableGuard g(in, true);
            if (g.valid) {
                std::string ackPdu;
                AParcel_readInt32(in, &msgRef);
                read_string(in, ackPdu);
                AParcel_readInt32(in, &errCode);
            }
        }
        std::lock_guard<std::mutex> lk(s->mtx);
        if (ri.serial == s->last_sms_serial) {
            s->last_sms_error = ri.error;
            s->last_sms_ref = msgRef;
            s->last_sms_done = true;
            s->cv.notify_all();
        }
        logi("slot%d sendSmsResponse(code=%u) serial=%d err=%d ref=%d errCode=%d",
             s->slot + 1, (unsigned)code, ri.serial, ri.error, msgRef, errCode);
    } else if (code == RadioAbi::kMsgRespGetSmsc) {
        std::string smsc;
        if (ri.error == 0) read_string(in, smsc);
        std::lock_guard<std::mutex> lk(s->mtx);
        if (!smsc.empty()) s->smsc = smsc;
        if (ri.serial == s->last_smsc_serial) {
            s->last_smsc_done = true;
            s->cv.notify_all();
        }
        logi("slot%d getSmscAddressResponse serial=%d err=%d smsc='%s'",
             s->slot + 1, ri.serial, ri.error, smsc.c_str());
    }
    return STATUS_OK;
}

static int32_t call_oneway_serial(AIBinder *svc, uint32_t tx);

static std::string calls_to_json(const std::vector<VoiceCallInfo> &calls) {
    std::ostringstream o;
    o << "[";
    for (size_t i = 0; i < calls.size(); i++) {
        if (i) o << ",";
        o << "{\"index\":" << calls[i].index
          << ",\"state\":" << calls[i].state
          << ",\"mt\":" << (calls[i].is_mt ? "true" : "false")
          << ",\"number\":\"" << json_escape(calls[i].number) << "\"}";
    }
    o << "]";
    return o.str();
}

static binder_status_t on_voice_tx(AIBinder *b, transaction_code_t code, const AParcel *in, AParcel *out) {
    auto *ctx = static_cast<CbCtx *>(AIBinder_getUserData(b));
    if (handle_meta_tx(code, out, ctx->hash)) return STATUS_OK;
    SlotState *s = ctx->s;

    if (ctx->is_ind) {
        if (code == RadioAbi::kVoiceIndState || code == RadioAbi::kVoiceIndRing) {
            logi("slot%d voice indication code=%u -> querying getCurrentCalls", s->slot + 1, code);
            call_oneway_serial(s->voice_svc, RadioAbi::kVoiceGetCalls);
        }
        return STATUS_OK;
    }

    RadioRespInfo ri;
    if (!read_resp_info(in, ri)) return STATUS_OK;

    if (code == RadioAbi::kVoiceRespCalls) {
        std::vector<VoiceCallInfo> list;
        if (ri.error == 0) {
            int32_t n = 0;
            if (AParcel_readInt32(in, &n) == STATUS_OK && n > 0 && n <= 16) {
                for (int32_t i = 0; i < n; i++) {
                    ParcelableGuard cg(in, true);
                    if (!cg.valid) continue;
                    VoiceCallInfo vc;
                    int32_t toa = 0;
                    bool mpty = false, is_voice = true, is_vp = false;
                    int8_t als = 0;
                    AParcel_readInt32(in, &vc.state);
                    AParcel_readInt32(in, &vc.index);
                    AParcel_readInt32(in, &toa);
                    AParcel_readBool(in, &mpty);
                    AParcel_readBool(in, &vc.is_mt);
                    AParcel_readByte(in, &als);
                    AParcel_readBool(in, &is_voice);
                    AParcel_readBool(in, &is_vp);
                    read_string(in, vc.number);
                    list.push_back(std::move(vc));
                }
            }
        }
        std::string cj;
        {
            std::lock_guard<std::mutex> lk(s->mtx);
            s->calls = list;
            cj = calls_to_json(s->calls);
            if (ri.serial == s->last_voice_serial) {
                s->last_voice_error = ri.error;
                s->last_voice_done = true;
                s->cv.notify_all();
            }
        }
        broadcast_event("{\"event\":\"calls\",\"slot\":" + std::to_string(s->slot) + ",\"calls\":" + cj + "}");
    } else if (code == RadioAbi::kVoiceRespDial || code == RadioAbi::kVoiceRespHangup ||
               code == RadioAbi::kVoiceRespAccept) {
        logi("slot%d voice resp code=%u serial=%d err=%d", s->slot + 1, code, ri.serial, ri.error);
        {
            std::lock_guard<std::mutex> lk(s->mtx);
            if (ri.serial == s->last_voice_serial) {
                s->last_voice_error = ri.error;
                s->last_voice_done = true;
                s->cv.notify_all();
            }
        }
        call_oneway_serial(s->voice_svc, RadioAbi::kVoiceGetCalls);
    }
    return STATUS_OK;
}

// ---- Outgoing AIDL helpers ----
static AIBinder_Class *get_or_define_class(const char *desc, AIBinder_Class_onTransact fn) {
    static std::mutex m;
    static std::unordered_map<std::string, AIBinder_Class *> cache;
    std::lock_guard<std::mutex> lk(m);
    auto it = cache.find(desc);
    if (it != cache.end()) return it->second;
    AIBinder_Class *cls = AIBinder_Class_define(desc, cb_onCreate, cb_onDestroy, fn);
    cache.emplace(desc, cls);
    return cls;
}

static binder_status_t proxy_dummy_tx(AIBinder *, transaction_code_t, const AParcel *, AParcel *) {
    return STATUS_UNKNOWN_TRANSACTION;
}

static AIBinder *make_cb(const char *desc, const char *hash, SlotState *s, bool is_ind,
                         AIBinder_Class_onTransact fn) {
    AIBinder_Class *cls = get_or_define_class(desc, fn);
    AIBinder *b = AIBinder_new(cls, new CbCtx{s, hash, is_ind});
    if (p_markVintf) p_markVintf(b);
    return b;
}

static bool call_set_response_functions(AIBinder *svc, uint32_t tx, AIBinder *resp, AIBinder *ind) {
    if (!svc) return false;
    AParcel *in = nullptr, *out = nullptr;
    binder_status_t st = AIBinder_prepareTransaction(svc, &in);
    if (st != STATUS_OK) { logi("prepareTransaction failed: %d", st); return false; }
    AParcel_writeStrongBinder(in, resp);
    AParcel_writeStrongBinder(in, ind);
    st = AIBinder_transact(svc, tx, &in, &out, 0);
    int32_t ex = 0;
    if (st == STATUS_OK && out && AParcel_getDataSize(out) >= 4) AParcel_readInt32(out, &ex);
    if (st != STATUS_OK || ex != 0) logi("setResponseFunctions tx=%u st=%d ex=%d", tx, st, ex);
    if (out) AParcel_delete(out);
    return st == STATUS_OK && ex == 0;
}

static int32_t call_oneway_serial(AIBinder *svc, uint32_t tx) {
    if (!svc) return -1;
    int32_t ser = g_serial.fetch_add(1);
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    binder_status_t st = AIBinder_transact(svc, tx, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    return st == STATUS_OK ? ser : -1;
}

static void sim_request_imsi(SlotState *s, const std::string &aid) {
    if (!s->sim_svc) return;
    int32_t ser = g_serial.fetch_add(1);
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s->sim_svc, &in) != STATUS_OK) return;
    AParcel_writeInt32(in, ser);
    write_string(in, aid);
    AIBinder_transact(s->sim_svc, RadioAbi::kSimGetImsi, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
}

static void msg_ack_sms(SlotState *s, bool ok) {
    if (!s->msg_svc) return;
    int32_t ser = g_serial.fetch_add(1);
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s->msg_svc, &in) != STATUS_OK) return;
    AParcel_writeInt32(in, ser);
    AParcel_writeBool(in, ok);
    AParcel_writeInt32(in, 0); // cause = 0
    AIBinder_transact(s->msg_svc, RadioAbi::kMsgAckSms, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
}

static bool connect_slot(SlotState &s, int idx) {
    s.slot = idx;
    const char *suf = (idx == 0) ? "/slot1" : "/slot2";

    auto get_svc = [&](const char *desc) -> AIBinder * {
        std::string name = std::string(desc) + suf;
        AIBinder *b = p_checkService(name.c_str());
        if (!b) {
            logi("slot%d: service %s not found", idx + 1, name.c_str());
            return nullptr;
        }
        AIBinder_Class *cls = get_or_define_class(desc, proxy_dummy_tx);
        if (!AIBinder_associateClass(b, cls)) {
            logi("slot%d: AIBinder_associateClass(%s) failed", idx + 1, desc);
            AIBinder_decStrong(b);
            return nullptr;
        }
        return b;
    };

    s.modem_svc = get_svc(RadioAbi::kModemDesc);
    s.sim_svc   = get_svc(RadioAbi::kSimDesc);
    s.net_svc   = get_svc(RadioAbi::kNetDesc);
    s.data_svc  = get_svc(RadioAbi::kDataDesc);
    s.msg_svc   = get_svc(RadioAbi::kMsgDesc);
    s.voice_svc = get_svc(RadioAbi::kVoiceDesc);

    if (s.modem_svc) {
        s.modem_resp = make_cb(RadioAbi::kModemRespDesc, RadioAbi::kModemHash, &s, false, on_modem_tx);
        s.modem_ind  = make_cb(RadioAbi::kModemIndDesc,  RadioAbi::kModemHash, &s, true,  on_modem_tx);
        bool ok = call_set_response_functions(s.modem_svc, RadioAbi::kModemSetResp, s.modem_resp, s.modem_ind);
        logi("slot%d IRadioModem::setResponseFunctions = %d", idx + 1, ok ? 1 : 0);
    }
    if (s.sim_svc) {
        s.sim_resp = make_cb(RadioAbi::kSimRespDesc, RadioAbi::kSimHash, &s, false, on_sim_tx);
        s.sim_ind  = make_cb(RadioAbi::kSimIndDesc,  RadioAbi::kSimHash, &s, true,  on_sim_tx);
        bool ok = call_set_response_functions(s.sim_svc, RadioAbi::kSimSetResp, s.sim_resp, s.sim_ind);
        logi("slot%d IRadioSim::setResponseFunctions = %d", idx + 1, ok ? 1 : 0);
    }
    if (s.net_svc) {
        s.net_resp = make_cb(RadioAbi::kNetRespDesc, RadioAbi::kNetHash, &s, false, on_net_tx);
        s.net_ind  = make_cb(RadioAbi::kNetIndDesc,  RadioAbi::kNetHash, &s, true,  on_net_tx);
        bool ok = call_set_response_functions(s.net_svc, RadioAbi::kNetSetResp, s.net_resp, s.net_ind);
        logi("slot%d IRadioNetwork::setResponseFunctions = %d", idx + 1, ok ? 1 : 0);
    }
    if (s.data_svc) {
        s.data_resp = make_cb(RadioAbi::kDataRespDesc, RadioAbi::kDataHash, &s, false, on_data_tx);
        s.data_ind  = make_cb(RadioAbi::kDataIndDesc,  RadioAbi::kDataHash, &s, true,  on_data_tx);
        bool ok = call_set_response_functions(s.data_svc, RadioAbi::kDataSetResp, s.data_resp, s.data_ind);
        logi("slot%d IRadioData::setResponseFunctions = %d", idx + 1, ok ? 1 : 0);
    }
    if (s.msg_svc) {
        s.msg_resp = make_cb(RadioAbi::kMsgRespDesc, RadioAbi::kMsgHash, &s, false, on_msg_tx);
        s.msg_ind  = make_cb(RadioAbi::kMsgIndDesc,  RadioAbi::kMsgHash, &s, true,  on_msg_tx);
        bool ok = call_set_response_functions(s.msg_svc, RadioAbi::kMsgSetResp, s.msg_resp, s.msg_ind);
        logi("slot%d IRadioMessaging::setResponseFunctions = %d", idx + 1, ok ? 1 : 0);
    }
    if (s.voice_svc) {
        s.voice_resp = make_cb(RadioAbi::kVoiceRespDesc, RadioAbi::kVoiceHash, &s, false, on_voice_tx);
        s.voice_ind  = make_cb(RadioAbi::kVoiceIndDesc,  RadioAbi::kVoiceHash, &s, true,  on_voice_tx);
        bool ok = call_set_response_functions(s.voice_svc, RadioAbi::kVoiceSetResp, s.voice_resp, s.voice_ind);
        logi("slot%d IRadioVoice::setResponseFunctions = %d", idx + 1, ok ? 1 : 0);
    }
    return s.data_svc != nullptr;
}

static void refresh_slot(SlotState &s, int wait_ms = 600) {
    int before = s.info_updates.load();
    call_oneway_serial(s.modem_svc, RadioAbi::kModemGetImei);
    call_oneway_serial(s.modem_svc, RadioAbi::kModemGetDevId);
    call_oneway_serial(s.sim_svc,   RadioAbi::kSimGetStatus);
    call_oneway_serial(s.net_svc,   RadioAbi::kNetGetOp);
    call_oneway_serial(s.net_svc,   RadioAbi::kNetGetSig);
    call_oneway_serial(s.net_svc,   RadioAbi::kNetGetDataReg);
    call_oneway_serial(s.net_svc,   RadioAbi::kNetGetVoiceReg);
    call_oneway_serial(s.data_svc,  RadioAbi::kDataGetList);
    call_oneway_serial(s.msg_svc,   RadioAbi::kMsgGetSmsc);
    if (wait_ms > 0) {
        std::unique_lock<std::mutex> lk(s.mtx);
        s.cv.wait_for(lk, std::chrono::milliseconds(wait_ms), [&] {
            return s.info_updates.load() >= before + 6;
        });
    }
}

static int32_t do_data_up(SlotState &s, const std::string &apn, const std::string &user,
                          const std::string &pass, bool roaming, int32_t proto, bool is_ims = false) {
    if (!s.data_svc) return -1;

    // 1. DSDS: for default internet data, ensure other slot releases data allowance if idle
    if (!is_ims) {
        int other = (s.slot == 0) ? 1 : 0;
        if (g_slots[other].data_svc) {
            bool other_active = false;
            {
                std::lock_guard<std::mutex> lk(g_slots[other].mtx);
                other_active = g_slots[other].has_data_call;
            }
            if (!other_active) {
                AParcel *in = nullptr, *out = nullptr;
                if (AIBinder_prepareTransaction(g_slots[other].data_svc, &in) == STATUS_OK) {
                    AParcel_writeInt32(in, g_serial.fetch_add(1));
                    AParcel_writeBool(in, false);
                    AIBinder_transact(g_slots[other].data_svc, RadioAbi::kDataSetAllowed, &in, &out, FLAG_ONEWAY);
                    if (out) AParcel_delete(out);
                }
            }
        }
    }
    {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(s.data_svc, &in) == STATUS_OK) {
            AParcel_writeInt32(in, g_serial.fetch_add(1));
            AParcel_writeBool(in, true);
            AIBinder_transact(s.data_svc, RadioAbi::kDataSetAllowed, &in, &out, FLAG_ONEWAY);
            if (out) AParcel_delete(out);
        }
    }

    // 2. Determine accessNetwork from current RAT (3=EUTRAN, 6=NGRAN, 2=UTRAN, 1=GERAN)
    int32_t accessNet = 3; // EUTRAN default
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        if (s.data_rat == 20) accessNet = 6;
        else if (s.data_rat == 3 || s.data_rat == 9 || s.data_rat == 10 || s.data_rat == 11 || s.data_rat == 15) accessNet = 2;
        else if (s.data_rat == 1 || s.data_rat == 2 || s.data_rat == 16) accessNet = 1;
    }

    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_data_serial = ser;
        s.last_data_error = -1;
        s.last_data_done = false;
        s.pending_is_ims = is_ims;
    }

    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.data_svc, &in) != STATUS_OK) return -1;

    AParcel_writeInt32(in, ser);
    AParcel_writeInt32(in, accessNet);

    // DataProfileInfo (non-null parcelable)
    AParcel_writeInt32(in, 1);
    int32_t dp_start = AParcel_getDataPosition(in);
    AParcel_writeInt32(in, 0); // size placeholder
    AParcel_writeInt32(in, is_ims ? 2 : 0); // profileId (0=DEFAULT, 2=IMS)
    write_string(in, apn);
    AParcel_writeInt32(in, proto); // protocol (0=IP, 1=IPV6, 2=IPV4V6)
    AParcel_writeInt32(in, proto); // roamingProtocol
    AParcel_writeInt32(in, user.empty() ? 0 : 3); // authType (0=NONE, 3=PAP_OR_CHAP)
    write_string(in, user);
    write_string(in, pass);
    AParcel_writeInt32(in, 1); // type = THREE_GPP
    AParcel_writeInt32(in, 0); // maxConnsTime
    AParcel_writeInt32(in, 0); // maxConns
    AParcel_writeInt32(in, 0); // waitTime
    AParcel_writeBool(in, true); // enabled
    AParcel_writeInt32(in, is_ims ? 64 : 17); // supportedApnTypesBitmask (64=IMS, 17=DEFAULT|SUPL)
    AParcel_writeInt32(in, 0); // bearerBitmask = ALL
    AParcel_writeInt32(in, 0); // mtuV4
    AParcel_writeInt32(in, 0); // mtuV6
    AParcel_writeBool(in, true);  // preferred
    AParcel_writeBool(in, false); // persistent
    AParcel_writeBool(in, false); // alwaysOn
    // TrafficDescriptor (non-nullable parcelable in IRadioData V3)
    AParcel_writeInt32(in, 1);
    {
        int32_t td_start = AParcel_getDataPosition(in);
        AParcel_writeInt32(in, 0); // size placeholder
        write_string(in, apn);     // dnn = apn
        AParcel_writeInt32(in, 0); // osAppId = null
        int32_t td_end = AParcel_getDataPosition(in);
        AParcel_setDataPosition(in, td_start);
        AParcel_writeInt32(in, td_end - td_start);
        AParcel_setDataPosition(in, td_end);
    }
    AParcel_writeInt32(in, 1);    // infrastructure = CELLULAR (V3)
    int32_t dp_end = AParcel_getDataPosition(in);
    AParcel_setDataPosition(in, dp_start);
    AParcel_writeInt32(in, dp_end - dp_start);
    AParcel_setDataPosition(in, dp_end);

    AParcel_writeBool(in, roaming); // roamingAllowed
    AParcel_writeInt32(in, 1);      // reason = NORMAL
    AParcel_writeInt32(in, 0);      // LinkAddress[] addresses (empty)
    AParcel_writeInt32(in, 0);      // string[] dnses (empty)
    AParcel_writeInt32(in, 0);      // pduSessionId
    AParcel_writeInt32(in, 0);      // optional SliceInfo = null
    AParcel_writeBool(in, true);    // matchAllRuleAllowed

    binder_status_t st = AIBinder_transact(s.data_svc, RadioAbi::kDataSetupCall, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    if (st != STATUS_OK) return -2;

    std::unique_lock<std::mutex> lk(s.mtx);
    if (!s.cv.wait_for(lk, std::chrono::seconds(15), [&] { return s.last_data_done; }))
        return -110; // timeout
    return s.last_data_error;
}

static int32_t do_data_down(SlotState &s, int32_t cid) {
    if (!s.data_svc) return -1;
    if (cid < 0) {
        std::lock_guard<std::mutex> lk(s.mtx);
        if (s.has_data_call) cid = s.data_call.cid;
    }
    if (cid < 0) return 0;

    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_data_serial = ser;
        s.last_data_error = -1;
        s.last_data_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.data_svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    AParcel_writeInt32(in, cid);
    AParcel_writeInt32(in, 1); // NORMAL
    binder_status_t st = AIBinder_transact(s.data_svc, RadioAbi::kDataDeactCall, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    if (st != STATUS_OK) return -2;

    std::unique_lock<std::mutex> lk(s.mtx);
    if (!s.cv.wait_for(lk, std::chrono::seconds(10), [&] { return s.last_data_done; }))
        return -110;
    return s.last_data_error;
}

static std::string do_get_smsc(SlotState &s) {
    if (!s.msg_svc) return "";
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        if (!s.smsc.empty()) return s.smsc;
    }
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_smsc_serial = ser;
        s.last_smsc_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.msg_svc, &in) == STATUS_OK) {
        AParcel_writeInt32(in, ser);
        AIBinder_transact(s.msg_svc, RadioAbi::kMsgGetSmsc, &in, &out, FLAG_ONEWAY);
        if (out) AParcel_delete(out);
    }
    std::unique_lock<std::mutex> lk(s.mtx);
    s.cv.wait_for(lk, std::chrono::seconds(3), [&] { return s.last_smsc_done; });
    return s.smsc;
}

static int32_t do_send_sms(SlotState &s, const std::string &smsc_pdu, const std::string &pdu_hex, int32_t &ref_out) {
    if (!s.msg_svc) return -1;
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_sms_serial = ser;
        s.last_sms_error = -1;
        s.last_sms_ref = -1;
        s.last_sms_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.msg_svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    AParcel_writeInt32(in, 1); // GsmSmsMessage non-null
    int32_t start = AParcel_getDataPosition(in);
    AParcel_writeInt32(in, 0);
    write_string(in, smsc_pdu);
    write_string(in, pdu_hex);
    int32_t end = AParcel_getDataPosition(in);
    AParcel_setDataPosition(in, start);
    AParcel_writeInt32(in, end - start);
    AParcel_setDataPosition(in, end);

    binder_status_t st = AIBinder_transact(s.msg_svc, RadioAbi::kMsgSendSms, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    if (st != STATUS_OK) return -2;

    std::unique_lock<std::mutex> lk(s.mtx);
    if (!s.cv.wait_for(lk, std::chrono::seconds(15), [&] { return s.last_sms_done; }))
        return -110;
    ref_out = s.last_sms_ref;
    return s.last_sms_error;
}

static std::string vec_to_json(const std::vector<std::string> &v) {
    std::string o = "[";
    for (size_t i = 0; i < v.size(); i++) {
        if (i) o += ",";
        o += "\"" + json_escape(v[i]) + "\"";
    }
    o += "]";
    return o;
}

static std::string slot_to_json(SlotState &s) {
    std::lock_guard<std::mutex> lk(s.mtx);
    std::ostringstream o;
    o << "{"
      << "\"slot\":" << s.slot
      << ",\"sim_present\":" << (s.card_state == 1 ? "true" : "false")
      << ",\"is_esim\":" << (!s.eid.empty() ? "true" : "false")
      << ",\"imei\":\"" << json_escape(s.imei) << "\""
      << ",\"iccid\":\"" << json_escape(s.iccid) << "\""
      << ",\"eid\":\"" << json_escape(s.eid) << "\""
      << ",\"imsi\":\"" << json_escape(s.imsi) << "\""
      << ",\"operator_name\":\"" << json_escape(!s.op_long.empty() ? s.op_long : s.op_short) << "\""
      << ",\"operator_code\":\"" << json_escape(s.op_numeric) << "\""
      << ",\"data_reg\":" << s.data_reg_state
      << ",\"data_rat\":" << s.data_rat
      << ",\"voice_reg\":" << s.voice_reg_state
      << ",\"voice_rat\":" << s.voice_rat
      << ",\"signal_pct\":" << s.signal_pct
      << ",\"rsrp\":" << s.rsrp_dbm
      << ",\"data_active\":" << (s.has_data_call ? "true" : "false")
      << ",\"cid\":" << (s.has_data_call ? s.data_call.cid : -1)
      << ",\"ifname\":\"" << json_escape(s.has_data_call ? s.data_call.ifname : "") << "\""
      << ",\"addresses\":" << vec_to_json(s.has_data_call ? s.data_call.addresses : std::vector<std::string>{})
      << ",\"dnses\":" << vec_to_json(s.has_data_call ? s.data_call.dnses : std::vector<std::string>{})
      << ",\"gateways\":" << vec_to_json(s.has_data_call ? s.data_call.gateways : std::vector<std::string>{})
      << ",\"mtu_v4\":" << (s.has_data_call ? s.data_call.mtu_v4 : 1500)
      << ",\"mtu_v6\":" << (s.has_data_call ? s.data_call.mtu_v6 : 1500)
      << "}";
    return o.str();
}

static int32_t do_voice_dial(SlotState &s, const std::string &number) {
    if (!s.voice_svc || number.empty()) return -1;
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_voice_serial = ser;
        s.last_voice_error = -1;
        s.last_voice_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.voice_svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    // Dial parcelable (non-null): address (string), clir (int32), uusInfo (UusInfo[] empty)
    AParcel_writeInt32(in, 1);
    int32_t ds = AParcel_getDataPosition(in);
    AParcel_writeInt32(in, 0);
    write_string(in, number);
    AParcel_writeInt32(in, 0); // CLIR_DEFAULT
    AParcel_writeInt32(in, 0); // empty UusInfo[]
    int32_t de = AParcel_getDataPosition(in);
    AParcel_setDataPosition(in, ds);
    AParcel_writeInt32(in, de - ds);
    AParcel_setDataPosition(in, de);

    binder_status_t st = AIBinder_transact(s.voice_svc, RadioAbi::kVoiceDial, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    if (st != STATUS_OK) return -2;

    std::unique_lock<std::mutex> lk(s.mtx);
    if (!s.cv.wait_for(lk, std::chrono::seconds(10), [&] { return s.last_voice_done; }))
        return -110;
    return s.last_voice_error;
}

static int32_t do_voice_hangup(SlotState &s, int32_t gsm_index) {
    if (!s.voice_svc) return -1;
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_voice_serial = ser;
        s.last_voice_error = -1;
        s.last_voice_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.voice_svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    if (gsm_index > 0) {
        AParcel_writeInt32(in, gsm_index);
        AIBinder_transact(s.voice_svc, RadioAbi::kVoiceHangup, &in, &out, FLAG_ONEWAY);
    } else {
        AIBinder_transact(s.voice_svc, RadioAbi::kVoiceReject, &in, &out, FLAG_ONEWAY);
    }
    if (out) AParcel_delete(out);
    std::unique_lock<std::mutex> lk(s.mtx);
    s.cv.wait_for(lk, std::chrono::seconds(5), [&] { return s.last_voice_done; });
    return s.last_voice_done ? s.last_voice_error : 0;
}

static int32_t do_voice_accept(SlotState &s) {
    if (!s.voice_svc) return -1;
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_voice_serial = ser;
        s.last_voice_error = -1;
        s.last_voice_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.voice_svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    AIBinder_transact(s.voice_svc, RadioAbi::kVoiceAccept, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    std::unique_lock<std::mutex> lk(s.mtx);
    s.cv.wait_for(lk, std::chrono::seconds(5), [&] { return s.last_voice_done; });
    return s.last_voice_done ? s.last_voice_error : 0;
}

static void do_voice_dtmf(SlotState &s, const std::string &d) {
    if (!s.voice_svc || d.empty()) return;
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.voice_svc, &in) != STATUS_OK) return;
    AParcel_writeInt32(in, g_serial.fetch_add(1));
    write_string(in, d);
    AIBinder_transact(s.voice_svc, RadioAbi::kVoiceDtmf, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
}

static std::string do_voice_list(SlotState &s) {
    if (!s.voice_svc) return "[]";
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_voice_serial = ser;
        s.last_voice_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.voice_svc, &in) == STATUS_OK) {
        AParcel_writeInt32(in, ser);
        AIBinder_transact(s.voice_svc, RadioAbi::kVoiceGetCalls, &in, &out, FLAG_ONEWAY);
        if (out) AParcel_delete(out);
    }
    std::unique_lock<std::mutex> lk(s.mtx);
    s.cv.wait_for(lk, std::chrono::milliseconds(800), [&] { return s.last_voice_done; });
    return calls_to_json(s.calls);
}

static int32_t do_sim_auth(SlotState &s, const std::string &auth_b64, bool use_usim,
                           int32_t &sw1_out, int32_t &sw2_out, std::string &resp_out) {
    if (!s.sim_svc) return -1;
    std::string aid;
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        aid = (!use_usim && !s.isim_aid.empty()) ? s.isim_aid : s.aid;
    }
    if (aid.empty()) return -2;
    int32_t ser = g_serial.fetch_add(1);
    {
        std::lock_guard<std::mutex> lk(s.mtx);
        s.last_auth_serial = ser;
        s.last_auth_error = -1;
        s.last_auth_sw1 = 0;
        s.last_auth_sw2 = 0;
        s.last_auth_resp.clear();
        s.last_auth_done = false;
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(s.sim_svc, &in) != STATUS_OK) return -1;
    AParcel_writeInt32(in, ser);
    AParcel_writeInt32(in, 129); // AUTH_CONTEXT_EAP_AKA (0x81)
    write_string(in, auth_b64);
    write_string(in, aid);
    binder_status_t st = AIBinder_transact(s.sim_svc, RadioAbi::kSimAuth, &in, &out, FLAG_ONEWAY);
    if (out) AParcel_delete(out);
    if (st != STATUS_OK) return -2;
    std::unique_lock<std::mutex> lk(s.mtx);
    if (!s.cv.wait_for(lk, std::chrono::seconds(8), [&] { return s.last_auth_done; }))
        return -110;
    sw1_out = s.last_auth_sw1;
    sw2_out = s.last_auth_sw2;
    resp_out = s.last_auth_resp;
    return s.last_auth_error;
}

static std::string ims_to_json(SlotState &s) {
    std::lock_guard<std::mutex> lk(s.mtx);
    auto vec_j = [](const std::vector<std::string> &v) {
        std::ostringstream o;
        o << "[";
        for (size_t i = 0; i < v.size(); i++) {
            if (i) o << ",";
            o << "\"" << json_escape(v[i]) << "\"";
        }
        o << "]";
        return o.str();
    };
    std::ostringstream o;
    o << "{\"active\":" << (s.has_ims_call ? "true" : "false")
      << ",\"cid\":" << s.ims_call.cid
      << ",\"ifname\":\"" << json_escape(s.ims_call.ifname) << "\""
      << ",\"addresses\":" << vec_j(s.ims_call.addresses)
      << ",\"pcscf\":" << vec_j(s.ims_call.pcscf)
      << ",\"dnses\":" << vec_j(s.ims_call.dnses)
      << ",\"gateways\":" << vec_j(s.ims_call.gateways)
      << ",\"mtu_v6\":" << s.ims_call.mtu_v6
      << ",\"imsi\":\"" << json_escape(s.imsi) << "\""
      << ",\"imei\":\"" << json_escape(s.imei) << "\""
      << ",\"op_code\":\"" << json_escape(s.op_numeric) << "\""
      << ",\"isim_aid\":\"" << json_escape(s.isim_aid) << "\""
      << ",\"usim_aid\":\"" << json_escape(s.aid) << "\""
      << ",\"smsc\":\"" << json_escape(s.smsc) << "\"}";
    return o.str();
}

static std::string handle_cmd(const std::string &line) {
    std::istringstream iss(line);
    std::string cmd;
    iss >> cmd;
    if (cmd == "STATUS") {
        for (int i = 0; i < kNumSlots; i++) refresh_slot(g_slots[i], 350);
        return "{\"ok\":true,\"slots\":[" + slot_to_json(g_slots[0]) + "," + slot_to_json(g_slots[1]) + "]}";
    }
    if (cmd == "DATA_UP") {
        int slot = 0, roaming = 1;
        std::string apn, user, pass, proto_s = "IPV4V6";
        iss >> slot >> apn;
        if (iss >> user) { if (user == "-") user.clear(); }
        if (iss >> pass) { if (pass == "-") pass.clear(); }
        iss >> roaming >> proto_s;
        if (slot < 0 || slot >= kNumSlots || apn.empty())
            return "{\"ok\":false,\"error\":\"bad_args\"}";
        int32_t proto = 2;
        if (proto_s == "IP") proto = 0;
        else if (proto_s == "IPV6") proto = 1;
        int32_t err = do_data_up(g_slots[slot], apn, user, pass, roaming != 0, proto);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) + ",\"slot\":" + slot_to_json(g_slots[slot]) + "}";
    }
    if (cmd == "DATA_DOWN") {
        int slot = 0, cid = -1;
        iss >> slot;
        iss >> cid;
        if (slot < 0 || slot >= kNumSlots)
            return "{\"ok\":false,\"error\":\"bad_slot\"}";
        int32_t err = do_data_down(g_slots[slot], cid);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") + ",\"error\":" + std::to_string(err) + "}";
    }
    if (cmd == "GET_SMSC") {
        int slot = 0;
        iss >> slot;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"smsc\":\"\"}";
        std::string smsc = do_get_smsc(g_slots[slot]);
        return "{\"ok\":true,\"smsc\":\"" + json_escape(smsc) + "\"}";
    }
    if (cmd == "SEND_SMS") {
        int slot = 0;
        std::string smsc, pdu;
        iss >> slot >> smsc >> pdu;
        if (smsc == "-") smsc.clear();
        if (slot < 0 || slot >= kNumSlots || pdu.empty())
            return "{\"ok\":false,\"error\":\"bad_args\"}";
        int32_t ref = -1;
        int32_t err = do_send_sms(g_slots[slot], smsc, pdu, ref);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) + ",\"ref\":" + std::to_string(ref) + "}";
    }
    if (cmd == "CALL_DIAL") {
        int slot = 0;
        std::string number;
        iss >> slot >> number;
        if (slot < 0 || slot >= kNumSlots || number.empty())
            return "{\"ok\":false,\"error\":\"bad_args\"}";
        int32_t err = do_voice_dial(g_slots[slot], number);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) + "}";
    }
    if (cmd == "CALL_HANGUP") {
        int slot = 0, idx = 1;
        iss >> slot >> idx;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"error\":\"bad_slot\"}";
        int32_t err = do_voice_hangup(g_slots[slot], idx);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) + "}";
    }
    if (cmd == "CALL_ACCEPT") {
        int slot = 0;
        iss >> slot;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"error\":\"bad_slot\"}";
        int32_t err = do_voice_accept(g_slots[slot]);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) + "}";
    }
    if (cmd == "CALL_DTMF") {
        int slot = 0;
        std::string d;
        iss >> slot >> d;
        if (slot < 0 || slot >= kNumSlots || d.empty()) return "{\"ok\":false}";
        do_voice_dtmf(g_slots[slot], d);
        return "{\"ok\":true}";
    }
    if (cmd == "CALL_LIST") {
        int slot = 0;
        iss >> slot;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"calls\":[]}";
        return "{\"ok\":true,\"calls\":" + do_voice_list(g_slots[slot]) + "}";
    }
    if (cmd == "IMS_UP") {
        int slot = 0;
        std::string apn = "ims";
        iss >> slot;
        if (iss >> apn) {}
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"error\":\"bad_slot\"}";
        // Try IPv6 first (3GPP IMS standard; avoids FailCause 51 ONLY_IPV6_ALLOWED on carriers like Telcel),
        // falling back to IPV4V6 only if the carrier explicitly rejects IPv6-only while LTE is registered.
        int32_t err = do_data_up(g_slots[slot], apn, "", "", true, 1, true);
        if (err != 0 && err != -7 && err != -8 && err != 33) {
            err = do_data_up(g_slots[slot], apn, "", "", true, 2, true);
        }
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) + ",\"ims\":" + ims_to_json(g_slots[slot]) + "}";
    }
    if (cmd == "RADIO_CYCLE") {
        int slot = 0;
        iss >> slot;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"error\":\"bad_slot\"}";
        SlotState &s = g_slots[slot];
        if (!s.modem_svc) return "{\"ok\":false,\"error\":\"no_modem\"}";
        auto send_power = [&](bool on) -> bool {
            AParcel *in = nullptr, *out = nullptr;
            if (AIBinder_prepareTransaction(s.modem_svc, &in) != STATUS_OK) return false;
            AParcel_writeInt32(in, g_serial.fetch_add(1));
            AParcel_writeBool(in, on);
            AParcel_writeBool(in, false);
            AParcel_writeBool(in, false);
            binder_status_t st = AIBinder_transact(s.modem_svc, RadioAbi::kModemSetPower, &in, &out, FLAG_ONEWAY);
            if (out) AParcel_delete(out);
            return st == STATUS_OK;
        };
        logi("slot%d RADIO_CYCLE: setRadioPower(false) -> 1.5s -> setRadioPower(true)", slot + 1);
        bool ok1 = send_power(false);
        usleep(1500000);
        bool ok2 = send_power(true);
        return std::string("{\"ok\":") + ((ok1 && ok2) ? "true" : "false") + "}";
    }
    if (cmd == "IMS_STATUS") {
        int slot = 0;
        iss >> slot;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"error\":\"bad_slot\"}";
        return "{\"ok\":true,\"ims\":" + ims_to_json(g_slots[slot]) + "}";
    }
    if (cmd == "IMS_DOWN") {
        int slot = 0;
        iss >> slot;
        if (slot < 0 || slot >= kNumSlots) return "{\"ok\":false,\"error\":\"bad_slot\"}";
        int32_t cid = -1;
        {
            std::lock_guard<std::mutex> lk(g_slots[slot].mtx);
            if (g_slots[slot].has_ims_call) {
                cid = g_slots[slot].ims_call.cid;
                g_slots[slot].pending_is_ims = true;
            }
        }
        int32_t err = (cid >= 0) ? do_data_down(g_slots[slot], cid) : 0;
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") + "}";
    }
    if (cmd == "SIM_AUTH") {
        int slot = 0;
        std::string auth_b64, mode;
        iss >> slot >> auth_b64 >> mode;
        if (slot < 0 || slot >= kNumSlots || auth_b64.empty())
            return "{\"ok\":false,\"error\":\"bad_args\"}";
        int32_t sw1 = 0, sw2 = 0;
        std::string resp;
        int32_t err = do_sim_auth(g_slots[slot], auth_b64, mode == "usim", sw1, sw2, resp);
        return std::string("{\"ok\":") + (err == 0 ? "true" : "false") +
               ",\"error\":" + std::to_string(err) +
               ",\"sw1\":" + std::to_string(sw1) +
               ",\"sw2\":" + std::to_string(sw2) +
               ",\"response\":\"" + json_escape(resp) + "\"}";
    }
    return "{\"ok\":false,\"error\":\"unknown_cmd\"}";
}

static void client_worker(int fd) {
    {
        std::lock_guard<std::mutex> lk(g_clients_mtx);
        g_client_fds.push_back(fd);
    }
    std::string acc;
    char buf[1024];
    while (!g_stop.load()) {
        ssize_t r = ::recv(fd, buf, sizeof(buf), 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        acc.append(buf, static_cast<size_t>(r));
        size_t pos;
        while ((pos = acc.find('\n')) != std::string::npos) {
            std::string line = acc.substr(0, pos);
            acc.erase(0, pos + 1);
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.empty()) continue;
            send_line(fd, handle_cmd(line));
        }
    }
    {
        std::lock_guard<std::mutex> lk(g_clients_mtx);
        for (auto it = g_client_fds.begin(); it != g_client_fds.end(); ++it) {
            if (*it == fd) { g_client_fds.erase(it); break; }
        }
    }
    ::close(fd);
}

static void on_sig(int) { g_stop.store(true); }

static void cleanup_data_calls() {
    for (int i = 0; i < kNumSlots; i++) {
        std::vector<int32_t> cids;
        {
            std::lock_guard<std::mutex> lk(g_slots[i].mtx);
            cids = g_slots[i].owned_cids;
        }
        for (int32_t cid : cids) {
            logi("slot%d cleanup: deactivateDataCall(cid=%d)", i + 1, cid);
            do_data_down(g_slots[i], cid);
        }
    }
}

} // namespace

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    bool probe = false;
    bool test_data = false;
    bool test_down = false;
    int test_slot = 0;
    int test_cid = -1;
    std::string test_apn, test_user, test_pass;
    std::string sock_path;
    std::string pidfile;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--probe")) probe = true;
        else if (!strcmp(argv[i], "--test-data") && i + 2 < argc) {
            test_data = true;
            test_slot = atoi(argv[++i]);
            test_apn = argv[++i];
            if (i + 1 < argc && argv[i + 1][0] != '-') test_user = argv[++i];
            if (i + 1 < argc && argv[i + 1][0] != '-') test_pass = argv[++i];
        } else if (!strcmp(argv[i], "--test-down") && i + 2 < argc) {
            test_down = true;
            test_slot = atoi(argv[++i]);
            test_cid = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "--socket") && i + 1 < argc) sock_path = argv[++i];
        else if (!strcmp(argv[i], "--pidfile") && i + 1 < argc) pidfile = argv[++i];
    }

    if (!init_binder_syms()) return 1;
    for (int i = 0; i < kNumSlots; i++) connect_slot(g_slots[i], i);

    // Ensure Samsung RILD's LoadSimOperator() sees gsm.sim.operator.numeric even when Android
    // Telephony isn't running (otherwise RILD logs "Failed to set IMSI from [gsm.sim.operator.numeric]"
    // and rejects IMS PDN setup). Derive MCC+MNC from live SIM IMSIs when the property is blank.
    if (!probe && !test_data && !test_down) {
        char cur_prop[PROP_VALUE_MAX] = "";
        __system_property_get("gsm.sim.operator.numeric", cur_prop);
        bool blank = (cur_prop[0] == '\0' || strcmp(cur_prop, ",") == 0);
        if (blank) {
            for (int i = 0; i < kNumSlots; i++) refresh_slot(g_slots[i], 1200);
            std::string m0, m1;
            {
                std::lock_guard<std::mutex> lk0(g_slots[0].mtx);
                if (!g_slots[0].imsi.empty() && g_slots[0].imsi.size() >= 6) {
                    // Use 6-digit op_numeric if it matches the IMSI prefix (e.g. Mexico 334020), else 5-digit MCC+MNC
                    if (!g_slots[0].op_numeric.empty() && g_slots[0].imsi.rfind(g_slots[0].op_numeric, 0) == 0)
                        m0 = g_slots[0].op_numeric;
                    else
                        m0 = g_slots[0].imsi.substr(0, 5);
                } else {
                    m0 = g_slots[0].op_numeric;
                }
            }
            {
                std::lock_guard<std::mutex> lk1(g_slots[1].mtx);
                if (!g_slots[1].imsi.empty() && g_slots[1].imsi.size() >= 6) {
                    if (!g_slots[1].op_numeric.empty() && g_slots[1].imsi.rfind(g_slots[1].op_numeric, 0) == 0)
                        m1 = g_slots[1].op_numeric;
                    else
                        m1 = g_slots[1].imsi.substr(0, 5);
                } else {
                    m1 = g_slots[1].op_numeric;
                }
            }
            std::string val = m0 + "," + m1;
            if (val != ",") {
                pid_t p = fork();
                if (p == 0) {
                    execl("/system/bin/setprop", "setprop", "gsm.sim.operator.numeric", val.c_str(), (char *)nullptr);
                    _exit(127);
                } else if (p > 0) {
                    int wst = 0;
                    waitpid(p, &wst, 0);
                    logi("populated empty gsm.sim.operator.numeric=%s for Samsung RILD", val.c_str());
                }
            }
        }
    }

    if (probe) {
        for (int i = 0; i < kNumSlots; i++) refresh_slot(g_slots[i], 1000);
        printf("{\"slots\":[%s,%s]}\n", slot_to_json(g_slots[0]).c_str(), slot_to_json(g_slots[1]).c_str());
        return 0;
    }

    if (test_down) {
        int32_t err = do_data_down(g_slots[test_slot], test_cid);
        printf("DATA_DOWN slot=%d cid=%d err=%d\n", test_slot, test_cid, err);
        return err == 0 ? 0 : 1;
    }

    if (test_data) {
        refresh_slot(g_slots[test_slot], 1000);
        int32_t err = do_data_up(g_slots[test_slot], test_apn, test_user, test_pass, true, 2);
        printf("DATA_UP slot=%d apn=%s err=%d -> %s\n",
               test_slot, test_apn.c_str(), err, slot_to_json(g_slots[test_slot]).c_str());
        fflush(stdout);
        return err == 0 ? 0 : 1;
    }

    if (sock_path.empty()) {
        fprintf(stderr, "usage: oneos_ril --probe | --test-data <slot> <apn> | --socket <path> [--pidfile <path>]\n");
        return 2;
    }

    if (!pidfile.empty()) {
        FILE *pf = fopen(pidfile.c_str(), "w");
        if (pf) { fprintf(pf, "%d\n", static_cast<int>(getpid())); fclose(pf); }
    }

    int ls = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (ls < 0) { perror("socket"); return 1; }
    ::unlink(sock_path.c_str());
    struct sockaddr_un sa {};
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", sock_path.c_str());
    if (::bind(ls, reinterpret_cast<struct sockaddr *>(&sa), sizeof(sa)) < 0 || ::listen(ls, 8) < 0) {
        perror("bind/listen");
        return 1;
    }
    ::chmod(sock_path.c_str(), 0666);
    logi("listening on %s (slots=%d)", sock_path.c_str(), kNumSlots);

    // Initial refresh so status is warm immediately
    for (int i = 0; i < kNumSlots; i++) refresh_slot(g_slots[i], 500);

    while (!g_stop.load()) {
        struct pollfd pfd { ls, POLLIN, 0 };
        int pr = ::poll(&pfd, 1, 500);
        if (pr <= 0) continue;
        int cfd = ::accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
        if (cfd >= 0) std::thread(client_worker, cfd).detach();
    }

    logi("stopping, cleaning up active data calls...");
    cleanup_data_calls();
    ::close(ls);
    ::unlink(sock_path.c_str());
    if (!pidfile.empty()) ::unlink(pidfile.c_str());
    return 0;
}
