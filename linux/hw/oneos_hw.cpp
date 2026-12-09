// OneOS Linux: Android host hardware bridge (Vibrator AIDL V2, PM8550 Torch LED, GNSS AIDL V4).
// Connects to live vendor services on Android without stopping or interfering with One UI:
//   - android.hardware.vibrator.IVibrator/default (haptics)
//   - /sys/class/leds/led:torch_0 + led:switch_0  (rear flashlight LED)
//   - android.hardware.gnss.IGnss/default         (hardware GPS/GLONASS/Galileo/BeiDou)
//
// Modes:
//   oneos_hw --test-vib <ms> [amp]
//   oneos_hw --test-torch <0|1> [level]
//   oneos_hw --test-gnss <seconds>
//   oneos_hw --socket <path> [--pidfile <path>]
//
// Build: linux/hw/build.sh (Android NDK API 31+, C++17, -lbinder_ndk -llog -ldl)

#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <android/log.h>
#include <android/looper.h>
#include <android/sensor.h>
#include <dlfcn.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

static constexpr const char *LOG_TAG = "oneos_hw";
static constexpr uint32_t kTxGetInterfaceVersion = 0x00ffffffu;
static constexpr uint32_t kTxGetInterfaceHash    = 0x00fffffeu;

// Verified on Galaxy S25 (SM-S931B, Android 17):
//   /vendor/lib64/android.hardware.vibrator-V2-ndk.so
//   /vendor/lib64/android.hardware.gnss-V4-ndk.so
static constexpr const char *kVibSvc     = "android.hardware.vibrator.IVibrator/default";
static constexpr const char *kVibDesc    = "android.hardware.vibrator.IVibrator";
static constexpr uint32_t    kVibTxOff   = 2;
static constexpr uint32_t    kVibTxOn    = 3;
static constexpr uint32_t    kVibTxPerf  = 4;
static constexpr uint32_t    kVibTxAmp   = 6;

static constexpr const char *kGnssSvc    = "android.hardware.gnss.IGnss/default";
static constexpr const char *kGnssDesc   = "android.hardware.gnss.IGnss";
static constexpr const char *kGnssCbDesc = "android.hardware.gnss.IGnssCallback";
static constexpr const char *kGnssHash   = "3552d3a7d21e743a59aa62eb395be44dddc0797e";
static constexpr int32_t     kGnssVer    = 4;
static constexpr uint32_t    kGnssSetCb  = 1;
static constexpr uint32_t    kGnssClose  = 2;
static constexpr uint32_t    kGnssStart  = 14;
static constexpr uint32_t    kGnssStop   = 15;
static constexpr uint32_t    kGnssInjTm  = 16;
static constexpr uint32_t    kGnssInjLoc = 17;
static constexpr uint32_t    kGnssSetPos = 20;
static constexpr uint32_t    kGnssCbLoc  = 4;
static constexpr uint32_t    kGnssCbStat = 2;
static constexpr uint32_t    kGnssCbSv   = 3;

static constexpr const char *kNfcSvc     = "android.hardware.nfc.INfc/default";
static constexpr const char *kNfcDesc    = "android.hardware.nfc.INfc";
static constexpr const char *kNfcCbDesc  = "android.hardware.nfc.INfcClientCallback";
static constexpr uint32_t    kNfcTxOpen  = 1;
static constexpr uint32_t    kNfcTxClose = 2;
static constexpr uint32_t    kNfcTxInitd = 3;
static constexpr uint32_t    kNfcTxWrite = 8;

static constexpr const char *kFpSvc      = "android.hardware.biometrics.fingerprint.IFingerprint/default";
static constexpr const char *kFpDesc     = "android.hardware.biometrics.fingerprint.IFingerprint";
static constexpr const char *kFpSessDesc = "android.hardware.biometrics.fingerprint.ISession";
static constexpr const char *kFpCbDesc   = "android.hardware.biometrics.fingerprint.ISessionCallback";

static constexpr const char *kTorchBright = "/sys/class/leds/led:torch_0/brightness";
static constexpr const char *kTorchSwitch = "/sys/class/leds/led:switch_0/brightness";
static constexpr const char *kPanelBright = "/sys/class/backlight/panel0-backlight/brightness";
static constexpr const char *kPanelPower  = "/sys/class/backlight/panel0-backlight/bl_power";

using fn_checkService = AIBinder *(*)(const char *);
using fn_markVintf    = void (*)(AIBinder *);
using fn_setMaxTh     = bool (*)(uint32_t);
using fn_startPool    = void (*)();

static fn_checkService p_checkService = nullptr;
static fn_markVintf    p_markVintf    = nullptr;
static fn_setMaxTh     p_setMaxTh     = nullptr;
static fn_startPool    p_startPool    = nullptr;

static std::atomic<bool> g_stop{false};
static std::mutex g_hw_mtx;
static AIBinder *g_vib = nullptr;
static AIBinder *g_gnss = nullptr;
static AIBinder *g_gnss_cb = nullptr;
static bool g_gnss_active = false;
static bool g_torch_on = false;
static std::atomic<int> g_gnss_sats{0};
static std::atomic<bool> g_prox_want{false};
static std::atomic<bool> g_light_want{false};
static std::atomic<bool> g_prox_near{false};
static std::atomic<float> g_light_lux{-1.0f};
static bool g_screen_blanked = false;
static int g_saved_brightness = 250;
static int g_touch_grab_fd = -1;

// NFC state (android.hardware.nfc.INfc/default — NCI 2.0)
static AIBinder *g_nfc = nullptr;
static AIBinder *g_nfc_cb = nullptr;
static bool g_nfc_active = false;
static std::atomic<int> g_nfc_event{-1};
static std::atomic<int> g_nfc_rsp_cnt{0};
static std::mutex g_nfc_mtx;
static std::mutex g_nfc_data_mtx;
static std::vector<uint8_t> g_nfc_last_data;
static std::atomic<int> g_nfc_data_seq{0};

// Fingerprint transient callback state
static std::mutex g_fp_mtx;
static std::vector<int32_t> g_fp_ids;
static std::atomic<bool> g_fp_enum_done{false};
static std::atomic<int> g_fp_auth_res{0}; // 0=pending, 1=ok, -1=fail, -2=err
static std::atomic<int32_t> g_fp_auth_id{-1};
static std::atomic<int32_t> g_fp_err_code{0};

static void logi(const char *fmt, ...);
static void broadcast_event(const std::string &json);
static bool write_sysfs(const char *path, const char *val);

static int g_touch_stop_efd = -1;
static std::thread g_touch_thr;

