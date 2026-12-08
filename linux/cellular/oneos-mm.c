// OneOS Linux: Guest-side org.freedesktop.ModemManager1 D-Bus daemon (oneos-mm).
// Bridges Android host oneos_ril (/run/x400-radio/ril.sock) to native Linux
// NetworkManager (libnm-device-plugin-wwan), mmcli, ModemManagerQt, and Plasma Mobile
// (status bar signal/4G/5G indicator, Mobile Data quick toggle, kcm_cellular_network, SMS).
//
// Exposes:
//   /org/freedesktop/ModemManager1               (ObjectManager + ModemManager1)
//   /org/freedesktop/ModemManager1/Modem/{0,1}   (Modem, Modem3gpp, Modem.Simple, Modem.Messaging, Modem.Voice)
//   /org/freedesktop/ModemManager1/SIM/{0,1}     (Sim)
//   /org/freedesktop/ModemManager1/Bearer/{0,1}  (Bearer)
//   /org/freedesktop/ModemManager1/SMS/<id>      (Sms)
//   /org/freedesktop/ModemManager1/Call/<id>     (Call)
//
// Build: cross-compiled by linux/common/build-guest-bins.sh with -lsystemd.

#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <systemd/sd-bus.h>
#include <time.h>
#include <unistd.h>

#define NUM_SLOTS 2
#define MAX_SMS   64
#define MAX_CALLS 8

#define MM_PATH_ROOT   "/org/freedesktop/ModemManager1"
#define MM_IFACE_ROOT  "org.freedesktop.ModemManager1"
#define MM_IFACE_MODEM "org.freedesktop.ModemManager1.Modem"
#define MM_IFACE_3GPP  "org.freedesktop.ModemManager1.Modem.Modem3gpp"
#define MM_IFACE_SIMPL "org.freedesktop.ModemManager1.Modem.Simple"
#define MM_IFACE_MSG   "org.freedesktop.ModemManager1.Modem.Messaging"
#define MM_IFACE_VOICE "org.freedesktop.ModemManager1.Modem.Voice"
#define MM_IFACE_SIM   "org.freedesktop.ModemManager1.Sim"
#define MM_IFACE_BRR   "org.freedesktop.ModemManager1.Bearer"
#define MM_IFACE_SMS   "org.freedesktop.ModemManager1.Sms"
#define MM_IFACE_CALL  "org.freedesktop.ModemManager1.Call"

// ModemManager enum constants (verified against ModemManager-enums.h 1.24.2)
enum {
    MM_CAP_GSM_UMTS = 1u << 2,
    MM_CAP_LTE      = 1u << 3,
    MM_CAP_5GNR     = 1u << 6,

    MM_STATE_DISABLED   = 3,
    MM_STATE_ENABLED    = 6,
    MM_STATE_SEARCHING  = 7,
    MM_STATE_REGISTERED = 8,
    MM_STATE_CONNECTING = 10,
    MM_STATE_CONNECTED  = 11,

    MM_POWER_OFF = 1,
    MM_POWER_LOW = 2,
    MM_POWER_ON  = 3,

    MM_LOCK_NONE = 1,

    MM_PORT_NET = 2,
    MM_PORT_AT  = 3,
    MM_PORT_QMI = 6,

    MM_TECH_UNKNOWN   = 0,
    MM_TECH_GSM       = 1u << 1,
    MM_TECH_GPRS      = 1u << 3,
    MM_TECH_EDGE      = 1u << 4,
    MM_TECH_UMTS      = 1u << 5,
    MM_TECH_HSDPA     = 1u << 6,
    MM_TECH_HSUPA     = 1u << 7,
    MM_TECH_HSPA      = 1u << 8,
    MM_TECH_HSPA_PLUS = 1u << 9,
    MM_TECH_LTE       = 1u << 14,
    MM_TECH_5GNR      = 1u << 15,

    MM_MODE_2G = 1u << 1,
    MM_MODE_3G = 1u << 2,
    MM_MODE_4G = 1u << 3,
    MM_MODE_5G = 1u << 4,

    MM_IP_METHOD_UNKNOWN = 0,
    MM_IP_METHOD_STATIC  = 2,

    MM_IP_FAMILY_IPV4   = 1u << 0,
    MM_IP_FAMILY_IPV6   = 1u << 1,
    MM_IP_FAMILY_IPV4V6 = 1u << 2,

    MM_BEARER_TYPE_DEFAULT = 1,

    MM_SIM_TYPE_PHYSICAL = 1,
    MM_SIM_TYPE_ESIM     = 2,
    MM_ESIM_UNKNOWN      = 0,
    MM_ESIM_WITH_PROF    = 2,
    MM_REMOVABLE         = 1,
    MM_NOT_REMOVABLE     = 2,

    MM_SMS_STATE_STORED   = 1,
    MM_SMS_STATE_RECEIVED = 3,
    MM_SMS_STATE_SENT     = 5,
    MM_SMS_PDU_DELIVER    = 1,
    MM_SMS_PDU_SUBMIT     = 2,
    MM_SMS_STORAGE_ME     = 2,

    MM_CALL_STATE_UNKNOWN     = 0,
    MM_CALL_STATE_DIALING     = 1,
    MM_CALL_STATE_RINGING_OUT = 2,
    MM_CALL_STATE_RINGING_IN  = 3,
    MM_CALL_STATE_ACTIVE      = 4,
    MM_CALL_STATE_HELD        = 5,
    MM_CALL_STATE_WAITING     = 6,
    MM_CALL_STATE_TERMINATED  = 7,

    MM_CALL_REASON_UNKNOWN          = 0,
    MM_CALL_REASON_OUTGOING_STARTED = 1,
    MM_CALL_REASON_INCOMING_NEW     = 2,
    MM_CALL_REASON_ACCEPTED         = 3,
    MM_CALL_REASON_TERMINATED       = 4,
    MM_CALL_REASON_REFUSED_OR_BUSY  = 5,
    MM_CALL_REASON_ERROR            = 6,

    MM_CALL_DIR_UNKNOWN  = 0,
    MM_CALL_DIR_INCOMING = 1,
    MM_CALL_DIR_OUTGOING = 2,
};

typedef struct {
    bool used;
    uint32_t id;
    int slot;
    int gsm_index;
    char path[96];
    int32_t state;
    int32_t state_reason;
    int32_t direction;
    char number[64];
    sd_bus_slot *vtable_slot;
} CallObj;

typedef struct {
    bool used;
    uint32_t id;
    int slot;
    char path[96];
    uint32_t state;
    uint32_t pdu_type;
    char number[64];
    char text[1024];
    char timestamp[40];
    uint32_t msg_ref;
    sd_bus_slot *vtable_slot;
} SmsObj;

typedef struct {
    int idx; // 0 or 1
    bool registered_dbus;
    bool sim_registered_dbus;
    bool bearer_registered_dbus;
    bool enabled;

    char modem_path[96];
    char sim_path[96];
    char bearer_path[96];
    char primary_port[32];
    char device_id[64];

    // Live state from oneos_ril
    bool sim_present;
    bool is_esim;
    char imei[32];
    char iccid[40];
    char eid[64];
    char imsi[32];
    char op_name[64];
    char op_code[16];
    int data_reg;
    int data_rat;
    int voice_reg;
    int voice_rat;
    uint32_t signal_pct;
    int rsrp;

    // Active bearer state
    bool bearer_active;
    int cid;
    char apn[128];
    char user[64];
    char pass[64];
    bool allow_roaming;
    uint32_t ip_type;
    char ifname[32];

    char ip4_addr[64];
    uint32_t ip4_prefix;
    char ip4_gw[64];
    char ip4_dns[3][64];
    int ip4_ndns;
    uint32_t mtu_v4;

    char ip6_addr[80];
    uint32_t ip6_prefix;
    char ip6_gw[80];
    char ip6_dns[3][80];
    int ip6_ndns;
    uint32_t mtu_v6;

    int32_t last_state;

    sd_bus_slot *modem_vt;
    sd_bus_slot *gpp_vt;
    sd_bus_slot *simple_vt;
    sd_bus_slot *msg_vt;
    sd_bus_slot *voice_vt;
    sd_bus_slot *sim_vt;
    sd_bus_slot *bearer_vt;
    bool is_esim_hint;
    char label_hint[64];
    bool volte_reg;
    char own_number[32];
} ModemSlot;

static volatile sig_atomic_t g_stop = 0;
static sd_bus *g_bus = NULL;
static int g_ril_fd = -1;
static char g_sock_path[256] = "/run/x400-radio/ril.sock";
static int g_volte_fd = -1;
static char g_volte_sock_path[256] = "/run/x400-radio/volte.sock";
static ModemSlot g_slots[NUM_SLOTS];
static SmsObj g_sms[MAX_SMS];
static uint32_t g_next_sms_id = 1;
static CallObj g_calls[MAX_CALLS];
static uint32_t g_next_call_id = 1;

static void on_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

static void mmlog(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    fprintf(stderr, "%02d:%02d:%02d oneos-mm: ", tm.tm_hour, tm.tm_min, tm.tm_sec);
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    fflush(stderr);
    va_end(ap);
}

// Read persistent user SIM routing preferences from /home/x400/.config/oneos-sim.conf:
//   data_slot=0|1, voice_slot=-1|0|1 (-1 = ask in Calls), sms_slot=0|1
static int read_sim_pref(const char *key, int def_val) {
    FILE *f = fopen("/home/x400/.config/oneos-sim.conf", "r");
    if (!f) f = fopen("/etc/oneos-sim.conf", "r");
    if (!f) return def_val;
    char line[128];
    size_t klen = strlen(key);
    int val = def_val;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, key, klen) == 0 && line[klen] == '=') {
            val = atoi(line + klen + 1);
            break;
        }
    }
    fclose(f);
    return val;
}

// ---- Minimal safe JSON helpers for oneos_ril's flat JSON-lines protocol ----

static const char *json_find_key(const char *obj, const char *key) {
    char pat[80];
    snprintf(pat, sizeof(pat), "\"%s\":", key);
    const char *p = strstr(obj, pat);
    if (!p) return NULL;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t') p++;
    return p;
}

static bool json_get_str(const char *obj, const char *key, char *out, size_t out_sz) {
    out[0] = '\0';
    const char *p = json_find_key(obj, key);
    if (!p || *p != '"') return false;
    p++;
    size_t n = 0;
    while (*p && *p != '"') {
        if (*p == '\\' && p[1]) {
            p++;
            char c = *p++;
            if (c == 'n') c = '\n';
            else if (c == 'r') c = '\r';
            else if (c == 't') c = '\t';
            if (n + 1 < out_sz) out[n++] = c;
        } else {
            if (n + 1 < out_sz) out[n++] = *p;
            p++;
        }
    }
    out[n] = '\0';
    return true;
}

static bool json_get_int(const char *obj, const char *key, int *out) {
    const char *p = json_find_key(obj, key);
    if (!p) return false;
    if (*p != '-' && !isdigit((unsigned char)*p)) return false;
    *out = atoi(p);
    return true;
}

static bool json_get_bool(const char *obj, const char *key, bool *out) {
    const char *p = json_find_key(obj, key);
    if (!p) return false;
    if (strncmp(p, "true", 4) == 0) { *out = true; return true; }
    if (strncmp(p, "false", 5) == 0) { *out = false; return true; }
    return false;
}

static int json_get_str_array(const char *obj, const char *key, char out[][80], int max_items) {
    const char *p = json_find_key(obj, key);
    if (!p || *p != '[') return 0;
    p++;
    int count = 0;
    while (*p && *p != ']' && count < max_items) {
        while (*p && *p != '"' && *p != ']') p++;
        if (*p != '"') break;
        p++;
        size_t n = 0;
        while (*p && *p != '"') {
            if (*p == '\\' && p[1]) p++;
            if (n + 1 < 80) out[count][n++] = *p;
            p++;
        }
        out[count][n] = '\0';
        if (*p == '"') p++;
        count++;
    }
    return count;
}

// ---- GSM 03.40 SMS PDU decode (deliver) & encode (submit) ----

static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static size_t hex_decode(const char *hex, uint8_t *out, size_t max_len) {
    size_t n = 0;
    while (hex[0] && hex[1] && n < max_len) {
        int hi = hex_val(hex[0]), lo = hex_val(hex[1]);
        if (hi < 0 || lo < 0) break;
        out[n++] = (uint8_t)((hi << 4) | lo);
        hex += 2;
    }
    return n;
}

static void decode_semi_octet(const uint8_t *b, int ndigits, char *out, size_t out_sz) {
    size_t pos = 0;
    for (int i = 0; i < (ndigits + 1) / 2 && pos + 2 < out_sz; i++) {
        uint8_t lo = b[i] & 0x0f;
        uint8_t hi = (b[i] >> 4) & 0x0f;
        if (lo <= 9) out[pos++] = (char)('0' + lo);
        else if (lo == 0x0a) out[pos++] = '*';
        else if (lo == 0x0b) out[pos++] = '#';
        if (hi <= 9 && (int)pos < ndigits) out[pos++] = (char)('0' + hi);
        else if (hi == 0x0a) out[pos++] = '*';
        else if (hi == 0x0b) out[pos++] = '#';
    }
    out[pos] = '\0';
}

static void decode_gsm7(const uint8_t *ud, size_t ud_bytes, int septets, int skip_bits,
                        char *out, size_t out_sz) {
    size_t pos = 0;
    for (int i = 0; i < septets && pos + 1 < out_sz; i++) {
        int bit = i * 7 + skip_bits;
        int bi = bit / 8;
        int bo = bit % 8;
        if ((size_t)bi >= ud_bytes) break;
        uint8_t c = (uint8_t)((ud[bi] >> bo) & 0x7f);
        if (bo > 1 && (size_t)(bi + 1) < ud_bytes)
            c |= (uint8_t)((ud[bi + 1] << (8 - bo)) & 0x7f);
        if (c == 0x00) c = '@';
        else if (c == 0x02) c = '$';
        else if (c < 0x20 && c != '\n' && c != '\r') c = ' ';
        out[pos++] = (char)c;
    }
    out[pos] = '\0';
}

