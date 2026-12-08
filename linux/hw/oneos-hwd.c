// OneOS Linux: Guest-side hardware D-Bus daemon & CLI (oneos-hwd).
// Bridges Android host oneos_hw (/run/x400-hw/hw.sock) to native Linux/Plasma Mobile:
//   --system    System D-Bus: org.oneos.Hardware (Flashlight) + org.freedesktop.GeoClue2 (Hardware GPS/GNSS)
//   --haptics   Session D-Bus: org.sigxcpu.Feedback + org.sigxcpu.Feedback.Haptic (Plasma Mobile Haptics)
//   --torch <on|off|toggle|status>   Instant CLI toggle for Plasma Mobile Flashlight quick setting
//
// Build: cross-compiled by linux/common/build-guest-bins.sh with -lsystemd.

#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <systemd/sd-bus.h>
#include <time.h>
#include <unistd.h>

#define MAX_CLIENTS 16

static volatile sig_atomic_t g_stop = 0;
static char g_sock_path[108] = "/run/x400-hw/hw.sock";
static int g_hw_fd = -1;
static sd_bus *g_bus = NULL;

static void on_sig(int s) { (void)s; g_stop = 1; }

static void hwlog(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    fprintf(stderr, "%02d:%02d:%02d oneos-hwd: ", tm.tm_hour, tm.tm_min, tm.tm_sec);
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    fflush(stderr);
    va_end(ap);
}

// ---- Socket client to Android oneos_hw ----

static bool hw_connect(void) {
    if (g_hw_fd >= 0) return true;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%.107s", g_sock_path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(fd);
        return false;
    }
    g_hw_fd = fd;
    return true;
}

static void hw_close(void) {
    if (g_hw_fd >= 0) { close(g_hw_fd); g_hw_fd = -1; }
}

static char g_rx[8192];
static size_t g_rx_len = 0;

static void handle_hw_event(const char *line);

static bool hw_read_line(char *out, size_t out_sz, int timeout_ms) {
    while (1) {
        char *nl = memchr(g_rx, '\n', g_rx_len);
        if (nl) {
            size_t len = (size_t)(nl - g_rx);
            size_t cp = len < out_sz - 1 ? len : out_sz - 1;
            memcpy(out, g_rx, cp);
            out[cp] = '\0';
            if (cp > 0 && out[cp - 1] == '\r') out[cp - 1] = '\0';
            size_t rem = g_rx_len - (len + 1);
            if (rem > 0) memmove(g_rx, nl + 1, rem);
            g_rx_len = rem;
            return true;
        }
        if (g_hw_fd < 0) return false;
        struct pollfd pf = { .fd = g_hw_fd, .events = POLLIN };
        if (poll(&pf, 1, timeout_ms) <= 0) return false;
        if (g_rx_len >= sizeof(g_rx) - 1) g_rx_len = 0;
        ssize_t r = recv(g_hw_fd, g_rx + g_rx_len, sizeof(g_rx) - 1 - g_rx_len, 0);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            hw_close();
            g_rx_len = 0;
            return false;
        }
        g_rx_len += (size_t)r;
    }
}

static bool hw_cmd(const char *cmd, char *reply, size_t rep_sz, int timeout_ms) {
    if (!hw_connect()) return false;
    char buf[256];
    int n = snprintf(buf, sizeof(buf), "%s\n", cmd);
    if (n <= 0 || (size_t)n >= sizeof(buf)) return false;
    size_t sent = 0;
    while (sent < (size_t)n) {
        ssize_t w = send(g_hw_fd, buf + sent, (size_t)n - sent, MSG_NOSIGNAL);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            hw_close();
            return false;
        }
        sent += (size_t)w;
    }
    for (int tries = 0; tries < 16; tries++) {
        if (!hw_read_line(reply, rep_sz, timeout_ms)) return false;
        if (strstr(reply, "\"event\":")) {
            handle_hw_event(reply);
            continue;
        }
        return true;
    }
    return false;
}

static bool json_dbl(const char *j, const char *key, double *out) {
    char pat[48];
    snprintf(pat, sizeof(pat), "\"%s\":", key);
    const char *p = strstr(j, pat);
    if (!p) return false;
    p += strlen(pat);
    *out = strtod(p, NULL);
    return true;
}

static bool json_i64(const char *j, const char *key, int64_t *out) {
    char pat[48];
    snprintf(pat, sizeof(pat), "\"%s\":", key);
    const char *p = strstr(j, pat);
    if (!p) return false;
    p += strlen(pat);
    *out = strtoll(p, NULL, 10);
    return true;
}

// =========================================================================
// System D-Bus mode: org.oneos.Hardware + org.freedesktop.GeoClue2
// =========================================================================

static bool g_torch_on = false;
static bool g_nfc_on = false;
static bool g_earpiece_active = false;
static bool g_prox_near = false;
static bool g_prox_blanked = false;
static bool g_power_blanked = false;
static bool g_effective_blanked = false;

static bool g_ab_enabled = true;
static int g_ab_max_bl = 12750;
static double g_ab_last_lux = -1.0;
static double g_ab_ref_lux = -1.0;
static int g_ab_target = -1;
static int g_ab_last_written = -1;
static bool g_ab_manual_override = false;
static double g_ab_override_lux = -1.0;

static void apply_screen_blank_state(void);
static void ab_save_config(bool en);
static void ab_on_lux(double lux, bool force);

static int hw_toggle_torch(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    char cmd[32], rep[256];
    snprintf(cmd, sizeof(cmd), "TORCH %d 150", g_torch_on ? 0 : 1);
    if (hw_cmd(cmd, rep, sizeof(rep), 2000))
        g_torch_on = strstr(rep, "\"torch\":true") != NULL;
    sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "TorchEnabled", NULL);
    return sd_bus_reply_method_return(msg, "b", g_torch_on ? 1 : 0);
}

static int hw_set_torch(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int on = 0;
    int r = sd_bus_message_read(msg, "b", &on);
    if (r < 0) return r;
    char cmd[32], rep[256];
    snprintf(cmd, sizeof(cmd), "TORCH %d 150", on ? 1 : 0);
    if (hw_cmd(cmd, rep, sizeof(rep), 2000))
        g_torch_on = strstr(rep, "\"torch\":true") != NULL;
    sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "TorchEnabled", NULL);
    return sd_bus_reply_method_return(msg, "b", g_torch_on ? 1 : 0);
}

static int hw_toggle_power_sleep(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    g_power_blanked = !g_power_blanked;
    apply_screen_blank_state();
    return sd_bus_reply_method_return(msg, "b", g_effective_blanked ? 1 : 0);
}

static int hw_set_power_sleep(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int off = 0;
    int r = sd_bus_message_read(msg, "b", &off);
    if (r < 0) return r;
    g_power_blanked = (off != 0);
    apply_screen_blank_state();
    return sd_bus_reply_method_return(msg, "b", g_effective_blanked ? 1 : 0);
}