static int64_t mono_ms() {
    struct timespec ts {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000LL + ts.tv_nsec / 1000000LL;
}

static void tsp_set_aot(bool enable) {
    if (write_sysfs("/sys/class/sec/tsp/cmd", enable ? "aot_enable,1" : "aot_enable,0")) {
        logi("sec_tsp: aot_enable,%d sent (DT2W %s)", enable ? 1 : 0, enable ? "armed" : "off");
    }
}

static void tsp_ensure_active() {
    FILE *f = fopen("/sys/class/sec/tsp/enabled", "r");
    if (!f) return;
    int st = -1;
    (void)fscanf(f, "%d", &st);
    fclose(f);
    if (st == 0) {
        write_sysfs("/sys/class/sec/tsp/enabled", "2,1");
        logi("sec_tsp: woke digitizer from off (0 -> 2,1)");
    }
}

static void touch_dt2w_worker(int tfd, int stop_efd) {
    // Drain any pre-existing touch events queued right before screen-off, and ignore DT2W for 350ms
    // so touching the screen right before pressing Power never causes an instant bounce wake.
    struct input_event drain[32];
    while (::read(tfd, drain, sizeof(drain)) > 0) {}
    const int64_t armed_after_ms = mono_ms() + 350;

    bool touching = false;
    bool have_down_pos = false;
    bool saw_pos_in_frame = false;
    int cur_x = 0, cur_y = 0, down_x = 0, down_y = 0;
    int last_tap_x = 0, last_tap_y = 0;
    int64_t down_ms = 0, last_tap_ms = 0, last_fire_ms = 0;
    bool moved_too_far = false;

    while (true) {
        struct pollfd pfs[2] = {
            { tfd, POLLIN, 0 },
            { stop_efd, POLLIN, 0 }
        };
        int pr = ::poll(pfs, 2, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pfs[1].revents & (POLLIN | POLLHUP | POLLERR)) break;
        if (pfs[0].revents & (POLLHUP | POLLERR | POLLNVAL)) break;
        if (!(pfs[0].revents & POLLIN)) continue;

        struct input_event evs[32];
        ssize_t n = ::read(tfd, evs, sizeof(evs));
        if (n <= 0) {
            if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
            break;
        }
        size_t cnt = static_cast<size_t>(n) / sizeof(evs[0]);
        int64_t now = mono_ms();
        if (now < armed_after_ms) continue;
        for (size_t i = 0; i < cnt; i++) {
            const auto &e = evs[i];
            // 1. Hardware Samsung stm_ts_spi LPM double-tap gesture (KEY_WAKEUP=143 or KEY_BLACK_UI_GESTURE=702)
            if (e.type == EV_KEY && (e.code == KEY_WAKEUP || e.code == 702) && e.value == 1) {
                if (now - last_fire_ms >= 650) {
                    last_fire_ms = now;
                    logi("DT2W: hardware LPM gesture (code=%u) -> wake", static_cast<unsigned>(e.code));
                    broadcast_event("{\"event\":\"dt2w\"}");
                }
                continue;
            }
            // 2. Active-mode fallback (Samsung sec_touchscreen Protocol B, raw 0..4095 coordinates):
            // Wait until SYN_REPORT to snapshot down_x/down_y because ABS_MT_POSITION_X/Y arrive
            // AFTER BTN_TOUCH=1 in the initial down frame!
            if (e.type == EV_ABS) {
                if (e.code == ABS_MT_POSITION_X || e.code == ABS_X) {
                    cur_x = e.value;
                    saw_pos_in_frame = true;
                } else if (e.code == ABS_MT_POSITION_Y || e.code == ABS_Y) {
                    cur_y = e.value;
                    saw_pos_in_frame = true;
                }
            } else if (e.type == EV_KEY && e.code == BTN_TOUCH) {
                if (e.value == 1) {
                    touching = true;
                    have_down_pos = false;
                    saw_pos_in_frame = false;
                    down_ms = now;
                    moved_too_far = false;
                } else if (e.value == 0 && touching) {
                    touching = false;
                    int64_t hold = now - down_ms;
                    if (!moved_too_far && hold <= 380) {
                        if (last_tap_ms > 0 && (now - last_tap_ms) <= 500 &&
                            abs(cur_x - last_tap_x) <= 550 && abs(cur_y - last_tap_y) <= 550) {
                            last_tap_ms = 0;
                            if (now - last_fire_ms >= 650) {
                                last_fire_ms = now;
                                logi("DT2W: double-tap detected -> wake");
                                broadcast_event("{\"event\":\"dt2w\"}");
                            }
                        } else {
                            last_tap_ms = now;
                            last_tap_x = cur_x;
                            last_tap_y = cur_y;
                        }
                    } else {
                        last_tap_ms = 0;
                    }
                }
            } else if (e.type == EV_SYN && e.code == SYN_REPORT) {
                if (touching && saw_pos_in_frame) {
                    if (!have_down_pos) {
                        down_x = cur_x;
                        down_y = cur_y;
                        have_down_pos = true;
                    } else if (abs(cur_x - down_x) > 350 || abs(cur_y - down_y) > 350) {
                        moved_too_far = true;
                    }
                    saw_pos_in_frame = false;
                }
            }
        }
    }
}

static std::string find_touchscreen_dev() {
    DIR *d = opendir("/sys/class/input");
    if (!d) return "";
    std::string found;
    struct dirent *de;
    while ((de = readdir(d)) != nullptr) {
        if (strncmp(de->d_name, "event", 5) != 0) continue;
        std::string np = std::string("/sys/class/input/") + de->d_name + "/device/name";
        FILE *f = fopen(np.c_str(), "r");
        if (!f) continue;
        char name[128] = "";
        if (fgets(name, sizeof(name), f)) {
            size_t len = strlen(name);
            while (len > 0 && (name[len - 1] == '\n' || name[len - 1] == '\r')) name[--len] = '\0';
            if (strcmp(name, "sec_touchscreen") == 0) {
                found = std::string("/dev/input/") + de->d_name;
                fclose(f);
                break;
            }
        }
        fclose(f);
    }
    closedir(d);
    return found;
}

static void touch_grab_set(bool grab) {
    if (grab) {
        if (g_touch_grab_fd >= 0) return;
        std::string dev = find_touchscreen_dev();
        if (dev.empty()) return;
        int fd = ::open(dev.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) {
            if (::ioctl(fd, EVIOCGRAB, 1) == 0) {
                g_touch_grab_fd = fd;
                g_touch_stop_efd = ::eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
                if (g_touch_stop_efd >= 0) {
                    g_touch_thr = std::thread(touch_dt2w_worker, g_touch_grab_fd, g_touch_stop_efd);
                }
                logi("touch grabbed (%s, DT2W listener active)", dev.c_str());
            } else {
                logi("EVIOCGRAB(%s) failed: %s", dev.c_str(), strerror(errno));
                ::close(fd);
            }
        }
    } else {
        if (g_touch_stop_efd >= 0) {
            uint64_t one = 1;
            (void)::write(g_touch_stop_efd, &one, sizeof(one));
        }
        if (g_touch_thr.joinable()) g_touch_thr.join();
        if (g_touch_stop_efd >= 0) {
            ::close(g_touch_stop_efd);
            g_touch_stop_efd = -1;
        }
        if (g_touch_grab_fd >= 0) {
            ::ioctl(g_touch_grab_fd, EVIOCGRAB, 0);
            ::close(g_touch_grab_fd);
            g_touch_grab_fd = -1;
            logi("touch released");
        }
    }
}

static std::mutex g_clients_mtx;
static std::vector<int> g_client_fds;

static void logi(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[oneos_hw] %s\n", buf);
    fflush(stderr);
    __android_log_write(ANDROID_LOG_INFO, LOG_TAG, buf);
}

static bool init_binder() {
    p_checkService = reinterpret_cast<fn_checkService>(dlsym(RTLD_DEFAULT, "AServiceManager_checkService"));
    p_markVintf    = reinterpret_cast<fn_markVintf>(dlsym(RTLD_DEFAULT, "AIBinder_markVintfStability"));
    p_setMaxTh     = reinterpret_cast<fn_setMaxTh>(dlsym(RTLD_DEFAULT, "ABinderProcess_setThreadPoolMaxThreadCount"));
    p_startPool    = reinterpret_cast<fn_startPool>(dlsym(RTLD_DEFAULT, "ABinderProcess_startThreadPool"));
    if (!p_checkService || !p_setMaxTh || !p_startPool) {
        logi("FATAL: missing libbinder_ndk symbols");
        return false;
    }
    p_setMaxTh(4);
    p_startPool();
    return true;
}

static void *noop_create(void *a) { return a; }
static void  noop_destroy(void *) {}
static binder_status_t proxy_tx(AIBinder *, transaction_code_t, const AParcel *, AParcel *) {
    return STATUS_UNKNOWN_TRANSACTION;
}

static AIBinder_Class *get_cls(const char *desc, AIBinder_Class_onTransact fn) {
    static std::mutex m;
    static std::unordered_map<std::string, AIBinder_Class *> map;
    std::lock_guard<std::mutex> lk(m);
    auto it = map.find(desc);
    if (it != map.end()) return it->second;
    auto *c = AIBinder_Class_define(desc, noop_create, noop_destroy, fn);
    map.emplace(desc, c);
    return c;
}

static void send_line(int fd, const std::string &line) {
    std::string msg = line + "\n";
    const char *p = msg.data();
    size_t rem = msg.size();
    while (rem > 0) {
        ssize_t w = ::send(fd, p, rem, MSG_NOSIGNAL);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) break;
        p += w;
        rem -= static_cast<size_t>(w);
    }
}

static void broadcast_event(const std::string &json) {
    std::lock_guard<std::mutex> lk(g_clients_mtx);
    for (int fd : g_client_fds) send_line(fd, json);
}

// ---- Torch LED ----
static bool write_sysfs(const char *path, const char *val) {
    int fd = ::open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t n = ::write(fd, val, strlen(val));
    ::close(fd);
    return n > 0;
}

static bool set_torch(bool on, int level = 150) {
    std::lock_guard<std::mutex> lk(g_hw_mtx);
    if (on) {
        if (level < 10) level = 10;
        if (level > 500) level = 500;
        char b[16];
        snprintf(b, sizeof(b), "%d", level);
        bool ok1 = write_sysfs(kTorchBright, b);
        bool ok2 = write_sysfs(kTorchSwitch, "1");
        g_torch_on = ok1 && ok2;
        return g_torch_on;
    } else {
        write_sysfs(kTorchSwitch, "0");
        write_sysfs(kTorchBright, "0");
        g_torch_on = false;
        return true;
    }
}

// ---- Vibrator AIDL V2 ----
static bool ensure_vibrator_locked() {
    if (g_vib && AIBinder_isAlive(g_vib)) return true;
    if (g_vib) { AIBinder_decStrong(g_vib); g_vib = nullptr; }
    AIBinder *b = p_checkService(kVibSvc);
    if (!b) return false;
    if (!AIBinder_associateClass(b, get_cls(kVibDesc, proxy_tx))) {
        AIBinder_decStrong(b);
        return false;
    }
    g_vib = b;
    return true;
}

