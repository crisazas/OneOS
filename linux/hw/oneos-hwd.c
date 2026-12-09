// OneOS Linux: Guest-side hardware D-Bus daemon & CLI (oneos-hwd).
// Bridges Android host oneos_hw (/run/x400-hw/hw.sock) to native Linux/Plasma Mobile:
//   --system    System D-Bus: org.oneos.Hardware (Flashlight) + org.freedesktop.GeoClue2 (Hardware GPS/GNSS)
//   --haptics   Session D-Bus: org.sigxcpu.Feedback + org.sigxcpu.Feedback.Haptic (Plasma Mobile Haptics)
//   --torch <on|off|toggle|status>   Instant CLI toggle for Plasma Mobile Flashlight quick setting
//
// Build: cross-compiled by linux/common/build-guest-bins.sh with -lsystemd.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <crypt.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/uinput.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <shadow.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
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
static bool g_internal_only_blanked = false;
static atomic_bool g_dex_grab_want = false;
static atomic_bool g_dex_grab_active = false;
static atomic_int g_dex_rot = 0; // 0=portrait, 90=CCW(KScreen left), 180=inverted, 270=CW(KScreen right)
static double g_dex_sens = 2.3;
static int g_dex_jump_dir = 2; // 2=D (below DSI-1 at 0,780), -1=L, 1=R
static bool g_pending_lock_after_blank = false;
static bool g_sess_locked = false;
static bool g_dpms_was_on = false;
static int g_dpms_off_streak = 0;
static time_t g_lock_blank_at = 0;
static time_t g_wakelock_until = 0;
static bool g_wakelock_held = false;

static bool g_ab_enabled = true;
static int g_ab_max_bl = 12750;
static double g_ab_last_lux = -1.0;
static double g_ab_ref_lux = -1.0;
static int g_ab_target = -1;
static int g_ab_last_written = -1;
static bool g_ab_manual_override = false;
static double g_ab_override_lux = -1.0;

static void apply_screen_blank_state(void);
static void set_internal_only_blank(bool off);
static void write_small_file(const char *path, const char *val);
static void wakelock_sync(void);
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
    // Fail-safe: if raw DeX trackpad grab is active, Power releases grab first without locking!
    if (atomic_load(&g_dex_grab_want) || atomic_load(&g_dex_grab_active)) {
        atomic_store(&g_dex_grab_want, false);
        write_small_file("/run/x400-hw/dex_grab", "0\n");
        if (g_internal_only_blanked) set_internal_only_blank(false);
        return sd_bus_reply_method_return(msg, "b", 0);
    }
    // If only internal phone OLED was blacked out while using DP-1 external monitor,
    // Power button simply wakes the phone's internal screen without locking or touching DP-1!
    if (g_internal_only_blanked) {
        set_internal_only_blank(false);
        return sd_bus_reply_method_return(msg, "b", 0);
    }
    if (g_effective_blanked) {
        // Power button is ALWAYS an unconditional wake/escape hatch (even if prox_blanked was set)
        g_power_blanked = false;
        g_prox_blanked = false;
        g_pending_lock_after_blank = false;
    } else {
        // Turn screen OFF FIRST, then lock silently in the dark (syncing with Plasma Screen Locking)
        g_pending_lock_after_blank = true;
        g_power_blanked = true;
    }
    apply_screen_blank_state();
    return sd_bus_reply_method_return(msg, "b", g_effective_blanked ? 1 : 0);
}

static int hw_set_internal_screen_off(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int off = 0;
    int r = sd_bus_message_read(msg, "b", &off);
    if (r < 0) return r;
    set_internal_only_blank(off != 0);
    return sd_bus_reply_method_return(msg, "b", g_internal_only_blanked ? 1 : 0);
}

static int hw_toggle_internal_screen_off(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    set_internal_only_blank(!g_internal_only_blanked);
    return sd_bus_reply_method_return(msg, "b", g_internal_only_blanked ? 1 : 0);
}

static int hw_set_power_sleep(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int off = 0;
    int r = sd_bus_message_read(msg, "b", &off);
    if (r < 0) return r;
    if (!off) {
        g_power_blanked = false;
        g_prox_blanked = false;
    } else {
        g_power_blanked = true;
    }
    apply_screen_blank_state();
    return sd_bus_reply_method_return(msg, "b", g_effective_blanked ? 1 : 0);
}