static int hw_wake_screen(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    if (g_power_blanked) {
        g_power_blanked = false;
        apply_screen_blank_state();
    }
    return sd_bus_reply_method_return(msg, "b", g_effective_blanked ? 0 : 1);
}

static int hw_toggle_autobrightness(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    g_ab_enabled = !g_ab_enabled;
    g_ab_manual_override = false;
    g_ab_last_written = -1;
    ab_save_config(g_ab_enabled);
    if (g_ab_enabled && g_ab_last_lux >= 0.0) ab_on_lux(g_ab_last_lux, true);
    hwlog("auto-brightness %s", g_ab_enabled ? "ON" : "OFF");
    sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "AutoBrightnessEnabled", NULL);
    return sd_bus_reply_method_return(msg, "b", g_ab_enabled ? 1 : 0);
}

static int hw_set_autobrightness(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int en = 0;
    int r = sd_bus_message_read(msg, "b", &en);
    if (r < 0) return r;
    g_ab_enabled = (en != 0);
    g_ab_manual_override = false;
    g_ab_last_written = -1;
    ab_save_config(g_ab_enabled);
    if (g_ab_enabled && g_ab_last_lux >= 0.0) ab_on_lux(g_ab_last_lux, true);
    hwlog("auto-brightness %s", g_ab_enabled ? "ON" : "OFF");
    sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "AutoBrightnessEnabled", NULL);
    return sd_bus_reply_method_return(msg, "b", g_ab_enabled ? 1 : 0);
}

static int hw_toggle_nfc(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    char cmd[32], rep[256];
    snprintf(cmd, sizeof(cmd), "NFC_ENABLE %d", g_nfc_on ? 0 : 1);
    if (hw_cmd(cmd, rep, sizeof(rep), 4000))
        g_nfc_on = strstr(rep, "\"nfc\":true") != NULL;
    sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "NfcEnabled", NULL);
    return sd_bus_reply_method_return(msg, "b", g_nfc_on ? 1 : 0);
}

static int hw_set_nfc(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int on = 0;
    int r = sd_bus_message_read(msg, "b", &on);
    if (r < 0) return r;
    char cmd[32], rep[256];
    snprintf(cmd, sizeof(cmd), "NFC_ENABLE %d", on ? 1 : 0);
    if (hw_cmd(cmd, rep, sizeof(rep), 4000))
        g_nfc_on = strstr(rep, "\"nfc\":true") != NULL;
    sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "NfcEnabled", NULL);
    return sd_bus_reply_method_return(msg, "b", g_nfc_on ? 1 : 0);
}

static int hw_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "TorchEnabled") == 0)          return sd_bus_message_append(reply, "b", g_torch_on ? 1 : 0);
    if (strcmp(prop, "NfcEnabled") == 0)            return sd_bus_message_append(reply, "b", g_nfc_on ? 1 : 0);
    if (strcmp(prop, "ScreenOff") == 0)             return sd_bus_message_append(reply, "b", g_effective_blanked ? 1 : 0);
    if (strcmp(prop, "AutoBrightnessEnabled") == 0) return sd_bus_message_append(reply, "b", g_ab_enabled ? 1 : 0);
    return -ENOENT;
}