static bool vib_off() {
    std::lock_guard<std::mutex> lk(g_hw_mtx);
    if (!ensure_vibrator_locked()) return false;
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(g_vib, &in) != STATUS_OK) return false;
    binder_status_t st = AIBinder_transact(g_vib, kVibTxOff, &in, &out, 0);
    if (out) AParcel_delete(out);
    return st == STATUS_OK;
}

static bool vib_on(int ms, float amp) {
    if (ms <= 0) return vib_off();
    if (ms > 2000) ms = 2000;
    if (amp < 0.05f) amp = 0.05f;
    if (amp > 1.0f) amp = 1.0f;

    std::lock_guard<std::mutex> lk(g_hw_mtx);
    if (!ensure_vibrator_locked()) return false;

    // For short crisp UI haptics (<= 30ms), try native Effect::CLICK/TICK first for crisp LRA feel
    if (ms <= 30) {
        int32_t effect = (ms <= 15) ? 2 : 0; // TICK=2, CLICK=0
        int8_t strength = (amp < 0.35f) ? 0 : (amp < 0.75f ? 1 : 2); // LIGHT/MEDIUM/STRONG
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_vib, &in) == STATUS_OK) {
            AParcel_writeInt32(in, effect);
            AParcel_writeByte(in, strength);
            AParcel_writeStrongBinder(in, nullptr);
            binder_status_t st = AIBinder_transact(g_vib, kVibTxPerf, &in, &out, 0);
            int32_t ex = -1;
            if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
            if (out) AParcel_delete(out);
            if (st == STATUS_OK && ex == 0) return true;
        }
    }

    // Set amplitude then timed on(ms, nullptr)
    {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_vib, &in) == STATUS_OK) {
            AParcel_writeFloat(in, amp);
            AIBinder_transact(g_vib, kVibTxAmp, &in, &out, 0);
            if (out) AParcel_delete(out);
        }
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(g_vib, &in) != STATUS_OK) return false;
    AParcel_writeInt32(in, ms);
    AParcel_writeStrongBinder(in, nullptr);
    binder_status_t st = AIBinder_transact(g_vib, kVibTxOn, &in, &out, 0);
    int32_t ex = -1;
    if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
    if (out) AParcel_delete(out);
    return st == STATUS_OK && ex == 0;
}

// ---- GNSS AIDL V4 ----
static binder_status_t on_gnss_cb_tx(AIBinder *, transaction_code_t code, const AParcel *in, AParcel *out) {
    if (code == kTxGetInterfaceVersion) {
        AParcel_writeInt32(out, 0);
        AParcel_writeInt32(out, kGnssVer);
        return STATUS_OK;
    }
    if (code == kTxGetInterfaceHash) {
        AParcel_writeInt32(out, 0);
        AParcel_writeString(out, kGnssHash, static_cast<int32_t>(strlen(kGnssHash)));
        return STATUS_OK;
    }
    if (code == kGnssCbLoc) {
        int32_t nonNull = 0;
        if (AParcel_readInt32(in, &nonNull) == STATUS_OK && nonNull != 0) {
            int32_t start = AParcel_getDataPosition(in);
            int32_t sz = 0;
            if (AParcel_readInt32(in, &sz) == STATUS_OK && sz >= 4) {
                int32_t flags = 0;
                double lat = 0, lon = 0, alt = 0, spd = 0, brg = 0, hacc = 0, vacc = 0, sacc = 0, bacc = 0;
                int64_t ts = 0;
                AParcel_readInt32(in, &flags);
                AParcel_readDouble(in, &lat);
                AParcel_readDouble(in, &lon);
                AParcel_readDouble(in, &alt);
                AParcel_readDouble(in, &spd);
                AParcel_readDouble(in, &brg);
                AParcel_readDouble(in, &hacc);
                AParcel_readDouble(in, &vacc);
                AParcel_readDouble(in, &sacc);
                AParcel_readDouble(in, &bacc);
                AParcel_readInt64(in, &ts);
                AParcel_setDataPosition(in, start + sz);
                if (std::isfinite(lat) && std::isfinite(lon) && (flags & 1)) {
                    char buf[384];
                    snprintf(buf, sizeof(buf),
                             "{\"event\":\"gnss\",\"lat\":%.7f,\"lon\":%.7f,\"alt\":%.2f,"
                             "\"speed\":%.2f,\"bearing\":%.2f,\"acc\":%.2f,\"ts\":%lld,\"sats\":%d}",
                             lat, lon, alt, spd, brg, hacc > 0 ? hacc : 10.0,
                             static_cast<long long>(ts), g_gnss_sats.load());
                    logi("GNSS fix: lat=%.6f lon=%.6f alt=%.1f acc=%.1fm sats=%d",
                         lat, lon, alt, hacc, g_gnss_sats.load());
                    broadcast_event(buf);
                }
            }
        }
        AParcel_writeInt32(out, 0);
        return STATUS_OK;
    }
    if (code == kGnssCbSv) {
        int32_t n = 0;
        if (AParcel_readInt32(in, &n) == STATUS_OK && n >= 0 && n <= 256)
            g_gnss_sats.store(n);
        AParcel_writeInt32(out, 0);
        return STATUS_OK;
    }
    if (code == kGnssCbStat) {
        int32_t st = 0;
        AParcel_readInt32(in, &st);
        logi("GNSS status=%d", st);
        AParcel_writeInt32(out, 0);
        return STATUS_OK;
    }
    AParcel_writeInt32(out, 0);
    return STATUS_OK;
}

static bool gnss_start() {
    std::lock_guard<std::mutex> lk(g_hw_mtx);
    if (g_gnss_active) return true;
    if (!g_gnss || !AIBinder_isAlive(g_gnss)) {
        if (g_gnss) { AIBinder_decStrong(g_gnss); g_gnss = nullptr; }
        g_gnss = p_checkService(kGnssSvc);
        if (!g_gnss) { logi("IGnss/default not found"); return false; }
        if (!AIBinder_associateClass(g_gnss, get_cls(kGnssDesc, proxy_tx))) {
            AIBinder_decStrong(g_gnss); g_gnss = nullptr; return false;
        }
    }
    if (!g_gnss_cb) {
        g_gnss_cb = AIBinder_new(get_cls(kGnssCbDesc, on_gnss_cb_tx), nullptr);
        if (p_markVintf) p_markVintf(g_gnss_cb);
    }

    auto call0 = [&](uint32_t tx) -> bool {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_gnss, &in) != STATUS_OK) return false;
        binder_status_t st = AIBinder_transact(g_gnss, tx, &in, &out, 0);
        int32_t ex = -1;
        if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
        if (out) AParcel_delete(out);
        return st == STATUS_OK && ex == 0;
    };

    {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_gnss, &in) != STATUS_OK) return false;
        AParcel_writeStrongBinder(in, g_gnss_cb);
        binder_status_t st = AIBinder_transact(g_gnss, kGnssSetCb, &in, &out, 0);
        int32_t ex = -1;
        if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
        if (out) AParcel_delete(out);
        logi("IGnss::setCallback st=%d ex=%d", st, ex);
        if (st != STATUS_OK || ex != 0) return false;
    }
    // Inject current UTC wall time so cold-start GNSS locks much faster
    {
        struct timespec rt {}, mt {};
        clock_gettime(CLOCK_REALTIME, &rt);
        clock_gettime(CLOCK_BOOTTIME, &mt);
        int64_t utc_ms = static_cast<int64_t>(rt.tv_sec) * 1000LL + rt.tv_nsec / 1000000LL;
        int64_t mono_ms = static_cast<int64_t>(mt.tv_sec) * 1000LL + mt.tv_nsec / 1000000LL;
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_gnss, &in) == STATUS_OK) {
            AParcel_writeInt64(in, utc_ms);
            AParcel_writeInt64(in, mono_ms);
            AParcel_writeInt32(in, 100); // uncertaintyMs
            AIBinder_transact(g_gnss, kGnssInjTm, &in, &out, 0);
            if (out) AParcel_delete(out);
        }
    }
    // Set active 1 Hz periodic STANDALONE position mode (required by QTI GNSS HAL)
    {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_gnss, &in) == STATUS_OK) {
            AParcel_writeInt32(in, 1); // non-null PositionModeOptions
            int32_t start = AParcel_getDataPosition(in);
            AParcel_writeInt32(in, 0);    // size placeholder
            AParcel_writeInt32(in, 0);    // mode = STANDALONE
            AParcel_writeInt32(in, 0);    // recurrence = PERIODIC
            AParcel_writeInt32(in, 1000); // minIntervalMs = 1000
            AParcel_writeInt32(in, 0);    // preferredAccuracyMeters
            AParcel_writeInt32(in, 0);    // preferredTimeMs
            AParcel_writeBool(in, false); // lowPowerMode
            int32_t end = AParcel_getDataPosition(in);
            AParcel_setDataPosition(in, start);
            AParcel_writeInt32(in, end - start);
            AParcel_setDataPosition(in, end);
            binder_status_t st = AIBinder_transact(g_gnss, kGnssSetPos, &in, &out, 0);
            int32_t ex = -1;
            if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
            if (out) AParcel_delete(out);
            logi("IGnss::setPositionMode st=%d ex=%d", st, ex);
        }
    }
    bool ok = call0(kGnssStart);
    logi("IGnss::start = %d", ok ? 1 : 0);
    g_gnss_active = ok;
    return ok;
}