static int hw_wake_screen(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    if (g_power_blanked || (!g_earpiece_active && g_prox_blanked)) {
        g_power_blanked = false;
        if (!g_earpiece_active) g_prox_blanked = false;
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
    char rep[128];
    hw_cmd(g_ab_enabled ? "LIGHT_ENABLE 1" : "LIGHT_ENABLE 0", rep, sizeof(rep), 1000);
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
    char rep[128];
    hw_cmd(g_ab_enabled ? "LIGHT_ENABLE 1" : "LIGHT_ENABLE 0", rep, sizeof(rep), 1000);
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

static int hw_verify_password(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *user = NULL, *pass = NULL;
    int r = sd_bus_message_read(msg, "ss", &user, &pass);
    if (r < 0 || !user || !pass) return sd_bus_reply_method_return(msg, "b", 0);
    struct spwd *sp = getspnam(user);
    if (!sp || !sp->sp_pwdp || sp->sp_pwdp[0] == '!' || sp->sp_pwdp[0] == '*')
        return sd_bus_reply_method_return(msg, "b", 0);
    struct crypt_data cd;
    memset(&cd, 0, sizeof(cd));
    char *hashed = crypt_r(pass, sp->sp_pwdp, &cd);
    int match = 0;
    if (hashed && strlen(hashed) == strlen(sp->sp_pwdp)) {
        unsigned char diff = 0;
        for (size_t i = 0; hashed[i]; i++) diff |= (unsigned char)(hashed[i] ^ sp->sp_pwdp[i]);
        match = (diff == 0) ? 1 : 0;
    }
    return sd_bus_reply_method_return(msg, "b", match);
}

static int hw_change_password(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *user = NULL, *old_p = NULL, *new_p = NULL;
    int r = sd_bus_message_read(msg, "sss", &user, &old_p, &new_p);
    if (r < 0 || !user || !old_p || !new_p || strcmp(user, "x400") != 0 || strlen(new_p) < 4 || strlen(new_p) > 128)
        return sd_bus_reply_method_return(msg, "b", 0);

    struct spwd *sp = getspnam(user);
    if (!sp || !sp->sp_pwdp || sp->sp_pwdp[0] == '!' || sp->sp_pwdp[0] == '*')
        return sd_bus_reply_method_return(msg, "b", 0);

    struct crypt_data cd;
    memset(&cd, 0, sizeof(cd));
    char *chk = crypt_r(old_p, sp->sp_pwdp, &cd);
    if (!chk || strcmp(chk, sp->sp_pwdp) != 0)
        return sd_bus_reply_method_return(msg, "b", 0);

    char salt[128];
    if (!crypt_gensalt_rn("$y$", 0, NULL, 0, salt, (int)sizeof(salt))) {
        if (!crypt_gensalt_rn("$6$", 0, NULL, 0, salt, (int)sizeof(salt)))
            return sd_bus_reply_method_return(msg, "b", 0);
    }
    memset(&cd, 0, sizeof(cd));
    char *newhash = crypt_r(new_p, salt, &cd);
    if (!newhash || !newhash[0])
        return sd_bus_reply_method_return(msg, "b", 0);

    FILE *in = fopen("/etc/shadow", "r");
    if (!in) return sd_bus_reply_method_return(msg, "b", 0);
    int out_fd = open("/etc/shadow.oneos.tmp", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (out_fd < 0) { fclose(in); return sd_bus_reply_method_return(msg, "b", 0); }
    FILE *out = fdopen(out_fd, "w");
    if (!out) { close(out_fd); fclose(in); return sd_bus_reply_method_return(msg, "b", 0); }

    char line[1024];
    bool replaced = false;
    size_t ulen = strlen(user);
    while (fgets(line, sizeof(line), in)) {
        if (strncmp(line, user, ulen) == 0 && line[ulen] == ':') {
            char *p2 = strchr(line + ulen + 1, ':');
            if (p2) {
                fprintf(out, "%s:%s%s", user, newhash, p2);
                replaced = true;
                continue;
            }
        }
        fputs(line, out);
    }
    fclose(in);
    fflush(out);
    fsync(fileno(out));
    fclose(out);
    if (!replaced) {
        unlink("/etc/shadow.oneos.tmp");
        return sd_bus_reply_method_return(msg, "b", 0);
    }
    chmod("/etc/shadow.oneos.tmp", 0600);
    chown("/etc/shadow.oneos.tmp", 0, 0);
    if (rename("/etc/shadow.oneos.tmp", "/etc/shadow") != 0) {
        unlink("/etc/shadow.oneos.tmp");
        return sd_bus_reply_method_return(msg, "b", 0);
    }
    hwlog("password/PIN updated cleanly for user '%s'", user);
    return sd_bus_reply_method_return(msg, "b", 1);
}

static int hw_return_to_oneui(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    hwlog("ReturnToOneUI requested via D-Bus (Knox-KDP-safe, zero sudo)");
    // Release raw DeX trackpad grab & internal blackout before handing back to One UI
    atomic_store(&g_dex_grab_want, false);
    write_small_file("/run/x400-hw/dex_grab", "0\n");
    // 1. Primary path: write /run/x400-return/oneos_return directly as root (watched by oneos_switch.sh)
    struct stat st;
    if (stat("/run/x400-return", &st) == 0 && S_ISDIR(st.st_mode)) {
        write_small_file("/run/x400-return/oneos_return", "app\n");
    }
    // 2. Fallback path: ask Android host oneos_hw to run ONEOS_RETURN_MODE=inplace return_to_oneui.sh if watcher didn't trigger
    char rep[128];
    hw_cmd("RETURN_TO_ONEUI", rep, sizeof(rep), 1500);
    return sd_bus_reply_method_return(msg, "b", 1);
}

static const char *dolby_normalize(const char *in) {
    if (!in) return NULL;
    while (*in == ' ' || *in == '\t' || *in == '\r' || *in == '\n') in++;
    if (strncasecmp(in, "off", 3) == 0 || in[0] == '0') return "off";
    if (strncasecmp(in, "auto", 4) == 0 || strncasecmp(in, "dynamic", 7) == 0 || strncasecmp(in, "on", 2) == 0 || in[0] == '1') return "auto";
    if (strncasecmp(in, "movie", 5) == 0) return "movie";
    if (strncasecmp(in, "music", 5) == 0) return "music";
    if (strncasecmp(in, "voice", 5) == 0) return "voice";
    return NULL;
}

static const char *dolby_read_mode(void) {
    char b[32] = "";
    int fd = open("/tmp/x400-audio-dolby", O_RDONLY | O_CLOEXEC);
    if (fd < 0) fd = open("/home/x400/.config/oneos-dolby.conf", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, b, sizeof(b) - 1);
        close(fd);
        if (n > 0) {
            b[n] = '\0';
            const char *m = dolby_normalize(b);
            if (m) return m;
        }
    }
    return "off";
}

static const char *dolby_set_mode(const char *req, bool persist) {
    const char *m = dolby_normalize(req);
    if (!m) m = "off";
    char line[16];
    int ln = snprintf(line, sizeof(line), "%s\n", m);
    int fd = open("/tmp/x400-audio-dolby", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (fd >= 0) {
        if (ln > 0) (void)write(fd, line, (size_t)ln);
        close(fd);
        chmod("/tmp/x400-audio-dolby", 0666);
    }
    if (persist) {
        mkdir("/home/x400/.config", 0755);
        int cf = open("/home/x400/.config/oneos-dolby.conf", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (cf >= 0) {
            if (ln > 0) (void)write(cf, line, (size_t)ln);
            close(cf);
            chown("/home/x400/.config/oneos-dolby.conf", 12000, 12000);
            chmod("/home/x400/.config/oneos-dolby.conf", 0644);
        }
    }
    return m;
}

static int hw_set_dolby_mode(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *req = NULL;
    if (sd_bus_message_read(msg, "s", &req) < 0 || !req) return -EINVAL;
    const char *m = dolby_set_mode(req, true);
    hwlog("dolby mode -> %s", m);
    if (g_bus)
        sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "DolbyMode", NULL);
    return sd_bus_reply_method_return(msg, "s", m);
}

static int hw_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "TorchEnabled") == 0)          return sd_bus_message_append(reply, "b", g_torch_on ? 1 : 0);
    if (strcmp(prop, "NfcEnabled") == 0)            return sd_bus_message_append(reply, "b", g_nfc_on ? 1 : 0);
    if (strcmp(prop, "ScreenOff") == 0)             return sd_bus_message_append(reply, "b", g_effective_blanked ? 1 : 0);
    if (strcmp(prop, "InternalScreenOff") == 0)     return sd_bus_message_append(reply, "b", g_internal_only_blanked ? 1 : 0);
    if (strcmp(prop, "AutoBrightnessEnabled") == 0) return sd_bus_message_append(reply, "b", g_ab_enabled ? 1 : 0);
    if (strcmp(prop, "DolbyMode") == 0)             return sd_bus_message_append(reply, "s", dolby_read_mode());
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
    SD_BUS_METHOD("SetInternalScreenOff",    "b", "b", hw_set_internal_screen_off,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ToggleInternalScreenOff", "",  "b", hw_toggle_internal_screen_off, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ToggleAutoBrightness", "",  "b", hw_toggle_autobrightness, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetAutoBrightness",    "b", "b", hw_set_autobrightness,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetDolbyMode",         "s", "s", hw_set_dolby_mode,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("VerifyPassword",       "ss",  "b", hw_verify_password,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ChangePassword",       "sss", "b", hw_change_password,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ReturnToOneUI",        "",    "b", hw_return_to_oneui,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("TorchEnabled",          "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("NfcEnabled",            "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("ScreenOff",             "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("InternalScreenOff",     "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("AutoBrightnessEnabled", "b", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("DolbyMode",             "s", hw_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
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
static int g_saved_user_bl = 0;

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

static bool bl_write_raw(int val) {
    if (val < 0) val = 0;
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

static bool bl_write_int(int val) {
    if (val < 1) val = 1;
    return bl_write_raw(val);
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

static time_t g_ab_start_ts = 0;

static void ab_tick(void) {
    if (!g_ab_enabled || g_effective_blanked || g_ab_target < 0 || g_ab_manual_override) return;
    if (g_ab_start_ts == 0) g_ab_start_ts = time(NULL);
    int cur = bl_read_int("brightness");
    if (cur < 0) return;
    if (g_ab_last_written > 0 && (time(NULL) - g_ab_start_ts) >= 5) {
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

static void run_kscreen_args(const char *const *args, int timeout_ms) {
    pid_t p = fork();
    if (p == 0) {
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); close(dn); }
        const char *argv[24];
        int k = 0;
        argv[k++] = "setpriv";
        argv[k++] = "--reuid=12000";
        argv[k++] = "--regid=12000";
        argv[k++] = "--init-groups";
        argv[k++] = "env";
        argv[k++] = "-i";
        argv[k++] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
        argv[k++] = "TMPDIR=/tmp";
        argv[k++] = "HOME=/home/x400";
        argv[k++] = "USER=x400";
        argv[k++] = "XDG_RUNTIME_DIR=/run/user/12000";
        argv[k++] = "QT_QPA_PLATFORM=wayland";
        argv[k++] = "WAYLAND_DISPLAY=wayland-x400";
        argv[k++] = "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus";
        argv[k++] = "kscreen-doctor";
        for (int i = 0; args[i] && k < 23; i++) argv[k++] = args[i];
        argv[k] = NULL;
        execvp("setpriv", (char *const *)argv);
        _exit(127);
    }
    if (p > 0) {
        int elapsed = 0;
        while (elapsed < timeout_ms) {
            int st = 0;
            pid_t w = waitpid(p, &st, WNOHANG);
            if (w == p || w < 0) return;
            usleep(25000);
            elapsed += 25;
        }
        hwlog("warn: kscreen-doctor timed out after %dms, killing pid %d", timeout_ms, (int)p);
        kill(p, SIGKILL);
        int st = 0;
        waitpid(p, &st, 0);
    }
}

static void run_kscreen_timeout(const char *a1, const char *a2, const char *a3, int timeout_ms) {
    const char *args[4] = { a1, a2, a3, NULL };
    run_kscreen_args(args, timeout_ms);
}

static bool dsi_panel_is_dpms_off(void) {
    char b[32] = "";
    int fd = open("/sys/class/drm/card0-DSI-1/dpms", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, b, sizeof(b) - 1);
        close(fd);
        if (n > 0) {
            b[n] = '\0';
            if (strncmp(b, "Off", 3) == 0) return true;
        }
    }
    fd = open("/sys/class/drm/card0-DSI-1/enabled", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, b, sizeof(b) - 1);
        close(fd);
        if (n > 0) {
            b[n] = '\0';
            if (strncmp(b, "disabled", 8) == 0) return true;
        }
    }
    return false;
}

static void set_wayland_dpms(bool on) {
    run_kscreen_timeout("--dpms", on ? "on" : "off", NULL, 1500);
}

static bool g_dp_connected = false;
static time_t g_last_dp_poll = 0;

static void wakelock_set(bool hold) {
    if (hold == g_wakelock_held) return;
    int fd = open(hold ? "/sys/power/wake_lock" : "/sys/power/wake_unlock", O_WRONLY | O_CLOEXEC);
    if (fd >= 0) {
        (void)write(fd, "oneos_display\n", 14);
        close(fd);
        g_wakelock_held = hold;
        hwlog("kernel wakelock oneos_display -> %s", hold ? "HELD (awake)" : "RELEASED (deep sleep allowed)");
    }
}

static void wakelock_sync(void) {
    time_t now = time(NULL);
    bool need_awake = (!g_effective_blanked) || g_dp_connected || g_earpiece_active ||
                      g_gnss_running || (now < g_wakelock_until);
    wakelock_set(need_awake);
}

static bool kscreenlocker_wants_lock_on_sleep(void) {
    FILE *f = fopen("/home/x400/.config/kscreenlockerrc", "r");
    if (!f) return true;
    bool lock_on_resume = true;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "LockOnResume=", 13) == 0) {
            lock_on_resume = (strncmp(line + 13, "false", 5) != 0 && line[13] != '0');
        }
    }
    fclose(f);
    return lock_on_resume;
}

static void set_internal_only_blank(bool off) {
    if (off && !g_dp_connected) {
        hwlog("internal-screen-off ignored: no external DP-1 monitor connected");
        return;
    }
    if (off == g_internal_only_blanked) return;
    char rep[128];
    if (off) {
        // SAFE AMOLED BLACKOUT (SM8750 Qualcomm SDE):
        // NEVER call output.DSI-1.disable while DP-1 is active (it wedges SDE TE/CRTC & kills DP-1!).
        // Instead, oneos-dex-pad renders fullscreen pure #000000 AMOLED black (0.000 nit pixels OFF!),
        // backlight drops to minimum (1), and touchscreen is grabbed (unless raw trackpad grab is active).
        int pre_bl = bl_read_int("brightness");
        if (pre_bl > 1) g_saved_user_bl = pre_bl;
        bl_write_int(1);
        if (!atomic_load(&g_dex_grab_want))
            hw_cmd("TOUCH_GRAB 1", rep, sizeof(rep), 1000);
        g_internal_only_blanked = true;
        write_small_file("/run/x400-hw/internal_off", "1\n");
        hwlog("internal phone AMOLED blackout ON (DP-1 untouched & unlocked, saved_bl=%d)", g_saved_user_bl);
    } else {
        int target = g_saved_user_bl > 1 ? g_saved_user_bl : 250;
        bl_write_int(target);
        if (!atomic_load(&g_dex_grab_want))
            hw_cmd("TOUCH_GRAB 0", rep, sizeof(rep), 1000);
        g_internal_only_blanked = false;
        write_small_file("/run/x400-hw/internal_off", "0\n");
        hwlog("internal phone AMOLED blackout OFF (bl=%d)", target);
    }
    if (g_bus)
        sd_bus_emit_properties_changed(g_bus, "/org/oneos/Hardware", "org.oneos.Hardware", "InternalScreenOff", NULL);
}

static void spawn_user_bg(const char *bin, const char *arg1) {
    pid_t p = fork();
    if (p == 0) {
        if (fork() == 0) {
            setsid();
            int dn = open("/dev/null", O_RDWR);
            if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); close(dn); }
            const char *argv[] = {
                "setpriv", "--reuid=12000", "--regid=12000", "--init-groups",
                "env", "-i",
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "TMPDIR=/tmp", "HOME=/home/x400", "USER=x400",
                "XDG_RUNTIME_DIR=/run/user/12000",
                "QT_QPA_PLATFORM=wayland", "WAYLAND_DISPLAY=wayland-x400",
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus",
                bin, arg1, NULL
            };
            execvp("setpriv", (char *const *)argv);
            _exit(127);
        }
        _exit(0);
    }
    if (p > 0) {
        int st = 0;
        waitpid(p, &st, 0);
    }
}

static void check_dp_hotplug(void) {
    time_t now = time(NULL);
    if (now == g_last_dp_poll) return;
    g_last_dp_poll = now;
    int fd = open("/sys/class/drm/card0-DP-1/status", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    char b[32] = "";
    ssize_t n = read(fd, b, sizeof(b) - 1);
    close(fd);
    if (n <= 0) return;
    b[n] = '\0';
    bool conn = (strncmp(b, "connected", 9) == 0);
    if (conn != g_dp_connected) {
        g_dp_connected = conn;
        hwlog("USB-C DisplayPort DP-1 -> %s", conn ? "CONNECTED" : "DISCONNECTED");
        if (conn) {
            // Configure DP-1 at 0,0 and DSI-1 at DP_W,0 (1080x2340@120 scale 3 primary, non-overlapping)
            // and launch the DP-1 Docked Desktop taskbar via oneos-display-ctl.
            spawn_user_bg("/usr/local/bin/oneos-display-ctl", "auto-dp");
        } else {
            // Always release raw trackpad grab, stop external DeX dock & restore phone OLED when DP-1 is unplugged
            spawn_user_bg("/usr/local/bin/oneos-display-ctl", "auto-dp-off");
            if (atomic_load(&g_dex_grab_want)) {
                atomic_store(&g_dex_grab_want, false);
                write_small_file("/run/x400-hw/dex_grab", "0\n");
            }
            if (g_internal_only_blanked) set_internal_only_blank(false);
        }
        wakelock_sync();
    }
}

static void apply_screen_blank_state(void) {
    bool want_blank = g_power_blanked || g_prox_blanked;
    if (want_blank == g_effective_blanked) return;
    char rep[128];
    if (want_blank) {
        g_lock_blank_at = 0;
        int pre_bl = bl_read_int("brightness");
        if (pre_bl > 0) g_saved_user_bl = pre_bl;
        // Step 1: Cut OLED brightness=0 AND bl_power=4 + grab touch FIRST (<5ms) so the panel is
        // physically pitch-black BEFORE KWin DPMS or kscreenlocker can paint a single lockscreen frame!
        bl_write_raw(0);
        write_small_file("/run/x400-hw/screen_off", "1\n");
        hw_cmd("SCREEN_BLANK 1", rep, sizeof(rep), 1000);
        // Step 2: Commit KWin DPMS off so DRM CRTC shuts down cleanly
        set_wayland_dpms(false);
        g_effective_blanked = true;
        // Step 3: Wait until DRM confirms DSI-1 DPMS is physically Off (+80ms OLED settle)
        // BEFORE emitting Lock, so the user NEVER sees the lockscreen before screen-off!
        for (int wi = 0; wi < 20 && !dsi_panel_is_dpms_off(); wi++) usleep(20000);
        usleep(80000);
        bool do_lock = g_pending_lock_after_blank && kscreenlocker_wants_lock_on_sleep();
        g_pending_lock_after_blank = false;
        if (do_lock && g_bus) {
            sd_bus_emit_signal(g_bus, "/org/freedesktop/login1/session/c1", "org.freedesktop.login1.Session", "Lock", "");
            // Do NOT emit org.freedesktop.login1.Manager.PrepareForSleep(true) on smartphone screen-off:
            // NetworkManager subscribes to PrepareForSleep and tears down wlan0 (nl80211 deinit + route
            // flush in table 1044), racing with QCA WoWLAN no-deauth on quick screen-off/on and dropping
            // internet while Wi-Fi still appears connected. Session.Lock already locks kscreenlocker cleanly.
            // Hold wakelock briefly (2s) so kscreenlocker finishes locking in the dark before kernel s2idle/mem sleep
            g_wakelock_until = time(NULL) + 2;
        } else {
            g_wakelock_until = time(NULL) + 1;
        }
        wakelock_sync();
        hwlog("screen OFF (power=%d prox=%d saved_bl=%d lock=%d)", g_power_blanked ? 1 : 0, g_prox_blanked ? 1 : 0, g_saved_user_bl, do_lock ? 1 : 0);
    } else {
        // Acquire wakelock FIRST so kernel never suspends mid-resume
        g_wakelock_until = time(NULL) + 3;
        g_effective_blanked = false;
        wakelock_sync();
        // Restore panel power + exact user brightness, then DPMS on, wait 1-2 frames,
        // and pulse target-1 -> target so Samsung ss_dsi_panel sets display_on=1 snappily.
        hw_cmd("SCREEN_BLANK 0", rep, sizeof(rep), 1000);
        int target = g_saved_user_bl > 0 ? g_saved_user_bl : bl_read_int("brightness");
        if (target < 1) target = 250;
        bl_write_int(target);
        set_wayland_dpms(true);
        usleep(60000);
        bl_write_int(target > 1 ? target - 1 : target + 1);
        usleep(12000);
        bl_write_int(target);
        write_small_file("/run/x400-hw/screen_off", "0\n");
        g_ab_last_written = target;
        // If waking onto the lockscreen (e.g. checking clock/notifications), auto-blank again after 30s if not unlocked
        if (g_sess_locked && !g_dp_connected && !g_earpiece_active)
            g_lock_blank_at = time(NULL) + 30;
        else
            g_lock_blank_at = 0;
        hwlog("screen ON (power=%d prox=%d bl=%d locked=%d)", g_power_blanked ? 1 : 0, g_prox_blanked ? 1 : 0, target, g_sess_locked ? 1 : 0);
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
    if (strstr(line, "\"event\":\"dt2w\"")) {
        if (g_effective_blanked && !g_prox_blanked && !g_internal_only_blanked) {
            hwlog("double-tap to wake (DT2W) -> waking screen");
            g_power_blanked = false;
            g_pending_lock_after_blank = false;
            apply_screen_blank_state();
        }
        return;
    }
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
        char tech[32] = "NFC", uid[64] = "", ntype[24] = "none", nval[512] = "";
        const char *tp = strstr(line, "\"tech\":\"");
        if (tp) { tp += 8; size_t i = 0; while (tp[i] && tp[i] != '"' && i < sizeof(tech) - 1) { tech[i] = tp[i]; i++; } tech[i] = '\0'; }
        const char *up = strstr(line, "\"uid\":\"");
        if (up) { up += 7; size_t i = 0; while (up[i] && up[i] != '"' && i < sizeof(uid) - 1) { uid[i] = up[i]; i++; } uid[i] = '\0'; }
        const char *nt = strstr(line, "\"ndef_type\":\"");
        if (nt) { nt += 13; size_t i = 0; while (nt[i] && nt[i] != '"' && i < sizeof(ntype) - 1) { ntype[i] = nt[i]; i++; } ntype[i] = '\0'; }
        const char *nv = strstr(line, "\"ndef\":\"");
        if (nv) {
            nv += 8;
            size_t i = 0;
            while (nv[i] && nv[i] != '"' && i < sizeof(nval) - 1) {
                if (nv[i] == '\\' && nv[i + 1]) {
                    if (nv[i + 1] == 't') { nval[i++] = '\t'; nv++; continue; }
                    if (nv[i + 1] == 'n') { nval[i++] = '\n'; nv++; continue; }
                    nv++;
                }
                nval[i] = nv[i];
                i++;
            }
            nval[i] = '\0';
        }
        hwlog("NFC tag: %s UID=%s ndef=%s:'%s'", tech, uid, ntype, nval);
        // Double-fork to avoid zombies while keeping waitpid/popen intact
        pid_t p = fork();
        if (p == 0) {
            pid_t p2 = fork();
            if (p2 == 0) {
                int dn = open("/dev/null", O_RDWR);
                if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); close(dn); }
                const char *clip = nval[0] ? nval : uid;
                char title[96] = "Etiqueta NFC detectada";
                char body[640];
                if (strcmp(ntype, "uri") == 0 && nval[0]) {
                    snprintf(title, sizeof(title), "Enlace NFC abierto");
                    snprintf(body, sizeof(body), "%.500s", nval);
                } else if (strcmp(ntype, "wifi") == 0 && nval[0]) {
                    char ssid[128] = "", pass[128] = "";
                    const char *tab = strchr(nval, '\t');
                    if (tab) {
                        size_t sl = (size_t)(tab - nval);
                        if (sl >= sizeof(ssid)) sl = sizeof(ssid) - 1;
                        memcpy(ssid, nval, sl); ssid[sl] = '\0';
                        snprintf(pass, sizeof(pass), "%.127s", tab + 1);
                    } else {
                        snprintf(ssid, sizeof(ssid), "%.127s", nval);
                    }
                    snprintf(title, sizeof(title), "Wi-Fi NFC: %s", ssid);
                    snprintf(body, sizeof(body), "Conectando a la red %s...", ssid);
                    if (ssid[0]) {
                        pid_t nw = fork();
                        if (nw == 0) {
                            setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/run/dbus/system_bus_socket", 1);
                            if (pass[0]) execlp("nmcli", "nmcli", "dev", "wifi", "connect", ssid, "password", pass, (char *)NULL);
                            else execlp("nmcli", "nmcli", "dev", "wifi", "connect", ssid, (char *)NULL);
                            _exit(127);
                        }
                    }
                } else if (strcmp(ntype, "text") == 0 && nval[0]) {
                    snprintf(title, sizeof(title), "Texto NFC copiado");
                    snprintf(body, sizeof(body), "%.500s", nval);
                } else {
                    snprintf(body, sizeof(body), "%s  UID: %s (copiado al portapapeles)", tech, uid);
                }
                // Copy payload/UID to Plasma clipboard (Klipper)
                if (clip[0]) {
                    pid_t cp = fork();
                    if (cp == 0) {
                        execlp("setpriv", "setpriv", "--reuid=12000", "--regid=12000", "--init-groups",
                               "env", "HOME=/home/x400", "XDG_RUNTIME_DIR=/run/user/12000",
                               "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus",
                               "qdbus6", "org.kde.klipper", "/klipper", "setClipboardContents", clip, (char *)NULL);
                        _exit(127);
                    }
                }
                // Auto-open safe URI schemes (http/https/tel/mailto)
                if (strcmp(ntype, "uri") == 0 &&
                    (strncmp(nval, "https://", 8) == 0 || strncmp(nval, "http://", 7) == 0 ||
                     strncmp(nval, "tel:", 4) == 0 || strncmp(nval, "mailto:", 7) == 0)) {
                    pid_t op = fork();
                    if (op == 0) {
                        execlp("setpriv", "setpriv", "--reuid=12000", "--regid=12000", "--init-groups",
                               "env", "HOME=/home/x400", "USER=x400", "XDG_RUNTIME_DIR=/run/user/12000",
                               "WAYLAND_DISPLAY=wayland-x400", "QT_QPA_PLATFORM=wayland",
                               "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus",
                               "xdg-open", nval, (char *)NULL);
                        _exit(127);
                    }
                }
                execlp("setpriv", "setpriv", "--reuid=12000", "--regid=12000", "--init-groups",
                       "env", "HOME=/home/x400", "XDG_RUNTIME_DIR=/run/user/12000",
                       "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus",
                       "qdbus6", "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
                       "org.freedesktop.Notifications.Notify",
                       "NFC", "0", "network-wireless-signal-excellent", title, body, "", "", "5000", (char *)NULL);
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

// =========================================================================
// Native org.freedesktop.login1 (logind) on System D-Bus (conflict-free with Arch systemd --user)

static int l1_get_session(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *id = NULL;
    sd_bus_message_read(msg, "s", &id);
    return sd_bus_reply_method_return(msg, "o", "/org/freedesktop/login1/session/c1");
}

static int l1_get_session_by_pid(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    uint32_t pid = 0;
    sd_bus_message_read(msg, "u", &pid);
    return sd_bus_reply_method_return(msg, "o", "/org/freedesktop/login1/session/c1");
}

static int l1_list_sessions(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "(susso)");
    sd_bus_message_append(rep, "(susso)", "c1", (uint32_t)12000, "x400", "seat0", "/org/freedesktop/login1/session/c1");
    sd_bus_message_close_container(rep);
    r = sd_bus_send(g_bus, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int l1_get_seat(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *id = NULL;
    sd_bus_message_read(msg, "s", &id);
    return sd_bus_reply_method_return(msg, "o", "/org/freedesktop/login1/seat/seat0");
}

static int l1_list_seats(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "(so)");
    sd_bus_message_append(rep, "(so)", "seat0", "/org/freedesktop/login1/seat/seat0");
    sd_bus_message_close_container(rep);
    r = sd_bus_send(g_bus, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int l1_get_user(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    uint32_t uid = 0;
    sd_bus_message_read(msg, "u", &uid);
    return sd_bus_reply_method_return(msg, "o", "/org/freedesktop/login1/user/_12000");
}

static int l1_list_users(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "(uso)");
    sd_bus_message_append(rep, "(uso)", (uint32_t)12000, "x400", "/org/freedesktop/login1/user/_12000");
    sd_bus_message_close_container(rep);
    r = sd_bus_send(g_bus, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int l1_lock_sess(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    if (!g_effective_blanked && !g_dp_connected && !g_earpiece_active) {
        // Turn screen OFF FIRST, then lock silently in the dark so lockscreen never flashes before sleep!
        g_pending_lock_after_blank = true;
        g_power_blanked = true;
        apply_screen_blank_state();
    } else {
        sd_bus_emit_signal(g_bus, "/org/freedesktop/login1/session/c1", "org.freedesktop.login1.Session", "Lock", "");
    }
    return sd_bus_reply_method_return(msg, "");
}

static int l1_unlock_sess(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    sd_bus_emit_signal(g_bus, "/org/freedesktop/login1/session/c1", "org.freedesktop.login1.Session", "Unlock", "");
    return sd_bus_reply_method_return(msg, "");
}

static int l1_inhibit(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int fds[2];
    if (pipe2(fds, O_CLOEXEC) < 0) return -errno;
    close(fds[1]);
    int r = sd_bus_reply_method_return(msg, "h", fds[0]);
    close(fds[0]);
    return r;
}

static int l1_can_yes(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "s", "yes");
}

static int l1_can_no(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "s", "no");
}

static int l1_suspend(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    // Never suspend while external DP-1 monitor or active voice call is in use
    if (!g_dp_connected && !g_earpiece_active) {
        g_pending_lock_after_blank = true;
        g_power_blanked = true;
        apply_screen_blank_state();
    }
    return sd_bus_reply_method_return(msg, "");
}

static int l1_noop(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "");
}

static int l1_mgr_prop(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "Docked") == 0)               return sd_bus_message_append(reply, "b", g_dp_connected ? 1 : 0);
    if (strcmp(prop, "LidClosed") == 0)            return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "OnExternalPower") == 0)      return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "PreparingForShutdown") == 0) return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "PreparingForSleep") == 0)    return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "IdleHint") == 0)             return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "NCurrentInhibitors") == 0)   return sd_bus_message_append(reply, "t", (uint64_t)0);
    return -ENOENT;
}