static const sd_bus_vtable g_hw_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("ToggleTorch",          "",  "b", hw_toggle_torch,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetTorch",             "b", "b", hw_set_torch,             SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ToggleNfc",            "",  "b", hw_toggle_nfc,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetNfc",               "b", "b", hw_set_nfc,               SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("TogglePowerSleep",     "",  "b", hw_toggle_power_sleep,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetPowerSleep",        "b", "b", hw_set_power_sleep,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("WakeScreen",           "",  "b", hw_wake_screen,           SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ToggleAutoBrightness", "",  "b", hw_toggle_autobrightness, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetAutoBrightness",    "b", "b", hw_set_autobrightness,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("TorchEnabled",          "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("NfcEnabled",            "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("ScreenOff",             "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("AutoBrightnessEnabled", "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

// ---- GeoClue2 (org.freedesktop.GeoClue2) ----

typedef struct {
    bool used;
    bool active;
    uint32_t id;
    char path[96];
    char owner[96];
    char desktop_id[96];
    char loc_path[96];
    uint32_t dist_thresh;
    uint32_t time_thresh;
    uint32_t req_acc;
    sd_bus_slot *slot;
} GeoClient;

typedef struct {
    bool valid;
    bool is_gnss;
    uint32_t seq;
    char path[96];
    char desc[64];
    double lat, lon, alt, acc, speed, heading;
    uint64_t ts_sec, ts_usec;
    sd_bus_slot *slot;
} GeoLoc;

static GeoClient g_gc[MAX_CLIENTS];
static uint32_t g_next_gc = 1;
static GeoLoc g_loc;
static bool g_gnss_running = false;
static time_t g_last_gnss_fix_ts = 0;
static time_t g_last_wps_ts = 0;

static int gc_active_count(void) {
    int n = 0;
    for (int i = 0; i < MAX_CLIENTS; i++) if (g_gc[i].used && g_gc[i].active) n++;
    return n;
}

static void gc_sync_gnss(void) {
    bool want = gc_active_count() > 0;
    if (want == g_gnss_running) return;
    char rep[256];
    if (want) {
        if (hw_cmd("GNSS_START", rep, sizeof(rep), 3000) && strstr(rep, "\"ok\":true")) {
            g_gnss_running = true;
            g_last_wps_ts = 0; // trigger immediate Wi-Fi WPS fix + GNSS warm-start injection
            hwlog("GNSS started for GeoClue2 client(s)");
        }
    } else {
        hw_cmd("GNSS_STOP", rep, sizeof(rep), 2000);
        g_gnss_running = false;
        hwlog("GNSS stopped (no active GeoClue2 clients)");
    }
    if (g_bus)
        sd_bus_emit_properties_changed(g_bus, "/org/freedesktop/GeoClue2/Manager",
                                       "org.freedesktop.GeoClue2.Manager", "InUse", NULL);
}

static int loc_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    GeoLoc *l = ud;
    if (strcmp(prop, "Latitude") == 0)    return sd_bus_message_append(reply, "d", l->lat);
    if (strcmp(prop, "Longitude") == 0)   return sd_bus_message_append(reply, "d", l->lon);
    if (strcmp(prop, "Accuracy") == 0)    return sd_bus_message_append(reply, "d", l->acc);
    if (strcmp(prop, "Altitude") == 0)    return sd_bus_message_append(reply, "d", l->alt);
    if (strcmp(prop, "Speed") == 0)       return sd_bus_message_append(reply, "d", l->speed);
    if (strcmp(prop, "Heading") == 0)     return sd_bus_message_append(reply, "d", l->heading);
    if (strcmp(prop, "Description") == 0) return sd_bus_message_append(reply, "s", l->desc[0] ? l->desc : "Hardware GNSS");
    if (strcmp(prop, "Timestamp") == 0)   return sd_bus_message_append(reply, "(tt)", l->ts_sec, l->ts_usec);
    return -ENOENT;
}

static const sd_bus_vtable g_loc_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_PROPERTY("Latitude",    "d",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Longitude",   "d",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Accuracy",    "d",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Altitude",    "d",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Speed",       "d",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Heading",     "d",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Description", "s",    loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Timestamp",   "(tt)", loc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

static void publish_location(double lat, double lon, double alt, double acc,
                             double spd, double brg, int64_t ts_ms, bool is_gnss, const char *desc) {
    if (!g_bus) return;
    char old_path[96];
    snprintf(old_path, sizeof(old_path), "%s", g_loc.valid ? g_loc.path : "/");

    if (g_loc.slot) { sd_bus_slot_unref(g_loc.slot); g_loc.slot = NULL; }
    g_loc.seq++;
    snprintf(g_loc.path, sizeof(g_loc.path), "/org/freedesktop/GeoClue2/Location/%u", g_loc.seq);
    snprintf(g_loc.desc, sizeof(g_loc.desc), "%.63s", desc ? desc : "Hardware GNSS");
    g_loc.lat = lat; g_loc.lon = lon; g_loc.alt = alt;
    g_loc.acc = acc > 0 ? acc : 10.0;
    g_loc.speed = spd; g_loc.heading = brg;
    if (ts_ms > 0) {
        g_loc.ts_sec = (uint64_t)(ts_ms / 1000);
        g_loc.ts_usec = (uint64_t)((ts_ms % 1000) * 1000);
    } else {
        g_loc.ts_sec = (uint64_t)time(NULL);
        g_loc.ts_usec = 0;
    }
    g_loc.valid = true;
    g_loc.is_gnss = is_gnss;
    sd_bus_add_object_vtable(g_bus, &g_loc.slot, g_loc.path,
                             "org.freedesktop.GeoClue2.Location", g_loc_vtable, &g_loc);

    for (int i = 0; i < MAX_CLIENTS; i++) {
        if (!g_gc[i].used || !g_gc[i].active) continue;
        snprintf(g_gc[i].loc_path, sizeof(g_gc[i].loc_path), "%s", g_loc.path);
        sd_bus_emit_signal(g_bus, g_gc[i].path, "org.freedesktop.GeoClue2.Client",
                           "LocationUpdated", "oo", old_path, g_loc.path);
        sd_bus_emit_properties_changed(g_bus, g_gc[i].path, "org.freedesktop.GeoClue2.Client",
                                       "Location", NULL);
    }
}

static void try_network_location_fallback(void) {
    time_t now = time(NULL);
    // If real hardware GNSS delivered a fresh fix in the last 12s, prefer hardware GNSS!
    if (g_loc.valid && g_loc.is_gnss && (now - g_last_gnss_fix_ts) < 12) return;
    const char *helper = "/usr/local/bin/oneos-wps-locate";
    if (access(helper, X_OK) != 0) helper = "/tmp/x400/sensors/oneos-wps-locate";
    FILE *fp = popen(access(helper, X_OK) == 0 ? helper :
                     "curl -fsS --max-time 4 http://ip-api.com/json/?fields=status,lat,lon 2>/dev/null", "r");
    if (!fp) return;
    char buf[512];
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    pclose(fp);
    buf[n] = '\0';
    double lat = 0, lon = 0, acc = 3000.0;
    bool ok = (strstr(buf, "\"ok\":true") || strstr(buf, "\"ok\": true") || strstr(buf, "\"success\"")) &&
              json_dbl(buf, "lat", &lat) && json_dbl(buf, "lon", &lon);
    if (!ok) return;
    json_dbl(buf, "acc", &acc);
    bool is_wifi = strstr(buf, "\"Wi-Fi\"") != NULL;
    const char *desc = is_wifi ? "Wi-Fi Positioning (awaiting GNSS)" : "Network IP (awaiting GNSS)";
    hwlog("%s fix: lat=%.6f lon=%.6f acc=%.0fm", is_wifi ? "Wi-Fi WPS" : "IP fallback", lat, lon, acc);
    publish_location(lat, lon, -1.7976931348623157e+308, acc, -1.0, -1.0, 0, false, desc);
    // Inject into Qualcomm IGnss so hardware satellite cold-start becomes a fast warm-start
    if (is_wifi) {
        char cmd[128], rep[128];
        snprintf(cmd, sizeof(cmd), "GNSS_INJECT_LOC %.7f %.7f %.1f", lat, lon, acc);
        hw_cmd(cmd, rep, sizeof(rep), 1500);
    }
}

static void write_small_file(const char *path, const char *val) {
    char tmp[160];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return;
    (void)write(fd, val, strlen(val));
    close(fd);
    chmod(tmp, 0644);
    rename(tmp, path);
}

static const char *kBlDir = "/sys/class/backlight/panel0-backlight";
static const char *kAbCfg = "/home/x400/.config/oneos-autobrightness";

static int bl_read_int(const char *name) {
    char p[160], b[32];
    snprintf(p, sizeof(p), "%s/%s", kBlDir, name);
    int fd = open(p, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = read(fd, b, sizeof(b) - 1);
    close(fd);
    if (n <= 0) return -1;
    b[n] = '\0';
    return atoi(b);
}

static bool bl_write_int(int val) {
    if (val < 1) val = 1;
    if (val > g_ab_max_bl) val = g_ab_max_bl;
    char p[160], b[32];
    snprintf(p, sizeof(p), "%s/brightness", kBlDir);
    int fd = open(p, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return false;
    int n = snprintf(b, sizeof(b), "%d\n", val);
    bool ok = (write(fd, b, (size_t)n) == n);
    close(fd);
    return ok;
}

static void ab_load_config(void) {
    int mx = bl_read_int("max_brightness");
    if (mx > 100) g_ab_max_bl = mx;
    int fd = open(kAbCfg, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        g_ab_enabled = true;
        return;
    }
    char b[16] = "";
    ssize_t n = read(fd, b, sizeof(b) - 1);
    close(fd);
    if (n > 0 && b[0] == '0') g_ab_enabled = false;
    else g_ab_enabled = true;
}

static void ab_save_config(bool en) {
    int fd = open(kAbCfg, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd >= 0) {
        (void)write(fd, en ? "1\n" : "0\n", 2);
        close(fd);
        (void)chown(kAbCfg, 12000, 12000);
    }
}

static int ab_lux_to_bl(double lux) {
    if (lux < 0.0) lux = 0.0;
    double norm = log10(lux + 1.0) / 4.3;
    if (norm < 0.0) norm = 0.0;
    if (norm > 1.0) norm = 1.0;
    double curved = pow(norm, 2.6);
    int min_bl = 110;
    int v = min_bl + (int)((g_ab_max_bl - min_bl) * curved + 0.5);
    if (v < min_bl) v = min_bl;
    if (v > g_ab_max_bl) v = g_ab_max_bl;
    return v;
}

static void ab_on_lux(double lux, bool force) {
    g_ab_last_lux = lux;
    if (!g_ab_enabled) return;
    if (g_ab_manual_override && !force) {
        double lo = g_ab_override_lux / 3.0;
        double hi = g_ab_override_lux * 3.0;
        if (fabs(lux - g_ab_override_lux) >= 12.0 && (lux < lo || lux > hi)) {
            g_ab_manual_override = false;
            g_ab_last_written = -1;
            hwlog("auto-brightness: ambient shift (%.1f -> %.1f lux), resuming auto", g_ab_override_lux, lux);
        } else {
            return;
        }
    }
    double thresh = g_ab_ref_lux > 0.0 ? fmax(3.0, g_ab_ref_lux * 0.25) : 0.0;
    if (force || g_ab_ref_lux < 0.0 || fabs(lux - g_ab_ref_lux) >= thresh) {
        g_ab_ref_lux = lux;
        g_ab_target = ab_lux_to_bl(lux);
    }
}

static void ab_tick(void) {
    if (!g_ab_enabled || g_effective_blanked || g_ab_target < 0 || g_ab_manual_override) return;
    int cur = bl_read_int("brightness");
    if (cur < 0) return;
    if (g_ab_last_written > 0) {
        int tol = g_ab_last_written / 10;
        if (tol < 60) tol = 60;
        if (abs(cur - g_ab_last_written) > tol) {
            g_ab_manual_override = true;
            g_ab_override_lux = g_ab_last_lux >= 0.0 ? g_ab_last_lux : 0.0;
            g_ab_last_written = cur;
            hwlog("auto-brightness: manual slider detected (cur=%d), pausing until wake or large lux shift", cur);
            return;
        }
    }
    int diff = g_ab_target - cur;
    if (abs(diff) <= 15) {
        if (cur != g_ab_target && abs(diff) > 3) {
            if (bl_write_int(g_ab_target)) g_ab_last_written = g_ab_target;
        } else {
            g_ab_last_written = cur;
        }
        return;
    }
    int step = diff / 4;
    if (step == 0) step = diff > 0 ? 8 : -8;
    else if (abs(step) < 12) step = diff > 0 ? 12 : -12;
    int next = cur + step;
    if ((diff > 0 && next > g_ab_target) || (diff < 0 && next < g_ab_target)) next = g_ab_target;
    if (bl_write_int(next)) g_ab_last_written = next;
}

static void set_wayland_dpms(bool on) {
    pid_t p = fork();
    if (p == 0) {
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); close(dn); }
        execlp("setpriv", "setpriv", "--reuid=12000", "--regid=12000", "--init-groups",
               "env", "HOME=/home/x400", "USER=x400", "XDG_RUNTIME_DIR=/run/user/12000",
               "QT_QPA_PLATFORM=wayland", "WAYLAND_DISPLAY=wayland-x400",
               "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus",
               "kscreen-doctor", "--dpms", on ? "on" : "off", (char *)NULL);
        _exit(127);
    }
    if (p > 0) {
        int st = 0;
        waitpid(p, &st, 0);
    }
}

static void apply_screen_blank_state(void) {
    bool want_blank = g_power_blanked || g_prox_blanked;
    if (want_blank == g_effective_blanked) return;
    char rep[128];
    if (want_blank) {
        write_small_file("/run/x400-hw/screen_off", "1\n");
        // Grab touchscreen FIRST so touches cannot wake DPMS, then turn OLED panel off
        hw_cmd("SCREEN_BLANK 1", rep, sizeof(rep), 1000);
        set_wayland_dpms(false);
        g_effective_blanked = true;
        hwlog("screen OFF (power=%d prox=%d)", g_power_blanked ? 1 : 0, g_prox_blanked ? 1 : 0);
    } else {
        set_wayland_dpms(true);
        hw_cmd("SCREEN_BLANK 0", rep, sizeof(rep), 1000);
        write_small_file("/run/x400-hw/screen_off", "0\n");
        g_effective_blanked = false;
        g_ab_manual_override = false;
        g_ab_last_written = -1;
        if (g_ab_enabled && g_ab_last_lux >= 0.0) ab_on_lux(g_ab_last_lux, true);
        hwlog("screen ON (power=%d prox=%d)", g_power_blanked ? 1 : 0, g_prox_blanked ? 1 : 0);
    }
    if (g_bus)
        sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "ScreenOff", NULL);
}

static void sync_call_proximity(void) {
    char b[32] = "";
    int fd = open("/tmp/x400-audio-route", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, b, sizeof(b) - 1);
        close(fd);
        if (n > 0) b[n] = '\0';
    }
    bool ear = (strstr(b, "earpiece") != NULL);
    char rep[128];
    if (ear != g_earpiece_active) {
        g_earpiece_active = ear;
        hw_cmd(ear ? "PROX_ENABLE 1" : "PROX_ENABLE 0", rep, sizeof(rep), 1000);
        if (!ear) {
            g_prox_near = false;
            write_small_file("/run/x400-hw/prox_near", "0\n");
            if (g_prox_blanked) {
                g_prox_blanked = false;
                apply_screen_blank_state();
            }
        }
        hwlog("earpiece call mode=%d (proximity %s)", ear ? 1 : 0, ear ? "armed" : "off");
    }
    if (g_earpiece_active && g_prox_near != g_prox_blanked) {
        g_prox_blanked = g_prox_near;
        apply_screen_blank_state();
    }
}

static void handle_hw_event(const char *line) {
    if (strstr(line, "\"event\":\"light\"")) {
        double lux = 0.0;
        if (json_dbl(line, "lux", &lux)) {
            char buf[32];
            snprintf(buf, sizeof(buf), "%.1f\n", lux);
            write_small_file("/run/x400-hw/light_lux", buf);
            ab_on_lux(lux, false);
        }
        return;
    }
    if (strstr(line, "\"event\":\"prox\"")) {
        bool near = (strstr(line, "\"near\":true") != NULL);
        g_prox_near = near;
        write_small_file("/run/x400-hw/prox_near", near ? "1\n" : "0\n");
        sync_call_proximity();
        return;
    }
    if (strstr(line, "\"event\":\"nfc\"")) {
        write_small_file("/run/x400-hw/last_nfc", line);
        char rep[128];
        hw_cmd("VIBRATE 35 0.70", rep, sizeof(rep), 500);
        // Extract tech & uid for desktop notification
        char tech[32] = "NFC", uid[64] = "";
        const char *tp = strstr(line, "\"tech\":\"");
        if (tp) { tp += 8; size_t i = 0; while (tp[i] && tp[i] != '"' && i < sizeof(tech) - 1) { tech[i] = tp[i]; i++; } tech[i] = '\0'; }
        const char *up = strstr(line, "\"uid\":\"");
        if (up) { up += 7; size_t i = 0; while (up[i] && up[i] != '"' && i < sizeof(uid) - 1) { uid[i] = up[i]; i++; } uid[i] = '\0'; }
        hwlog("NFC tag: %s UID=%s", tech, uid);
        pid_t p = fork();
        if (p == 0) {
            pid_t p2 = fork();
            if (p2 == 0) {
                int dn = open("/dev/null", O_RDWR);
                if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); close(dn); }
                char body[160];
                snprintf(body, sizeof(body), "%s  UID: %s", tech, uid);
                execlp("setpriv", "setpriv", "--reuid=12000", "--regid=12000", "--init-groups",
                       "env", "HOME=/home/x400", "XDG_RUNTIME_DIR=/run/user/12000",
                       "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus",
                       "qdbus6", "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
                       "org.freedesktop.Notifications.Notify",
                       "NFC", "0", "network-wireless-hotspot", "Etiqueta NFC detectada", body, "", "", "5000", (char *)NULL);
                _exit(127);
            }
            _exit(0);
        } else if (p > 0) {
            int st = 0;
            waitpid(p, &st, 0);
        }
        return;
    }
    if (!g_bus || !strstr(line, "\"event\":\"gnss\"")) return;
    double lat = 0, lon = 0, alt = -1.7976931348623157e+308, acc = 10.0, spd = -1.0, brg = -1.0;
    int64_t ts_ms = 0;
    if (!json_dbl(line, "lat", &lat) || !json_dbl(line, "lon", &lon)) return;
    json_dbl(line, "alt", &alt);
    json_dbl(line, "acc", &acc);
    json_dbl(line, "speed", &spd);
    json_dbl(line, "bearing", &brg);
    json_i64(line, "ts", &ts_ms);
    g_last_gnss_fix_ts = time(NULL);
    publish_location(lat, lon, alt, acc, spd, brg, ts_ms, true, "Hardware GNSS");
}