static bool gnss_inject_location(double lat, double lon, double acc) {
    std::lock_guard<std::mutex> lk(g_hw_mtx);
    if (!g_gnss) return false;
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(g_gnss, &in) != STATUS_OK) return false;

    struct timespec rt {}, mt {};
    clock_gettime(CLOCK_REALTIME, &rt);
    clock_gettime(CLOCK_BOOTTIME, &mt);
    int64_t utc_ms = static_cast<int64_t>(rt.tv_sec) * 1000LL + rt.tv_nsec / 1000000LL;
    int64_t mono_ns = static_cast<int64_t>(mt.tv_sec) * 1000000000LL + mt.tv_nsec;

    AParcel_writeInt32(in, 1); // non-null GnssLocation
    int32_t loc_start = AParcel_getDataPosition(in);
    AParcel_writeInt32(in, 0);          // size placeholder
    AParcel_writeInt32(in, 0x01 | 0x10); // HAS_LAT_LONG | HAS_HORIZONTAL_ACCURACY
    AParcel_writeDouble(in, lat);
    AParcel_writeDouble(in, lon);
    AParcel_writeDouble(in, 0.0); // alt
    AParcel_writeDouble(in, 0.0); // speed
    AParcel_writeDouble(in, 0.0); // bearing
    AParcel_writeDouble(in, acc > 0.0 ? acc : 50.0);
    AParcel_writeDouble(in, 0.0); // vert acc
    AParcel_writeDouble(in, 0.0); // speed acc
    AParcel_writeDouble(in, 0.0); // bearing acc
    AParcel_writeInt64(in, utc_ms);
    AParcel_writeInt32(in, 1); // non-null ElapsedRealtime
    int32_t er_start = AParcel_getDataPosition(in);
    AParcel_writeInt32(in, 0); // size placeholder
    AParcel_writeInt32(in, 3); // HAS_TIMESTAMP_NS | HAS_TIME_UNCERTAINTY_NS
    AParcel_writeInt64(in, mono_ns);
    AParcel_writeDouble(in, 1000000000.0);
    int32_t er_end = AParcel_getDataPosition(in);
    AParcel_setDataPosition(in, er_start);
    AParcel_writeInt32(in, er_end - er_start);
    AParcel_setDataPosition(in, er_end);

    int32_t loc_end = AParcel_getDataPosition(in);
    AParcel_setDataPosition(in, loc_start);
    AParcel_writeInt32(in, loc_end - loc_start);
    AParcel_setDataPosition(in, loc_end);

    binder_status_t st = AIBinder_transact(g_gnss, kGnssInjLoc, &in, &out, 0);
    int32_t ex = -1;
    if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
    if (out) AParcel_delete(out);
    logi("IGnss::injectLocation(%.5f,%.5f,%.0fm) st=%d ex=%d", lat, lon, acc, st, ex);
    return st == STATUS_OK && ex == 0;
}

static bool gnss_stop() {
    std::lock_guard<std::mutex> lk(g_hw_mtx);
    if (!g_gnss) { g_gnss_active = false; return true; }
    auto call0 = [&](uint32_t tx) {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(g_gnss, &in) == STATUS_OK) {
            AIBinder_transact(g_gnss, tx, &in, &out, 0);
            if (out) AParcel_delete(out);
        }
    };
    if (g_gnss_active) {
        call0(kGnssStop);
        call0(kGnssClose);
        g_gnss_active = false;
        logi("IGnss stopped & closed");
    }
    return true;
}

// ---- Hardware NFC (android.hardware.nfc.INfc/default — NCI 2.0) ----

static bool nfc_alloc_bytes(void *data, int32_t len, int8_t **out_buf) {
    auto *vec = static_cast<std::vector<uint8_t> *>(data);
    if (len < 0) return false;
    vec->resize(static_cast<size_t>(len));
    *out_buf = len > 0 ? reinterpret_cast<int8_t *>(vec->data()) : nullptr;
    return true;
}

static bool nfc_write_nci(const uint8_t *buf, size_t len) {
    if (!g_nfc || !buf || len == 0) return false;
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(g_nfc, &in) != STATUS_OK) return false;
    AParcel_writeByteArray(in, reinterpret_cast<const int8_t *>(buf), static_cast<int32_t>(len));
    binder_status_t st = AIBinder_transact(g_nfc, kNfcTxWrite, &in, &out, 0);
    int32_t ex = -1, ret = -1;
    if (st == STATUS_OK && out) {
        AParcel_readInt32(out, &ex);
        if (ex == 0) AParcel_readInt32(out, &ret);
    }
    if (out) AParcel_delete(out);
    return st == STATUS_OK && ex == 0 && ret > 0;
}

static std::string fmt_hex_uid(const uint8_t *p, size_t n) {
    std::string out;
    char b[4];
    for (size_t i = 0; i < n; i++) {
        if (i) out.push_back(':');
        snprintf(b, sizeof(b), "%02X", p[i]);
        out.append(b);
    }
    return out;
}

static std::string json_escape(const std::string &s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') { o.push_back('\\'); o.push_back(static_cast<char>(c)); }
        else if (c == '\n') o.append("\\n");
        else if (c == '\r') o.append("\\r");
        else if (c == '\t') o.append("\\t");
        else if (c >= 0x20 && c < 0x7f) o.push_back(static_cast<char>(c));
    }
    return o;
}

static bool parse_ndef_bytes(const std::vector<uint8_t> &mem, std::string &out_type, std::string &out_val) {
    // Scan Type 2 Tag TLV blocks for NDEF Message TLV (0x03)
    size_t i = 0;
    while (i < mem.size()) {
        uint8_t t = mem[i++];
        if (t == 0x00) continue; // NULL TLV
        if (t == 0xFE) break;    // Terminator TLV
        if (i >= mem.size()) break;
        size_t len = mem[i++];
        if (len == 0xFF) {
            if (i + 2 > mem.size()) break;
            len = (static_cast<size_t>(mem[i]) << 8) | mem[i + 1];
            i += 2;
        }
        if (t == 0x03 && len > 2 && i < mem.size()) {
            size_t avail = std::min(len, mem.size() - i);
            const uint8_t *r = mem.data() + i;
            uint8_t hdr = r[0];
            uint8_t tnf = hdr & 0x07;
            bool sr = (hdr & 0x10) != 0;
            bool il = (hdr & 0x08) != 0;
            size_t pos = 1;
            if (pos >= avail) break;
            uint8_t type_len = r[pos++];
            size_t pay_len = 0;
            if (sr) {
                if (pos >= avail) break;
                pay_len = r[pos++];
            } else {
                if (pos + 4 > avail) break;
                pay_len = (static_cast<size_t>(r[pos]) << 24) | (static_cast<size_t>(r[pos + 1]) << 16) |
                          (static_cast<size_t>(r[pos + 2]) << 8) | r[pos + 3];
                pos += 4;
            }
            uint8_t id_len = 0;
            if (il) {
                if (pos >= avail) break;
                id_len = r[pos++];
            }
            if (pos + type_len + id_len > avail) break;
            std::string rtype(reinterpret_cast<const char *>(r + pos), type_len);
            pos += type_len + id_len;
            size_t plen = std::min(pay_len, avail - pos);
            const uint8_t *pay = r + pos;
            if (tnf == 1 && rtype == "U" && plen >= 1) {
                static const char *kUriPfx[] = {
                    "", "http://www.", "https://www.", "http://", "https://", "tel:", "mailto:",
                    "ftp://anonymous:anonymous@", "ftp://ftp.", "ftps://", "sftp://", "smb://",
                    "nfs://", "ftp://", "dav://", "news:", "telnet://", "imap:", "rtsp://",
                    "urn:", "pop:", "sip:", "sips:", "tftp:", "btspp://", "btl2cap://", "btgoep://",
                    "tcpobex://", "irdaobex://", "file://", "urn:epc:id:", "urn:epc:tag:",
                    "urn:epc:pat:", "urn:epc:raw:", "urn:epc:", "urn:nfc:"
                };
                uint8_t code = pay[0];
                const char *pfx = (code < sizeof(kUriPfx) / sizeof(kUriPfx[0])) ? kUriPfx[code] : "";
                out_type = "uri";
                out_val = std::string(pfx) + std::string(reinterpret_cast<const char *>(pay + 1), plen - 1);
                return true;
            }
            if (tnf == 1 && rtype == "T" && plen >= 1) {
                size_t lang_len = pay[0] & 0x3F;
                if (1 + lang_len <= plen) {
                    out_type = "text";
                    out_val.assign(reinterpret_cast<const char *>(pay + 1 + lang_len), plen - 1 - lang_len);
                    return true;
                }
            }
            if (tnf == 2 && rtype == "application/vnd.wfa.wsc" && plen >= 4) {
                std::string ssid, key;
                size_t k = 0;
                while (k + 4 <= plen) {
                    uint16_t attr = (static_cast<uint16_t>(pay[k]) << 8) | pay[k + 1];
                    uint16_t alen = (static_cast<uint16_t>(pay[k + 2]) << 8) | pay[k + 3];
                    k += 4;
                    if (k + alen > plen) break;
                    if (attr == 0x100E) {
                        // Credential container: parse inner TLVs
                        size_t j = k, kend = k + alen;
                        while (j + 4 <= kend) {
                            uint16_t ia = (static_cast<uint16_t>(pay[j]) << 8) | pay[j + 1];
                            uint16_t il2 = (static_cast<uint16_t>(pay[j + 2]) << 8) | pay[j + 3];
                            j += 4;
                            if (j + il2 > kend) break;
                            if (ia == 0x1045) ssid.assign(reinterpret_cast<const char *>(pay + j), il2);
                            else if (ia == 0x1027) key.assign(reinterpret_cast<const char *>(pay + j), il2);
                            j += il2;
                        }
                    } else if (attr == 0x1045) {
                        ssid.assign(reinterpret_cast<const char *>(pay + k), alen);
                    } else if (attr == 0x1027) {
                        key.assign(reinterpret_cast<const char *>(pay + k), alen);
                    }
                    k += alen;
                }
                if (!ssid.empty()) {
                    out_type = "wifi";
                    out_val = ssid + "\t" + key;
                    return true;
                }
            }
            break;
        }
        i += len;
    }
    return false;
}