static void decode_ucs2(const uint8_t *ud, size_t len, char *out, size_t out_sz) {
    size_t pos = 0;
    for (size_t i = 0; i + 1 < len && pos + 4 < out_sz; i += 2) {
        uint16_t cp = (uint16_t)((ud[i] << 8) | ud[i + 1]);
        if (cp < 0x80) {
            out[pos++] = (char)cp;
        } else if (cp < 0x800) {
            out[pos++] = (char)(0xc0 | (cp >> 6));
            out[pos++] = (char)(0x80 | (cp & 0x3f));
        } else {
            out[pos++] = (char)(0xe0 | (cp >> 12));
            out[pos++] = (char)(0x80 | ((cp >> 6) & 0x3f));
            out[pos++] = (char)(0x80 | (cp & 0x3f));
        }
    }
    out[pos] = '\0';
}

static void decode_sms_deliver_pdu(const char *hex_pdu, char *number, size_t num_sz,
                                   char *text, size_t txt_sz, char *ts, size_t ts_sz) {
    number[0] = text[0] = ts[0] = '\0';
    uint8_t pdu[512];
    size_t len = hex_decode(hex_pdu, pdu, sizeof(pdu));
    if (len < 10) return;

    size_t off = 0;
    uint8_t smsc_len = pdu[off++];
    if (off + smsc_len >= len) return;
    off += smsc_len;

    uint8_t first = pdu[off++];
    bool has_udhi = (first & 0x40) != 0;
    if (off + 2 >= len) return;

    uint8_t oa_len = pdu[off++]; // digits (or semi-octets)
    uint8_t oa_toa = pdu[off++];
    size_t oa_bytes = (oa_len + 1) / 2;
    if (off + oa_bytes + 9 >= len) return;

    if ((oa_toa & 0x70) == 0x50) {
        // Alphanumeric sender ID (GSM-7 packed)
        int septets = (oa_len * 4) / 7;
        decode_gsm7(pdu + off, oa_bytes, septets, 0, number, num_sz);
    } else {
        size_t pre = 0;
        if (oa_toa == 0x91 && num_sz > 2) { number[0] = '+'; pre = 1; }
        decode_semi_octet(pdu + off, oa_len, number + pre, num_sz - pre);
    }
    off += oa_bytes;

    off++; // PID
    uint8_t dcs = pdu[off++];
    // 7-byte SCTS (YYMMDDHHMMSS+TZ, swapped nibbles)
    if (off + 7 < len) {
        int yy = (pdu[off] & 0xf) * 10 + (pdu[off] >> 4);
        int mo = (pdu[off + 1] & 0xf) * 10 + (pdu[off + 1] >> 4);
        int dd = (pdu[off + 2] & 0xf) * 10 + (pdu[off + 2] >> 4);
        int hh = (pdu[off + 3] & 0xf) * 10 + (pdu[off + 3] >> 4);
        int mi = (pdu[off + 4] & 0xf) * 10 + (pdu[off + 4] >> 4);
        int ss = (pdu[off + 5] & 0xf) * 10 + (pdu[off + 5] >> 4);
        snprintf(ts, ts_sz, "20%02d-%02d-%02dT%02d:%02d:%02dZ", yy, mo, dd, hh, mi, ss);
    }
    off += 7;
    if (off >= len) return;

    uint8_t udl = pdu[off++];
    const uint8_t *ud = pdu + off;
    size_t ud_rem = len - off;

    int udh_bytes = 0;
    if (has_udhi && ud_rem > 0) {
        udh_bytes = 1 + ud[0];
        if ((size_t)udh_bytes > ud_rem) udh_bytes = 0;
    }

    bool is_ucs2 = ((dcs & 0x0c) == 0x08);
    if (is_ucs2) {
        size_t pay_len = (udl > (size_t)udh_bytes) ? (udl - (size_t)udh_bytes) : 0;
        if (pay_len > ud_rem - (size_t)udh_bytes) pay_len = ud_rem - (size_t)udh_bytes;
        decode_ucs2(ud + udh_bytes, pay_len, text, txt_sz);
    } else {
        int skip_septets = udh_bytes ? ((udh_bytes * 8 + 6) / 7) : 0;
        int skip_bits = skip_septets * 7;
        int text_septets = (udl > skip_septets) ? (udl - skip_septets) : 0;
        decode_gsm7(ud, ud_rem, text_septets, skip_bits, text, txt_sz);
    }
}

static bool encode_sms_submit_pdu(const char *number, const char *text, char *hex_out, size_t hex_sz) {
    uint8_t pdu[300];
    size_t off = 0;
    pdu[off++] = 0x11; // SMS-SUBMIT + relative VP
    pdu[off++] = 0x00; // TP-MR

    bool intl = (number[0] == '+');
    const char *digits = intl ? number + 1 : number;
    char clean[40];
    size_t dn = 0;
    for (size_t i = 0; digits[i] && dn + 1 < sizeof(clean); i++) {
        if (isdigit((unsigned char)digits[i])) clean[dn++] = digits[i];
    }
    if (dn == 0) return false;
    clean[dn] = '\0';

    pdu[off++] = (uint8_t)dn;
    pdu[off++] = intl ? 0x91 : 0x81;
    for (size_t i = 0; i < dn; i += 2) {
        uint8_t lo = (uint8_t)(clean[i] - '0');
        uint8_t hi = (i + 1 < dn) ? (uint8_t)(clean[i + 1] - '0') : 0x0f;
        pdu[off++] = (uint8_t)((hi << 4) | lo);
    }

    pdu[off++] = 0x00; // TP-PID

    // Check if pure ASCII (GSM-7) or needs UCS-2 (Spanish accents, emoji, etc.)
    bool need_ucs2 = false;
    for (const unsigned char *s = (const unsigned char *)text; *s; s++) {
        if (*s >= 0x80) { need_ucs2 = true; break; }
    }

    if (!need_ucs2) {
        pdu[off++] = 0x00; // DCS = GSM-7
        pdu[off++] = 0xAA; // VP = 4 days
        size_t slen = strlen(text);
        if (slen > 160) slen = 160;
        pdu[off++] = (uint8_t)slen;
        size_t packed = (slen * 7 + 7) / 8;
        memset(pdu + off, 0, packed);
        for (size_t i = 0; i < slen; i++) {
            uint8_t c = (uint8_t)(text[i] & 0x7f);
            size_t bit = i * 7;
            size_t bi = bit / 8;
            size_t bo = bit % 8;
            pdu[off + bi] |= (uint8_t)(c << bo);
            if (bo > 1) pdu[off + bi + 1] |= (uint8_t)(c >> (8 - bo));
        }
        off += packed;
    } else {
        pdu[off++] = 0x08; // DCS = UCS-2
        pdu[off++] = 0xAA; // VP = 4 days
        uint8_t u16[140];
        size_t ulen = 0;
        const unsigned char *s = (const unsigned char *)text;
        while (*s && ulen + 2 <= sizeof(u16)) {
            uint32_t cp = 0;
            if (*s < 0x80) { cp = *s++; }
            else if ((*s & 0xe0) == 0xc0 && s[1]) { cp = ((*s & 0x1f) << 6) | (s[1] & 0x3f); s += 2; }
            else if ((*s & 0xf0) == 0xe0 && s[1] && s[2]) {
                cp = ((*s & 0x0f) << 12) | ((s[1] & 0x3f) << 6) | (s[2] & 0x3f); s += 3;
            } else { cp = '?'; s++; }
            u16[ulen++] = (uint8_t)((cp >> 8) & 0xff);
            u16[ulen++] = (uint8_t)(cp & 0xff);
        }
        pdu[off++] = (uint8_t)ulen;
        memcpy(pdu + off, u16, ulen);
        off += ulen;
    }

    static const char *H = "0123456789ABCDEF";
    if (off * 2 + 1 > hex_sz) return false;
    for (size_t i = 0; i < off; i++) {
        hex_out[i * 2]     = H[pdu[i] >> 4];
        hex_out[i * 2 + 1] = H[pdu[i] & 0x0f];
    }
    hex_out[off * 2] = '\0';
    return true;
}

// ---- udev marker helper so NetworkManager recognizes rmnet_data* immediately ----

static void seed_udev_netdev(const char *ifname) {
    if (!ifname || !ifname[0]) return;
    char sys_path[128];
    snprintf(sys_path, sizeof(sys_path), "/sys/class/net/%s/ifindex", ifname);
    FILE *f = fopen(sys_path, "r");
    if (!f) return;
    int idx = 0;
    if (fscanf(f, "%d", &idx) != 1 || idx <= 0) { fclose(f); return; }
    fclose(f);

    mkdir("/run/udev", 0755);
    mkdir("/run/udev/data", 0755);
    char udev_path[96];
    snprintf(udev_path, sizeof(udev_path), "/run/udev/data/n%d", idx);
    FILE *u = fopen(udev_path, "w");
    if (!u) return;
    fprintf(u, "I:%lld\nE:INTERFACE=%s\nG:oneos\n", (long long)time(NULL) * 1000000LL, ifname);
    fclose(u);
}

// ---- Access tech & state helpers ----

static uint32_t android_rat_to_mm_tech(int rat) {
    switch (rat) {
        case 1:  return MM_TECH_GPRS;
        case 2:  return MM_TECH_EDGE;
        case 3:  return MM_TECH_UMTS;
        case 9:  return MM_TECH_HSDPA;
        case 10: return MM_TECH_HSUPA;
        case 11: return MM_TECH_HSPA;
        case 14: return MM_TECH_LTE;
        case 15: return MM_TECH_HSPA_PLUS;
        case 16: return MM_TECH_GSM;
        case 19: return MM_TECH_LTE; // LTE_CA
        case 20: return MM_TECH_5GNR;
        default: return MM_TECH_UNKNOWN;
    }
}

static uint32_t android_reg_to_mm_3gpp(int reg) {
    // Android RegState matches 3GPP TS 27.007 values directly:
    // 0=NOT_REG, 1=HOME, 2=SEARCHING, 3=DENIED, 4=UNKNOWN, 5=ROAMING
    if (reg >= 0 && reg <= 5) return (uint32_t)reg;
    return 0;
}

static int32_t compute_modem_state(const ModemSlot *m) {
    if (!m->enabled) return MM_STATE_DISABLED;
    if (m->bearer_active && m->ifname[0]) return MM_STATE_CONNECTED;
    int reg = (m->data_reg == 1 || m->data_reg == 5) ? m->data_reg : m->voice_reg;
    if (reg == 1 || reg == 5) return MM_STATE_REGISTERED;
    if (reg == 2) return MM_STATE_SEARCHING;
    return MM_STATE_ENABLED;
}

static void split_cidr(const char *cidr, char *addr_out, size_t addr_sz, uint32_t *prefix_out, uint32_t def_prefix) {
    const char *slash = strchr(cidr, '/');
    if (slash) {
        size_t len = (size_t)(slash - cidr);
        if (len >= addr_sz) len = addr_sz - 1;
        memcpy(addr_out, cidr, len);
        addr_out[len] = '\0';
        *prefix_out = (uint32_t)atoi(slash + 1);
    } else {
        snprintf(addr_out, addr_sz, "%s", cidr);
        *prefix_out = def_prefix;
    }
}

static void parse_slot_json(ModemSlot *m, const char *j) {
    bool sim_present = false, is_esim = false, data_active = false;
    int data_reg = 0, data_rat = 0, voice_reg = 0, voice_rat = 0, sig = 0, rsrp = 0, cid = -1;
    int mtu4 = 1500, mtu6 = 1500;

    if (json_get_bool(j, "sim_present", &sim_present)) m->sim_present = sim_present;
    if (json_get_bool(j, "is_esim", &is_esim)) m->is_esim = is_esim || m->is_esim_hint;

    char tmp[128];
    if (json_get_str(j, "imei", tmp, sizeof(tmp)) && tmp[0]) snprintf(m->imei, sizeof(m->imei), "%.31s", tmp);
    if (json_get_str(j, "iccid", tmp, sizeof(tmp)) && tmp[0]) snprintf(m->iccid, sizeof(m->iccid), "%.39s", tmp);
    if (json_get_str(j, "eid", tmp, sizeof(tmp)) && tmp[0]) snprintf(m->eid, sizeof(m->eid), "%.63s", tmp);
    if (json_get_str(j, "imsi", tmp, sizeof(tmp)) && tmp[0]) snprintf(m->imsi, sizeof(m->imsi), "%.31s", tmp);
    if (json_get_str(j, "operator_name", tmp, sizeof(tmp))) snprintf(m->op_name, sizeof(m->op_name), "%.63s", tmp);
    if (json_get_str(j, "operator_code", tmp, sizeof(tmp))) snprintf(m->op_code, sizeof(m->op_code), "%.15s", tmp);

    if (json_get_int(j, "data_reg", &data_reg)) m->data_reg = data_reg;
    if (json_get_int(j, "data_rat", &data_rat)) m->data_rat = data_rat;
    if (json_get_int(j, "voice_reg", &voice_reg)) m->voice_reg = voice_reg;
    if (json_get_int(j, "voice_rat", &voice_rat)) m->voice_rat = voice_rat;
    if (json_get_int(j, "signal_pct", &sig) && sig >= 0) m->signal_pct = (uint32_t)sig;
    if (json_get_int(j, "rsrp", &rsrp)) m->rsrp = rsrp;

    if (json_get_bool(j, "data_active", &data_active)) m->bearer_active = data_active;
    if (json_get_int(j, "cid", &cid)) m->cid = cid;
    if (json_get_str(j, "ifname", tmp, sizeof(tmp))) snprintf(m->ifname, sizeof(m->ifname), "%.31s", tmp);
    if (json_get_int(j, "mtu_v4", &mtu4) && mtu4 > 0) m->mtu_v4 = (uint32_t)mtu4;
    if (json_get_int(j, "mtu_v6", &mtu6) && mtu6 > 0) m->mtu_v6 = (uint32_t)mtu6;

    // Parse addresses / gateways / dnses into IPv4 and IPv6 slots
    m->ip4_addr[0] = m->ip4_gw[0] = m->ip6_addr[0] = m->ip6_gw[0] = '\0';
    m->ip4_prefix = 32; m->ip6_prefix = 64;
    m->ip4_ndns = 0; m->ip6_ndns = 0;

    char arr[8][80];
    int n = json_get_str_array(j, "addresses", arr, 8);
    for (int i = 0; i < n; i++) {
        if (strchr(arr[i], ':')) {
            if (!m->ip6_addr[0]) split_cidr(arr[i], m->ip6_addr, sizeof(m->ip6_addr), &m->ip6_prefix, 64);
        } else {
            if (!m->ip4_addr[0]) split_cidr(arr[i], m->ip4_addr, sizeof(m->ip4_addr), &m->ip4_prefix, 32);
        }
    }
    n = json_get_str_array(j, "gateways", arr, 8);
    for (int i = 0; i < n; i++) {
        if (strchr(arr[i], ':')) {
            if (!m->ip6_gw[0]) snprintf(m->ip6_gw, sizeof(m->ip6_gw), "%.79s", arr[i]);
        } else {
            if (!m->ip4_gw[0]) snprintf(m->ip4_gw, sizeof(m->ip4_gw), "%.63s", arr[i]);
        }
    }
    n = json_get_str_array(j, "dnses", arr, 8);
    for (int i = 0; i < n; i++) {
        if (strchr(arr[i], ':')) {
            if (m->ip6_ndns < 3) snprintf(m->ip6_dns[m->ip6_ndns++], 80, "%.79s", arr[i]);
        } else {
            if (m->ip4_ndns < 3) snprintf(m->ip4_dns[m->ip4_ndns++], 64, "%.63s", arr[i]);
        }
    }

    if (m->bearer_active && m->ifname[0])
        seed_udev_netdev(m->ifname);
}