static int gc_start(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    GeoClient *c = ud;
    c->active = true;
    gc_sync_gnss();
    if (g_gnss_running && !g_loc.valid) {
        g_last_wps_ts = 0;
    }
    sd_bus_emit_properties_changed(g_bus, c->path, "org.freedesktop.GeoClue2.Client", "Active", NULL);
    if (g_loc.valid) {
        snprintf(c->loc_path, sizeof(c->loc_path), "%s", g_loc.path);
        sd_bus_emit_signal(g_bus, c->path, "org.freedesktop.GeoClue2.Client",
                           "LocationUpdated", "oo", "/", g_loc.path);
        sd_bus_emit_properties_changed(g_bus, c->path, "org.freedesktop.GeoClue2.Client",
                                       "Location", NULL);
    }
    return sd_bus_reply_method_return(msg, "");
}

static int gc_stop(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    GeoClient *c = ud;
    c->active = false;
    gc_sync_gnss();
    sd_bus_emit_properties_changed(g_bus, c->path, "org.freedesktop.GeoClue2.Client", "Active", NULL);
    return sd_bus_reply_method_return(msg, "");
}

static int gc_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    GeoClient *c = ud;
    if (strcmp(prop, "Location") == 0)               return sd_bus_message_append(reply, "o", c->loc_path[0] ? c->loc_path : "/");
    if (strcmp(prop, "DistanceThreshold") == 0)      return sd_bus_message_append(reply, "u", c->dist_thresh);
    if (strcmp(prop, "TimeThreshold") == 0)          return sd_bus_message_append(reply, "u", c->time_thresh);
    if (strcmp(prop, "DesktopId") == 0)              return sd_bus_message_append(reply, "s", c->desktop_id);
    if (strcmp(prop, "RequestedAccuracyLevel") == 0) return sd_bus_message_append(reply, "u", c->req_acc);
    if (strcmp(prop, "Active") == 0)                 return sd_bus_message_append(reply, "b", c->active ? 1 : 0);
    return -ENOENT;
}