static bool nfc_t2t_read_ndef(std::string &out_type, std::string &out_val) {
    std::vector<uint8_t> mem;
    mem.reserve(64);
    for (uint8_t page = 4; page <= 16; page += 4) {
        int before = g_nfc_data_seq.load();
        const uint8_t cmd[] = { 0x00, 0x00, 0x02, 0x30, page }; // NCI Data (Conn 0): T2T READ(page)
        {
            std::lock_guard<std::mutex> lk(g_nfc_mtx);
            if (!g_nfc_active || !g_nfc || !nfc_write_nci(cmd, sizeof(cmd))) return false;
        }
        for (int w = 0; w < 12 && g_nfc_data_seq.load() == before; w++) usleep(15000);
        if (g_nfc_data_seq.load() == before) break;
        std::vector<uint8_t> rx;
        {
            std::lock_guard<std::mutex> dlk(g_nfc_data_mtx);
            rx = g_nfc_last_data;
        }
        // NCI Data packet: [0..2]=header, [3..18]=16 bytes of 4 pages, trailing status byte may be present
        if (rx.size() < 19) break;
        mem.insert(mem.end(), rx.begin() + 3, rx.begin() + 19);
        if (mem.size() >= 16 && mem[0] != 0x03 && mem[0] != 0x00 && mem[0] != 0x01) break;
    }
    return !mem.empty() && parse_ndef_bytes(mem, out_type, out_val);
}

static binder_status_t nfc_cb_tx(AIBinder *, transaction_code_t code, const AParcel *in, AParcel *out) {
    if (code == FIRST_CALL_TRANSACTION + 0) { // sendData(byte[] data)
        std::vector<uint8_t> pkt;
        if (AParcel_readByteArray(in, &pkt, nfc_alloc_bytes) == STATUS_OK && pkt.size() >= 3) {
            uint8_t mt_gid = pkt[0], oid = pkt[1];
            if ((mt_gid & 0xE0) == 0x00) { // NCI Data packet (tag response)
                {
                    std::lock_guard<std::mutex> dlk(g_nfc_data_mtx);
                    g_nfc_last_data = pkt;
                }
                g_nfc_data_seq.fetch_add(1);
            } else if ((mt_gid & 0xE0) == 0x40) {
                g_nfc_rsp_cnt.fetch_add(1);
            } else if (mt_gid == 0x61 && oid == 0x05 && pkt.size() >= 10) {
                // NCI RF_INTF_ACTIVATED_NTF: [3]=rf_disc_id [4]=iface [5]=proto [6]=tech_mode [7]=max_payload [8]=credits [9]=tech_params_len
                uint8_t proto = pkt[5];
                uint8_t tech = pkt[6];
                uint8_t tlen = pkt[9];
                const char *tname = "NFC";
                std::string uid;
                if (tech == 0x00 && pkt.size() >= 13 && tlen >= 3) {
                    tname = "NFC-A";
                    uint8_t uid_len = pkt[12];
                    if (uid_len > 0 && uid_len <= 10 && pkt.size() >= static_cast<size_t>(13 + uid_len))
                        uid = fmt_hex_uid(&pkt[13], uid_len);
                } else if (tech == 0x01 && pkt.size() >= 14 && tlen >= 4) {
                    tname = "NFC-B";
                    uid = fmt_hex_uid(&pkt[10], 4);
                } else if (tech == 0x02 && pkt.size() >= 19 && tlen >= 9) {
                    tname = "NFC-F";
                    uid = fmt_hex_uid(&pkt[11], 8);
                } else if (tech == 0x06 && pkt.size() >= 20 && tlen >= 10) {
                    tname = "NFC-V";
                    uid = fmt_hex_uid(&pkt[12], 8);
                }
                if (uid.empty()) uid = fmt_hex_uid(pkt.data() + 3, std::min<size_t>(pkt.size() - 3, 8));
                std::string tname_s(tname);
                // Read optional T2T NDEF payload off-callback, emit event, then re-arm RF discovery
                std::thread([tname_s, uid, proto]() {
                    std::string ndef_type = "none", ndef_val;
                    if (proto == 0x02) {
                        nfc_t2t_read_ndef(ndef_type, ndef_val);
                    }
                    logi("NFC tag detected: %s UID=%s ndef=%s:'%s'",
                         tname_s.c_str(), uid.c_str(), ndef_type.c_str(), ndef_val.c_str());
                    std::string jb = std::string("{\"event\":\"nfc\",\"tech\":\"") + tname_s +
                                     "\",\"uid\":\"" + uid +
                                     "\",\"ndef_type\":\"" + ndef_type +
                                     "\",\"ndef\":\"" + json_escape(ndef_val) + "\"}";
                    broadcast_event(jb);
                    usleep(600000);
                    std::lock_guard<std::mutex> lk(g_nfc_mtx);
                    if (g_nfc_active && g_nfc) {
                        const uint8_t deact_disc[] = { 0x21, 0x06, 0x01, 0x03 };
                        nfc_write_nci(deact_disc, sizeof(deact_disc));
                    }
                }).detach();
            }
        }
        AParcel_writeInt32(out, 0);
        return STATUS_OK;
    } else if (code == FIRST_CALL_TRANSACTION + 1) { // sendEvent(NfcEvent, NfcStatus)
        int32_t ev = -1, st = -1;
        AParcel_readInt32(in, &ev);
        AParcel_readInt32(in, &st);
        logi("INfcClientCallback::sendEvent ev=%d status=%d", ev, st);
        if (st == 0) g_nfc_event.store(ev);
        AParcel_writeInt32(out, 0);
        return STATUS_OK;
    }
    return STATUS_UNKNOWN_TRANSACTION;
}