// ---- RIL socket client (synchronous command + async event handling) ----

static void handle_ril_event(const char *line);

static bool ril_connect(void) {
    if (g_ril_fd >= 0) return true;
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
    g_ril_fd = fd;
    mmlog("connected to %s", g_sock_path);
    return true;
}

static void ril_close(void) {
    if (g_ril_fd >= 0) {
        close(g_ril_fd);
        g_ril_fd = -1;
    }
}

static char g_rx_buf[16384];
static size_t g_rx_len = 0;

static bool ril_read_line(char *out, size_t out_sz, int timeout_ms) {
    while (1) {
        char *nl = memchr(g_rx_buf, '\n', g_rx_len);
        if (nl) {
            size_t len = (size_t)(nl - g_rx_buf);
            size_t copy = len < out_sz - 1 ? len : out_sz - 1;
            memcpy(out, g_rx_buf, copy);
            out[copy] = '\0';
            if (copy > 0 && out[copy - 1] == '\r') out[copy - 1] = '\0';
            size_t rem = g_rx_len - (len + 1);
            if (rem > 0) memmove(g_rx_buf, nl + 1, rem);
            g_rx_len = rem;
            return true;
        }
        if (g_ril_fd < 0) return false;
        struct pollfd pf = { .fd = g_ril_fd, .events = POLLIN };
        int pr = poll(&pf, 1, timeout_ms);
        if (pr <= 0) return false;
        if (g_rx_len >= sizeof(g_rx_buf) - 1) g_rx_len = 0;
        ssize_t r = recv(g_ril_fd, g_rx_buf + g_rx_len, sizeof(g_rx_buf) - 1 - g_rx_len, 0);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            ril_close();
            g_rx_len = 0;
            return false;
        }
        g_rx_len += (size_t)r;
    }
}

static bool ril_request(const char *cmd, char *reply, size_t reply_sz, int timeout_ms) {
    if (!ril_connect()) return false;
    char line[1024];
    int n = snprintf(line, sizeof(line), "%s\n", cmd);
    if (n <= 0 || (size_t)n >= sizeof(line)) return false;
    size_t sent = 0;
    while (sent < (size_t)n) {
        ssize_t w = send(g_ril_fd, line + sent, (size_t)n - sent, MSG_NOSIGNAL);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            ril_close();
            return false;
        }
        sent += (size_t)w;
    }

    // Read lines until we get the non-event reply (dispatch any interleaved push events)
    for (int tries = 0; tries < 16; tries++) {
        if (!ril_read_line(reply, reply_sz, timeout_ms)) return false;
        if (strstr(reply, "\"event\":")) {
            handle_ril_event(reply);
            continue;
        }
        return true;
    }
    return false;
}

// ---- Optional native VoLTE daemon (oneos-volted) client ----

static char g_vrx_buf[8192];
static size_t g_vrx_len = 0;

static void volte_close(void) {
    if (g_volte_fd >= 0) {
        close(g_volte_fd);
        g_volte_fd = -1;
    }
    g_vrx_len = 0;
    for (int i = 0; i < NUM_SLOTS; i++) g_slots[i].volte_reg = false;
}

static bool volte_connect(void) {
    if (g_volte_fd >= 0) return true;
    if (!g_volte_sock_path[0]) return false;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%.107s", g_volte_sock_path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        close(fd);
        return false;
    }
    g_volte_fd = fd;
    mmlog("connected to VoLTE daemon %s", g_volte_sock_path);
    return true;
}

static bool volte_read_line(char *out, size_t out_sz, int timeout_ms) {
    while (1) {
        char *nl = memchr(g_vrx_buf, '\n', g_vrx_len);
        if (nl) {
            size_t len = (size_t)(nl - g_vrx_buf);
            size_t copy = len < out_sz - 1 ? len : out_sz - 1;
            memcpy(out, g_vrx_buf, copy);
            out[copy] = '\0';
            if (copy > 0 && out[copy - 1] == '\r') out[copy - 1] = '\0';
            size_t rem = g_vrx_len - (len + 1);
            if (rem > 0) memmove(g_vrx_buf, nl + 1, rem);
            g_vrx_len = rem;
            return true;
        }
        if (g_volte_fd < 0) return false;
        struct pollfd pf = { .fd = g_volte_fd, .events = POLLIN };
        int pr = poll(&pf, 1, timeout_ms);
        if (pr <= 0) return false;
        if (g_vrx_len >= sizeof(g_vrx_buf) - 1) g_vrx_len = 0;
        ssize_t r = recv(g_volte_fd, g_vrx_buf + g_vrx_len, sizeof(g_vrx_buf) - 1 - g_vrx_len, 0);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            volte_close();
            return false;
        }
        g_vrx_len += (size_t)r;
    }
}

static bool volte_request(const char *cmd, char *reply, size_t reply_sz, int timeout_ms) {
    if (!volte_connect()) return false;
    char line[1024];
    int n = snprintf(line, sizeof(line), "%s\n", cmd);
    if (n <= 0 || (size_t)n >= sizeof(line)) return false;
    size_t sent = 0;
    while (sent < (size_t)n) {
        ssize_t w = send(g_volte_fd, line + sent, (size_t)n - sent, MSG_NOSIGNAL);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            volte_close();
            return false;
        }
        sent += (size_t)w;
    }
    for (int tries = 0; tries < 16; tries++) {
        if (!volte_read_line(reply, reply_sz, timeout_ms)) return false;
        if (strstr(reply, "\"event\":")) {
            handle_ril_event(reply);
            continue;
        }
        return true;
    }
    return false;
}

static bool voice_request(int slot, const char *cmd, char *reply, size_t reply_sz, int timeout_ms) {
    if (slot >= 0 && slot < NUM_SLOTS && g_slots[slot].volte_reg && g_volte_fd >= 0) {
        if (volte_request(cmd, reply, reply_sz, timeout_ms)) return true;
    }
    return ril_request(cmd, reply, reply_sz, timeout_ms);
}

// ---- D-Bus notification helpers ----

static void emit_modem_state_update(ModemSlot *m, uint32_t reason) {
    if (!g_bus || !m->registered_dbus) return;
    int32_t ns = compute_modem_state(m);
    if (ns != m->last_state) {
        int32_t old = m->last_state;
        m->last_state = ns;
        sd_bus_emit_signal(g_bus, m->modem_path, MM_IFACE_MODEM, "StateChanged", "iiu", old, ns, reason);
        sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MODEM,
                                       "State", "Bearers", "AccessTechnologies", "SignalQuality", NULL);
    } else {
        sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MODEM,
                                       "AccessTechnologies", "SignalQuality", "Bearers", NULL);
    }
    sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_3GPP,
                                   "RegistrationState", "OperatorCode", "OperatorName", NULL);
}

static void emit_bearer_update(ModemSlot *m) {
    if (!g_bus || !m->bearer_registered_dbus) return;
    sd_bus_emit_properties_changed(g_bus, m->bearer_path, MM_IFACE_BRR,
                                   "Interface", "Connected", "Ip4Config", "Ip6Config", "Properties", NULL);
}

// Forward declarations for vtables
static void register_sms_dbus(SmsObj *sms);
static void register_call_dbus(CallObj *call);
static void register_slot_dbus(ModemSlot *m);

static void refresh_all_slots(void) {
    char resp[8192];
    if (!ril_request("STATUS", resp, sizeof(resp), 4000)) return;
    // Split {"slots":[{...slot0...},{...slot1...}]}
    const char *s0 = strstr(resp, "\"slot\":0");
    const char *s1 = strstr(resp, "\"slot\":1");
    if (s0) {
        while (s0 > resp && *s0 != '{') s0--;
        size_t len = s1 ? (size_t)(s1 - s0) : strlen(s0);
        char buf[4096];
        if (len >= sizeof(buf)) len = sizeof(buf) - 1;
        memcpy(buf, s0, len);
        buf[len] = '\0';
        parse_slot_json(&g_slots[0], buf);
        if (g_slots[0].sim_present) register_slot_dbus(&g_slots[0]);
        emit_modem_state_update(&g_slots[0], 0);
    }
    if (s1) {
        while (s1 > resp && *s1 != '{') s1--;
        parse_slot_json(&g_slots[1], s1);
        if (g_slots[1].sim_present) register_slot_dbus(&g_slots[1]);
        emit_modem_state_update(&g_slots[1], 0);
    }
}

static SmsObj *alloc_sms(int slot, uint32_t state, uint32_t pdu_type,
                         const char *number, const char *text, const char *ts) {
    SmsObj *s = NULL;
    for (int i = 0; i < MAX_SMS; i++) {
        if (!g_sms[i].used) { s = &g_sms[i]; break; }
    }
    if (!s) return NULL;
    memset(s, 0, sizeof(*s));
    s->used = true;
    s->id = g_next_sms_id++;
    s->slot = slot;
    snprintf(s->path, sizeof(s->path), "/org/freedesktop/ModemManager1/SMS/%u", s->id);
    s->state = state;
    s->pdu_type = pdu_type;
    snprintf(s->number, sizeof(s->number), "%s", number ? number : "");
    snprintf(s->text, sizeof(s->text), "%s", text ? text : "");
    if (ts && ts[0]) {
        snprintf(s->timestamp, sizeof(s->timestamp), "%s", ts);
    } else {
        time_t now = time(NULL);
        struct tm tm;
        gmtime_r(&now, &tm);
        snprintf(s->timestamp, sizeof(s->timestamp), "%04d-%02d-%02dT%02d:%02d:%02dZ",
                 tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec);
    }
    register_sms_dbus(s);
    return s;
}

static int32_t android_call_state_to_mm(int st) {
    switch (st) {
        case 0: return MM_CALL_STATE_ACTIVE;
        case 1: return MM_CALL_STATE_HELD;
        case 2: return MM_CALL_STATE_DIALING;
        case 3: return MM_CALL_STATE_RINGING_OUT;
        case 4: return MM_CALL_STATE_RINGING_IN;
        case 5: return MM_CALL_STATE_WAITING;
        default: return MM_CALL_STATE_UNKNOWN;
    }
}

static void set_call_state(CallObj *c, int32_t new_state, uint32_t reason) {
    if (!c || c->state == new_state) return;
    int32_t old = c->state;
    c->state = new_state;
    c->state_reason = (int32_t)reason;
    if (g_bus && c->vtable_slot) {
        sd_bus_emit_signal(g_bus, c->path, MM_IFACE_CALL, "StateChanged", "iiu", old, new_state, reason);
        sd_bus_emit_properties_changed(g_bus, c->path, MM_IFACE_CALL, "State", "StateReason", NULL);
    }
}

static CallObj *alloc_call(int slot, int gsm_index, int32_t state, int32_t reason,
                           int32_t dir, const char *number) {
    CallObj *c = NULL;
    for (int i = 0; i < MAX_CALLS; i++) {
        if (!g_calls[i].used) { c = &g_calls[i]; break; }
    }
    if (!c) {
        for (int i = 0; i < MAX_CALLS; i++) {
            if (g_calls[i].used && g_calls[i].state == MM_CALL_STATE_TERMINATED) {
                ModemSlot *om = &g_slots[g_calls[i].slot];
                if (g_calls[i].vtable_slot) {
                    sd_bus_slot_unref(g_calls[i].vtable_slot);
                    g_calls[i].vtable_slot = NULL;
                }
                if (g_bus && om->registered_dbus) {
                    sd_bus_emit_properties_changed(g_bus, om->modem_path, MM_IFACE_VOICE, "Calls", NULL);
                    sd_bus_emit_signal(g_bus, om->modem_path, MM_IFACE_VOICE, "CallDeleted", "o", g_calls[i].path);
                }
                g_calls[i].used = false;
                c = &g_calls[i];
                break;
            }
        }
    }
    if (!c) return NULL;
    memset(c, 0, sizeof(*c));
    c->used = true;
    c->id = g_next_call_id++;
    c->slot = slot;
    c->gsm_index = gsm_index;
    snprintf(c->path, sizeof(c->path), "/org/freedesktop/ModemManager1/Call/%u", c->id);
    c->state = state;
    c->state_reason = reason;
    c->direction = dir;
    snprintf(c->number, sizeof(c->number), "%.63s", number ? number : "");
    register_call_dbus(c);
    if (g_bus && slot >= 0 && slot < NUM_SLOTS && g_slots[slot].registered_dbus) {
        // Emit PropertiesChanged("Calls") BEFORE CallAdded so libmm-glib's cached Calls
        // property already contains the new call when CallsMMOrigin's call-added handler runs!
        sd_bus_emit_properties_changed(g_bus, g_slots[slot].modem_path, MM_IFACE_VOICE, "Calls", NULL);
        sd_bus_emit_signal(g_bus, g_slots[slot].modem_path, MM_IFACE_VOICE, "CallAdded", "o", c->path);
    }
    return c;
}