static int gc_prop_set(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *val, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    GeoClient *c = ud;
    if (strcmp(prop, "DistanceThreshold") == 0)      return sd_bus_message_read(val, "u", &c->dist_thresh);
    if (strcmp(prop, "TimeThreshold") == 0)          return sd_bus_message_read(val, "u", &c->time_thresh);
    if (strcmp(prop, "RequestedAccuracyLevel") == 0) return sd_bus_message_read(val, "u", &c->req_acc);
    if (strcmp(prop, "DesktopId") == 0) {
        const char *s = NULL;
        int r = sd_bus_message_read(val, "s", &s);
        if (r >= 0 && s) snprintf(c->desktop_id, sizeof(c->desktop_id), "%.95s", s);
        return r;
    }
    return -ENOENT;
}

static const sd_bus_vtable g_gc_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Start", "", "", gc_start, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Stop",  "", "", gc_stop,  SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("LocationUpdated", "oo", 0),
    SD_BUS_PROPERTY("Location", "o", gc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_WRITABLE_PROPERTY("DistanceThreshold",      "u", gc_prop_get, gc_prop_set, 0, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_WRITABLE_PROPERTY("TimeThreshold",          "u", gc_prop_get, gc_prop_set, 0, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_WRITABLE_PROPERTY("DesktopId",              "s", gc_prop_get, gc_prop_set, 0, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_WRITABLE_PROPERTY("RequestedAccuracyLevel", "u", gc_prop_get, gc_prop_set, 0, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("Active", "b", gc_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

static int gm_get_client(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud;
    const char *sender = sd_bus_message_get_sender(msg);
    GeoClient *c = NULL;
    for (int i = 0; i < MAX_CLIENTS; i++) {
        if (!g_gc[i].used) { c = &g_gc[i]; break; }
    }
    if (!c) {
        sd_bus_error_set(err, "org.freedesktop.DBus.Error.LimitsExceeded", "Too many GeoClue2 clients");
        return -ENOSPC;
    }
    memset(c, 0, sizeof(*c));
    c->used = true;
    c->id = g_next_gc++;
    c->req_acc = 8; // GCLUE_ACCURACY_LEVEL_EXACT
    snprintf(c->path, sizeof(c->path), "/org/freedesktop/GeoClue2/Client/%u", c->id);
    if (sender) snprintf(c->owner, sizeof(c->owner), "%.95s", sender);
    snprintf(c->loc_path, sizeof(c->loc_path), "/");
    sd_bus_add_object_vtable(g_bus, &c->slot, c->path, "org.freedesktop.GeoClue2.Client", g_gc_vtable, c);
    return sd_bus_reply_method_return(msg, "o", c->path);
}

static int gm_delete_client(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *p = NULL;
    sd_bus_message_read(msg, "o", &p);
    if (p) {
        for (int i = 0; i < MAX_CLIENTS; i++) {
            if (g_gc[i].used && strcmp(g_gc[i].path, p) == 0) {
                if (g_gc[i].slot) sd_bus_slot_unref(g_gc[i].slot);
                g_gc[i].used = false;
                g_gc[i].active = false;
                gc_sync_gnss();
                break;
            }
        }
    }
    return sd_bus_reply_method_return(msg, "");
}

static int gm_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "InUse") == 0) return sd_bus_message_append(reply, "b", g_gnss_running ? 1 : 0);
    if (strcmp(prop, "AvailableAccuracyLevel") == 0) return sd_bus_message_append(reply, "u", (uint32_t)8);
    return -ENOENT;
}

static int gm_add_agent(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *id = NULL;
    sd_bus_message_read(msg, "s", &id);
    return sd_bus_reply_method_return(msg, "");
}

static const sd_bus_vtable g_gm_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("GetClient",    "",  "o", gm_get_client,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CreateClient", "",  "o", gm_get_client,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("DeleteClient", "o", "",  gm_delete_client, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("AddAgent",     "s", "",  gm_add_agent,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("InUse",                  "b", gm_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("AvailableAccuracyLevel", "u", gm_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

static int on_name_owner_changed(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *name = NULL, *old_o = NULL, *new_o = NULL;
    if (sd_bus_message_read(msg, "sss", &name, &old_o, &new_o) < 0) return 0;
    if (name && new_o && new_o[0] == '\0') {
        bool changed = false;
        for (int i = 0; i < MAX_CLIENTS; i++) {
            if (g_gc[i].used && strcmp(g_gc[i].owner, name) == 0) {
                if (g_gc[i].slot) sd_bus_slot_unref(g_gc[i].slot);
                g_gc[i].used = false;
                g_gc[i].active = false;
                changed = true;
            }
        }
        if (changed) gc_sync_gnss();
    }
    return 0;
}

static int run_system_daemon(void) {
    for (int i = 0; i < 40 && !g_stop; i++) {
        if (hw_connect()) break;
        usleep(150000);
    }
    if (g_hw_fd < 0) {
        hwlog("FATAL: could not connect to %s", g_sock_path);
        return 1;
    }

    int r = sd_bus_open_system(&g_bus);
    if (r < 0) {
        hwlog("FATAL: sd_bus_open_system: %s", strerror(-r));
        return 1;
    }

    sd_bus_slot *hw_slot = NULL, *gm_slot = NULL, *noc_slot = NULL;
    sd_bus_add_object_vtable(g_bus, &hw_slot, "/org/oneos/Hardware", "org.oneos.Hardware", g_hw_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &gm_slot, "/org/freedesktop/GeoClue2/Manager",
                             "org.freedesktop.GeoClue2.Manager", g_gm_vtable, NULL);
    sd_bus_match_signal(g_bus, &noc_slot, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                        "org.freedesktop.DBus", "NameOwnerChanged", on_name_owner_changed, NULL);

    r = sd_bus_request_name(g_bus, "org.oneos.Hardware", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) hwlog("warn: request_name org.oneos.Hardware: %s", strerror(-r));
    r = sd_bus_request_name(g_bus, "org.freedesktop.GeoClue2", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) hwlog("warn: request_name org.freedesktop.GeoClue2: %s", strerror(-r));
    hwlog("serving org.oneos.Hardware + org.freedesktop.GeoClue2 on system D-Bus");
    ab_load_config();
    write_small_file("/run/x400-hw/screen_off", "0\n");
    {
        char rep[256];
        double init_lux = -1.0;
        if (hw_cmd("SENSOR_STATUS", rep, sizeof(rep), 1000) && json_dbl(rep, "light_lux", &init_lux) && init_lux >= 0.0) {
            char lb[32];
            snprintf(lb, sizeof(lb), "%.1f\n", init_lux);
            write_small_file("/run/x400-hw/light_lux", lb);
            ab_on_lux(init_lux, true);
        }
    }
    hwlog("auto-brightness=%s max_bl=%d", g_ab_enabled ? "ON" : "OFF", g_ab_max_bl);

    while (!g_stop) {
        while ((r = sd_bus_process(g_bus, NULL)) > 0) {}
        if (r < 0) break;
        struct pollfd pfs[2];
        int npfs = 0;
        pfs[npfs].fd = sd_bus_get_fd(g_bus);
        pfs[npfs].events = (short)sd_bus_get_events(g_bus);
        pfs[npfs].revents = 0;
        npfs++;
        if (g_hw_fd >= 0) {
            pfs[npfs].fd = g_hw_fd;
            pfs[npfs].events = POLLIN;
            pfs[npfs].revents = 0;
            npfs++;
        }
        if (poll(pfs, (nfds_t)npfs, 250) < 0 && errno != EINTR) break;
        if (npfs > 1 && (pfs[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            char line[1024];
            while (hw_read_line(line, sizeof(line), 0)) handle_hw_event(line);
        }
        sync_call_proximity();
        ab_tick();
        if (g_gnss_running) {
            time_t now = time(NULL);
            bool fresh_gnss = g_loc.valid && g_loc.is_gnss && (now - g_last_gnss_fix_ts) < 12;
            if (!fresh_gnss && (g_last_wps_ts == 0 || (now - g_last_wps_ts) >= 15)) {
                g_last_wps_ts = now;
                try_network_location_fallback();
            }
        }
    }

    if (g_effective_blanked) {
        g_power_blanked = false;
        g_prox_blanked = false;
        apply_screen_blank_state();
    }
    if (g_gnss_running) { char rep[128]; hw_cmd("GNSS_STOP", rep, sizeof(rep), 1000); }
    hw_close();
    if (noc_slot) sd_bus_slot_unref(noc_slot);
    if (gm_slot) sd_bus_slot_unref(gm_slot);
    if (hw_slot) sd_bus_slot_unref(hw_slot);
    sd_bus_flush_close_unref(g_bus);
    return 0;
}

// =========================================================================
// Session D-Bus mode: org.sigxcpu.Feedback + org.sigxcpu.Feedback.Haptic
// =========================================================================

static uint32_t g_fb_id = 1;

static int fb_vibrate(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *app_id = NULL;
    int r = sd_bus_message_read(msg, "s", &app_id);
    if (r < 0) return r;
    r = sd_bus_message_enter_container(msg, 'a', "(du)");
    if (r < 0) return r;

    double best_amp = 0.0;
    uint32_t total_ms = 0;
    double amp = 0.0;
    uint32_t dur = 0;
    while (sd_bus_message_read(msg, "(du)", &amp, &dur) > 0) {
        if (amp > 0.01 && dur > 0) {
            if (amp > best_amp) best_amp = amp;
            total_ms += dur;
        }
    }
    sd_bus_message_exit_container(msg);

    bool ok = true;
    if (total_ms > 0) {
        if (total_ms > 1500) total_ms = 1500;
        char cmd[64], rep[128];
        snprintf(cmd, sizeof(cmd), "VIBRATE %u %.2f", total_ms, best_amp > 0.05 ? best_amp : 0.6);
        ok = hw_cmd(cmd, rep, sizeof(rep), 1000);
    }
    return sd_bus_reply_method_return(msg, "b", ok ? 1 : 0);
}

static int fb_trigger(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *app_id = NULL, *event = NULL;
    sd_bus_message_read(msg, "ss", &app_id, &event);
    int ms = 25;
    double amp = 0.65;
    if (event) {
        if (strstr(event, "message") || strstr(event, "alarm") || strstr(event, "phone")) {
            ms = 120; amp = 0.85;
        } else if (strstr(event, "button") || strstr(event, "key") || strstr(event, "pressed")) {
            ms = 18; amp = 0.55;
        }
    }
    char cmd[64], rep[128];
    snprintf(cmd, sizeof(cmd), "VIBRATE %d %.2f", ms, amp);
    hw_cmd(cmd, rep, sizeof(rep), 1000);
    return sd_bus_reply_method_return(msg, "u", g_fb_id++);
}

static int fb_end(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    uint32_t id = 0;
    sd_bus_message_read(msg, "u", &id);
    char rep[128];
    hw_cmd("VIB_OFF", rep, sizeof(rep), 500);
    return sd_bus_reply_method_return(msg, "");
}

static int fb_prop_profile(sd_bus *bus, const char *path, const char *iface, const char *prop,
                           sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)ud; (void)err;
    return sd_bus_message_append(reply, "s", "full");
}

static const sd_bus_vtable g_fb_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("TriggerFeedback", "ssa{sv}i", "u", fb_trigger, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("EndFeedback",     "u",        "",  fb_end,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("Profile", "s", fb_prop_profile, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

static const sd_bus_vtable g_fb_haptic_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Vibrate", "sa(du)", "b", fb_vibrate, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_VTABLE_END
};

// ---- org.mobian_project.CallAudio (GNOME Calls earpiece/speaker/mute routing) ----

static uint32_t g_ca_mode = 0;     // 0=DEFAULT, 1=CALL
static uint32_t g_ca_speaker = 0;  // 0=OFF (earpiece), 1=ON (speakerphone)
static uint32_t g_ca_mic = 1;      // 0=OFF (muted), 1=ON (unmuted)

static void ca_apply_route(void) {
    const char *r = (g_ca_mode == 1) ? (g_ca_speaker ? "speaker\n" : "earpiece\n") : "media\n";
    int fd = open("/tmp/x400-audio-route", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (fd >= 0) {
        (void)write(fd, r, strlen(r));
        close(fd);
    }
    int mf = open("/tmp/x400-mic-mute", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (mf >= 0) {
        const char *mv = g_ca_mic ? "0\n" : "1\n";
        (void)write(mf, mv, strlen(mv));
        close(mf);
    }
    hwlog("CallAudio: mode=%u speaker=%u mic=%u -> route=%s",
          g_ca_mode, g_ca_speaker, g_ca_mic, g_ca_mode ? (g_ca_speaker ? "speaker" : "earpiece") : "media");
}

static int ca_select_mode(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    uint32_t m = 0;
    if (sd_bus_message_read(msg, "u", &m) < 0) return -EINVAL;
    g_ca_mode = (m != 0) ? 1 : 0;
    if (g_ca_mode == 0) {
        g_ca_speaker = 0;
        g_ca_mic = 1;
    }
    ca_apply_route();
    sd_bus_emit_properties_changed(g_bus, "/org/mobian_project/CallAudio",
                                   "org.mobian_project.CallAudio",
                                   "AudioMode", "SpeakerState", "MicState", NULL);
    return sd_bus_reply_method_return(msg, "b", 1);
}

static int ca_enable_speaker(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int en = 0;
    if (sd_bus_message_read(msg, "b", &en) < 0) return -EINVAL;
    g_ca_speaker = en ? 1 : 0;
    ca_apply_route();
    sd_bus_emit_properties_changed(g_bus, "/org/mobian_project/CallAudio",
                                   "org.mobian_project.CallAudio", "SpeakerState", NULL);
    return sd_bus_reply_method_return(msg, "b", 1);
}

static int ca_mute_mic(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int mute = 0;
    if (sd_bus_message_read(msg, "b", &mute) < 0) return -EINVAL;
    g_ca_mic = mute ? 0 : 1;
    ca_apply_route();
    sd_bus_emit_properties_changed(g_bus, "/org/mobian_project/CallAudio",
                                   "org.mobian_project.CallAudio", "MicState", NULL);
    return sd_bus_reply_method_return(msg, "b", 1);
}

static int ca_get_mode(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "u", g_ca_mode);
}

static int ca_get_speaker(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "u", g_ca_speaker);
}

static int ca_get_mic(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "u", g_ca_mic);
}

static int ca_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "AudioMode") == 0)    return sd_bus_message_append(reply, "u", g_ca_mode);
    if (strcmp(prop, "SpeakerState") == 0) return sd_bus_message_append(reply, "u", g_ca_speaker);
    if (strcmp(prop, "MicState") == 0)     return sd_bus_message_append(reply, "u", g_ca_mic);
    return -ENOENT;
}

static const sd_bus_vtable g_ca_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("SelectMode",      "u", "b", ca_select_mode,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("EnableSpeaker",   "b", "b", ca_enable_speaker, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("MuteMic",         "b", "b", ca_mute_mic,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetAudioMode",    "",  "u", ca_get_mode,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetSpeakerState", "",  "u", ca_get_speaker,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetMicState",     "",  "u", ca_get_mic,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("AudioMode",    "u", ca_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SpeakerState", "u", ca_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("MicState",     "u", ca_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

static int run_haptics_daemon(void) {
    for (int i = 0; i < 40 && !g_stop; i++) {
        if (hw_connect()) break;
        usleep(150000);
    }
    int r = sd_bus_open_user(&g_bus);
    if (r < 0) {
        hwlog("FATAL: sd_bus_open_user: %s", strerror(-r));
        return 1;
    }
    sd_bus_slot *s1 = NULL, *s2 = NULL, *s3 = NULL;
    sd_bus_add_object_vtable(g_bus, &s1, "/org/sigxcpu/Feedback", "org.sigxcpu.Feedback", g_fb_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &s2, "/org/sigxcpu/Feedback", "org.sigxcpu.Feedback.Haptic", g_fb_haptic_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &s3, "/org/mobian_project/CallAudio", "org.mobian_project.CallAudio", g_ca_vtable, NULL);
    r = sd_bus_request_name(g_bus, "org.sigxcpu.Feedback", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) {
        hwlog("FATAL: request_name org.sigxcpu.Feedback: %s", strerror(-r));
        return 1;
    }
    int r2 = sd_bus_request_name(g_bus, "org.mobian_project.CallAudio", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r2 < 0) hwlog("warn: request_name org.mobian_project.CallAudio: %s", strerror(-r2));
    hwlog("serving org.sigxcpu.Feedback (+Haptic) + org.mobian_project.CallAudio on session D-Bus");
    while (!g_stop) {
        while ((r = sd_bus_process(g_bus, NULL)) > 0) {}
        if (r < 0) break;
        sd_bus_wait(g_bus, 1000000);
    }
    hw_close();
    if (s1) sd_bus_slot_unref(s1);
    if (s2) sd_bus_slot_unref(s2);
    if (s3) sd_bus_slot_unref(s3);
    sd_bus_flush_close_unref(g_bus);
    return 0;
}

// =========================================================================
// CLI mode: --torch <on|off|toggle|status>
// =========================================================================

static int run_torch_cli(const char *action) {
    char rep[256];
    if (strcmp(action, "status") == 0) {
        if (!hw_cmd("TORCH_STATUS", rep, sizeof(rep), 2000)) return 1;
        puts(strstr(rep, "\"torch\":true") ? "1" : "0");
        return 0;
    }
    if (strcmp(action, "toggle") == 0) {
        if (!hw_cmd("TORCH_STATUS", rep, sizeof(rep), 2000)) return 1;
        bool cur = strstr(rep, "\"torch\":true") != NULL;
        char cmd[32];
        snprintf(cmd, sizeof(cmd), "TORCH %d 150", cur ? 0 : 1);
        if (!hw_cmd(cmd, rep, sizeof(rep), 2000)) return 1;
        puts(strstr(rep, "\"torch\":true") ? "1" : "0");
        return 0;
    }
    int on = (strcmp(action, "on") == 0 || strcmp(action, "1") == 0) ? 1 : 0;
    char cmd[32];
    snprintf(cmd, sizeof(cmd), "TORCH %d 150", on);
    if (!hw_cmd(cmd, rep, sizeof(rep), 2000)) return 1;
    puts(strstr(rep, "\"torch\":true") ? "1" : "0");
    return 0;
}

static int run_sysbus_bool_call(const char *method, bool has_arg, int arg_val) {
    sd_bus *bus = NULL;
    if (sd_bus_open_system(&bus) < 0) return 1;
    sd_bus_error err = SD_BUS_ERROR_NULL;
    sd_bus_message *rep = NULL;
    int r = has_arg
        ? sd_bus_call_method(bus, "org.oneos.Hardware", "/org/oneos/Hardware",
                             "org.oneos.Hardware", method, &err, &rep, "b", arg_val ? 1 : 0)
        : sd_bus_call_method(bus, "org.oneos.Hardware", "/org/oneos/Hardware",
                             "org.oneos.Hardware", method, &err, &rep, "");
    int out = 0;
    if (r >= 0 && rep) {
        sd_bus_message_read(rep, "b", &out);
        puts(out ? "1" : "0");
    }
    sd_bus_error_free(&err);
    if (rep) sd_bus_message_unref(rep);
    sd_bus_flush_close_unref(bus);
    return r < 0 ? 1 : 0;
}

static int run_sysbus_bool_prop(const char *prop) {
    sd_bus *bus = NULL;
    if (sd_bus_open_system(&bus) < 0) return 1;
    sd_bus_error err = SD_BUS_ERROR_NULL;
    int out = 0;
    int r = sd_bus_get_property_trivial(bus, "org.oneos.Hardware", "/org/oneos/Hardware",
                                        "org.oneos.Hardware", prop, &err, 'b', &out);
    if (r >= 0) puts(out ? "1" : "0");
    sd_bus_error_free(&err);
    sd_bus_flush_close_unref(bus);
    return r < 0 ? 1 : 0;
}

static int run_ab_cli(const char *action) {
    if (strcmp(action, "status") == 0) return run_sysbus_bool_prop("AutoBrightnessEnabled");
    if (strcmp(action, "toggle") == 0) return run_sysbus_bool_call("ToggleAutoBrightness", false, 0);
    int on = (strcmp(action, "on") == 0 || strcmp(action, "1") == 0) ? 1 : 0;
    return run_sysbus_bool_call("SetAutoBrightness", true, on);
}

static int run_nfc_cli(const char *action) {
    if (strcmp(action, "status") == 0) return run_sysbus_bool_prop("NfcEnabled");
    if (strcmp(action, "toggle") == 0) return run_sysbus_bool_call("ToggleNfc", false, 0);
    int on = (strcmp(action, "on") == 0 || strcmp(action, "1") == 0) ? 1 : 0;
    return run_sysbus_bool_call("SetNfc", true, on);
}

static int run_raw_hw_cli(const char *cmd, int timeout_ms) {
    char rep[512];
    if (!hw_cmd(cmd, rep, sizeof(rep), timeout_ms)) return 1;
    puts(rep);
    return 0;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    bool mode_sys = false, mode_hap = false;
    bool mode_pwr_toggle = false, mode_sleep = false, mode_wake = false;
    bool mode_fp_status = false;
    int fp_auth_sec = 0;
    const char *torch_act = NULL;
    const char *ab_act = NULL;
    const char *nfc_act = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc)
            snprintf(g_sock_path, sizeof(g_sock_path), "%.107s", argv[++i]);
        else if (strcmp(argv[i], "--system") == 0) mode_sys = true;
        else if (strcmp(argv[i], "--haptics") == 0) mode_hap = true;
        else if (strcmp(argv[i], "--torch") == 0 && i + 1 < argc) torch_act = argv[++i];
        else if (strcmp(argv[i], "--autobrightness") == 0 && i + 1 < argc) ab_act = argv[++i];
        else if (strcmp(argv[i], "--nfc") == 0 && i + 1 < argc) nfc_act = argv[++i];
        else if (strcmp(argv[i], "--fp-status") == 0) mode_fp_status = true;
        else if (strcmp(argv[i], "--fp-auth") == 0) {
            fp_auth_sec = 10;
            if (i + 1 < argc && isdigit((unsigned char)argv[i + 1][0])) fp_auth_sec = atoi(argv[++i]);
        }
        else if (strcmp(argv[i], "--power-toggle") == 0) mode_pwr_toggle = true;
        else if (strcmp(argv[i], "--sleep") == 0) mode_sleep = true;
        else if (strcmp(argv[i], "--wake") == 0) mode_wake = true;
    }

    if (torch_act)       return run_torch_cli(torch_act);
    if (ab_act)          return run_ab_cli(ab_act);
    if (nfc_act)         return run_nfc_cli(nfc_act);
    if (mode_fp_status)  return run_raw_hw_cli("FP_STATUS", 3000);
    if (fp_auth_sec > 0) {
        char cmd[32];
        snprintf(cmd, sizeof(cmd), "FP_AUTH %d", fp_auth_sec);
        return run_raw_hw_cli(cmd, (fp_auth_sec + 3) * 1000);
    }
    if (mode_pwr_toggle) return run_sysbus_bool_call("TogglePowerSleep", false, 0);
    if (mode_sleep)      return run_sysbus_bool_call("SetPowerSleep", true, 1);
    if (mode_wake)       return run_sysbus_bool_call("WakeScreen", false, 0);
    if (mode_sys)        return run_system_daemon();
    if (mode_hap)        return run_haptics_daemon();

    fprintf(stderr, "usage: oneos-hwd [--socket <path>] --system | --haptics | --torch <on|off|toggle|status> | --autobrightness <on|off|toggle|status> | --nfc <on|off|toggle|status> | --fp-status | --fp-auth [sec] | --power-toggle | --sleep | --wake\n");
    return 2;
}