static bool nfc_set_enabled(bool en) {
    std::lock_guard<std::mutex> lk(g_nfc_mtx);
    if (en == g_nfc_active) return true;
    if (!en) {
        if (g_nfc) {
            AParcel *in = nullptr, *out = nullptr;
            if (AIBinder_prepareTransaction(g_nfc, &in) == STATUS_OK) {
                AParcel_writeInt32(in, 0); // NfcCloseType::DISABLE
                AIBinder_transact(g_nfc, kNfcTxClose, &in, &out, 0);
                if (out) AParcel_delete(out);
            }
            AIBinder_decStrong(g_nfc);
            g_nfc = nullptr;
        }
        if (g_nfc_cb) {
            AIBinder_decStrong(g_nfc_cb);
            g_nfc_cb = nullptr;
        }
        g_nfc_active = false;
        logi("NFC disabled");
        return true;
    }

    AIBinder *b = p_checkService(kNfcSvc);
    if (!b) {
        logi("NFC service %s unavailable", kNfcSvc);
        return false;
    }
    AIBinder_associateClass(b, get_cls(kNfcDesc, proxy_tx));
    AIBinder *cb = AIBinder_new(get_cls(kNfcCbDesc, nfc_cb_tx), nullptr);
    if (p_markVintf) p_markVintf(cb);

    g_nfc_event.store(-1);
    AParcel *in = nullptr, *out = nullptr;
    AIBinder_prepareTransaction(b, &in);
    AParcel_writeStrongBinder(in, cb);
    binder_status_t st = AIBinder_transact(b, kNfcTxOpen, &in, &out, 0);
    int32_t ex = -1;
    if (st == STATUS_OK && out) AParcel_readInt32(out, &ex);
    if (out) AParcel_delete(out);
    if (st != STATUS_OK || ex != 0) {
        logi("INfc::open failed st=%d ex=%d", st, ex);
        AIBinder_decStrong(cb);
        AIBinder_decStrong(b);
        return false;
    }
    for (int i = 0; i < 30 && g_nfc_event.load() != 0; i++) usleep(100000);
    if (g_nfc_event.load() != 0) {
        logi("INfc::open timed out waiting for OPEN_CPLT");
        AIBinder_decStrong(cb);
        AIBinder_decStrong(b);
        return false;
    }

    g_nfc = b;
    g_nfc_cb = cb;

    auto send_and_wait = [&](const uint8_t *cmd, size_t len) {
        int before = g_nfc_rsp_cnt.load();
        if (!nfc_write_nci(cmd, len)) return false;
        for (int i = 0; i < 15 && g_nfc_rsp_cnt.load() == before; i++) usleep(40000);
        return g_nfc_rsp_cnt.load() > before;
    };

    const uint8_t core_reset[] = { 0x20, 0x00, 0x01, 0x01 };
    const uint8_t core_init[]  = { 0x20, 0x01, 0x02, 0x00, 0x00 };
    const uint8_t disc_map[]   = { 0x21, 0x00, 0x07, 0x02, 0x02, 0x01, 0x01, 0x04, 0x01, 0x02 };
    const uint8_t rf_disc[]    = { 0x21, 0x03, 0x07, 0x03, 0x00, 0x01, 0x01, 0x01, 0x02, 0x01 };

    send_and_wait(core_reset, sizeof(core_reset));
    usleep(80000);
    send_and_wait(core_init, sizeof(core_init));
    {
        g_nfc_event.store(-1);
        in = nullptr; out = nullptr;
        if (AIBinder_prepareTransaction(g_nfc, &in) == STATUS_OK) {
            AIBinder_transact(g_nfc, kNfcTxInitd, &in, &out, 0);
            if (out) AParcel_delete(out);
        }
        for (int i = 0; i < 15 && g_nfc_event.load() != 2; i++) usleep(50000);
    }
    send_and_wait(disc_map, sizeof(disc_map));
    send_and_wait(rf_disc, sizeof(rf_disc));

    g_nfc_active = true;
    logi("NFC enabled & polling (NCI 2.0 NFC-A/B/F)");
    return true;
}

// ---- Ultrasonic Fingerprint (android.hardware.biometrics.fingerprint.IFingerprint/default) ----

static bool fp_alloc_i32(void *data, int32_t len, int32_t **out_buf) {
    auto *vec = static_cast<std::vector<int32_t> *>(data);
    if (len < 0) return false;
    vec->resize(static_cast<size_t>(len));
    *out_buf = len > 0 ? vec->data() : nullptr;
    return true;
}

static binder_status_t fp_cb_tx(AIBinder *, transaction_code_t code, const AParcel *in, AParcel *out) {
    if (code == FIRST_CALL_TRANSACTION + 1) { // onError(Error, int vendorCode)
        int32_t err = 0;
        AParcel_readInt32(in, &err);
        g_fp_err_code.store(err);
        g_fp_auth_res.store(-2);
    } else if (code == FIRST_CALL_TRANSACTION + 4) { // onAuthenticationSucceeded(int enrollmentId, HardwareAuthToken)
        int32_t eid = -1;
        AParcel_readInt32(in, &eid);
        g_fp_auth_id.store(eid);
        g_fp_auth_res.store(1);
    } else if (code == FIRST_CALL_TRANSACTION + 5) { // onAuthenticationFailed()
        g_fp_auth_res.store(-1);
    } else if (code == FIRST_CALL_TRANSACTION + 11) { // onEnrollmentsEnumerated(int[] enrollmentIds)
        std::vector<int32_t> ids;
        AParcel_readInt32Array(in, &ids, fp_alloc_i32);
        {
            std::lock_guard<std::mutex> lk(g_fp_mtx);
            g_fp_ids = std::move(ids);
        }
        g_fp_enum_done.store(true);
    }
    AParcel_writeInt32(out, 0);
    return STATUS_OK;
}

static AIBinder *fp_open_session(AIBinder **out_fp, AIBinder **out_cb) {
    AIBinder *fp = p_checkService(kFpSvc);
    if (!fp) return nullptr;
    AIBinder_associateClass(fp, get_cls(kFpDesc, proxy_tx));
    AIBinder *cb = AIBinder_new(get_cls(kFpCbDesc, fp_cb_tx), nullptr);
    if (p_markVintf) p_markVintf(cb);

    AParcel *in = nullptr, *out = nullptr;
    AIBinder_prepareTransaction(fp, &in);
    AParcel_writeInt32(in, 0); // sensorId
    AParcel_writeInt32(in, 0); // userId
    AParcel_writeStrongBinder(in, cb);
    binder_status_t st = AIBinder_transact(fp, FIRST_CALL_TRANSACTION + 1, &in, &out, 0);
    int32_t ex = -1;
    AIBinder *sess = nullptr;
    if (st == STATUS_OK && out) {
        AParcel_readInt32(out, &ex);
        if (ex == 0) AParcel_readStrongBinder(out, &sess);
    }
    if (out) AParcel_delete(out);
    if (!sess) {
        AIBinder_decStrong(cb);
        AIBinder_decStrong(fp);
        return nullptr;
    }
    AIBinder_associateClass(sess, get_cls(kFpSessDesc, proxy_tx));
    *out_fp = fp;
    *out_cb = cb;
    return sess;
}

static void fp_close_session(AIBinder *fp, AIBinder *cb, AIBinder *sess) {
    if (sess) {
        AParcel *in = nullptr, *out = nullptr;
        if (AIBinder_prepareTransaction(sess, &in) == STATUS_OK) {
            AIBinder_transact(sess, FIRST_CALL_TRANSACTION + 10, &in, &out, 0); // close()
            if (out) AParcel_delete(out);
        }
        AIBinder_decStrong(sess);
    }
    if (cb) AIBinder_decStrong(cb);
    if (fp) AIBinder_decStrong(fp);
}

static std::string fp_query_status() {
    AIBinder *fp = nullptr, *cb = nullptr;
    AIBinder *sess = fp_open_session(&fp, &cb);
    if (!sess) return "{\"ok\":false,\"available\":false,\"enrolled\":0}";
    g_fp_enum_done.store(false);
    {
        std::lock_guard<std::mutex> lk(g_fp_mtx);
        g_fp_ids.clear();
    }
    AParcel *in = nullptr, *out = nullptr;
    if (AIBinder_prepareTransaction(sess, &in) == STATUS_OK) {
        AIBinder_transact(sess, FIRST_CALL_TRANSACTION + 5, &in, &out, 0); // enumerateEnrollments()
        if (out) AParcel_delete(out);
    }
    for (int i = 0; i < 20 && !g_fp_enum_done.load(); i++) usleep(50000);
    fp_close_session(fp, cb, sess);

    std::lock_guard<std::mutex> lk(g_fp_mtx);
    std::ostringstream js;
    js << "{\"ok\":true,\"available\":true,\"enrolled\":" << g_fp_ids.size() << ",\"ids\":[";
    for (size_t i = 0; i < g_fp_ids.size(); i++) {
        if (i) js << ",";
        js << g_fp_ids[i];
    }
    js << "]}";
    return js.str();
}

static std::string fp_run_auth(int timeout_sec) {
    AIBinder *fp = nullptr, *cb = nullptr;
    AIBinder *sess = fp_open_session(&fp, &cb);
    if (!sess) return "{\"ok\":false,\"matched\":false,\"status\":\"unavailable\"}";
    g_fp_auth_res.store(0);
    g_fp_auth_id.store(-1);
    g_fp_err_code.store(0);

    AParcel *in = nullptr, *out = nullptr;
    AIBinder *cancel_sig = nullptr;
    if (AIBinder_prepareTransaction(sess, &in) == STATUS_OK) {
        AParcel_writeInt64(in, 0); // operationId
        binder_status_t st = AIBinder_transact(sess, FIRST_CALL_TRANSACTION + 3, &in, &out, 0); // authenticate()
        int32_t ex = -1;
        if (st == STATUS_OK && out) {
            AParcel_readInt32(out, &ex);
            if (ex == 0) AParcel_readStrongBinder(out, &cancel_sig);
        }
        if (out) AParcel_delete(out);
    }
    for (int i = 0; i < timeout_sec * 10 && g_fp_auth_res.load() == 0 && !g_stop.load(); i++) usleep(100000);
    if (cancel_sig) {
        if (g_fp_auth_res.load() == 0) {
            AIBinder_associateClass(cancel_sig, get_cls("android.hardware.biometrics.common.ICancellationSignal", proxy_tx));
            in = nullptr; out = nullptr;
            if (AIBinder_prepareTransaction(cancel_sig, &in) == STATUS_OK) {
                AIBinder_transact(cancel_sig, FIRST_CALL_TRANSACTION + 0, &in, &out, 0); // cancel()
                if (out) AParcel_delete(out);
            }
        }
        AIBinder_decStrong(cancel_sig);
    }
    fp_close_session(fp, cb, sess);

    int res = g_fp_auth_res.load();
    char jb[160];
    if (res == 1) {
        snprintf(jb, sizeof(jb), "{\"ok\":true,\"matched\":true,\"enrollment_id\":%d,\"status\":\"authenticated\"}", g_fp_auth_id.load());
    } else if (res == -1) {
        snprintf(jb, sizeof(jb), "{\"ok\":true,\"matched\":false,\"status\":\"not_recognized\"}");
    } else if (res == -2) {
        snprintf(jb, sizeof(jb), "{\"ok\":true,\"matched\":false,\"status\":\"error_%d\"}", g_fp_err_code.load());
    } else {
        snprintf(jb, sizeof(jb), "{\"ok\":true,\"matched\":false,\"status\":\"timeout\"}");
    }
    return jb;
}