static void trigger_screen_wake(void) {
    if (!g_bus) return;
    sd_bus_call_method_async(g_bus, NULL, "org.oneos.Hardware", "/org/oneos/Hardware",
                             "org.oneos.Hardware", "WakeScreen", NULL, NULL, "");
}

static void sync_calls_from_json(int slot, const char *line) {
    const char *p = json_find_key(line, "calls");
    if (!p || *p != '[') return;
    p++;

    bool seen[MAX_CALLS];
    memset(seen, 0, sizeof(seen));

    while (*p && *p != ']') {
        while (*p && *p != '{' && *p != ']') p++;
        if (*p != '{') break;
        const char *end = strchr(p, '}');
        if (!end) break;
        size_t len = (size_t)(end - p + 1);
        char obj[256];
        if (len >= sizeof(obj)) len = sizeof(obj) - 1;
        memcpy(obj, p, len);
        obj[len] = '\0';
        p = end + 1;

        int idx = 0, st = 0;
        bool mt = false;
        char num[64] = "";
        json_get_int(obj, "index", &idx);
        json_get_int(obj, "state", &st);
        json_get_bool(obj, "mt", &mt);
        json_get_str(obj, "number", num, sizeof(num));
        int32_t mm_st = android_call_state_to_mm(st);

        int match = -1;
        for (int i = 0; i < MAX_CALLS; i++) {
            if (g_calls[i].used && g_calls[i].slot == slot && g_calls[i].gsm_index == idx && idx > 0) {
                match = i;
                break;
            }
        }
        if (match < 0 && !mt) {
            for (int i = 0; i < MAX_CALLS; i++) {
                if (g_calls[i].used && g_calls[i].slot == slot && g_calls[i].gsm_index == 0 &&
                    g_calls[i].direction == MM_CALL_DIR_OUTGOING &&
                    g_calls[i].state != MM_CALL_STATE_TERMINATED) {
                    g_calls[i].gsm_index = idx;
                    match = i;
                    break;
                }
            }
        }
        if (match >= 0) {
            seen[match] = true;
            if (!g_calls[match].number[0] && num[0]) {
                snprintf(g_calls[match].number, sizeof(g_calls[match].number), "%.63s", num);
                if (g_bus && g_calls[match].vtable_slot)
                    sd_bus_emit_properties_changed(g_bus, g_calls[match].path, MM_IFACE_CALL, "Number", NULL);
            }
            uint32_t reason = (mm_st == MM_CALL_STATE_ACTIVE) ? MM_CALL_REASON_ACCEPTED : MM_CALL_REASON_UNKNOWN;
            set_call_state(&g_calls[match], mm_st, reason);
        } else {
            int32_t dir = mt ? MM_CALL_DIR_INCOMING : MM_CALL_DIR_OUTGOING;
            int32_t reason = mt ? MM_CALL_REASON_INCOMING_NEW : MM_CALL_REASON_OUTGOING_STARTED;
            CallObj *nc = alloc_call(slot, idx, mm_st, reason, dir, num);
            if (nc) {
                ptrdiff_t ci = nc - g_calls;
                if (ci >= 0 && ci < MAX_CALLS) seen[ci] = true;
                mmlog("slot%d %s call idx=%d num='%s' state=%d",
                      slot + 1, mt ? "incoming" : "outgoing", idx, num, mm_st);
                if (mt) trigger_screen_wake();
            }
        }
    }

    for (int i = 0; i < MAX_CALLS; i++) {
        if (g_calls[i].used && g_calls[i].slot == slot && !seen[i] &&
            g_calls[i].state != MM_CALL_STATE_TERMINATED &&
            (g_calls[i].gsm_index > 0 || g_calls[i].state != MM_CALL_STATE_UNKNOWN)) {
            set_call_state(&g_calls[i], MM_CALL_STATE_TERMINATED, MM_CALL_REASON_TERMINATED);
            mmlog("slot%d call %s terminated", slot + 1, g_calls[i].path);
        }
    }
}

static void handle_ril_event(const char *line) {
    char ev[32];
    int slot = 0;
    if (!json_get_str(line, "event", ev, sizeof(ev))) return;
    json_get_int(line, "slot", &slot);
    if (slot < 0 || slot >= NUM_SLOTS) return;
    ModemSlot *m = &g_slots[slot];

    if (strcmp(ev, "signal") == 0) {
        int pct = 0, rsrp = 0;
        if (json_get_int(line, "signal_pct", &pct) && pct >= 0) m->signal_pct = (uint32_t)pct;
        if (json_get_int(line, "rsrp", &rsrp)) m->rsrp = rsrp;
        if (g_bus && m->registered_dbus) {
            sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MODEM, "SignalQuality", NULL);
        }
    } else if (strcmp(ev, "network_changed") == 0) {
        // Trigger a quick refresh on next main loop tick (avoid recursive ril_request inside ril_request)
        mmlog("slot%d network_changed", slot + 1);
    } else if (strcmp(ev, "data_changed") == 0) {
        bool active = false;
        char ifn[32] = "";
        json_get_bool(line, "active", &active);
        json_get_str(line, "ifname", ifn, sizeof(ifn));
        if (!active && m->bearer_active) {
            m->bearer_active = false;
            m->ifname[0] = '\0';
            emit_bearer_update(m);
            emit_modem_state_update(m, 0);
        }
    } else if (strcmp(ev, "sms") == 0) {
        char pdu[1024];
        if (json_get_str(line, "pdu", pdu, sizeof(pdu)) && pdu[0]) {
            char num[64], txt[1024], ts[40];
            decode_sms_deliver_pdu(pdu, num, sizeof(num), txt, sizeof(txt), ts, sizeof(ts));
            mmlog("slot%d inbound SMS from %s: %s", slot + 1, num, txt);
            SmsObj *s = alloc_sms(slot, MM_SMS_STATE_RECEIVED, MM_SMS_PDU_DELIVER, num, txt, ts);
            if (s && g_bus && m->registered_dbus) {
                sd_bus_emit_signal(g_bus, m->modem_path, MM_IFACE_MSG, "Added", "ob", s->path, 1);
                sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MSG, "Messages", NULL);
            }
            trigger_screen_wake();
        }
    } else if (strcmp(ev, "calls") == 0) {
        sync_calls_from_json(slot, line);
    } else if (strcmp(ev, "volte_state") == 0) {
        bool reg = false;
        char num[32] = "";
        json_get_bool(line, "registered", &reg);
        json_get_str(line, "number", num, sizeof(num));
        m->volte_reg = reg;
        if (num[0]) snprintf(m->own_number, sizeof(m->own_number), "%.31s", num);
        mmlog("slot%d VoLTE %s (number='%s')", slot + 1, reg ? "REGISTERED" : "offline", m->own_number);
        if (g_bus && m->registered_dbus && m->own_number[0])
            sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MODEM, "OwnNumbers", NULL);
    }
}

// ---- Root org.freedesktop.ModemManager1 vtable ----

static int root_noop(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "");
}

static int root_scan(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    refresh_all_slots();
    return sd_bus_reply_method_return(msg, "");
}

static int root_prop_version(sd_bus *bus, const char *path, const char *iface, const char *prop,
                             sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)ud; (void)err;
    return sd_bus_message_append(reply, "s", "1.24.2");
}

static const sd_bus_vtable g_root_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("ScanDevices",       "",      "", root_scan, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetLogging",        "s",     "", root_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ReportKernelEvent", "a{sv}", "", root_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("InhibitDevice",     "sb",    "", root_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("Version", "s", root_prop_version, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

// ---- Helper: connect/disconnect data call for a ModemSlot ----

static bool parse_connect_props(sd_bus_message *msg, ModemSlot *m) {
    int r = sd_bus_message_enter_container(msg, 'a', "{sv}");
    if (r < 0) return false;
    // Defaults if caller omits optional fields
    m->apn[0] = '\0';
    m->user[0] = '\0';
    m->pass[0] = '\0';
    m->allow_roaming = true;
    m->ip_type = MM_IP_FAMILY_IPV4V6;

    while ((r = sd_bus_message_enter_container(msg, 'e', "sv")) > 0) {
        const char *key = NULL;
        const char *contents = NULL;
        char type = 0;
        if (sd_bus_message_read(msg, "s", &key) < 0) break;
        if (sd_bus_message_peek_type(msg, &type, &contents) < 0 || type != 'v') {
            sd_bus_message_skip(msg, NULL);
            sd_bus_message_exit_container(msg);
            continue;
        }
        sd_bus_message_enter_container(msg, 'v', contents);
        if (strcmp(key, "apn") == 0 && strcmp(contents, "s") == 0) {
            const char *v = NULL;
            if (sd_bus_message_read(msg, "s", &v) >= 0 && v) snprintf(m->apn, sizeof(m->apn), "%s", v);
        } else if (strcmp(key, "user") == 0 && strcmp(contents, "s") == 0) {
            const char *v = NULL;
            if (sd_bus_message_read(msg, "s", &v) >= 0 && v) snprintf(m->user, sizeof(m->user), "%s", v);
        } else if (strcmp(key, "password") == 0 && strcmp(contents, "s") == 0) {
            const char *v = NULL;
            if (sd_bus_message_read(msg, "s", &v) >= 0 && v) snprintf(m->pass, sizeof(m->pass), "%s", v);
        } else if (strcmp(key, "allow-roaming") == 0 && strcmp(contents, "b") == 0) {
            int b = 1;
            if (sd_bus_message_read(msg, "b", &b) >= 0) m->allow_roaming = (b != 0);
        } else if (strcmp(key, "ip-type") == 0 && strcmp(contents, "u") == 0) {
            uint32_t u = MM_IP_FAMILY_IPV4V6;
            if (sd_bus_message_read(msg, "u", &u) >= 0) m->ip_type = u;
        } else {
            sd_bus_message_skip(msg, contents);
        }
        sd_bus_message_exit_container(msg);
        sd_bus_message_exit_container(msg);
    }
    sd_bus_message_exit_container(msg);
    return true;
}

static bool modem_do_connect(ModemSlot *m, sd_bus_error *err) {
    // Convert MMBearerIpFamily -> Android PdpProtocolType (0=IP, 1=IPV6, 2=IPV4V6)
    int proto = 2;
    if (m->ip_type == MM_IP_FAMILY_IPV4) proto = 0;
    else if (m->ip_type == MM_IP_FAMILY_IPV6) proto = 1;

    char cmd[512];
    snprintf(cmd, sizeof(cmd), "DATA_UP %d %s %s %s %d %d",
             m->idx,
             m->apn[0] ? m->apn : "-",
             m->user[0] ? m->user : "-",
             m->pass[0] ? m->pass : "-",
             m->allow_roaming ? 1 : 0,
             proto);
    mmlog("slot%d Connect: apn='%s' user='%s' roaming=%d proto=%d",
         m->idx + 1, m->apn, m->user, m->allow_roaming ? 1 : 0, proto);

    char resp[4096];
    if (!ril_request(cmd, resp, sizeof(resp), 20000)) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "RIL socket timeout");
        return false;
    }
    bool ok = false;
    json_get_bool(resp, "ok", &ok);
    const char *st = strstr(resp, "\"slot\":");
    if (st) parse_slot_json(m, st);

    if (!ok || !m->bearer_active || !m->ifname[0]) {
        int code = -1;
        json_get_int(resp, "error", &code);
        mmlog("slot%d Connect failed (err=%d): %s", m->idx + 1, code, resp);
        sd_bus_error_setf(err, "org.freedesktop.ModemManager1.Error.Core.Failed",
                          "setupDataCall failed (code=%d)", code);
        return false;
    }

    seed_udev_netdev(m->ifname);
    emit_bearer_update(m);
    emit_modem_state_update(m, 1);
    mmlog("slot%d Connected: if=%s ip4=%s/%u gw4=%s ip6=%s/%u mtu=%u",
         m->idx + 1, m->ifname, m->ip4_addr, m->ip4_prefix, m->ip4_gw, m->ip6_addr, m->ip6_prefix, m->mtu_v4);
    return true;
}

static bool modem_do_disconnect(ModemSlot *m) {
    if (!m->bearer_active && m->cid < 0) return true;
    char cmd[64];
    snprintf(cmd, sizeof(cmd), "DATA_DOWN %d %d", m->idx, m->cid);
    char resp[1024];
    ril_request(cmd, resp, sizeof(resp), 12000);
    m->bearer_active = false;
    m->cid = -1;
    m->ifname[0] = '\0';
    m->ip4_addr[0] = m->ip4_gw[0] = m->ip6_addr[0] = m->ip6_gw[0] = '\0';
    m->ip4_ndns = m->ip6_ndns = 0;
    emit_bearer_update(m);
    emit_modem_state_update(m, 1);
    mmlog("slot%d Disconnected", m->idx + 1);
    return true;
}

// ---- org.freedesktop.ModemManager1.Modem vtable ----

static int modem_enable(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    int en = 1;
    int r = sd_bus_message_read(msg, "b", &en);
    if (r < 0) return r;
    m->enabled = (en != 0);
    if (!m->enabled && m->bearer_active) modem_do_disconnect(m);
    emit_modem_state_update(m, 1);
    return sd_bus_reply_method_return(msg, "");
}

static int modem_list_bearers(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "o");
    if (m->bearer_registered_dbus) sd_bus_message_append(rep, "o", m->bearer_path);
    sd_bus_message_close_container(rep);
    r = sd_bus_send(NULL, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int modem_create_bearer(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    parse_connect_props(msg, m);
    emit_bearer_update(m);
    return sd_bus_reply_method_return(msg, "o", m->bearer_path);
}

static int modem_delete_bearer(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    const char *p = NULL;
    sd_bus_message_read(msg, "o", &p);
    if (m->bearer_active) modem_do_disconnect(m);
    return sd_bus_reply_method_return(msg, "");
}

static int modem_noop(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "");
}

static int modem_get_cell_info(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "aa{sv}", 0);
}

static int modem_command(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "s", "");
}