static const sd_bus_vtable g_l1_mgr_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("GetSession",      "s",    "o",       l1_get_session,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetSessionByPID", "u",    "o",       l1_get_session_by_pid, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ListSessions",    "",     "a(susso)",l1_list_sessions,      SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetSeat",         "s",    "o",       l1_get_seat,           SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ListSeats",       "",     "a(so)",   l1_list_seats,         SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetUser",         "u",    "o",       l1_get_user,           SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ListUsers",       "",     "a(uso)",  l1_list_users,         SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("LockSession",     "s",    "",        l1_lock_sess,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("UnlockSession",   "s",    "",        l1_unlock_sess,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("LockSessions",    "",     "",        l1_lock_sess,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("UnlockSessions",  "",     "",        l1_unlock_sess,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Inhibit",         "ssss", "h",       l1_inhibit,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CanPowerOff",     "",     "s",       l1_can_yes,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CanReboot",       "",     "s",       l1_can_yes,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CanSuspend",      "",     "s",       l1_can_yes,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CanHibernate",    "",     "s",       l1_can_no,             SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CanHybridSleep",  "",     "s",       l1_can_no,             SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Suspend",         "b",    "",        l1_suspend,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("PowerOff",        "b",    "",        l1_noop,               SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Reboot",          "b",    "",        l1_noop,               SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("PrepareForSleep",    "b",  0),
    SD_BUS_SIGNAL("PrepareForShutdown", "b",  0),
    SD_BUS_SIGNAL("SessionNew",         "so", 0),
    SD_BUS_SIGNAL("SessionRemoved",     "so", 0),
    SD_BUS_PROPERTY("Docked",               "b", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("LidClosed",            "b", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("OnExternalPower",      "b", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("PreparingForShutdown", "b", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("PreparingForSleep",    "b", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("IdleHint",             "b", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("NCurrentInhibitors",   "t", l1_mgr_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

static int l1_seat_prop(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "Id") == 0)              return sd_bus_message_append(reply, "s", "seat0");
    if (strcmp(prop, "ActiveSession") == 0)   return sd_bus_message_append(reply, "(so)", "c1", "/org/freedesktop/login1/session/c1");
    if (strcmp(prop, "CanTTY") == 0)          return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "CanGraphical") == 0)    return sd_bus_message_append(reply, "b", 1);
    if (strcmp(prop, "CanMultiSession") == 0) return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "IdleHint") == 0)        return sd_bus_message_append(reply, "b", 0);
    return -ENOENT;
}

static const sd_bus_vtable g_l1_seat_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_PROPERTY("Id",              "s",    l1_seat_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("ActiveSession",   "(so)", l1_seat_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("CanTTY",          "b",    l1_seat_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("CanGraphical",    "b",    l1_seat_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("CanMultiSession", "b",    l1_seat_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("IdleHint",        "b",    l1_seat_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

static int l1_sess_set_locked(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    int v = 0;
    sd_bus_message_read(msg, "b", &v);
    bool was_locked = g_sess_locked;
    g_sess_locked = (v != 0);
    if (g_sess_locked && !was_locked && !g_effective_blanked && !g_dp_connected && !g_earpiece_active) {
        // Plasma's native screen locker just locked while screen is awake -> cut OLED & blank IMMEDIATELY
        // (no 2s delay showing the lockscreen!)
        g_lock_blank_at = 0;
        g_power_blanked = true;
        g_pending_lock_after_blank = false;
        apply_screen_blank_state();
    } else if (!g_sess_locked) {
        g_lock_blank_at = 0;
    }
    sd_bus_emit_properties_changed(g_bus, "/org/freedesktop/login1/session/c1", "org.freedesktop.login1.Session", "LockedHint", NULL);
    return sd_bus_reply_method_return(msg, "");
}

static int l1_sess_prop(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "Id") == 0)         return sd_bus_message_append(reply, "s", "c1");
    if (strcmp(prop, "User") == 0)       return sd_bus_message_append(reply, "(uo)", (uint32_t)12000, "/org/freedesktop/login1/user/_12000");
    if (strcmp(prop, "Name") == 0)       return sd_bus_message_append(reply, "s", "x400");
    if (strcmp(prop, "Seat") == 0)       return sd_bus_message_append(reply, "(so)", "seat0", "/org/freedesktop/login1/seat/seat0");
    if (strcmp(prop, "Type") == 0)       return sd_bus_message_append(reply, "s", "wayland");
    if (strcmp(prop, "Class") == 0)      return sd_bus_message_append(reply, "s", "user");
    if (strcmp(prop, "State") == 0)      return sd_bus_message_append(reply, "s", "active");
    if (strcmp(prop, "Active") == 0)     return sd_bus_message_append(reply, "b", 1);
    if (strcmp(prop, "LockedHint") == 0) return sd_bus_message_append(reply, "b", g_sess_locked ? 1 : 0);
    if (strcmp(prop, "IdleHint") == 0)   return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "Desktop") == 0)    return sd_bus_message_append(reply, "s", "KDE");
    if (strcmp(prop, "Display") == 0)    return sd_bus_message_append(reply, "s", "wayland-x400");
    return -ENOENT;
}

static const sd_bus_vtable g_l1_sess_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Lock",          "",  "", l1_lock_sess,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Unlock",        "",  "", l1_unlock_sess,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetLockedHint", "b", "", l1_sess_set_locked, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Activate",      "",  "", l1_noop,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetIdleHint",   "b", "", l1_noop,            SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("Lock",   "", 0),
    SD_BUS_SIGNAL("Unlock", "", 0),
    SD_BUS_PROPERTY("Id",         "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("User",       "(uo)", l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Name",       "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Seat",       "(so)", l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Type",       "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Class",      "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("State",      "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Active",     "b",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("LockedHint", "b",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("IdleHint",   "b",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Desktop",    "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Display",    "s",    l1_sess_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

static int l1_user_prop(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "UID") == 0)         return sd_bus_message_append(reply, "u", (uint32_t)12000);
    if (strcmp(prop, "GID") == 0)         return sd_bus_message_append(reply, "u", (uint32_t)12000);
    if (strcmp(prop, "Name") == 0)        return sd_bus_message_append(reply, "s", "x400");
    if (strcmp(prop, "RuntimePath") == 0) return sd_bus_message_append(reply, "s", "/run/user/12000");
    if (strcmp(prop, "State") == 0)       return sd_bus_message_append(reply, "s", "active");
    if (strcmp(prop, "Display") == 0)     return sd_bus_message_append(reply, "(so)", "c1", "/org/freedesktop/login1/session/c1");
    return -ENOENT;
}

static const sd_bus_vtable g_l1_user_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_PROPERTY("UID",         "u",    l1_user_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("GID",         "u",    l1_user_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Name",        "s",    l1_user_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("RuntimePath", "s",    l1_user_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("State",       "s",    l1_user_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Display",     "(so)", l1_user_prop, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

// =========================================================================
// Native net.reactivated.Fprint (fprintd) over oneos_hw IFingerprint/default
// =========================================================================

static atomic_int g_fp_verify_state = 0; // 0=idle, 1=running, 2=match, 3=no-match

static void *fp_verify_worker(void *arg) {
    (void)arg;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) { atomic_store(&g_fp_verify_state, 3); return NULL; }
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%.107s", g_sock_path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(fd);
        atomic_store(&g_fp_verify_state, 3);
        return NULL;
    }
    const char *cmd = "FP_AUTH 12\n";
    (void)send(fd, cmd, strlen(cmd), MSG_NOSIGNAL);
    char buf[512];
    size_t len = 0;
    struct pollfd pf = { .fd = fd, .events = POLLIN };
    int matched = 0;
    for (int tries = 0; tries < 16; tries++) {
        if (poll(&pf, 1, 15000) <= 0) break;
        ssize_t r = recv(fd, buf + len, sizeof(buf) - 1 - len, 0);
        if (r <= 0) break;
        len += (size_t)r;
        buf[len] = '\0';
        char *nl = strchr(buf, '\n');
        if (nl) {
            *nl = '\0';
            if (strstr(buf, "\"matched\":true")) { matched = 1; break; }
            if (strstr(buf, "\"matched\":false")) { matched = 0; break; }
            // Skip async event lines
            size_t rem = len - (size_t)(nl - buf + 1);
            memmove(buf, nl + 1, rem);
            len = rem;
        }
    }
    close(fd);
    atomic_store(&g_fp_verify_state, matched ? 2 : 3);
    return NULL;
}

static void fp_poll_result(void) {
    int st = atomic_load(&g_fp_verify_state);
    if (st == 2 || st == 3) {
        atomic_store(&g_fp_verify_state, 0);
        if (g_bus) {
            sd_bus_emit_signal(g_bus, "/net/reactivated/Fprint/Device/0",
                               "net.reactivated.Fprint.Device", "VerifyStatus", "sb",
                               st == 2 ? "verify-match" : "verify-no-match", 1);
        }
        hwlog("fprintd: VerifyStatus -> %s", st == 2 ? "verify-match" : "verify-no-match");
    }
}

static int fp_mgr_get_devices(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "o");
    sd_bus_message_append(rep, "o", "/net/reactivated/Fprint/Device/0");
    sd_bus_message_close_container(rep);
    r = sd_bus_send(g_bus, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int fp_mgr_get_default(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "o", "/net/reactivated/Fprint/Device/0");
}

static const sd_bus_vtable g_fp_mgr_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("GetDevices",       "", "ao", fp_mgr_get_devices, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetDefaultDevice", "", "o",  fp_mgr_get_default, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_VTABLE_END
};

static int fp_dev_list_fingers(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *user = NULL;
    sd_bus_message_read(msg, "s", &user);
    char rep_hw[256] = "";
    int64_t enrolled = 0;
    if (hw_cmd("FP_STATUS", rep_hw, sizeof(rep_hw), 2500)) json_i64(rep_hw, "enrolled", &enrolled);
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "s");
    if (enrolled > 0) sd_bus_message_append(rep, "s", "right-index-finger");
    sd_bus_message_close_container(rep);
    r = sd_bus_send(g_bus, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int fp_dev_verify_start(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    const char *finger = NULL;
    sd_bus_message_read(msg, "s", &finger);
    int expected = 0;
    if (atomic_compare_exchange_strong(&g_fp_verify_state, &expected, 1)) {
        pthread_t th;
        if (pthread_create(&th, NULL, fp_verify_worker, NULL) == 0) pthread_detach(th);
        else atomic_store(&g_fp_verify_state, 0);
    }
    return sd_bus_reply_method_return(msg, "");
}

static int fp_dev_prop(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)ud; (void)err;
    if (strcmp(prop, "name") == 0) return sd_bus_message_append(reply, "s", "Qualcomm 3D Sonic Ultrasonic");
    return -ENOENT;
}

static const sd_bus_vtable g_fp_dev_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("ListEnrolledFingers", "s", "as", fp_dev_list_fingers, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Claim",               "s", "",   l1_noop,             SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Release",             "",  "",   l1_noop,             SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("VerifyStart",         "s", "",   fp_dev_verify_start, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("VerifyStop",          "",  "",   l1_noop,             SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("VerifyStatus", "sb", 0),
    SD_BUS_PROPERTY("name", "s", fp_dev_prop, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

// =========================================================================
// 120 Hz DeX Virtual Touchpad Server (WebSocket on 127.0.0.1:47471 -> /dev/uinput)
// =========================================================================

static void sha1_compute(const uint8_t *msg, size_t len, uint8_t out[20]) {
    uint32_t h0 = 0x67452301, h1 = 0xEFCDAB89, h2 = 0x98BADCFE, h3 = 0x10325476, h4 = 0xC3D2E1F0;
    size_t new_len = ((len + 8) / 64 + 1) * 64;
    uint8_t *buf = calloc(1, new_len);
    if (!buf) return;
    memcpy(buf, msg, len);
    buf[len] = 0x80;
    uint64_t bits = (uint64_t)len * 8;
    for (int i = 0; i < 8; i++) buf[new_len - 1 - i] = (uint8_t)(bits >> (i * 8));
    for (size_t off = 0; off < new_len; off += 64) {
        uint32_t w[80];
        for (int i = 0; i < 16; i++)
            w[i] = ((uint32_t)buf[off + i*4] << 24) | ((uint32_t)buf[off + i*4 + 1] << 16) |
                   ((uint32_t)buf[off + i*4 + 2] << 8) | buf[off + i*4 + 3];
        for (int i = 16; i < 80; i++) {
            uint32_t x = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16];
            w[i] = (x << 1) | (x >> 31);
        }
        uint32_t a = h0, b = h1, c = h2, d = h3, e = h4;
        for (int i = 0; i < 80; i++) {
            uint32_t f, k;
            if (i < 20)      { f = (b & c) | ((~b) & d); k = 0x5A827999; }
            else if (i < 40) { f = b ^ c ^ d;            k = 0x6ED9EBA1; }
            else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
            else             { f = b ^ c ^ d;            k = 0xCA62C1D6; }
            uint32_t t = ((a << 5) | (a >> 27)) + f + e + k + w[i];
            e = d; d = c; c = (b << 30) | (b >> 2); b = a; a = t;
        }
        h0 += a; h1 += b; h2 += c; h3 += d; h4 += e;
    }
    free(buf);
    uint32_t hs[5] = { h0, h1, h2, h3, h4 };
    for (int i = 0; i < 5; i++) {
        out[i*4]     = (uint8_t)(hs[i] >> 24);
        out[i*4 + 1] = (uint8_t)(hs[i] >> 16);
        out[i*4 + 2] = (uint8_t)(hs[i] >> 8);
        out[i*4 + 3] = (uint8_t)(hs[i]);
    }
}

static void b64_encode(const uint8_t *in, size_t len, char *out) {
    static const char T[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t j = 0;
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = ((uint32_t)in[i] << 16) |
                     ((i + 1 < len ? (uint32_t)in[i + 1] : 0) << 8) |
                     (i + 2 < len ? (uint32_t)in[i + 2] : 0);
        out[j++] = T[(v >> 18) & 63];
        out[j++] = T[(v >> 12) & 63];
        out[j++] = (i + 1 < len) ? T[(v >> 6) & 63] : '=';
        out[j++] = (i + 2 < len) ? T[v & 63] : '=';
    }
    out[j] = '\0';
}

static int g_uinput_fd = -1;
static int g_tpad_fd = -1;
static pthread_mutex_t g_uinput_mu = PTHREAD_MUTEX_INITIALIZER;

static void uinput_chmod_and_uevent(const char *dev_name) {
    // Eliminate the Android ueventd 0600 -> 0660 permission race so KWin ALWAYS opens our virtual device!
    for (int tries = 0; tries < 14; tries++) {
        usleep(30000);
        for (int i = 0; i < 32; i++) {
            char sp[96], nm[128] = "";
            snprintf(sp, sizeof(sp), "/sys/class/input/event%d/device/name", i);
            int nfd = open(sp, O_RDONLY | O_CLOEXEC);
            if (nfd < 0) continue;
            ssize_t nr = read(nfd, nm, sizeof(nm) - 1);
            close(nfd);
            if (nr > 0 && strstr(nm, dev_name)) {
                char dp[64], up[96];
                snprintf(dp, sizeof(dp), "/dev/input/event%d", i);
                snprintf(up, sizeof(up), "/sys/class/input/event%d/uevent", i);
                chmod(dp, 0666);
                usleep(20000);
                write_small_file(up, "add\n");
                // Second pass after 180ms defeats Android ueventd resetting /dev/input/eventN back to 0660
                usleep(180000);
                chmod(dp, 0666);
                usleep(20000);
                write_small_file(up, "add\n");
                hwlog("dex-pad: '%s' ready at %s (0666 + uevent add)", dev_name, dp);
                return;
            }
        }
    }
}

static bool uinput_ensure_open(void) {
    if (g_uinput_fd >= 0) return true;
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        hwlog("dex-pad: open(/dev/uinput) failed: %s", strerror(errno));
        return false;
    }
    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    ioctl(fd, UI_SET_KEYBIT, BTN_LEFT);
    ioctl(fd, UI_SET_KEYBIT, BTN_RIGHT);
    ioctl(fd, UI_SET_KEYBIT, BTN_MIDDLE);
    // Do NOT register keyboard keys (1..127) on this virtual pointer!
    // DeX keyboard input goes directly to nested wayland-dex via EIS (oneos-dex-kbd).
    // Registering EV_KEY 1..127 makes KWin classify this pointer as a physical hardware
    // keyboard (alphaNumericKeyboard=true), suppressing Plasma Mobile's on-screen keyboard!
    ioctl(fd, UI_SET_EVBIT, EV_REL);
    ioctl(fd, UI_SET_RELBIT, REL_X);
    ioctl(fd, UI_SET_RELBIT, REL_Y);
    ioctl(fd, UI_SET_RELBIT, REL_WHEEL);
    ioctl(fd, UI_SET_RELBIT, REL_HWHEEL);
    ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_POINTER);

    struct uinput_setup us;
    memset(&us, 0, sizeof(us));
    us.id.bustype = BUS_VIRTUAL;
    us.id.vendor  = 0x18d1;
    us.id.product = 0x4f51;
    us.id.version = 1;
    snprintf(us.name, sizeof(us.name), "OneOS DeX Pointer");
    if (ioctl(fd, UI_DEV_SETUP, &us) < 0 || ioctl(fd, UI_DEV_CREATE) < 0) {
        hwlog("dex-pad: UI_DEV_CREATE (pointer) failed: %s", strerror(errno));
        close(fd);
        return false;
    }
    g_uinput_fd = fd;
    uinput_chmod_and_uevent("OneOS DeX Pointer");
    return true;
}

static bool uinput_touchpad_ensure_open(int max_x, int max_y) {
    if (g_tpad_fd >= 0) return true;
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        hwlog("dex-tpad: open(/dev/uinput) failed: %s", strerror(errno));
        return false;
    }
    if (max_x < 100) max_x = 4095;
    if (max_y < 100) max_y = 4095;
    // Isotropic square virtual touchpad matching Galaxy S25's physical 65x141mm (2.17:1) glass:
    // Both portrait (0/180) and landscape (90/270) map at exact 1:1 physical mm (65 units/mm),
    // padded with a 600-unit (~9.2mm) outer margin so active touches NEVER hit libinput's 8mm
    // edge palm-exclusion zones on any edge in either portrait or landscape!
    int pad_max = (max_y * 217) / 100;
    int margin = 600;
    int virt_max = pad_max + 2 * margin;
    int res_xy = pad_max / 136; if (res_xy < 1) res_xy = 1;

    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    ioctl(fd, UI_SET_KEYBIT, BTN_LEFT);
    ioctl(fd, UI_SET_KEYBIT, BTN_RIGHT);
    ioctl(fd, UI_SET_KEYBIT, BTN_MIDDLE);
    ioctl(fd, UI_SET_KEYBIT, BTN_TOUCH);
    ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_FINGER);
    ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_DOUBLETAP);
    ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_TRIPLETAP);
    ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_QUADTAP);

    ioctl(fd, UI_SET_EVBIT, EV_ABS);
    ioctl(fd, UI_SET_ABSBIT, ABS_X);
    ioctl(fd, UI_SET_ABSBIT, ABS_Y);
    ioctl(fd, UI_SET_ABSBIT, ABS_MT_SLOT);
    ioctl(fd, UI_SET_ABSBIT, ABS_MT_TRACKING_ID);
    ioctl(fd, UI_SET_ABSBIT, ABS_MT_POSITION_X);
    ioctl(fd, UI_SET_ABSBIT, ABS_MT_POSITION_Y);

    // INPUT_PROP_POINTER (NOT DIRECT and NOT BUTTONPAD!) tells libinput this is a classic
    // multitouch touchpad with dedicated buttons: 100% of the surface tracks & taps with zero dead zone!
    ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_POINTER);

    struct uinput_abs_setup abs_cfg;
    memset(&abs_cfg, 0, sizeof(abs_cfg));
    abs_cfg.code = ABS_X; abs_cfg.absinfo.minimum = 0; abs_cfg.absinfo.maximum = virt_max; abs_cfg.absinfo.resolution = res_xy;
    ioctl(fd, UI_ABS_SETUP, &abs_cfg);
    abs_cfg.code = ABS_Y; abs_cfg.absinfo.minimum = 0; abs_cfg.absinfo.maximum = virt_max; abs_cfg.absinfo.resolution = res_xy;
    ioctl(fd, UI_ABS_SETUP, &abs_cfg);
    abs_cfg.code = ABS_MT_SLOT; abs_cfg.absinfo.minimum = 0; abs_cfg.absinfo.maximum = 9; abs_cfg.absinfo.resolution = 0;
    ioctl(fd, UI_ABS_SETUP, &abs_cfg);
    abs_cfg.code = ABS_MT_TRACKING_ID; abs_cfg.absinfo.minimum = 0; abs_cfg.absinfo.maximum = 65535; abs_cfg.absinfo.resolution = 0;
    ioctl(fd, UI_ABS_SETUP, &abs_cfg);
    abs_cfg.code = ABS_MT_POSITION_X; abs_cfg.absinfo.minimum = 0; abs_cfg.absinfo.maximum = virt_max; abs_cfg.absinfo.resolution = res_xy;
    ioctl(fd, UI_ABS_SETUP, &abs_cfg);
    abs_cfg.code = ABS_MT_POSITION_Y; abs_cfg.absinfo.minimum = 0; abs_cfg.absinfo.maximum = virt_max; abs_cfg.absinfo.resolution = res_xy;
    ioctl(fd, UI_ABS_SETUP, &abs_cfg);

    struct uinput_setup us;
    memset(&us, 0, sizeof(us));
    us.id.bustype = BUS_VIRTUAL;
    us.id.vendor  = 0x18d1;
    us.id.product = 0x4f50;
    us.id.version = 1;
    snprintf(us.name, sizeof(us.name), "OneOS DeX Touchpad");
    if (ioctl(fd, UI_DEV_SETUP, &us) < 0 || ioctl(fd, UI_DEV_CREATE) < 0) {
        hwlog("dex-tpad: UI_DEV_CREATE (touchpad) failed: %s", strerror(errno));
        close(fd);
        return false;
    }
    g_tpad_fd = fd;
    uinput_chmod_and_uevent("OneOS DeX Touchpad");
    // Apply KWin libinput touchpad defaults (tap-to-click, tap-and-drag, 2-finger smooth scroll)
    spawn_user_bg("/usr/local/bin/oneos-display-ctl", "configure-input");
    return true;
}

static void tpad_emit(uint16_t type, uint16_t code, int32_t val) {
    if (g_tpad_fd < 0) return;
    struct input_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = type;
    ev.code = code;
    ev.value = val;
    (void)write(g_tpad_fd, &ev, sizeof(ev));
}

static void uinput_emit(uint16_t type, uint16_t code, int32_t val) {
    if (g_uinput_fd < 0) return;
    struct input_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = type;
    ev.code = code;
    ev.value = val;
    (void)write(g_uinput_fd, &ev, sizeof(ev));
}

static int read_dp_side_dir(void) {
    char b[8] = "";
    int fd = open("/tmp/oneos-dp-side", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, b, sizeof(b) - 1);
        close(fd);
        if (n > 0) {
            if (b[0] == 'D' || b[0] == 'd') return 2;
            if (b[0] == 'R' || b[0] == 'r') return 1;
            if (b[0] == 'L' || b[0] == 'l') return -1;
        }
    }
    return g_dex_jump_dir;
}

static void uinput_jump_external(int dir) {
    // Sweep deterministically onto DP-1 regardless of resolution/rotation:
    // dir == 2 (DP-1 below DSI-1 at 0,780): sweep far down (+Y), then step up & right into DP-1 center.
    // dir < 0  (DP-1 on left at 0,0):       sweep far left (-X), then step right into DP-1 center.
    // dir == 1 (DP-1 on right):             sweep far right (+X), then step left into DP-1 center.
    if (dir == 2) {
        for (int i = 0; i < 14; i++) {
            uinput_emit(EV_REL, REL_Y, 200);
            uinput_emit(EV_SYN, SYN_REPORT, 0);
            usleep(3000);
        }
        for (int i = 0; i < 4; i++) {
            uinput_emit(EV_REL, REL_Y, -120);
            uinput_emit(EV_REL, REL_X, 140);
            uinput_emit(EV_SYN, SYN_REPORT, 0);
            usleep(3000);
        }
        return;
    }
    int step = (dir < 0) ? -200 : 200;
    for (int i = 0; i < 14; i++) {
        uinput_emit(EV_REL, REL_X, step);
        uinput_emit(EV_SYN, SYN_REPORT, 0);
        usleep(3000);
    }
    int back = (dir < 0) ? 160 : -160;
    for (int i = 0; i < 4; i++) {
        uinput_emit(EV_REL, REL_X, back);
        uinput_emit(EV_SYN, SYN_REPORT, 0);
        usleep(3000);
    }
}

static bool dex_kbd_forward(const char *cmd) {
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    struct timeval tv = { .tv_sec = 0, .tv_usec = 250000 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "/run/user/12000/oneos-dex-kbd.sock");
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(fd);
        return false;
    }
    char line[2100];
    int n = snprintf(line, sizeof(line), "%s\n", cmd);
    bool ok = (n > 0 && write(fd, line, (size_t)n) == n);
    close(fd);
    return ok;
}

static void uinput_handle_cmd(const char *s) {
    if (!uinput_ensure_open()) return;
    if (s[0] == 'M') {
        int dx = 0, dy = 0;
        if (sscanf(s + 1, "%d %d", &dx, &dy) == 2) {
            if (dx) uinput_emit(EV_REL, REL_X, dx);
            if (dy) uinput_emit(EV_REL, REL_Y, dy);
            if (dx || dy) uinput_emit(EV_SYN, SYN_REPORT, 0);
        }
    } else if (s[0] == 'W') {
        int dy = 0, dx = 0;
        int n = sscanf(s + 1, "%d %d", &dy, &dx);
        if (n >= 1 && dy) uinput_emit(EV_REL, REL_WHEEL, dy);
        if (n >= 2 && dx) uinput_emit(EV_REL, REL_HWHEEL, dx);
        if (n >= 1 && (dy || dx)) uinput_emit(EV_SYN, SYN_REPORT, 0);
    } else if (s[0] == 'B') {
        int btn = 1, st = 0;
        if (sscanf(s + 1, "%d %d", &btn, &st) == 2) {
            uint16_t code = (btn == 2) ? BTN_RIGHT : (btn == 3 ? BTN_MIDDLE : BTN_LEFT);
            uinput_emit(EV_KEY, code, st ? 1 : 0);
            uinput_emit(EV_SYN, SYN_REPORT, 0);
        }
    } else if (s[0] == 'C') {
        int btn = 1;
        sscanf(s + 1, "%d", &btn);
        uint16_t code = (btn == 2) ? BTN_RIGHT : (btn == 3 ? BTN_MIDDLE : BTN_LEFT);
        uinput_emit(EV_KEY, code, 1);
        uinput_emit(EV_SYN, SYN_REPORT, 0);
        usleep(12000);
        uinput_emit(EV_KEY, code, 0);
        uinput_emit(EV_SYN, SYN_REPORT, 0);
    } else if (strncmp(s, "JUMP", 4) == 0) {
        int dir = read_dp_side_dir();
        if (s[4] == ' ') {
            if (s[5] == 'L' || s[5] == 'l') dir = -1;
            else if (s[5] == 'R' || s[5] == 'r') dir = 1;
            else if (s[5] == 'D' || s[5] == 'd') dir = 2;
        }
        g_dex_jump_dir = dir;
        uinput_jump_external(dir);
    } else if (strncmp(s, "GRAB", 4) == 0) {
        int on = 0;
        sscanf(s + 4, "%d", &on);
        atomic_store(&g_dex_grab_want, on != 0);
        write_small_file("/run/x400-hw/dex_grab", on ? "1\n" : "0\n");
    } else if (strncmp(s, "ROT", 3) == 0) {
        int deg = 0;
        if (sscanf(s + 3, "%d", &deg) == 1 && (deg == 0 || deg == 90 || deg == 180 || deg == 270)) {
            int old = atomic_exchange(&g_dex_rot, deg);
            if (old != deg) hwlog("dex-raw: touchpad rotation %d -> %d deg", old, deg);
        }
    } else if (strncmp(s, "SENS", 4) == 0) {
        double v = 2.3;
        if (sscanf(s + 4, "%lf", &v) == 1 && v >= 0.5 && v <= 6.0) g_dex_sens = v;
    } else if (s[0] == 'K' || (s[0] == 'T' && s[1] == ' ')) {
        // Always route DeX keyboard input directly to nested wayland-dex via EIS (oneos-dex-kbd).
        // Never inject into outer /dev/uinput while Touchpad DeX holds focus on DSI-1, which
        // would echo back into Touchpad DeX's own TextInput in an infinite feedback loop.
        (void)dex_kbd_forward(s);
    }
}

static bool recv_exact(int fd, uint8_t *buf, size_t n) {
    size_t got = 0;
    while (got < n && !g_stop) {
        ssize_t r = recv(fd, buf + got, n - got, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        got += (size_t)r;
    }
    return got == n;
}

static void handle_ws_client(int cfd) {
    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    char hdr[2048];
    size_t hlen = 0;
    while (hlen < sizeof(hdr) - 1) {
        struct pollfd pf = { .fd = cfd, .events = POLLIN };
        if (poll(&pf, 1, 2000) <= 0) return;
        ssize_t r = recv(cfd, hdr + hlen, sizeof(hdr) - 1 - hlen, 0);
        if (r <= 0) return;
        hlen += (size_t)r;
        hdr[hlen] = '\0';
        if (strstr(hdr, "\r\n\r\n")) break;
    }
    const char *kp = strcasestr(hdr, "Sec-WebSocket-Key:");
    if (!kp) return;
    kp += 18;
    while (*kp == ' ' || *kp == '\t') kp++;
    char key[128] = "";
    size_t ki = 0;
    while (kp[ki] && kp[ki] != '\r' && kp[ki] != '\n' && ki < sizeof(key) - 1) {
        key[ki] = kp[ki];
        ki++;
    }
    key[ki] = '\0';
    char concat[200];
    snprintf(concat, sizeof(concat), "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", key);
    uint8_t digest[20];
    sha1_compute((const uint8_t *)concat, strlen(concat), digest);
    char accept_b64[64];
    b64_encode(digest, 20, accept_b64);
    char resp[256];
    int rn = snprintf(resp, sizeof(resp),
                      "HTTP/1.1 101 Switching Protocols\r\n"
                      "Upgrade: websocket\r\n"
                      "Connection: Upgrade\r\n"
                      "Sec-WebSocket-Accept: %s\r\n\r\n", accept_b64);
    (void)send(cfd, resp, (size_t)rn, MSG_NOSIGNAL);
    pthread_mutex_lock(&g_uinput_mu);
    bool ui_ok = uinput_ensure_open();
    if (ui_ok && g_dp_connected) {
        usleep(80000);
        uinput_jump_external(read_dp_side_dir());
    }
    pthread_mutex_unlock(&g_uinput_mu);

    while (!g_stop) {
        uint8_t b[2];
        if (!recv_exact(cfd, b, 2)) break;
        uint8_t op = b[0] & 0x0F;
        bool masked = (b[1] & 0x80) != 0;
        uint64_t plen = b[1] & 0x7F;
        if (plen == 126) {
            uint8_t ext[2];
            if (!recv_exact(cfd, ext, 2)) break;
            plen = ((uint64_t)ext[0] << 8) | ext[1];
        } else if (plen == 127) {
            uint8_t ext[8];
            if (!recv_exact(cfd, ext, 8)) break;
            plen = 0;
            for (int i = 0; i < 8; i++) plen = (plen << 8) | ext[i];
        }
        uint8_t mask[4] = {0, 0, 0, 0};
        if (masked && !recv_exact(cfd, mask, 4)) break;
        if (plen > 2048) break;
        uint8_t pay[2049];
        if (plen > 0 && !recv_exact(cfd, pay, (size_t)plen)) break;
        if (masked) for (size_t i = 0; i < plen; i++) pay[i] ^= mask[i & 3];
        pay[plen] = '\0';
        if (op == 0x8) break; // Close
        if (op == 0x9) {      // Ping -> Pong
            uint8_t pong[2] = { 0x8A, 0x00 };
            (void)send(cfd, pong, 2, MSG_NOSIGNAL);
            continue;
        }
        if (op == 0x1 || op == 0x2) {
            pthread_mutex_lock(&g_uinput_mu);
            uinput_handle_cmd((const char *)pay);
            pthread_mutex_unlock(&g_uinput_mu);
        }
    }
}

static int open_sec_touchscreen(int *max_x, int *max_y) {
    *max_x = 4095;
    *max_y = 4095;
    char path[64], name[128];
    int fd = -1;
    for (int i = 0; i < 24; i++) {
        snprintf(path, sizeof(path), "/dev/input/event%d", i);
        int t = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (t < 0) continue;
        memset(name, 0, sizeof(name));
        if (ioctl(t, EVIOCGNAME(sizeof(name) - 1), name) >= 0 && strstr(name, "sec_touchscreen")) {
            fd = t;
            break;
        }
        close(t);
    }
    if (fd < 0) fd = open("/dev/input/event7", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) {
        struct input_absinfo ax, ay;
        if (ioctl(fd, EVIOCGABS(ABS_MT_POSITION_X), &ax) == 0 && ax.maximum > 100) *max_x = ax.maximum;
        if (ioctl(fd, EVIOCGABS(ABS_MT_POSITION_Y), &ay) == 0 && ay.maximum > 100) *max_y = ay.maximum;
    }
    return fd;
}

// Transform raw portrait sec_touchscreen coordinates (rx, ry) into:
//   (nx, ny) in [0..nmax_x] x [0..nmax_y]: visual screen coordinates matching DSI-1 rotation
//   (tx, ty) in [600..9486]: isotropic 1:1 physical-mm virtual touchpad coordinates for libinput
static void dex_map_coords(int rx, int ry, int max_x, int max_y, int rot,
                           int *nx, int *ny, int *nmax_x, int *nmax_y,
                           int *tx, int *ty) {
    if (rx < 0) rx = 0; else if (rx > max_x) rx = max_x;
    if (ry < 0) ry = 0; else if (ry > max_y) ry = max_y;
    int vx, vy, vmx, vmy;
    if (rot == 90) {
        // KScreen left (Qt.InvertedLandscapeOrientation): phone rotated 90° CCW (camera left, physical left edge = bottom)
        vx = ry;
        vy = max_x - rx;
        vmx = max_y;
        vmy = max_x;
    } else if (rot == 180) {
        // KScreen inverted (Qt.InvertedPortraitOrientation): upside down
        vx = max_x - rx;
        vy = max_y - ry;
        vmx = max_x;
        vmy = max_y;
    } else if (rot == 270) {
        // KScreen right (Qt.LandscapeOrientation): phone rotated 90° CW (camera right, physical right edge = bottom)
        vx = max_y - ry;
        vy = rx;
        vmx = max_y;
        vmy = max_x;
    } else {
        // KScreen normal (Qt.PortraitOrientation): upright portrait
        vx = rx;
        vy = ry;
        vmx = max_x;
        vmy = max_y;
    }
    int pad_max = (max_y * 217) / 100;
    int margin = 600;
    int half_pad = (pad_max - max_x) / 2;
    if (half_pad < 0) half_pad = 0;
    *nx = vx;
    *ny = vy;
    *nmax_x = vmx;
    *nmax_y = vmy;
    if (rot == 90 || rot == 270) {
        *tx = margin + (vx * 217) / 100;
        *ty = margin + half_pad + vy;
    } else {
        *tx = margin + half_pad + vx;
        *ty = margin + (vy * 217) / 100;
    }
}

static void *dex_raw_trackpad_thread(void *arg) {
    (void)arg;
    while (!g_stop) {
        if (!atomic_load(&g_dex_grab_want)) {
            usleep(40000);
            continue;
        }
        int max_x = 4095, max_y = 4095;
        int tfd = open_sec_touchscreen(&max_x, &max_y);
        if (tfd < 0) {
            hwlog("dex-raw: failed to open sec_touchscreen: %s", strerror(errno));
            atomic_store(&g_dex_grab_want, false);
            write_small_file("/run/x400-hw/dex_grab", "0\n");
            usleep(200000);
            continue;
        }
        if (ioctl(tfd, EVIOCGRAB, 1) < 0) {
            hwlog("dex-raw: EVIOCGRAB failed: %s", strerror(errno));
            close(tfd);
            atomic_store(&g_dex_grab_want, false);
            write_small_file("/run/x400-hw/dex_grab", "0\n");
            usleep(200000);
            continue;
        }
        atomic_store(&g_dex_grab_active, true);
        hwlog("dex-raw: grabbed sec_touchscreen (%dx%d, rot=%d) — KWin cursor stays 100%% visible!",
              max_x, max_y, atomic_load(&g_dex_rot));

        // Ensure native libinput uinput multitouch touchpad exists (isotropic physical-mm bounds)
        // and immediately jump pointer onto DP-1 so cursor is visible right away
        pthread_mutex_lock(&g_uinput_mu);
        uinput_touchpad_ensure_open(max_x, max_y);
        if (uinput_ensure_open()) {
            uinput_jump_external(read_dp_side_dir());
            uinput_emit(EV_REL, REL_X, 2);
            uinput_emit(EV_SYN, SYN_REPORT, 0);
        }
        pthread_mutex_unlock(&g_uinput_mu);

        // 1:1 Multitouch Protocol B pass-through to KWin's native libinput touchpad driver!
        // - Assigns clean monotonic tracking IDs (1..32767) so ABS_MT_TRACKING_ID is always valid.
        // - Rotates raw sec_touchscreen coordinates live to match DSI-1 orientation (0/90/180/270°).
        // - Bottom 10% [Clic Izq. | Salir | Clic Der.] tracks its own btn_slot independently,
        //   so holding Clic Izq. with thumb while dragging with another finger ALSO works natively!
        // - 100% of upper 90% goes straight to libinput (native tap, double-tap-and-drag, 2-finger scroll!).
        struct { bool active; int raw_tid; int my_tid; int x, y; } sl[10], prev[10];
        memset(sl, 0, sizeof(sl));
        memset(prev, 0, sizeof(prev));
        for (int k = 0; k < 10; k++) { sl[k].raw_tid = -1; sl[k].my_tid = -1; prev[k].raw_tid = -1; prev[k].my_tid = -1; }
        int cur_slot = 0;
        struct input_absinfo slot_info;
        if (ioctl(tfd, EVIOCGABS(ABS_MT_SLOT), &slot_info) == 0 &&
            slot_info.value >= 0 && slot_info.value < 10) {
            cur_slot = slot_info.value;
        }
        int next_tid = 1;
        int prev_pad_cnt = 0;
        int btn_slot = -1;      // which MT slot owns the bottom tactile bar
        int held_zone_btn = 0;  // 1=left, 2=right, 9=exit zone
        int cur_rot = atomic_load(&g_dex_rot);

        while (!g_stop && atomic_load(&g_dex_grab_want)) {
            int want_rot = atomic_load(&g_dex_rot);
            if (want_rot != cur_rot) {
                // Orientation changed mid-grab: lift any active touches cleanly before switching axes
                pthread_mutex_lock(&g_uinput_mu);
                for (int k = 0; k < 10; k++) {
                    if (prev[k].active) {
                        tpad_emit(EV_ABS, ABS_MT_SLOT, k);
                        tpad_emit(EV_ABS, ABS_MT_TRACKING_ID, -1);
                    }
                    prev[k].active = false;
                    prev[k].my_tid = -1;
                    prev[k].raw_tid = -1;
                    if (sl[k].active) {
                        sl[k].my_tid = next_tid;
                        next_tid = (next_tid % 32000) + 1;
                    }
                }
                if (prev_pad_cnt > 0 || held_zone_btn == 1 || held_zone_btn == 2) {
                    tpad_emit(EV_KEY, BTN_TOUCH, 0);
                    tpad_emit(EV_KEY, BTN_TOOL_FINGER, 0);
                    tpad_emit(EV_KEY, BTN_TOOL_DOUBLETAP, 0);
                    tpad_emit(EV_KEY, BTN_TOOL_TRIPLETAP, 0);
                    tpad_emit(EV_KEY, BTN_TOOL_QUADTAP, 0);
                    tpad_emit(EV_KEY, BTN_LEFT, 0);
                    tpad_emit(EV_KEY, BTN_RIGHT, 0);
                }
                tpad_emit(EV_SYN, SYN_REPORT, 0);
                pthread_mutex_unlock(&g_uinput_mu);
                prev_pad_cnt = 0;
                btn_slot = -1;
                held_zone_btn = 0;
                cur_rot = want_rot;
            }
            struct pollfd pf = { .fd = tfd, .events = POLLIN };
            int pr = poll(&pf, 1, 50);
            if (pr <= 0) continue;
            struct input_event evs[64];
            ssize_t r = read(tfd, evs, sizeof(evs));
            if (r <= 0) continue;
            int nev = (int)(r / (ssize_t)sizeof(struct input_event));
            for (int i = 0; i < nev; i++) {
                struct input_event *e = &evs[i];
                if (e->type == EV_ABS) {
                    if (e->code == ABS_MT_SLOT) {
                        if (e->value >= 0 && e->value < 10) cur_slot = e->value;
                    } else if (e->code == ABS_MT_TRACKING_ID) {
                        sl[cur_slot].raw_tid = e->value;
                        if (e->value >= 0) {
                            if (!sl[cur_slot].active) {
                                sl[cur_slot].my_tid = next_tid;
                                next_tid = (next_tid % 32000) + 1;
                            }
                            sl[cur_slot].active = true;
                        } else {
                            sl[cur_slot].active = false;
                            sl[cur_slot].my_tid = -1;
                        }
                    } else if (e->code == ABS_MT_POSITION_X) {
                        sl[cur_slot].x = e->value;
                    } else if (e->code == ABS_MT_POSITION_Y) {
                        sl[cur_slot].y = e->value;
                    }
                } else if (e->type == EV_SYN && e->code == SYN_REPORT) {
                    // Transform all active slots into visual (nx, ny) and isotropic virtual touchpad (tx, ty)
                    int nx[10], ny[10], nmax_x = max_x, nmax_y = max_y, tx[10], ty[10];
                    for (int k = 0; k < 10; k++) {
                        if (sl[k].active) {
                            dex_map_coords(sl[k].x, sl[k].y, max_x, max_y, cur_rot,
                                           &nx[k], &ny[k], &nmax_x, &nmax_y, &tx[k], &ty[k]);
                        } else {
                            nx[k] = ny[k] = tx[k] = ty[k] = 0;
                        }
                    }
                    int bar_y = (nmax_y * 90) / 100;

                    // 1. Detect fresh press on visual bottom 10% tactile bar [Clic Izq. | Salir | Clic Der.]
                    if (btn_slot < 0) {
                        for (int k = 0; k < 10; k++) {
                            if (sl[k].active && !prev[k].active && ny[k] > bar_y) {
                                btn_slot = k;
                                if (nx[k] < nmax_x / 3) {
                                    held_zone_btn = 1;
                                    pthread_mutex_lock(&g_uinput_mu);
                                    tpad_emit(EV_KEY, BTN_LEFT, 1);
                                    tpad_emit(EV_SYN, SYN_REPORT, 0);
                                    pthread_mutex_unlock(&g_uinput_mu);
                                } else if (nx[k] > (nmax_x * 2) / 3) {
                                    held_zone_btn = 2;
                                    pthread_mutex_lock(&g_uinput_mu);
                                    tpad_emit(EV_KEY, BTN_RIGHT, 1);
                                    tpad_emit(EV_SYN, SYN_REPORT, 0);
                                    pthread_mutex_unlock(&g_uinput_mu);
                                } else {
                                    held_zone_btn = 9;
                                }
                                break;
                            }
                        }
                    } else if (!sl[btn_slot].active) {
                        // Bottom bar finger lifted -> release button or exit grab
                        if (held_zone_btn == 1 || held_zone_btn == 2) {
                            uint16_t code = (held_zone_btn == 2) ? BTN_RIGHT : BTN_LEFT;
                            pthread_mutex_lock(&g_uinput_mu);
                            tpad_emit(EV_KEY, code, 0);
                            tpad_emit(EV_SYN, SYN_REPORT, 0);
                            pthread_mutex_unlock(&g_uinput_mu);
                        } else if (held_zone_btn == 9) {
                            atomic_store(&g_dex_grab_want, false);
                            write_small_file("/run/x400-hw/dex_grab", "0\n");
                        }
                        btn_slot = -1;
                        held_zone_btn = 0;
                    }

                    // 2. Forward all non-button touchpad slots 1:1 to libinput (rotated + isotropic)!
                    int pad_cnt = 0, first_s = -1;
                    for (int k = 0; k < 10; k++) {
                        if (k == btn_slot) continue;
                        if (sl[k].active) { pad_cnt++; if (first_s < 0) first_s = k; }
                    }

                    pthread_mutex_lock(&g_uinput_mu);
                    bool any_emit = false;
                    for (int k = 0; k < 10; k++) {
                        if (k == btn_slot) {
                            // Never leak the bottom-bar finger onto the touchpad surface
                            if (prev[k].active) {
                                tpad_emit(EV_ABS, ABS_MT_SLOT, k);
                                tpad_emit(EV_ABS, ABS_MT_TRACKING_ID, -1);
                                any_emit = true;
                            }
                            prev[k].active = false;
                            prev[k].my_tid = -1;
                            prev[k].raw_tid = -1;
                            continue;
                        }
                        bool ch_tid = (sl[k].my_tid != prev[k].my_tid);
                        bool ch_x = sl[k].active && (ch_tid || tx[k] != prev[k].x);
                        bool ch_y = sl[k].active && (ch_tid || ty[k] != prev[k].y);
                        if (ch_tid || ch_x || ch_y) {
                            tpad_emit(EV_ABS, ABS_MT_SLOT, k);
                            if (ch_tid) tpad_emit(EV_ABS, ABS_MT_TRACKING_ID, sl[k].my_tid);
                            if (ch_x)   tpad_emit(EV_ABS, ABS_MT_POSITION_X, tx[k]);
                            if (ch_y)   tpad_emit(EV_ABS, ABS_MT_POSITION_Y, ty[k]);
                            any_emit = true;
                        }
                        prev[k].active = sl[k].active;
                        prev[k].raw_tid = sl[k].raw_tid;
                        prev[k].my_tid = sl[k].my_tid;
                        prev[k].x = tx[k];
                        prev[k].y = ty[k];
                    }
                    if (first_s >= 0 && any_emit) {
                        tpad_emit(EV_ABS, ABS_X, tx[first_s]);
                        tpad_emit(EV_ABS, ABS_Y, ty[first_s]);
                    }
                    if ((pad_cnt > 0) != (prev_pad_cnt > 0)) {
                        tpad_emit(EV_KEY, BTN_TOUCH, pad_cnt > 0 ? 1 : 0);
                        any_emit = true;
                    }
                    if ((pad_cnt == 1) != (prev_pad_cnt == 1)) {
                        tpad_emit(EV_KEY, BTN_TOOL_FINGER, pad_cnt == 1 ? 1 : 0);
                        any_emit = true;
                    }
                    if ((pad_cnt == 2) != (prev_pad_cnt == 2)) {
                        tpad_emit(EV_KEY, BTN_TOOL_DOUBLETAP, pad_cnt == 2 ? 1 : 0);
                        any_emit = true;
                    }
                    if ((pad_cnt == 3) != (prev_pad_cnt == 3)) {
                        tpad_emit(EV_KEY, BTN_TOOL_TRIPLETAP, pad_cnt == 3 ? 1 : 0);
                        any_emit = true;
                    }
                    if ((pad_cnt >= 4) != (prev_pad_cnt >= 4)) {
                        tpad_emit(EV_KEY, BTN_TOOL_QUADTAP, pad_cnt >= 4 ? 1 : 0);
                        any_emit = true;
                    }
                    if (any_emit) tpad_emit(EV_SYN, SYN_REPORT, 0);
                    pthread_mutex_unlock(&g_uinput_mu);
                    prev_pad_cnt = pad_cnt;
                }
            }
        }

        // Cleanly release any active slots & buttons on the virtual libinput touchpad
        pthread_mutex_lock(&g_uinput_mu);
        for (int k = 0; k < 10; k++) {
            if (prev[k].active) {
                tpad_emit(EV_ABS, ABS_MT_SLOT, k);
                tpad_emit(EV_ABS, ABS_MT_TRACKING_ID, -1);
            }
        }
        tpad_emit(EV_KEY, BTN_TOUCH, 0);
        tpad_emit(EV_KEY, BTN_TOOL_FINGER, 0);
        tpad_emit(EV_KEY, BTN_TOOL_DOUBLETAP, 0);
        tpad_emit(EV_KEY, BTN_TOOL_TRIPLETAP, 0);
        tpad_emit(EV_KEY, BTN_TOOL_QUADTAP, 0);
        tpad_emit(EV_KEY, BTN_LEFT, 0);
        tpad_emit(EV_KEY, BTN_RIGHT, 0);
        tpad_emit(EV_SYN, SYN_REPORT, 0);
        pthread_mutex_unlock(&g_uinput_mu);
        ioctl(tfd, EVIOCGRAB, 0);
        close(tfd);
        atomic_store(&g_dex_grab_active, false);
        write_small_file("/run/x400-hw/dex_grab", "0\n");
        hwlog("dex-raw: released sec_touchscreen grab");
    }
    return NULL;
}

static void *ws_client_thread(void *arg) {
    int cfd = (int)(intptr_t)arg;
    handle_ws_client(cfd);
    close(cfd);
    if (atomic_load(&g_dex_grab_want)) {
        atomic_store(&g_dex_grab_want, false);
        write_small_file("/run/x400-hw/dex_grab", "0\n");
    }
    return NULL;
}

static void *dex_pad_thread(void *arg) {
    (void)arg;
    int ls = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (ls < 0) return NULL;
    int one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sa.sin_port = htons(47471);
    if (bind(ls, (struct sockaddr *)&sa, sizeof(sa)) < 0 || listen(ls, 8) < 0) {
        hwlog("dex-pad: bind 127.0.0.1:47471 failed: %s", strerror(errno));
        close(ls);
        return NULL;
    }
    hwlog("dex-pad: WebSocket touchpad bridge listening on ws://127.0.0.1:47471");
    // Pre-create OneOS DeX Pointer + native libinput OneOS DeX Touchpad right at startup (0666 + uevent add)!
    pthread_mutex_lock(&g_uinput_mu);
    uinput_ensure_open();
    {
        int mx = 4095, my = 4095;
        int tfd = open_sec_touchscreen(&mx, &my);
        if (tfd >= 0) close(tfd);
        uinput_touchpad_ensure_open(mx, my);
    }
    pthread_mutex_unlock(&g_uinput_mu);
    while (!g_stop) {
        struct pollfd pf = { .fd = ls, .events = POLLIN };
        if (poll(&pf, 1, 500) <= 0) continue;
        int cfd = accept4(ls, NULL, NULL, SOCK_CLOEXEC);
        if (cfd >= 0) {
            pthread_t th;
            if (pthread_create(&th, NULL, ws_client_thread, (void *)(intptr_t)cfd) == 0)
                pthread_detach(th);
            else
                close(cfd);
        }
    }
    close(ls);
    pthread_mutex_lock(&g_uinput_mu);
    if (g_tpad_fd >= 0) {
        ioctl(g_tpad_fd, UI_DEV_DESTROY);
        close(g_tpad_fd);
        g_tpad_fd = -1;
    }
    if (g_uinput_fd >= 0) {
        ioctl(g_uinput_fd, UI_DEV_DESTROY);
        close(g_uinput_fd);
        g_uinput_fd = -1;
    }
    pthread_mutex_unlock(&g_uinput_mu);
    return NULL;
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

    /* Restore saved Dolby Atmos mode if the user previously chose one */
    {
        char db[32] = "";
        int df = open("/home/x400/.config/oneos-dolby.conf", O_RDONLY | O_CLOEXEC);
        if (df >= 0) {
            ssize_t n = read(df, db, sizeof(db) - 1);
            close(df);
            if (n > 0) {
                db[n] = '\0';
                const char *m = dolby_normalize(db);
                if (m) {
                    dolby_set_mode(m, false);
                    hwlog("dolby: restored saved mode '%s'", m);
                }
            }
        }
    }

    int r = sd_bus_open_system(&g_bus);
    if (r < 0) {
        hwlog("FATAL: sd_bus_open_system: %s", strerror(-r));
        return 1;
    }

    sd_bus_slot *hw_slot = NULL, *gm_slot = NULL, *noc_slot = NULL;
    sd_bus_slot *l1m_slot = NULL, *l1seat_slot = NULL, *l1sess_slot = NULL, *l1usr_slot = NULL;
    sd_bus_slot *fpm_slot = NULL, *fpd_slot = NULL;
    sd_bus_add_object_vtable(g_bus, &hw_slot, "/org/oneos/Hardware", "org.oneos.Hardware", g_hw_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &gm_slot, "/org/freedesktop/GeoClue2/Manager",
                             "org.freedesktop.GeoClue2.Manager", g_gm_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &l1m_slot, "/org/freedesktop/login1",
                             "org.freedesktop.login1.Manager", g_l1_mgr_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &l1seat_slot, "/org/freedesktop/login1/seat/seat0",
                             "org.freedesktop.login1.Seat", g_l1_seat_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &l1sess_slot, "/org/freedesktop/login1/session/c1",
                             "org.freedesktop.login1.Session", g_l1_sess_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &l1usr_slot, "/org/freedesktop/login1/user/_12000",
                             "org.freedesktop.login1.User", g_l1_user_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &fpm_slot, "/net/reactivated/Fprint/Manager",
                             "net.reactivated.Fprint.Manager", g_fp_mgr_vtable, NULL);
    sd_bus_add_object_vtable(g_bus, &fpd_slot, "/net/reactivated/Fprint/Device/0",
                             "net.reactivated.Fprint.Device", g_fp_dev_vtable, NULL);
    sd_bus_match_signal(g_bus, &noc_slot, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                        "org.freedesktop.DBus", "NameOwnerChanged", on_name_owner_changed, NULL);

    r = sd_bus_request_name(g_bus, "org.oneos.Hardware", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) hwlog("warn: request_name org.oneos.Hardware: %s", strerror(-r));
    r = sd_bus_request_name(g_bus, "org.freedesktop.GeoClue2", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) hwlog("warn: request_name org.freedesktop.GeoClue2: %s", strerror(-r));
    r = sd_bus_request_name(g_bus, "org.freedesktop.login1", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) hwlog("warn: request_name org.freedesktop.login1: %s", strerror(-r));
    r = sd_bus_request_name(g_bus, "net.reactivated.Fprint", SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) hwlog("warn: request_name net.reactivated.Fprint: %s", strerror(-r));
    hwlog("serving org.oneos.Hardware + GeoClue2 + login1 + Fprint on system D-Bus");
    ab_load_config();
    write_small_file("/run/x400-hw/screen_off", "0\n");
    write_small_file("/run/x400-hw/internal_off", "0\n");
    write_small_file("/run/x400-hw/dex_grab", "0\n");
    wakelock_sync();
    {
        char rep[256];
        hw_cmd(g_ab_enabled ? "LIGHT_ENABLE 1" : "LIGHT_ENABLE 0", rep, sizeof(rep), 1000);
        double init_lux = -1.0;
        if (g_ab_enabled && hw_cmd("SENSOR_STATUS", rep, sizeof(rep), 1000) && json_dbl(rep, "light_lux", &init_lux) && init_lux >= 0.0) {
            char lb[32];
            snprintf(lb, sizeof(lb), "%.1f\n", init_lux);
            write_small_file("/run/x400-hw/light_lux", lb);
            ab_on_lux(init_lux, true);
        }
        int64_t fp_cnt = 0;
        if (hw_cmd("FP_STATUS", rep, sizeof(rep), 2000)) json_i64(rep, "enrolled", &fp_cnt);
        char fb[16];
        snprintf(fb, sizeof(fb), "%lld\n", (long long)fp_cnt);
        write_small_file("/run/x400-hw/fp_enrolled", fb);
    }
    hwlog("auto-brightness=%s max_bl=%d", g_ab_enabled ? "ON" : "OFF", g_ab_max_bl);
    pthread_t dex_thr, dex_raw_thr;
    if (pthread_create(&dex_thr, NULL, dex_pad_thread, NULL) == 0) pthread_detach(dex_thr);
    if (pthread_create(&dex_raw_thr, NULL, dex_raw_trackpad_thread, NULL) == 0) pthread_detach(dex_raw_thr);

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
        check_dp_hotplug();
        fp_poll_result();
        // If PowerDevil turned DRM DPMS off on AC/USB idle (sustained On -> Off for >= 2s, ignoring mode-switch blips),
        // sync state & lock silently AFTER screen is already off.
        bool dpms_off = dsi_panel_is_dpms_off();
        if (!dpms_off) {
            g_dpms_was_on = true;
            g_dpms_off_streak = 0;
        } else if (g_dpms_was_on && !g_effective_blanked && !g_internal_only_blanked &&
                   !g_dp_connected && !g_earpiece_active && time(NULL) >= g_wakelock_until) {
            g_dpms_off_streak++;
            if (g_dpms_off_streak >= 8) {
                g_dpms_was_on = false;
                g_dpms_off_streak = 0;
                g_power_blanked = true;
                g_pending_lock_after_blank = true;
                apply_screen_blank_state();
            }
        } else {
            g_dpms_off_streak = 0;
        }
        if (g_lock_blank_at > 0 && !g_effective_blanked && g_sess_locked &&
            !g_dp_connected && !g_earpiece_active && time(NULL) >= g_lock_blank_at) {
            g_lock_blank_at = 0;
            g_power_blanked = true;
            g_pending_lock_after_blank = false;
            apply_screen_blank_state();
        }
        wakelock_sync();
        if (g_gnss_running) {
            time_t now = time(NULL);
            bool fresh_gnss = g_loc.valid && g_loc.is_gnss && (now - g_last_gnss_fix_ts) < 12;
            if (!fresh_gnss && (g_last_wps_ts == 0 || (now - g_last_wps_ts) >= 15)) {
                g_last_wps_ts = now;
                try_network_location_fallback();
            }
        }
    }

    if (g_internal_only_blanked) {
        set_internal_only_blank(false);
    }
    if (g_effective_blanked) {
        g_power_blanked = false;
        g_prox_blanked = false;
        apply_screen_blank_state();
    }
    wakelock_set(false);
    if (g_gnss_running) { char rep[128]; hw_cmd("GNSS_STOP", rep, sizeof(rep), 1000); }
    hw_close();
    if (noc_slot) sd_bus_slot_unref(noc_slot);
    if (fpd_slot) sd_bus_slot_unref(fpd_slot);
    if (fpm_slot) sd_bus_slot_unref(fpm_slot);
    if (l1usr_slot) sd_bus_slot_unref(l1usr_slot);
    if (l1sess_slot) sd_bus_slot_unref(l1sess_slot);
    if (l1seat_slot) sd_bus_slot_unref(l1seat_slot);
    if (l1m_slot) sd_bus_slot_unref(l1m_slot);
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

static int run_internal_screen_cli(const char *action) {
    if (strcmp(action, "status") == 0) return run_sysbus_bool_prop("InternalScreenOff");
    if (strcmp(action, "toggle") == 0) return run_sysbus_bool_call("ToggleInternalScreenOff", false, 0);
    int off = (strcmp(action, "off") == 0 || strcmp(action, "1") == 0) ? 1 : 0;
    return run_sysbus_bool_call("SetInternalScreenOff", true, off);
}

static int run_dolby_cli(const char *action) {
    if (strcmp(action, "status") == 0) {
        puts(dolby_read_mode());
        return 0;
    }
    const char *m = dolby_set_mode(action, true);
    puts(m);
    return 0;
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
    bool mode_pwr_toggle = false, mode_sleep = false, mode_wake = false, mode_return_oneui = false;
    bool mode_fp_status = false;
    int fp_auth_sec = 0;
    const char *torch_act = NULL;
    const char *ab_act = NULL;
    const char *nfc_act = NULL;
    const char *int_scr_act = NULL;
    const char *dolby_act = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc)
            snprintf(g_sock_path, sizeof(g_sock_path), "%.107s", argv[++i]);
        else if (strcmp(argv[i], "--system") == 0) mode_sys = true;
        else if (strcmp(argv[i], "--haptics") == 0) mode_hap = true;
        else if (strcmp(argv[i], "--torch") == 0 && i + 1 < argc) torch_act = argv[++i];
        else if (strcmp(argv[i], "--autobrightness") == 0 && i + 1 < argc) ab_act = argv[++i];
        else if (strcmp(argv[i], "--nfc") == 0 && i + 1 < argc) nfc_act = argv[++i];
        else if (strcmp(argv[i], "--internal-screen") == 0 && i + 1 < argc) int_scr_act = argv[++i];
        else if (strcmp(argv[i], "--dolby") == 0 && i + 1 < argc) dolby_act = argv[++i];
        else if (strcmp(argv[i], "--fp-status") == 0) mode_fp_status = true;
        else if (strcmp(argv[i], "--fp-auth") == 0) {
            fp_auth_sec = 10;
            if (i + 1 < argc && isdigit((unsigned char)argv[i + 1][0])) fp_auth_sec = atoi(argv[++i]);
        }
        else if (strcmp(argv[i], "--power-toggle") == 0) mode_pwr_toggle = true;
        else if (strcmp(argv[i], "--sleep") == 0) mode_sleep = true;
        else if (strcmp(argv[i], "--wake") == 0) mode_wake = true;
        else if (strcmp(argv[i], "--return-oneui") == 0) mode_return_oneui = true;
    }

    if (torch_act)         return run_torch_cli(torch_act);
    if (ab_act)            return run_ab_cli(ab_act);
    if (nfc_act)           return run_nfc_cli(nfc_act);
    if (int_scr_act)       return run_internal_screen_cli(int_scr_act);
    if (dolby_act)         return run_dolby_cli(dolby_act);
    if (mode_fp_status)    return run_raw_hw_cli("FP_STATUS", 3000);
    if (fp_auth_sec > 0) {
        char cmd[32];
        snprintf(cmd, sizeof(cmd), "FP_AUTH %d", fp_auth_sec);
        return run_raw_hw_cli(cmd, (fp_auth_sec + 3) * 1000);
    }
    if (mode_pwr_toggle)   return run_sysbus_bool_call("TogglePowerSleep", false, 0);
    if (mode_sleep)        return run_sysbus_bool_call("SetPowerSleep", true, 1);
    if (mode_wake)         return run_sysbus_bool_call("WakeScreen", false, 0);
    if (mode_return_oneui) {
        if (run_sysbus_bool_call("ReturnToOneUI", false, 0) == 0) return 0;
        return run_raw_hw_cli("RETURN_TO_ONEUI", 2000);
    }
    if (mode_sys)        return run_system_daemon();
    if (mode_hap)        return run_haptics_daemon();

    fprintf(stderr, "usage: oneos-hwd [--socket <path>] --system | --haptics | --torch <on|off|toggle|status> | --autobrightness <on|off|toggle|status> | --nfc <on|off|toggle|status> | --fp-status | --fp-auth [sec] | --power-toggle | --sleep | --wake\n");
    return 2;
}