// ---- Command dispatcher ----
static std::string handle_cmd(const std::string &line) {
    std::istringstream ss(line);
    std::string cmd;
    ss >> cmd;
    if (cmd == "VIBRATE") {
        int ms = 25;
        float amp = 0.7f;
        ss >> ms >> amp;
        bool ok = vib_on(ms, amp);
        return ok ? "{\"ok\":true}" : "{\"ok\":false}";
    }
    if (cmd == "VIB_OFF") {
        return vib_off() ? "{\"ok\":true}" : "{\"ok\":false}";
    }
    if (cmd == "TORCH") {
        int on = 0, lvl = 150;
        ss >> on >> lvl;
        bool ok = set_torch(on != 0, lvl);
        return std::string("{\"ok\":") + (ok ? "true" : "false") +
               ",\"torch\":" + (g_torch_on ? "true" : "false") + "}";
    }
    if (cmd == "TORCH_STATUS") {
        return std::string("{\"ok\":true,\"torch\":") + (g_torch_on ? "true" : "false") + "}";
    }
    if (cmd == "GNSS_START") {
        bool ok = gnss_start();
        return std::string("{\"ok\":") + (ok ? "true" : "false") + "}";
    }
    if (cmd == "GNSS_STOP") {
        gnss_stop();
        return "{\"ok\":true}";
    }
    if (cmd == "GNSS_INJECT_LOC") {
        double lat = 0.0, lon = 0.0, acc = 50.0;
        if (!(ss >> lat >> lon)) return "{\"ok\":false}";
        ss >> acc;
        bool ok = gnss_inject_location(lat, lon, acc);
        return std::string("{\"ok\":") + (ok ? "true" : "false") + "}";
    }
    if (cmd == "GNSS_STATUS") {
        return std::string("{\"ok\":true,\"active\":") + (g_gnss_active ? "true" : "false") +
               ",\"sats\":" + std::to_string(g_gnss_sats.load()) + "}";
    }
    if (cmd == "PROX_ENABLE") {
        int en = 0;
        ss >> en;
        g_prox_want.store(en != 0);
        if (!en) g_prox_near.store(false);
        logi("PROX_ENABLE %d", en != 0 ? 1 : 0);
        return std::string("{\"ok\":true,\"prox_enabled\":") + (en ? "true" : "false") + "}";
    }
    if (cmd == "LIGHT_ENABLE") {
        int en = 0;
        ss >> en;
        g_light_want.store(en != 0);
        logi("LIGHT_ENABLE %d", en != 0 ? 1 : 0);
        return std::string("{\"ok\":true,\"light_enabled\":") + (en ? "true" : "false") + "}";
    }
    if (cmd == "TOUCH_GRAB") {
        int grab = 0;
        ss >> grab;
        std::lock_guard<std::mutex> lk(g_hw_mtx);
        touch_grab_set(grab != 0);
        return std::string("{\"ok\":true,\"grabbed\":") + (g_touch_grab_fd >= 0 ? "true" : "false") + "}";
    }
    if (cmd == "SCREEN_BLANK") {
        int blank = 0;
        ss >> blank;
        std::lock_guard<std::mutex> lk(g_hw_mtx);
        if (blank && !g_screen_blanked) {
            FILE *bf = fopen(kPanelBright, "r");
            if (bf) {
                int cur = 0;
                if (fscanf(bf, "%d", &cur) == 1 && cur > 0) g_saved_brightness = cur;
                fclose(bf);
            }
            // Cut OLED power & brightness FIRST (<2ms) so nothing (not even a lockscreen frame) flashes!
            write_sysfs(kPanelBright, "0");
            write_sysfs(kPanelPower, "4");
            touch_grab_set(true);
            tsp_set_aot(true);
            g_screen_blanked = true;
            logi("SCREEN_BLANK 1 (saved brightness=%d, panel off + touch grabbed + DT2W armed)", g_saved_brightness);
        } else if (!blank && g_screen_blanked) {
            write_sysfs(kPanelPower, "0");
            int restore = g_saved_brightness > 0 ? g_saved_brightness : 250;
            write_sysfs(kPanelBright, std::to_string(restore).c_str());
            touch_grab_set(false);
            tsp_ensure_active();
            g_screen_blanked = false;
            logi("SCREEN_BLANK 0 (restored brightness=%d, touch released)", restore);
        }
        return std::string("{\"ok\":true,\"blanked\":") + (g_screen_blanked ? "true" : "false") + "}";
    }
    if (cmd == "SENSOR_STATUS") {
        char out[160];
        snprintf(out, sizeof(out), "{\"ok\":true,\"prox_near\":%s,\"light_lux\":%.1f}",
                 g_prox_near.load() ? "true" : "false", static_cast<double>(g_light_lux.load()));
        return out;
    }
    if (cmd == "NFC_ENABLE") {
        int en = 0;
        ss >> en;
        bool ok = nfc_set_enabled(en != 0);
        return std::string("{\"ok\":") + (ok ? "true" : "false") + ",\"nfc\":" + (g_nfc_active ? "true" : "false") + "}";
    }
    if (cmd == "NFC_STATUS") {
        std::lock_guard<std::mutex> lk(g_nfc_mtx);
        return std::string("{\"ok\":true,\"nfc\":") + (g_nfc_active ? "true" : "false") + "}";
    }
    if (cmd == "FP_STATUS") {
        return fp_query_status();
    }
    if (cmd == "FP_AUTH") {
        int sec = 10;
        ss >> sec;
        if (sec < 1) sec = 1;
        if (sec > 30) sec = 30;
        return fp_run_auth(sec);
    }
    if (cmd == "RETURN_TO_ONEUI") {
        // Release any touchscreen grab immediately and trigger in-place return on the Android host
        // if oneos_switch.sh's watcher hasn't already started return_to_oneui.sh after 1.5s.
        // CRITICAL: double-fork, enter PID 1's mount namespace (setns CLONE_NEWNS), chdir("/"),
        // and close all inherited fds (>= 3) so return_to_oneui.sh's guest-mntns kill loop NEVER
        // kills itself mid-return (which leaves the screen black after killing kwin_wayland!).
        touch_grab_set(false);
        static std::atomic<bool> g_returning{false};
        if (g_returning.exchange(true)) {
            logi("RETURN_TO_ONEUI already in progress");
            return "{\"ok\":true,\"returning\":true}";
        }
        logi("RETURN_TO_ONEUI requested");
        pid_t p = ::fork();
        if (p == 0) {
            ::setsid();
            pid_t p2 = ::fork();
            if (p2 == 0) {
                int nsfd = ::open("/proc/1/ns/mnt", O_RDONLY | O_CLOEXEC);
                if (nsfd >= 0) {
                    (void)::setns(nsfd, CLONE_NEWNS);
                    ::close(nsfd);
                }
                (void)::chdir("/");
                int dn = ::open("/dev/null", O_RDWR);
                if (dn >= 0) { ::dup2(dn, 0); ::dup2(dn, 1); ::dup2(dn, 2); if (dn > 2) ::close(dn); }
                for (int fd = 3; fd < 1024; fd++) ::close(fd);
                ::execl("/system/bin/sh", "sh", "-c",
                        "sleep 1.5; "
                        "if [ ! -e /data/local/tmp/oneos/data/oneos_rec_stop ]; then "
                        "  mkdir -p /data/local/tmp/oneos/logs; "
                        "  ONEOS_RETURN_MODE=inplace exec /system/bin/sh /data/local/tmp/oneos/return_to_oneui.sh "
                        "    >/data/local/tmp/oneos/logs/manual_return.log 2>&1; "
                        "fi",
                        (char *)nullptr);
                ::_exit(127);
            }
            ::_exit(0);
        } else if (p > 0) {
            int wst = 0;
            (void)::waitpid(p, &wst, 0);
        }
        return "{\"ok\":true,\"returning\":true}";
    }
    return "{\"ok\":false,\"error\":\"unknown_cmd\"}";
}