static int modem_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                          sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    ModemSlot *m = ud;

    if (strcmp(prop, "Sim") == 0)
        return sd_bus_message_append(reply, "o", m->sim_present ? m->sim_path : "/");
    if (strcmp(prop, "SimSlots") == 0) {
        sd_bus_message_open_container(reply, 'a', "o");
        if (m->sim_present) sd_bus_message_append(reply, "o", m->sim_path);
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "PrimarySimSlot") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)1);
    if (strcmp(prop, "Bearers") == 0) {
        sd_bus_message_open_container(reply, 'a', "o");
        if (m->bearer_registered_dbus) sd_bus_message_append(reply, "o", m->bearer_path);
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "SupportedCapabilities") == 0) {
        uint32_t cap = MM_CAP_GSM_UMTS | MM_CAP_LTE | MM_CAP_5GNR;
        return sd_bus_message_append(reply, "au", 1, cap);
    }
    if (strcmp(prop, "CurrentCapabilities") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)(MM_CAP_GSM_UMTS | MM_CAP_LTE | MM_CAP_5GNR));
    if (strcmp(prop, "MaxBearers") == 0 || strcmp(prop, "MaxActiveBearers") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)1);
    if (strcmp(prop, "MaxActiveMultiplexedBearers") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)0);
    if (strcmp(prop, "Manufacturer") == 0)
        return sd_bus_message_append(reply, "s", "Qualcomm");
    if (strcmp(prop, "Model") == 0) {
        char mdl[96];
        const char *tag = (m->idx == 0) ? "SIM 1" : (m->is_esim ? "eSIM 2" : "SIM 2");
        const char *lbl = m->label_hint[0] ? m->label_hint : (m->op_name[0] ? m->op_name : "Red móvil");
        snprintf(mdl, sizeof(mdl), "%s · %s", tag, lbl);
        return sd_bus_message_append(reply, "s", mdl);
    }
    if (strcmp(prop, "Revision") == 0)
        return sd_bus_message_append(reply, "s", "OneOS-RIL-AIDL-V3");
    if (strcmp(prop, "CarrierConfiguration") == 0)
        return sd_bus_message_append(reply, "s", m->op_name);
    if (strcmp(prop, "CarrierConfigurationRevision") == 0 || strcmp(prop, "HardwareRevision") == 0)
        return sd_bus_message_append(reply, "s", "SM-S931B");
    if (strcmp(prop, "DeviceIdentifier") == 0)
        return sd_bus_message_append(reply, "s", m->device_id);
    if (strcmp(prop, "Device") == 0 || strcmp(prop, "Physdev") == 0) {
        char devp[64];
        snprintf(devp, sizeof(devp), "/sys/devices/platform/oneos-ril%d", m->idx);
        return sd_bus_message_append(reply, "s", devp);
    }
    if (strcmp(prop, "Drivers") == 0)
        return sd_bus_message_append(reply, "as", 1, "oneos-ril");
    if (strcmp(prop, "Plugin") == 0)
        return sd_bus_message_append(reply, "s", "oneos-ril");
    if (strcmp(prop, "PrimaryPort") == 0)
        return sd_bus_message_append(reply, "s", m->primary_port);
    if (strcmp(prop, "Ports") == 0) {
        sd_bus_message_open_container(reply, 'a', "(su)");
        sd_bus_message_append(reply, "(su)", m->primary_port, (uint32_t)MM_PORT_QMI);
        if (m->ifname[0]) sd_bus_message_append(reply, "(su)", m->ifname, (uint32_t)MM_PORT_NET);
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "EquipmentIdentifier") == 0)
        return sd_bus_message_append(reply, "s", m->imei);
    if (strcmp(prop, "UnlockRequired") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)MM_LOCK_NONE);
    if (strcmp(prop, "UnlockRetries") == 0)
        return sd_bus_message_append(reply, "a{uu}", 0);
    if (strcmp(prop, "State") == 0)
        return sd_bus_message_append(reply, "i", compute_modem_state(m));
    if (strcmp(prop, "StateFailedReason") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)0);
    if (strcmp(prop, "AccessTechnologies") == 0) {
        uint32_t tech = android_rat_to_mm_tech(m->data_rat ? m->data_rat : m->voice_rat);
        return sd_bus_message_append(reply, "u", tech);
    }
    if (strcmp(prop, "SignalQuality") == 0)
        return sd_bus_message_append(reply, "(ub)", m->signal_pct, 1);
    if (strcmp(prop, "OwnNumbers") == 0) {
        if (m->own_number[0]) return sd_bus_message_append(reply, "as", 1, m->own_number);
        return sd_bus_message_append(reply, "as", 0);
    }
    if (strcmp(prop, "PowerState") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)(m->enabled ? MM_POWER_ON : MM_POWER_LOW));
    if (strcmp(prop, "SupportedModes") == 0) {
        uint32_t all = MM_MODE_2G | MM_MODE_3G | MM_MODE_4G | MM_MODE_5G;
        return sd_bus_message_append(reply, "a(uu)", 1, all, (uint32_t)MM_MODE_5G);
    }
    if (strcmp(prop, "CurrentModes") == 0) {
        uint32_t all = MM_MODE_2G | MM_MODE_3G | MM_MODE_4G | MM_MODE_5G;
        return sd_bus_message_append(reply, "(uu)", all, (uint32_t)MM_MODE_5G);
    }
    if (strcmp(prop, "SupportedBands") == 0 || strcmp(prop, "CurrentBands") == 0)
        return sd_bus_message_append(reply, "au", 0);
    if (strcmp(prop, "SupportedIpFamilies") == 0)
        return sd_bus_message_append(reply, "u",
                                     (uint32_t)(MM_IP_FAMILY_IPV4 | MM_IP_FAMILY_IPV6 | MM_IP_FAMILY_IPV4V6));
    return -ENOENT;
}