static void sensor_worker() {
    ALooper *looper = ALooper_prepare(ALOOPER_PREPARE_ALLOW_NON_CALLBACKS);
    if (!looper) {
        logi("sensors: ALooper_prepare failed");
        return;
    }
    ASensorManager *sm = ASensorManager_getInstanceForPackage("oneos.hw");
    if (!sm) {
        logi("sensors: ASensorManager unavailable");
        return;
    }
    const ASensor *s_light = ASensorManager_getDefaultSensor(sm, ASENSOR_TYPE_LIGHT);
    const ASensor *s_prox  = ASensorManager_getDefaultSensor(sm, ASENSOR_TYPE_PROXIMITY);
    if (!s_light && !s_prox) {
        logi("sensors: neither light nor proximity sensor found");
        return;
    }
    ASensorEventQueue *q = ASensorManager_createEventQueue(sm, looper, 1, nullptr, nullptr);
    if (!q) {
        logi("sensors: createEventQueue failed");
        return;
    }
    bool light_on = false;
    bool prox_on = false;
    float last_lux = -100.0f;
    int last_near = -1;
    int err_streak = 0;
    while (!g_stop.load()) {
        bool want_light = g_light_want.load();
        if (s_light && want_light != light_on) {
            if (want_light) {
                ASensorEventQueue_enableSensor(q, s_light);
                ASensorEventQueue_setEventRate(q, s_light, 500000); // 2 Hz max
                last_lux = -100.0f;
                logi("sensors: light enabled '%s'", ASensor_getName(s_light));
            } else {
                ASensorEventQueue_disableSensor(q, s_light);
                logi("sensors: light disabled (idle 0%% CPU)");
            }
            light_on = want_light;
        }
        bool want_prox = g_prox_want.load();
        if (s_prox && want_prox != prox_on) {
            if (want_prox) {
                ASensorEventQueue_enableSensor(q, s_prox);
                ASensorEventQueue_setEventRate(q, s_prox, 100000);
                last_near = -1;
                logi("sensors: proximity enabled '%s'", ASensor_getName(s_prox));
            } else {
                ASensorEventQueue_disableSensor(q, s_prox);
                g_prox_near.store(false);
                if (last_near != 0) {
                    last_near = 0;
                    broadcast_event("{\"event\":\"prox\",\"near\":false,\"cm\":5.0}");
                }
                logi("sensors: proximity disabled");
            }
            prox_on = want_prox;
        }
        // When neither auto-brightness nor call-proximity is active, sleep cleanly at 0.0% CPU!
        if (!light_on && !prox_on) {
            usleep(200000);
            continue;
        }
        int ident = ALooper_pollOnce(250, nullptr, nullptr, nullptr);
        if (ident == 1) {
            ASensorEvent evs[16];
            ssize_t n = 0;
            bool got_any = false;
            while ((n = ASensorEventQueue_getEvents(q, evs, 16)) > 0) {
                got_any = true;
                err_streak = 0;
                for (ssize_t i = 0; i < n; i++) {
                    if (evs[i].type == ASENSOR_TYPE_LIGHT) {
                        float lux = evs[i].light;
                        if (lux < 0.0f) lux = 0.0f;
                        g_light_lux.store(lux);
                        if (last_lux < 0.0f || fabsf(lux - last_lux) >= std::max(1.5f, last_lux * 0.12f)) {
                            last_lux = lux;
                            char jb[96];
                            snprintf(jb, sizeof(jb), "{\"event\":\"light\",\"lux\":%.1f}", static_cast<double>(lux));
                            broadcast_event(jb);
                        }
                    } else if (evs[i].type == ASENSOR_TYPE_PROXIMITY) {
                        float cm = evs[i].distance;
                        int near = (cm >= 0.0f && cm < 5.0f) ? 1 : 0;
                        g_prox_near.store(near != 0);
                        if (near != last_near) {
                            last_near = near;
                            char jb[96];
                            snprintf(jb, sizeof(jb), "{\"event\":\"prox\",\"near\":%s,\"cm\":%.2f}",
                                     near ? "true" : "false", static_cast<double>(cm));
                            broadcast_event(jb);
                            logi("sensors: proximity %s (cm=%.2f)", near ? "NEAR" : "FAR", static_cast<double>(cm));
                        }
                    }
                }
            }
            // Anti-spin guard: if bit-tube returned EOF/error or 0 events immediately, back off cleanly!
            if (n < 0 || !got_any) {
                err_streak++;
                usleep(250000);
                if (err_streak == 8) {
                    logi("sensors: event queue EOF/error (%zd), backing off to prevent CPU spin", n);
                    ASensorManager_destroyEventQueue(sm, q);
                    q = ASensorManager_createEventQueue(sm, looper, 1, nullptr, nullptr);
                    light_on = false;
                    prox_on = false;
                    err_streak = 0;
                    if (!q) { usleep(1000000); return; }
                }
            }
        } else if (ident == ALOOPER_POLL_ERROR) {
            usleep(300000);
        }
    }
    if (s_light && light_on) ASensorEventQueue_disableSensor(q, s_light);
    if (s_prox && prox_on) ASensorEventQueue_disableSensor(q, s_prox);
    ASensorManager_destroyEventQueue(sm, q);
}

static void client_worker(int fd) {
    {
        std::lock_guard<std::mutex> lk(g_clients_mtx);
        g_client_fds.push_back(fd);
    }
    std::string acc;
    char buf[512];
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

} // namespace

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    std::string sock_path, pidfile;
    int test_vib = -1, test_torch = -1, test_gnss = -1;
    float test_amp = 0.75f;
    int test_lvl = 150;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--socket") && i + 1 < argc) sock_path = argv[++i];
        else if (!strcmp(argv[i], "--pidfile") && i + 1 < argc) pidfile = argv[++i];
        else if (!strcmp(argv[i], "--test-vib") && i + 1 < argc) {
            test_vib = atoi(argv[++i]);
            if (i + 1 < argc && argv[i + 1][0] != '-') test_amp = static_cast<float>(atof(argv[++i]));
        } else if (!strcmp(argv[i], "--test-torch") && i + 1 < argc) {
            test_torch = atoi(argv[++i]);
            if (i + 1 < argc && argv[i + 1][0] != '-') test_lvl = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "--test-gnss") && i + 1 < argc) {
            test_gnss = atoi(argv[++i]);
        }
    }

    if (!init_binder()) return 1;

    if (test_vib >= 0) {
        bool ok = vib_on(test_vib, test_amp);
        printf("VIB ms=%d amp=%.2f -> %s\n", test_vib, test_amp, ok ? "OK" : "FAIL");
        return ok ? 0 : 1;
    }
    if (test_torch >= 0) {
        bool ok = set_torch(test_torch != 0, test_lvl);
        printf("TORCH on=%d lvl=%d -> %s\n", test_torch, test_lvl, ok ? "OK" : "FAIL");
        return ok ? 0 : 1;
    }
    if (test_gnss > 0) {
        if (!gnss_start()) return 1;
        for (int s = 0; s < test_gnss && !g_stop.load(); s++) sleep(1);
        printf("GNSS done sats=%d\n", g_gnss_sats.load());
        gnss_stop();
        return 0;
    }

    if (sock_path.empty()) {
        fprintf(stderr, "usage: oneos_hw --socket <path> [--pidfile <path>] | --test-vib <ms> | --test-torch <0|1> | --test-gnss <sec>\n");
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
    // World-accessible inside guest tmpfs so session-bus haptics (x400) & system-bus daemon both work
    ::chmod(sock_path.c_str(), 0666);
    logi("listening on %s", sock_path.c_str());
    tsp_set_aot(true);

    std::thread sensor_thr(sensor_worker);

    while (!g_stop.load()) {
        struct pollfd pfd { ls, POLLIN, 0 };
        int pr = ::poll(&pfd, 1, 500);
        if (pr <= 0) continue;
        int cfd = ::accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
        if (cfd >= 0) std::thread(client_worker, cfd).detach();
    }

    logi("shutting down cleanly");
    if (sensor_thr.joinable()) sensor_thr.join();
    if (g_screen_blanked) {
        write_sysfs(kPanelPower, "0");
        write_sysfs(kPanelBright, std::to_string(g_saved_brightness > 0 ? g_saved_brightness : 250).c_str());
        g_screen_blanked = false;
    }
    touch_grab_set(false);
    tsp_ensure_active();
    set_torch(false);
    vib_off();
    gnss_stop();
    nfc_set_enabled(false);
    ::close(ls);
    ::unlink(sock_path.c_str());
    if (!pidfile.empty()) ::unlink(pidfile.c_str());
    return 0;
}