static const sd_bus_vtable g_modem_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Enable",                 "b",     "",       modem_enable,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ListBearers",            "",      "ao",     modem_list_bearers,  SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CreateBearer",           "a{sv}", "o",      modem_create_bearer, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("DeleteBearer",           "o",     "",       modem_delete_bearer, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Reset",                  "",      "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("FactoryReset",           "s",     "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetPowerState",          "u",     "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetCurrentCapabilities", "u",     "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetCurrentModes",        "(uu)",  "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetCurrentBands",        "au",    "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetPrimarySimSlot",      "u",     "",       modem_noop,          SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetCellInfo",            "",      "aa{sv}", modem_get_cell_info, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Command",                "su",    "s",      modem_command,       SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("StateChanged",           "iiu",   0),
    SD_BUS_PROPERTY("Sim",                         "o",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SimSlots",                    "ao",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("PrimarySimSlot",              "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Bearers",                     "ao",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SupportedCapabilities",       "au",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("CurrentCapabilities",         "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("MaxBearers",                  "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("MaxActiveBearers",            "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("MaxActiveMultiplexedBearers", "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Manufacturer",                "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Model",                       "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Revision",                    "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("CarrierConfiguration",        "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("CarrierConfigurationRevision","s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("HardwareRevision",            "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("DeviceIdentifier",            "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Device",                      "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Physdev",                     "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Drivers",                     "as",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Plugin",                      "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("PrimaryPort",                 "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Ports",                       "a(su)", modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("EquipmentIdentifier",         "s",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("UnlockRequired",              "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("UnlockRetries",               "a{uu}", modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("State",                       "i",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("StateFailedReason",           "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("AccessTechnologies",          "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SignalQuality",               "(ub)",  modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("OwnNumbers",                  "as",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("PowerState",                  "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SupportedModes",              "a(uu)", modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("CurrentModes",                "(uu)",  modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SupportedBands",              "au",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("CurrentBands",                "au",    modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SupportedIpFamilies",         "u",     modem_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.ModemManager1.Modem.Modem3gpp vtable ----

static int gpp_scan(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "aa{sv}", 0);
}

static int gpp_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    ModemSlot *m = ud;
    if (strcmp(prop, "Imei") == 0)
        return sd_bus_message_append(reply, "s", m->imei);
    if (strcmp(prop, "RegistrationState") == 0) {
        int reg = (m->data_reg == 1 || m->data_reg == 5) ? m->data_reg : m->voice_reg;
        return sd_bus_message_append(reply, "u", android_reg_to_mm_3gpp(reg));
    }
    if (strcmp(prop, "NetworkRejection") == 0 || strcmp(prop, "InitialEpsBearerSettings") == 0 ||
        strcmp(prop, "Nr5gRegistrationSettings") == 0)
        return sd_bus_message_append(reply, "a{sv}", 0);
    if (strcmp(prop, "OperatorCode") == 0)
        return sd_bus_message_append(reply, "s", m->op_code);
    if (strcmp(prop, "OperatorName") == 0)
        return sd_bus_message_append(reply, "s", m->op_name);
    if (strcmp(prop, "EnabledFacilityLocks") == 0 || strcmp(prop, "SubscriptionState") == 0 ||
        strcmp(prop, "EpsUeModeOperation") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)0);
    if (strcmp(prop, "Pco") == 0)
        return sd_bus_message_append(reply, "a(ubay)", 0);
    if (strcmp(prop, "InitialEpsBearer") == 0)
        return sd_bus_message_append(reply, "o", "/");
    if (strcmp(prop, "PacketServiceState") == 0) {
        uint32_t ps = (m->data_reg == 1 || m->data_reg == 5) ? 2u : 1u; // 2=ATTACHED, 1=DETACHED
        return sd_bus_message_append(reply, "u", ps);
    }
    return -ENOENT;
}

static const sd_bus_vtable g_gpp_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Register",                   "s",     "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Scan",                       "",      "aa{sv}", gpp_scan,   SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetEpsUeModeOperation",      "u",     "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetInitialEpsBearerSettings","a{sv}", "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetNr5gRegistrationSettings","a{sv}", "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("DisableFacilityLock",        "(us)",  "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetCarrierLock",             "ay",    "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetPacketServiceState",      "u",     "",       modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("Imei",                     "s",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("RegistrationState",        "u",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("NetworkRejection",         "a{sv}",   gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("OperatorCode",             "s",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("OperatorName",             "s",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("EnabledFacilityLocks",     "u",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SubscriptionState",        "u",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("EpsUeModeOperation",       "u",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Pco",                      "a(ubay)", gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("InitialEpsBearer",         "o",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("InitialEpsBearerSettings", "a{sv}",   gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("PacketServiceState",       "u",       gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Nr5gRegistrationSettings", "a{sv}",   gpp_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.ModemManager1.Modem.Simple vtable ----

static int simple_connect(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    ModemSlot *m = ud;
    parse_connect_props(msg, m);
    if (!m->enabled) m->enabled = true;
    if (!modem_do_connect(m, err)) return -EIO;
    return sd_bus_reply_method_return(msg, "o", m->bearer_path);
}

static int simple_disconnect(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    const char *p = NULL;
    sd_bus_message_read(msg, "o", &p);
    modem_do_disconnect(m);
    return sd_bus_reply_method_return(msg, "");
}

static int simple_get_status(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    int reg = (m->data_reg == 1 || m->data_reg == 5) ? m->data_reg : m->voice_reg;
    uint32_t tech = android_rat_to_mm_tech(m->data_rat ? m->data_rat : m->voice_rat);

    sd_bus_message_open_container(rep, 'a', "{sv}");
    sd_bus_message_append(rep, "{sv}", "state", "u", (uint32_t)compute_modem_state(m));
    sd_bus_message_append(rep, "{sv}", "signal-quality", "(ub)", m->signal_pct, 1);
    sd_bus_message_append(rep, "{sv}", "access-technologies", "u", tech);
    sd_bus_message_append(rep, "{sv}", "m3gpp-registration-state", "u", android_reg_to_mm_3gpp(reg));
    sd_bus_message_append(rep, "{sv}", "m3gpp-operator-code", "s", m->op_code);
    sd_bus_message_append(rep, "{sv}", "m3gpp-operator-name", "s", m->op_name);
    sd_bus_message_close_container(rep);

    r = sd_bus_send(NULL, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static const sd_bus_vtable g_simple_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Connect",    "a{sv}", "o",     simple_connect,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Disconnect", "o",     "",      simple_disconnect, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetStatus",  "",      "a{sv}", simple_get_status, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.ModemManager1.Modem.Messaging vtable ----

static int msg_list(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "o");
    for (int i = 0; i < MAX_SMS; i++) {
        if (g_sms[i].used && g_sms[i].slot == m->idx)
            sd_bus_message_append(rep, "o", g_sms[i].path);
    }
    sd_bus_message_close_container(rep);
    r = sd_bus_send(NULL, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int msg_create(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    ModemSlot *m = ud;
    char number[64] = "", text[1024] = "";
    int r = sd_bus_message_enter_container(msg, 'a', "{sv}");
    if (r < 0) return r;
    while ((r = sd_bus_message_enter_container(msg, 'e', "sv")) > 0) {
        const char *key = NULL, *contents = NULL;
        char type = 0;
        sd_bus_message_read(msg, "s", &key);
        sd_bus_message_peek_type(msg, &type, &contents);
        sd_bus_message_enter_container(msg, 'v', contents);
        if (strcmp(key, "number") == 0 && strcmp(contents, "s") == 0) {
            const char *v = NULL;
            if (sd_bus_message_read(msg, "s", &v) >= 0 && v) snprintf(number, sizeof(number), "%s", v);
        } else if (strcmp(key, "text") == 0 && strcmp(contents, "s") == 0) {
            const char *v = NULL;
            if (sd_bus_message_read(msg, "s", &v) >= 0 && v) snprintf(text, sizeof(text), "%s", v);
        } else {
            sd_bus_message_skip(msg, contents);
        }
        sd_bus_message_exit_container(msg);
        sd_bus_message_exit_container(msg);
    }
    sd_bus_message_exit_container(msg);

    SmsObj *s = alloc_sms(m->idx, MM_SMS_STATE_STORED, MM_SMS_PDU_SUBMIT, number, text, NULL);
    if (!s) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "SMS store full");
        return -ENOSPC;
    }
    sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MSG, "Messages", NULL);
    sd_bus_emit_signal(g_bus, m->modem_path, MM_IFACE_MSG, "Added", "ob", s->path, 0);
    return sd_bus_reply_method_return(msg, "o", s->path);
}

static int msg_delete(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    const char *p = NULL;
    sd_bus_message_read(msg, "o", &p);
    if (p) {
        for (int i = 0; i < MAX_SMS; i++) {
            if (g_sms[i].used && strcmp(g_sms[i].path, p) == 0) {
                if (g_sms[i].vtable_slot) {
                    sd_bus_slot_unref(g_sms[i].vtable_slot);
                    g_sms[i].vtable_slot = NULL;
                }
                g_sms[i].used = false;
                sd_bus_emit_signal(g_bus, m->modem_path, MM_IFACE_MSG, "Deleted", "o", p);
                sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_MSG, "Messages", NULL);
                break;
            }
        }
    }
    return sd_bus_reply_method_return(msg, "");
}

static int msg_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    ModemSlot *m = ud;
    if (strcmp(prop, "Messages") == 0) {
        sd_bus_message_open_container(reply, 'a', "o");
        for (int i = 0; i < MAX_SMS; i++) {
            if (g_sms[i].used && g_sms[i].slot == m->idx)
                sd_bus_message_append(reply, "o", g_sms[i].path);
        }
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "SupportedStorages") == 0)
        return sd_bus_message_append(reply, "au", 1, (uint32_t)MM_SMS_STORAGE_ME);
    if (strcmp(prop, "DefaultStorage") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)MM_SMS_STORAGE_ME);
    return -ENOENT;
}

static const sd_bus_vtable g_msg_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("List",              "",      "ao", msg_list,   SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetDefaultStorage", "u",     "",   modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Delete",            "o",     "",   msg_delete, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Create",            "a{sv}", "o",  msg_create, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("Added",             "ob",    0),
    SD_BUS_SIGNAL("Deleted",           "o",     0),
    SD_BUS_PROPERTY("Messages",          "ao", msg_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SupportedStorages", "au", msg_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("DefaultStorage",    "u",  msg_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.ModemManager1.Sim vtable ----

static int sim_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    ModemSlot *m = ud;
    if (strcmp(prop, "Active") == 0)
        return sd_bus_message_append(reply, "b", m->sim_present ? 1 : 0);
    if (strcmp(prop, "SimIdentifier") == 0)
        return sd_bus_message_append(reply, "s", m->iccid);
    if (strcmp(prop, "Imsi") == 0)
        return sd_bus_message_append(reply, "s", m->imsi);
    if (strcmp(prop, "Eid") == 0)
        return sd_bus_message_append(reply, "s", m->eid);
    if (strcmp(prop, "OperatorIdentifier") == 0) {
        // Home PLMN from first 5-6 digits of IMSI (fallback to registered operator_code)
        char plmn[16] = "";
        if (strlen(m->imsi) >= 6 && strncmp(m->imsi, "334", 3) == 0)
            snprintf(plmn, sizeof(plmn), "%.6s", m->imsi);
        else if (strlen(m->imsi) >= 5)
            snprintf(plmn, sizeof(plmn), "%.5s", m->imsi);
        else
            snprintf(plmn, sizeof(plmn), "%s", m->op_code);
        return sd_bus_message_append(reply, "s", plmn);
    }
    if (strcmp(prop, "OperatorName") == 0)
        return sd_bus_message_append(reply, "s", m->op_name);
    if (strcmp(prop, "EmergencyNumbers") == 0)
        return sd_bus_message_append(reply, "as", 2, "911", "112");
    if (strcmp(prop, "PreferredNetworks") == 0)
        return sd_bus_message_append(reply, "a(su)", 0);
    if (strcmp(prop, "Gid1") == 0 || strcmp(prop, "Gid2") == 0)
        return sd_bus_message_append_array(reply, 'y', NULL, 0);
    if (strcmp(prop, "SimType") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)(m->is_esim ? MM_SIM_TYPE_ESIM : MM_SIM_TYPE_PHYSICAL));
    if (strcmp(prop, "EsimStatus") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)(m->is_esim ? MM_ESIM_WITH_PROF : MM_ESIM_UNKNOWN));
    if (strcmp(prop, "Removability") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)(m->is_esim ? MM_NOT_REMOVABLE : MM_REMOVABLE));
    return -ENOENT;
}

static const sd_bus_vtable g_sim_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("SendPin",              "s",     "", modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SendPuk",              "ss",    "", modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("EnablePin",            "sb",    "", modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ChangePin",            "ss",    "", modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SetPreferredNetworks", "a(su)", "", modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("Active",             "b",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("SimIdentifier",      "s",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Imsi",               "s",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Eid",                "s",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("OperatorIdentifier", "s",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("OperatorName",       "s",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("EmergencyNumbers",   "as",    sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("PreferredNetworks",  "a(su)", sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Gid1",               "ay",    sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Gid2",               "ay",    sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("SimType",            "u",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("EsimStatus",         "u",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Removability",       "u",     sim_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.ModemManager1.Bearer vtable ----

static int bearer_connect(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    ModemSlot *m = ud;
    if (!modem_do_connect(m, err)) return -EIO;
    return sd_bus_reply_method_return(msg, "");
}

static int bearer_disconnect(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    modem_do_disconnect(m);
    return sd_bus_reply_method_return(msg, "");
}

static int bearer_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                           sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    ModemSlot *m = ud;
    if (strcmp(prop, "Interface") == 0)
        return sd_bus_message_append(reply, "s", m->bearer_active ? m->ifname : "");
    if (strcmp(prop, "Connected") == 0)
        return sd_bus_message_append(reply, "b", m->bearer_active ? 1 : 0);
    if (strcmp(prop, "ConnectionError") == 0)
        return sd_bus_message_append(reply, "(ss)", "", "");
    if (strcmp(prop, "Suspended") == 0 || strcmp(prop, "Multiplexed") == 0 ||
        strcmp(prop, "ReloadStatsSupported") == 0)
        return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "Ip4Config") == 0) {
        sd_bus_message_open_container(reply, 'a', "{sv}");
        if (m->bearer_active && m->ip4_addr[0]) {
            sd_bus_message_append(reply, "{sv}", "method",  "u", (uint32_t)MM_IP_METHOD_STATIC);
            sd_bus_message_append(reply, "{sv}", "address", "s", m->ip4_addr);
            sd_bus_message_append(reply, "{sv}", "prefix",  "u", m->ip4_prefix);
            if (m->ip4_gw[0]) sd_bus_message_append(reply, "{sv}", "gateway", "s", m->ip4_gw);
            if (m->ip4_ndns >= 1) sd_bus_message_append(reply, "{sv}", "dns1", "s", m->ip4_dns[0]);
            if (m->ip4_ndns >= 2) sd_bus_message_append(reply, "{sv}", "dns2", "s", m->ip4_dns[1]);
            if (m->ip4_ndns >= 3) sd_bus_message_append(reply, "{sv}", "dns3", "s", m->ip4_dns[2]);
            if (m->mtu_v4 > 0) sd_bus_message_append(reply, "{sv}", "mtu", "u", m->mtu_v4);
        } else {
            sd_bus_message_append(reply, "{sv}", "method", "u", (uint32_t)MM_IP_METHOD_UNKNOWN);
        }
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "Ip6Config") == 0) {
        sd_bus_message_open_container(reply, 'a', "{sv}");
        if (m->bearer_active && m->ip6_addr[0]) {
            sd_bus_message_append(reply, "{sv}", "method",  "u", (uint32_t)MM_IP_METHOD_STATIC);
            sd_bus_message_append(reply, "{sv}", "address", "s", m->ip6_addr);
            sd_bus_message_append(reply, "{sv}", "prefix",  "u", m->ip6_prefix);
            if (m->ip6_gw[0]) sd_bus_message_append(reply, "{sv}", "gateway", "s", m->ip6_gw);
            if (m->ip6_ndns >= 1) sd_bus_message_append(reply, "{sv}", "dns1", "s", m->ip6_dns[0]);
            if (m->ip6_ndns >= 2) sd_bus_message_append(reply, "{sv}", "dns2", "s", m->ip6_dns[1]);
            if (m->ip6_ndns >= 3) sd_bus_message_append(reply, "{sv}", "dns3", "s", m->ip6_dns[2]);
            if (m->mtu_v6 > 0) sd_bus_message_append(reply, "{sv}", "mtu", "u", m->mtu_v6);
        } else {
            sd_bus_message_append(reply, "{sv}", "method", "u", (uint32_t)MM_IP_METHOD_UNKNOWN);
        }
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "Stats") == 0)
        return sd_bus_message_append(reply, "a{sv}", 0);
    if (strcmp(prop, "IpTimeout") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)20);
    if (strcmp(prop, "BearerType") == 0)
        return sd_bus_message_append(reply, "u", (uint32_t)MM_BEARER_TYPE_DEFAULT);
    if (strcmp(prop, "ProfileId") == 0)
        return sd_bus_message_append(reply, "i", (int32_t)0);
    if (strcmp(prop, "Properties") == 0) {
        sd_bus_message_open_container(reply, 'a', "{sv}");
        if (m->apn[0]) sd_bus_message_append(reply, "{sv}", "apn", "s", m->apn);
        sd_bus_message_append(reply, "{sv}", "ip-type", "u", m->ip_type ? m->ip_type : (uint32_t)MM_IP_FAMILY_IPV4V6);
        sd_bus_message_append(reply, "{sv}", "allow-roaming", "b", m->allow_roaming ? 1 : 0);
        return sd_bus_message_close_container(reply);
    }
    return -ENOENT;
}

static const sd_bus_vtable g_bearer_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Connect",    "", "", bearer_connect,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Disconnect", "", "", bearer_disconnect, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("Interface",            "s",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Connected",            "b",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("ConnectionError",      "(ss)",  bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Suspended",            "b",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Multiplexed",          "b",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Ip4Config",            "a{sv}", bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Ip6Config",            "a{sv}", bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Stats",                "a{sv}", bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("ReloadStatsSupported", "b",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("IpTimeout",            "u",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("BearerType",           "u",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("ProfileId",            "i",     bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Properties",           "a{sv}", bearer_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.ModemManager1.Sms vtable ----

static int sms_send(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    SmsObj *s = ud;
    char hex_pdu[640];
    if (!encode_sms_submit_pdu(s->number, s->text, hex_pdu, sizeof(hex_pdu))) {
        mmlog("SMS encode failed for number='%s'", s->number);
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.InvalidArgs", "Invalid SMS number/text");
        return -EINVAL;
    }
    char cmd[768], resp[512];
    int tx_slot = read_sim_pref("sms_slot", s->slot);
    if (tx_slot < 0 || tx_slot >= NUM_SLOTS || !g_slots[tx_slot].sim_present) tx_slot = s->slot;

    bool ok = false;
    int ref = 0;
    const char *via = "RIL";

    // Prefer 3GPP TS 24.341 SMS-over-IMS when VoLTE/IMS is registered on tx_slot
    if (g_slots[tx_slot].volte_reg && g_volte_fd >= 0) {
        snprintf(cmd, sizeof(cmd), "SEND_SMS %d %s", tx_slot, hex_pdu);
        if (volte_request(cmd, resp, sizeof(resp), 15000)) {
            json_get_bool(resp, "ok", &ok);
            json_get_int(resp, "ref", &ref);
            if (ok) via = "IMS";
            else mmlog("slot%d IMS SMS failed (%s), falling back to RIL", tx_slot + 1, resp);
        }
    }
    if (!ok) {
        snprintf(cmd, sizeof(cmd), "SEND_SMS %d - %s", tx_slot, hex_pdu);
        if (!ril_request(cmd, resp, sizeof(resp), 20000)) {
            mmlog("slot%d RIL SMS timeout for '%s'", tx_slot + 1, s->number);
            sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "RIL SMS timeout");
            return -EIO;
        }
        json_get_bool(resp, "ok", &ok);
        json_get_int(resp, "ref", &ref);
    }
    if (!ok) {
        mmlog("slot%d sendSms failed for '%s': %s", tx_slot + 1, s->number, resp);
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "sendSms failed");
        return -EIO;
    }
    s->state = MM_SMS_STATE_SENT;
    s->msg_ref = (uint32_t)(ref >= 0 ? ref : 0);
    sd_bus_emit_properties_changed(g_bus, s->path, MM_IFACE_SMS, "State", "MessageReference", NULL);
    mmlog("slot%d sent SMS to %s via %s (ref=%u)", tx_slot + 1, s->number, via, s->msg_ref);
    return sd_bus_reply_method_return(msg, "");
}

static int sms_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    SmsObj *s = ud;
    if (strcmp(prop, "State") == 0)                 return sd_bus_message_append(reply, "u", s->state);
    if (strcmp(prop, "PduType") == 0)               return sd_bus_message_append(reply, "u", s->pdu_type);
    if (strcmp(prop, "Number") == 0)                return sd_bus_message_append(reply, "s", s->number);
    if (strcmp(prop, "Text") == 0)                  return sd_bus_message_append(reply, "s", s->text);
    if (strcmp(prop, "Data") == 0)                  return sd_bus_message_append_array(reply, 'y', NULL, 0);
    if (strcmp(prop, "SMSC") == 0)                  return sd_bus_message_append(reply, "s", "");
    if (strcmp(prop, "Validity") == 0)              return sd_bus_message_append(reply, "(uv)", (uint32_t)0, "u", (uint32_t)0);
    if (strcmp(prop, "Class") == 0)                 return sd_bus_message_append(reply, "i", (int32_t)-1);
    if (strcmp(prop, "TeleserviceId") == 0)         return sd_bus_message_append(reply, "u", (uint32_t)0);
    if (strcmp(prop, "ServiceCategory") == 0)       return sd_bus_message_append(reply, "u", (uint32_t)0);
    if (strcmp(prop, "DeliveryReportRequest") == 0) return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "MessageReference") == 0)      return sd_bus_message_append(reply, "u", s->msg_ref);
    if (strcmp(prop, "Timestamp") == 0)             return sd_bus_message_append(reply, "s", s->timestamp);
    if (strcmp(prop, "DischargeTimestamp") == 0)    return sd_bus_message_append(reply, "s", "");
    if (strcmp(prop, "DeliveryState") == 0)         return sd_bus_message_append(reply, "u", (uint32_t)0x100);
    if (strcmp(prop, "Storage") == 0)               return sd_bus_message_append(reply, "u", (uint32_t)MM_SMS_STORAGE_ME);
    return -ENOENT;
}

static const sd_bus_vtable g_sms_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Send",  "",  "", sms_send,   SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Store", "u", "", modem_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_PROPERTY("State",                 "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("PduType",               "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Number",                "s",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Text",                  "s",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Data",                  "ay",   sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("SMSC",                  "s",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Validity",              "(uv)", sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Class",                 "i",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("TeleserviceId",         "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("ServiceCategory",       "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("DeliveryReportRequest", "b",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("MessageReference",      "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Timestamp",             "s",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("DischargeTimestamp",    "s",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("DeliveryState",         "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Storage",               "u",    sms_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

static void register_sms_dbus(SmsObj *sms) {
    if (!g_bus || sms->vtable_slot) return;
    sd_bus_add_object_vtable(g_bus, &sms->vtable_slot, sms->path, MM_IFACE_SMS, g_sms_vtable, sms);
}

// ---- org.freedesktop.ModemManager1.Call vtable ----

static void call_do_hangup(CallObj *c) {
    if (!c || c->state == MM_CALL_STATE_TERMINATED) return;
    int idx = c->gsm_index;
    if (idx <= 0 && c->direction == MM_CALL_DIR_OUTGOING) idx = 1;
    char cmd[64], resp[256];
    snprintf(cmd, sizeof(cmd), "CALL_HANGUP %d %d", c->slot, idx);
    voice_request(c->slot, cmd, resp, sizeof(resp), 8000);
    set_call_state(c, MM_CALL_STATE_TERMINATED, MM_CALL_REASON_TERMINATED);
    mmlog("slot%d hangup %s (idx=%d, %s)", c->slot + 1, c->path, idx,
          g_slots[c->slot].volte_reg ? "VoLTE" : "CS");
}

static int call_start(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    CallObj *c = ud;
    if (!c->number[0]) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.InvalidArgs", "Empty phone number");
        return -EINVAL;
    }
    // Strip whitespace from dial string
    char clean[64];
    size_t dn = 0;
    for (size_t i = 0; c->number[i] && dn + 1 < sizeof(clean); i++) {
        char ch = c->number[i];
        if (!isspace((unsigned char)ch) && ch != '-' && ch != '(' && ch != ')')
            clean[dn++] = ch;
    }
    clean[dn] = '\0';
    if (!clean[0]) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.InvalidArgs", "Invalid phone number");
        return -EINVAL;
    }
    int vpref = read_sim_pref("voice_slot", -1);
    if (vpref >= 0 && vpref < NUM_SLOTS && g_slots[vpref].sim_present)
        c->slot = vpref;
    char cmd[128], resp[512];
    snprintf(cmd, sizeof(cmd), "CALL_DIAL %d %s", c->slot, clean);
    mmlog("slot%d dialing %s (%s via %s)", c->slot + 1, clean, c->path,
          g_slots[c->slot].volte_reg ? "VoLTE" : "CS");
    if (!voice_request(c->slot, cmd, resp, sizeof(resp), 12000)) {
        set_call_state(c, MM_CALL_STATE_TERMINATED, MM_CALL_REASON_ERROR);
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "Dial timeout");
        return -EIO;
    }
    bool ok = false;
    int code = -1;
    json_get_bool(resp, "ok", &ok);
    json_get_int(resp, "error", &code);
    if (!ok) {
        mmlog("slot%d dial failed (err=%d): %s", c->slot + 1, code, resp);
        set_call_state(c, MM_CALL_STATE_TERMINATED, MM_CALL_REASON_ERROR);
        sd_bus_error_setf(err, "org.freedesktop.ModemManager1.Error.Core.Failed",
                          "Voice dial failed (code=%d)", code);
        return -EIO;
    }
    if (c->state == MM_CALL_STATE_UNKNOWN)
        set_call_state(c, MM_CALL_STATE_DIALING, MM_CALL_REASON_OUTGOING_STARTED);
    return sd_bus_reply_method_return(msg, "");
}

static int call_accept(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    CallObj *c = ud;
    char cmd[64], resp[256];
    snprintf(cmd, sizeof(cmd), "CALL_ACCEPT %d", c->slot);
    if (!voice_request(c->slot, cmd, resp, sizeof(resp), 8000)) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "Accept timeout");
        return -EIO;
    }
    bool ok = false;
    json_get_bool(resp, "ok", &ok);
    if (!ok) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "Voice accept failed");
        return -EIO;
    }
    set_call_state(c, MM_CALL_STATE_ACTIVE, MM_CALL_REASON_ACCEPTED);
    mmlog("slot%d accepted %s", c->slot + 1, c->path);
    return sd_bus_reply_method_return(msg, "");
}

static int call_hangup(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    call_do_hangup((CallObj *)ud);
    return sd_bus_reply_method_return(msg, "");
}

static int call_send_dtmf(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    CallObj *c = ud;
    const char *dtmf = NULL;
    if (sd_bus_message_read(msg, "s", &dtmf) < 0 || !dtmf) return -EINVAL;
    for (const char *p = dtmf; *p; p++) {
        char ch = (char)toupper((unsigned char)*p);
        if ((ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'D') || ch == '*' || ch == '#') {
            char cmd[64], resp[128];
            snprintf(cmd, sizeof(cmd), "CALL_DTMF %d %c", c->slot, ch);
            voice_request(c->slot, cmd, resp, sizeof(resp), 3000);
        }
    }
    return sd_bus_reply_method_return(msg, "");
}

static int call_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                         sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    CallObj *c = ud;
    if (strcmp(prop, "State") == 0)       return sd_bus_message_append(reply, "i", c->state);
    if (strcmp(prop, "StateReason") == 0) return sd_bus_message_append(reply, "i", c->state_reason);
    if (strcmp(prop, "Direction") == 0)   return sd_bus_message_append(reply, "i", c->direction);
    if (strcmp(prop, "Number") == 0)      return sd_bus_message_append(reply, "s", c->number);
    if (strcmp(prop, "Multiparty") == 0)  return sd_bus_message_append(reply, "b", 0);
    if (strcmp(prop, "AudioPort") == 0)   return sd_bus_message_append(reply, "s", "");
    if (strcmp(prop, "AudioFormat") == 0) return sd_bus_message_append(reply, "a{sv}", 0);
    return -ENOENT;
}

static const sd_bus_vtable g_call_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Start",           "",  "", call_start,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Accept",          "",  "", call_accept,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Deflect",         "s", "", modem_noop,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("JoinMultiparty",  "",  "", modem_noop,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("LeaveMultiparty", "",  "", modem_noop,     SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Hangup",          "",  "", call_hangup,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SendDtmf",        "s", "", call_send_dtmf, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("DtmfReceived", "s",   0),
    SD_BUS_SIGNAL("StateChanged", "iiu", 0),
    SD_BUS_PROPERTY("State",       "i",     call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("StateReason", "i",     call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Direction",   "i",     call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Number",      "s",     call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("Multiparty",  "b",     call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("AudioPort",   "s",     call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("AudioFormat", "a{sv}", call_prop_get, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END
};

static void register_call_dbus(CallObj *call) {
    if (!g_bus || call->vtable_slot) return;
    sd_bus_add_object_vtable(g_bus, &call->vtable_slot, call->path, MM_IFACE_CALL, g_call_vtable, call);
}

// ---- org.freedesktop.ModemManager1.Modem.Voice vtable ----

static int voice_list_calls(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "o");
    for (int i = 0; i < MAX_CALLS; i++) {
        if (g_calls[i].used && g_calls[i].slot == m->idx)
            sd_bus_message_append(rep, "o", g_calls[i].path);
    }
    sd_bus_message_close_container(rep);
    r = sd_bus_send(NULL, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int voice_create_call(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    ModemSlot *m = ud;
    char number[64] = "";
    int r = sd_bus_message_enter_container(msg, 'a', "{sv}");
    if (r < 0) return r;
    while ((r = sd_bus_message_enter_container(msg, 'e', "sv")) > 0) {
        const char *key = NULL, *contents = NULL;
        char type = 0;
        sd_bus_message_read(msg, "s", &key);
        sd_bus_message_peek_type(msg, &type, &contents);
        sd_bus_message_enter_container(msg, 'v', contents);
        if (key && (strcasecmp(key, "number") == 0) && contents && strcmp(contents, "s") == 0) {
            const char *v = NULL;
            if (sd_bus_message_read(msg, "s", &v) >= 0 && v)
                snprintf(number, sizeof(number), "%.63s", v);
        } else {
            sd_bus_message_skip(msg, contents);
        }
        sd_bus_message_exit_container(msg);
        sd_bus_message_exit_container(msg);
    }
    sd_bus_message_exit_container(msg);

    CallObj *c = alloc_call(m->idx, 0, MM_CALL_STATE_UNKNOWN, MM_CALL_REASON_UNKNOWN,
                            MM_CALL_DIR_OUTGOING, number);
    if (!c) {
        sd_bus_error_set(err, "org.freedesktop.ModemManager1.Error.Core.Failed", "Call table full");
        return -ENOSPC;
    }
    mmlog("slot%d CreateCall %s -> '%s'", m->idx + 1, c->path, c->number);
    return sd_bus_reply_method_return(msg, "o", c->path);
}

static int voice_delete_call(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    const char *p = NULL;
    sd_bus_message_read(msg, "o", &p);
    if (p) {
        for (int i = 0; i < MAX_CALLS; i++) {
            if (g_calls[i].used && g_calls[i].slot == m->idx && strcmp(g_calls[i].path, p) == 0) {
                if (g_calls[i].state != MM_CALL_STATE_TERMINATED &&
                    g_calls[i].state != MM_CALL_STATE_UNKNOWN) {
                    call_do_hangup(&g_calls[i]);
                }
                if (g_calls[i].vtable_slot) {
                    sd_bus_slot_unref(g_calls[i].vtable_slot);
                    g_calls[i].vtable_slot = NULL;
                }
                g_calls[i].used = false;
                sd_bus_emit_properties_changed(g_bus, m->modem_path, MM_IFACE_VOICE, "Calls", NULL);
                sd_bus_emit_signal(g_bus, m->modem_path, MM_IFACE_VOICE, "CallDeleted", "o", p);
                break;
            }
        }
    }
    return sd_bus_reply_method_return(msg, "");
}

static int voice_hangup_all(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    for (int i = 0; i < MAX_CALLS; i++) {
        if (g_calls[i].used && g_calls[i].slot == m->idx &&
            g_calls[i].state != MM_CALL_STATE_TERMINATED) {
            call_do_hangup(&g_calls[i]);
        }
    }
    return sd_bus_reply_method_return(msg, "");
}

static int voice_accept_next(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)err;
    ModemSlot *m = ud;
    char cmd[64], resp[256];
    snprintf(cmd, sizeof(cmd), "CALL_ACCEPT %d", m->idx);
    voice_request(m->idx, cmd, resp, sizeof(resp), 8000);
    return sd_bus_reply_method_return(msg, "");
}

static int voice_cw_query(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    return sd_bus_reply_method_return(msg, "b", 0);
}

static int voice_prop_get(sd_bus *bus, const char *path, const char *iface, const char *prop,
                          sd_bus_message *reply, void *ud, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)err;
    ModemSlot *m = ud;
    if (strcmp(prop, "Calls") == 0) {
        sd_bus_message_open_container(reply, 'a', "o");
        for (int i = 0; i < MAX_CALLS; i++) {
            if (g_calls[i].used && g_calls[i].slot == m->idx)
                sd_bus_message_append(reply, "o", g_calls[i].path);
        }
        return sd_bus_message_close_container(reply);
    }
    if (strcmp(prop, "EmergencyOnly") == 0) {
        bool reg = (m->voice_reg == 1 || m->voice_reg == 5 || m->data_reg == 1 || m->data_reg == 5);
        return sd_bus_message_append(reply, "b", reg ? 0 : 1);
    }
    return -ENOENT;
}

static const sd_bus_vtable g_voice_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("ListCalls",        "",      "ao", voice_list_calls,  SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("DeleteCall",       "o",     "",   voice_delete_call, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CreateCall",       "a{sv}", "o",  voice_create_call, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("HoldAndAccept",    "",      "",   voice_accept_next, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("HangupAndAccept",  "",      "",   voice_accept_next, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("HangupAll",        "",      "",   voice_hangup_all,  SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Transfer",         "",      "",   modem_noop,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CallWaitingSetup", "b",     "",   modem_noop,        SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("CallWaitingQuery", "",      "b",  voice_cw_query,    SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("CallAdded",   "o", 0),
    SD_BUS_SIGNAL("CallDeleted", "o", 0),
    SD_BUS_PROPERTY("Calls",         "ao", voice_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_PROPERTY("EmergencyOnly", "b",  voice_prop_get, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
    SD_BUS_VTABLE_END
};

// ---- org.freedesktop.DBus.ObjectManager (exposes ONLY /Modem/* objects, matching ModemManager) ----

static void om_append_prop_entry(sd_bus_message *rep, const char *name, const char *sig,
                                 int (*getter)(sd_bus *, const char *, const char *, const char *,
                                               sd_bus_message *, void *, sd_bus_error *),
                                 void *ud) {
    sd_bus_message_open_container(rep, 'e', "sv");
    sd_bus_message_append(rep, "s", name);
    sd_bus_message_open_container(rep, 'v', sig);
    sd_bus_error err = SD_BUS_ERROR_NULL;
    getter(g_bus, "", "", name, rep, ud, &err);
    sd_bus_error_free(&err);
    sd_bus_message_close_container(rep);
    sd_bus_message_close_container(rep);
}

static void om_append_modem_ifaces(sd_bus_message *rep, ModemSlot *m) {
    static const struct { const char *n; const char *s; } kModemProps[] = {
        {"Sim", "o"}, {"SimSlots", "ao"}, {"PrimarySimSlot", "u"}, {"Bearers", "ao"},
        {"SupportedCapabilities", "au"}, {"CurrentCapabilities", "u"},
        {"MaxBearers", "u"}, {"MaxActiveBearers", "u"}, {"MaxActiveMultiplexedBearers", "u"},
        {"Manufacturer", "s"}, {"Model", "s"}, {"Revision", "s"},
        {"CarrierConfiguration", "s"}, {"CarrierConfigurationRevision", "s"}, {"HardwareRevision", "s"},
        {"DeviceIdentifier", "s"}, {"Device", "s"}, {"Physdev", "s"},
        {"Drivers", "as"}, {"Plugin", "s"}, {"PrimaryPort", "s"}, {"Ports", "a(su)"},
        {"EquipmentIdentifier", "s"}, {"UnlockRequired", "u"}, {"UnlockRetries", "a{uu}"},
        {"State", "i"}, {"StateFailedReason", "u"}, {"AccessTechnologies", "u"},
        {"SignalQuality", "(ub)"}, {"OwnNumbers", "as"}, {"PowerState", "u"},
        {"SupportedModes", "a(uu)"}, {"CurrentModes", "(uu)"},
        {"SupportedBands", "au"}, {"CurrentBands", "au"}, {"SupportedIpFamilies", "u"},
    };
    static const struct { const char *n; const char *s; } kGppProps[] = {
        {"Imei", "s"}, {"RegistrationState", "u"}, {"NetworkRejection", "a{sv}"},
        {"OperatorCode", "s"}, {"OperatorName", "s"}, {"EnabledFacilityLocks", "u"},
        {"SubscriptionState", "u"}, {"EpsUeModeOperation", "u"}, {"Pco", "a(ubay)"},
        {"InitialEpsBearer", "o"}, {"InitialEpsBearerSettings", "a{sv}"},
        {"PacketServiceState", "u"}, {"Nr5gRegistrationSettings", "a{sv}"},
    };
    static const struct { const char *n; const char *s; } kMsgProps[] = {
        {"Messages", "ao"}, {"SupportedStorages", "au"}, {"DefaultStorage", "u"},
    };
    static const struct { const char *n; const char *s; } kVoiceProps[] = {
        {"Calls", "ao"}, {"EmergencyOnly", "b"},
    };

    sd_bus_message_open_container(rep, 'a', "{sa{sv}}");

    // Modem
    sd_bus_message_open_container(rep, 'e', "sa{sv}");
    sd_bus_message_append(rep, "s", MM_IFACE_MODEM);
    sd_bus_message_open_container(rep, 'a', "{sv}");
    for (size_t i = 0; i < sizeof(kModemProps) / sizeof(kModemProps[0]); i++)
        om_append_prop_entry(rep, kModemProps[i].n, kModemProps[i].s, modem_prop_get, m);
    sd_bus_message_close_container(rep);
    sd_bus_message_close_container(rep);

    // Modem3gpp
    sd_bus_message_open_container(rep, 'e', "sa{sv}");
    sd_bus_message_append(rep, "s", MM_IFACE_3GPP);
    sd_bus_message_open_container(rep, 'a', "{sv}");
    for (size_t i = 0; i < sizeof(kGppProps) / sizeof(kGppProps[0]); i++)
        om_append_prop_entry(rep, kGppProps[i].n, kGppProps[i].s, gpp_prop_get, m);
    sd_bus_message_close_container(rep);
    sd_bus_message_close_container(rep);

    // Modem.Simple (no properties)
    sd_bus_message_open_container(rep, 'e', "sa{sv}");
    sd_bus_message_append(rep, "s", MM_IFACE_SIMPL);
    sd_bus_message_open_container(rep, 'a', "{sv}");
    sd_bus_message_close_container(rep);
    sd_bus_message_close_container(rep);

    // Modem.Messaging
    sd_bus_message_open_container(rep, 'e', "sa{sv}");
    sd_bus_message_append(rep, "s", MM_IFACE_MSG);
    sd_bus_message_open_container(rep, 'a', "{sv}");
    for (size_t i = 0; i < sizeof(kMsgProps) / sizeof(kMsgProps[0]); i++)
        om_append_prop_entry(rep, kMsgProps[i].n, kMsgProps[i].s, msg_prop_get, m);
    sd_bus_message_close_container(rep);
    sd_bus_message_close_container(rep);

    // Modem.Voice
    sd_bus_message_open_container(rep, 'e', "sa{sv}");
    sd_bus_message_append(rep, "s", MM_IFACE_VOICE);
    sd_bus_message_open_container(rep, 'a', "{sv}");
    for (size_t i = 0; i < sizeof(kVoiceProps) / sizeof(kVoiceProps[0]); i++)
        om_append_prop_entry(rep, kVoiceProps[i].n, kVoiceProps[i].s, voice_prop_get, m);
    sd_bus_message_close_container(rep);
    sd_bus_message_close_container(rep);

    sd_bus_message_close_container(rep);
}

static int om_get_managed_objects(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    (void)ud; (void)err;
    sd_bus_message *rep = NULL;
    int r = sd_bus_message_new_method_return(msg, &rep);
    if (r < 0) return r;
    sd_bus_message_open_container(rep, 'a', "{oa{sa{sv}}}");
    for (int i = 0; i < NUM_SLOTS; i++) {
        if (!g_slots[i].registered_dbus) continue;
        sd_bus_message_open_container(rep, 'e', "oa{sa{sv}}");
        sd_bus_message_append(rep, "o", g_slots[i].modem_path);
        om_append_modem_ifaces(rep, &g_slots[i]);
        sd_bus_message_close_container(rep);
    }
    sd_bus_message_close_container(rep);
    r = sd_bus_send(NULL, rep, NULL);
    sd_bus_message_unref(rep);
    return r;
}

static int om_raw_handler(sd_bus_message *msg, void *ud, sd_bus_error *err) {
    if (sd_bus_message_is_method_call(msg, "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")) {
        om_get_managed_objects(msg, ud, err);
        return 1;
    }
    return 0;
}

static void emit_modem_added(ModemSlot *m) {
    sd_bus_message *sig = NULL;
    if (sd_bus_message_new_signal(g_bus, &sig, MM_PATH_ROOT,
                                  "org.freedesktop.DBus.ObjectManager", "InterfacesAdded") < 0)
        return;
    sd_bus_message_append(sig, "o", m->modem_path);
    om_append_modem_ifaces(sig, m);
    sd_bus_send(g_bus, sig, NULL);
    sd_bus_message_unref(sig);
}

static void register_slot_dbus(ModemSlot *m) {
    if (!g_bus || m->registered_dbus) return;

    if (!m->sim_registered_dbus) {
        sd_bus_add_object_vtable(g_bus, &m->sim_vt, m->sim_path, MM_IFACE_SIM, g_sim_vtable, m);
        m->sim_registered_dbus = true;
    }
    if (!m->bearer_registered_dbus) {
        sd_bus_add_object_vtable(g_bus, &m->bearer_vt, m->bearer_path, MM_IFACE_BRR, g_bearer_vtable, m);
        m->bearer_registered_dbus = true;
    }

    sd_bus_add_object_vtable(g_bus, &m->modem_vt,  m->modem_path, MM_IFACE_MODEM, g_modem_vtable,  m);
    sd_bus_add_object_vtable(g_bus, &m->gpp_vt,    m->modem_path, MM_IFACE_3GPP,  g_gpp_vtable,    m);
    sd_bus_add_object_vtable(g_bus, &m->simple_vt, m->modem_path, MM_IFACE_SIMPL, g_simple_vtable, m);
    sd_bus_add_object_vtable(g_bus, &m->msg_vt,    m->modem_path, MM_IFACE_MSG,   g_msg_vtable,    m);
    sd_bus_add_object_vtable(g_bus, &m->voice_vt,  m->modem_path, MM_IFACE_VOICE, g_voice_vtable,  m);
    m->last_state = compute_modem_state(m);
    m->registered_dbus = true;
    emit_modem_added(m);
    mmlog("registered %s (%s, op='%s' %s, imei=%s, iccid=%s)",
         m->modem_path, m->primary_port, m->op_name, m->op_code, m->imei, m->iccid);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc)
            snprintf(g_sock_path, sizeof(g_sock_path), "%s", argv[++i]);
        else if (strcmp(argv[i], "--volte-socket") == 0 && i + 1 < argc)
            snprintf(g_volte_sock_path, sizeof(g_volte_sock_path), "%s", argv[++i]);
    }

    for (int i = 0; i < NUM_SLOTS; i++) {
        ModemSlot *m = &g_slots[i];
        memset(m, 0, sizeof(*m));
        m->idx = i;
        m->enabled = true;
        m->cid = -1;
        m->allow_roaming = true;
        m->ip_type = MM_IP_FAMILY_IPV4V6;
        m->mtu_v4 = 1500;
        m->mtu_v6 = 1500;
        snprintf(m->modem_path,   sizeof(m->modem_path),   "/org/freedesktop/ModemManager1/Modem/%d", i);
        snprintf(m->sim_path,     sizeof(m->sim_path),     "/org/freedesktop/ModemManager1/SIM/%d", i);
        snprintf(m->bearer_path,  sizeof(m->bearer_path),  "/org/freedesktop/ModemManager1/Bearer/%d", i);
        snprintf(m->primary_port, sizeof(m->primary_port), "oneos-ril%d", i);
        snprintf(m->device_id,    sizeof(m->device_id),    "oneos-s25-ril-slot%d", i + 1);
    }

    // Optional One UI SIM metadata hint (slot \t is_esim \t carrier_label)
    {
        FILE *mf = fopen("/run/x400-radio/sim-meta.txt", "r");
        if (mf) {
            char line[160];
            while (fgets(line, sizeof(line), mf)) {
                int sid = -1, esim = 0;
                char lbl[64] = "";
                if (sscanf(line, "%d\t%d\t%63[^\r\n]", &sid, &esim, lbl) >= 2 &&
                    sid >= 0 && sid < NUM_SLOTS) {
                    g_slots[sid].is_esim_hint = (esim != 0);
                    g_slots[sid].is_esim = g_slots[sid].is_esim_hint;
                    if (lbl[0]) snprintf(g_slots[sid].label_hint, sizeof(g_slots[sid].label_hint), "%.63s", lbl);
                }
            }
            fclose(mf);
        }
    }

    // Wait up to 10s for Android-side oneos_ril socket
    for (int tries = 0; tries < 50 && !g_stop; tries++) {
        if (ril_connect()) break;
        usleep(200000);
    }
    if (g_ril_fd < 0) {
        mmlog("FATAL: could not connect to %s", g_sock_path);
        return 1;
    }

    int r = sd_bus_open_system(&g_bus);
    if (r < 0) {
        mmlog("FATAL: sd_bus_open_system failed: %s", strerror(-r));
        return 1;
    }

    sd_bus_slot *om_slot = NULL, *root_slot = NULL;
    r = sd_bus_add_object(g_bus, &om_slot, MM_PATH_ROOT, om_raw_handler, NULL);
    if (r < 0) {
        mmlog("FATAL: sd_bus_add_object(ObjectManager) failed: %s", strerror(-r));
        return 1;
    }
    r = sd_bus_add_object_vtable(g_bus, &root_slot, MM_PATH_ROOT, MM_IFACE_ROOT, g_root_vtable, NULL);
    if (r < 0) {
        mmlog("FATAL: sd_bus_add_object_vtable(root) failed: %s", strerror(-r));
        return 1;
    }

    // Fetch live SIM + network state BEFORE claiming the well-known D-Bus name
    // so NetworkManager & ModemManagerQt immediately see populated modems on GetManagedObjects().
    refresh_all_slots();

    r = sd_bus_request_name(g_bus, MM_IFACE_ROOT, SD_BUS_NAME_REPLACE_EXISTING | SD_BUS_NAME_ALLOW_REPLACEMENT);
    if (r < 0) {
        mmlog("FATAL: sd_bus_request_name(%s) failed: %s", MM_IFACE_ROOT, strerror(-r));
        return 1;
    }
    mmlog("claimed %s on system D-Bus", MM_IFACE_ROOT);

    time_t last_poll = time(NULL);
    while (!g_stop) {
        while ((r = sd_bus_process(g_bus, NULL)) > 0) {}
        if (r < 0) {
            mmlog("sd_bus_process error: %s", strerror(-r));
            break;
        }

        int bus_fd = sd_bus_get_fd(g_bus);
        int bus_ev = sd_bus_get_events(g_bus);
        struct pollfd pfs[3];
        int npfs = 0;
        int ril_pi = -1, volte_pi = -1;
        pfs[npfs].fd = bus_fd;
        pfs[npfs].events = (short)bus_ev;
        pfs[npfs].revents = 0;
        npfs++;

        if (g_ril_fd >= 0) {
            ril_pi = npfs;
            pfs[npfs].fd = g_ril_fd;
            pfs[npfs].events = POLLIN;
            pfs[npfs].revents = 0;
            npfs++;
        }
        if (g_volte_fd >= 0) {
            volte_pi = npfs;
            pfs[npfs].fd = g_volte_fd;
            pfs[npfs].events = POLLIN;
            pfs[npfs].revents = 0;
            npfs++;
        }

        int pr = poll(pfs, (nfds_t)npfs, 1000);
        if (pr < 0 && errno != EINTR) break;

        if (ril_pi >= 0 && (pfs[ril_pi].revents & (POLLIN | POLLHUP | POLLERR))) {
            char line[4096];
            while (ril_read_line(line, sizeof(line), 0)) {
                if (strstr(line, "\"event\":")) {
                    handle_ril_event(line);
                    if (strstr(line, "network_changed") || strstr(line, "data_changed"))
                        last_poll = 0; // trigger immediate refresh
                }
            }
        }
        if (volte_pi >= 0 && (pfs[volte_pi].revents & (POLLIN | POLLHUP | POLLERR))) {
            char line[4096];
            while (volte_read_line(line, sizeof(line), 0)) {
                if (strstr(line, "\"event\":"))
                    handle_ril_event(line);
            }
        }

        if (g_volte_fd < 0) volte_connect();

        time_t now = time(NULL);
        if (now - last_poll >= 10) {
            last_poll = now;
            if (g_ril_fd < 0) ril_connect();
            if (g_ril_fd >= 0) refresh_all_slots();
        }
    }

    mmlog("shutting down cleanly");
    for (int i = 0; i < NUM_SLOTS; i++) {
        if (g_slots[i].bearer_active) modem_do_disconnect(&g_slots[i]);
    }
    volte_close();
    ril_close();
    if (root_slot) sd_bus_slot_unref(root_slot);
    if (om_slot) sd_bus_slot_unref(om_slot);
    sd_bus_flush_close_unref(g_bus);
    return 0;
}
