// SPDX-License-Identifier: Apache-2.0
// OneOS iOS — Native DRM/KMS + evdev Display & Input Bridge for Samsung Galaxy S25 (SM-S931B)
//
// Zero-dependency pure-C client compiled with Android NDK:
//  - Claims /dev/dri/card0 (prefers external USB-C DP-1/HDMI; falls back to DSI-1 rotated landscape)
//  - Connects to local crosvm RFB 3.8 server (127.0.0.1:5900) in native XRGB8888
//  - Routes sec_touchscreen (1-finger left-click/drag, 2-finger right-click), USB/BT mouse & keyboard
//  - Exits cleanly on Vol+ + Vol- chord (>= 1500 ms) so oneos-ios-switch.sh restores One UI instantaneously.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <drm/drm.h>
#include <drm/drm_mode.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;

static void on_sig(int s) {
    (void)s;
    g_stop = 1;
}

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static int xioctl(int fd, unsigned long req, void *arg) {
    int r;
    do {
        r = ioctl(fd, req, arg);
    } while (r == -1 && errno == EINTR);
    return r;
}

/* ==================== DRM/KMS (double-buffered dumb FB) ==================== */

typedef struct {
    uint32_t handle;
    uint32_t fb_id;
    uint32_t pitch;
    uint64_t size;
    uint32_t *map;
} drm_buf_t;

typedef struct {
    int fd;
    uint32_t conn_id;
    uint32_t crtc_id;
    struct drm_mode_modeinfo mode;
    uint32_t w, h;
    bool rotate_cw90; /* true on portrait DSI-1 (1080x2340) -> landscape */
    drm_buf_t bufs[2];
    int front;
} kms_ctx_t;

static int drm_create_buf(int fd, uint32_t w, uint32_t h, drm_buf_t *b) {
    struct drm_mode_create_dumb creq = {0};
    creq.width = w;
    creq.height = h;
    creq.bpp = 32;
    if (xioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &creq) < 0) {
        perror("DRM_IOCTL_MODE_CREATE_DUMB");
        return -1;
    }
    b->handle = creq.handle;
    b->pitch = creq.pitch;
    b->size = creq.size;

    struct drm_mode_fb_cmd fb = {0};
    fb.width = w;
    fb.height = h;
    fb.pitch = b->pitch;
    fb.bpp = 32;
    fb.depth = 24;
    fb.handle = b->handle;
    if (xioctl(fd, DRM_IOCTL_MODE_ADDFB, &fb) < 0) {
        perror("DRM_IOCTL_MODE_ADDFB");
        return -1;
    }
    b->fb_id = fb.fb_id;

    struct drm_mode_map_dumb mreq = {0};
    mreq.handle = b->handle;
    if (xioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &mreq) < 0) {
        perror("DRM_IOCTL_MODE_MAP_DUMB");
        return -1;
    }
    b->map = mmap(NULL, b->size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, mreq.offset);
    if (b->map == MAP_FAILED) {
        perror("mmap dumb fb");
        b->map = NULL;
        return -1;
    }
    memset(b->map, 0, b->size);
    return 0;
}

static void drm_destroy_buf(int fd, drm_buf_t *b) {
    if (b->map) munmap(b->map, b->size);
    if (b->fb_id) xioctl(fd, DRM_IOCTL_MODE_RMFB, &b->fb_id);
    if (b->handle) {
        struct drm_mode_destroy_dumb dreq = {.handle = b->handle};
        xioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dreq);
    }
    memset(b, 0, sizeof(*b));
}

static int connector_priority(uint32_t type) {
    switch (type) {
        case DRM_MODE_CONNECTOR_DisplayPort: return 100;
        case DRM_MODE_CONNECTOR_HDMIA:       return 95;
        case DRM_MODE_CONNECTOR_HDMIB:       return 90;
        case DRM_MODE_CONNECTOR_eDP:         return 80;
        case DRM_MODE_CONNECTOR_DSI:         return 50;
        default:                             return 10;
    }
}

static int read_samsung_panel_vrr(int *out_hs) {
    FILE *f = fopen("/sys/class/lcd/panel/vrr", "r");
    if (!f) return -1;
    int hz = -1, hs = -1;
    if (fscanf(f, "%d %d", &hz, &hs) < 1) hz = -1;
    fclose(f);
    if (out_hs) *out_hs = hs;
    return hz;
}

static void set_samsung_vrr_lfd_fix(int fix) {
    FILE *f = fopen("/sys/class/lcd/panel/vrr_lfd", "w");
    if (!f) return;
    fprintf(f, "client=disp scope=normal fix=%d\n", fix ? 1 : 0);
    fclose(f);
}

static int drm_init(kms_ctx_t *d, const char *dev_path, int force_rotate) {
    memset(d, 0, sizeof(*d));
    d->fd = open(dev_path, O_RDWR | O_CLOEXEC);
    if (d->fd < 0) {
        perror("open /dev/dri/card0");
        return -1;
    }
    if (xioctl(d->fd, DRM_IOCTL_SET_MASTER, NULL) < 0) {
        fprintf(stderr, "WARN: DRM_IOCTL_SET_MASTER failed (%s), continuing...\n", strerror(errno));
    }

    struct drm_mode_card_res res = {0};
    if (xioctl(d->fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
        perror("DRM_IOCTL_MODE_GETRESOURCES");
        return -1;
    }
    uint32_t *conns = calloc(res.count_connectors ? res.count_connectors : 1, sizeof(uint32_t));
    uint32_t *crtcs = calloc(res.count_crtcs ? res.count_crtcs : 1, sizeof(uint32_t));
    uint32_t *encs  = calloc(res.count_encoders ? res.count_encoders : 1, sizeof(uint32_t));
    uint32_t *fbs   = calloc(res.count_fbs ? res.count_fbs : 1, sizeof(uint32_t));
    res.connector_id_ptr = (uint64_t)(uintptr_t)conns;
    res.crtc_id_ptr      = (uint64_t)(uintptr_t)crtcs;
    res.encoder_id_ptr   = (uint64_t)(uintptr_t)encs;
    res.fb_id_ptr        = (uint64_t)(uintptr_t)fbs;
    if (xioctl(d->fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
        perror("DRM_IOCTL_MODE_GETRESOURCES (2)");
        free(conns); free(crtcs); free(encs); free(fbs);
        return -1;
    }

    int best_prio = -1;
    uint32_t best_conn = 0, best_crtc = 0;
    struct drm_mode_modeinfo best_mode = {0};
    struct drm_mode_modeinfo alt_mode = {0};
    bool has_alt_mode = false;

    for (uint32_t i = 0; i < res.count_connectors; i++) {
        struct drm_mode_get_connector c = {0};
        c.connector_id = conns[i];
        if (xioctl(d->fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) continue;
        if (c.connection != 1 || c.count_modes == 0) continue;
        if (c.connector_type == DRM_MODE_CONNECTOR_VIRTUAL ||
            c.connector_type == DRM_MODE_CONNECTOR_WRITEBACK) continue;

        struct drm_mode_modeinfo *modes = calloc(c.count_modes, sizeof(*modes));
        uint32_t *cencs = calloc(c.count_encoders ? c.count_encoders : 1, sizeof(uint32_t));
        uint32_t *props = calloc(c.count_props ? c.count_props : 1, sizeof(uint32_t));
        uint64_t *pvals = calloc(c.count_props ? c.count_props : 1, sizeof(uint64_t));
        c.modes_ptr    = (uint64_t)(uintptr_t)modes;
        c.encoders_ptr = (uint64_t)(uintptr_t)cencs;
        c.props_ptr    = (uint64_t)(uintptr_t)props;
        c.prop_values_ptr = (uint64_t)(uintptr_t)pvals;
        if (xioctl(d->fd, DRM_IOCTL_MODE_GETCONNECTOR, &c) < 0) {
            free(modes); free(cencs); free(props); free(pvals);
            continue;
        }

        uint32_t crtc_id = 0;
        if (c.encoder_id) {
            struct drm_mode_get_encoder e = {.encoder_id = c.encoder_id};
            if (xioctl(d->fd, DRM_IOCTL_MODE_GETENCODER, &e) == 0 && e.crtc_id)
                crtc_id = e.crtc_id;
        }
        if (!crtc_id) {
            for (uint32_t ei = 0; ei < c.count_encoders && !crtc_id; ei++) {
                struct drm_mode_get_encoder e = {.encoder_id = cencs[ei]};
                if (xioctl(d->fd, DRM_IOCTL_MODE_GETENCODER, &e) == 0) {
                    for (uint32_t ci = 0; ci < res.count_crtcs; ci++) {
                        if (e.possible_crtcs & (1u << ci)) { crtc_id = crtcs[ci]; break; }
                    }
                }
            }
        }
        int prio = connector_priority(c.connector_type);
        if (crtc_id && prio > best_prio) {
            best_prio = prio;
            best_conn = c.connector_id;
            best_crtc = crtc_id;
            best_mode = modes[0];
            for (uint32_t mi = 0; mi < c.count_modes; mi++) {
                if (modes[mi].type & DRM_MODE_TYPE_PREFERRED) { best_mode = modes[mi]; break; }
            }
            /* Pick an alternate same-resolution refresh mode (prefer 60 Hz) so we can bounce
             * modeset while panel_initialized==1 if Samsung LTPO VRR stayed parked at 30/60 Hz. */
            has_alt_mode = false;
            for (uint32_t mi = 0; mi < c.count_modes; mi++) {
                if (modes[mi].hdisplay == best_mode.hdisplay &&
                    modes[mi].vdisplay == best_mode.vdisplay &&
                    modes[mi].vrefresh != best_mode.vrefresh) {
                    if (!has_alt_mode || modes[mi].vrefresh == 60) {
                        alt_mode = modes[mi];
                        has_alt_mode = true;
                        if (modes[mi].vrefresh == 60) break;
                    }
                }
            }
        }
        free(modes); free(cencs); free(props); free(pvals);
    }
    free(conns); free(crtcs); free(encs); free(fbs);

    if (!best_conn || !best_crtc) {
        fprintf(stderr, "ERROR: no connected DRM connector/CRTC found on %s\n", dev_path);
        return -1;
    }

    d->conn_id = best_conn;
    d->crtc_id = best_crtc;
    d->mode = best_mode;
    d->w = best_mode.hdisplay;
    d->h = best_mode.vdisplay;
    d->rotate_cw90 = (force_rotate >= 0) ? (force_rotate != 0) : false;

    if (drm_create_buf(d->fd, d->w, d->h, &d->bufs[0]) < 0 ||
        drm_create_buf(d->fd, d->w, d->h, &d->bufs[1]) < 0) {
        return -1;
    }

    struct drm_mode_crtc crtc = {0};
    crtc.set_connectors_ptr = (uint64_t)(uintptr_t)&d->conn_id;
    crtc.count_connectors = 1;
    crtc.crtc_id = d->crtc_id;
    crtc.fb_id = d->bufs[0].fb_id;
    crtc.mode_valid = 1;
    crtc.mode = d->mode;
    if (xioctl(d->fd, DRM_IOCTL_MODE_SETCRTC, &crtc) < 0) {
        perror("DRM_IOCTL_MODE_SETCRTC");
        return -1;
    }

    /* On Samsung SM8750 LTPO panels (msm_drm ss_vrr_apply_dsi_bridge_mode_fixup),
     * VRR switch is skipped while panel_initialized==0 (first OFF->ON SETCRTC), leaving
     * the DDIC hardware TE stuck at whatever idle rate One UI last used (often 30 Hz!).
     * Now that panel_initialized==1, bounce alt_mode -> best_mode if VRR != target Hz,
     * then pin LFD fix=1 so LTPO stays at full 120 Hz TE for iOS zero-copy scanout. */
    int hs = -1;
    int cur_vrr = read_samsung_panel_vrr(&hs);
    if (cur_vrr > 0 && cur_vrr != (int)d->mode.vrefresh && has_alt_mode) {
        fprintf(stderr, "[oneos-ios-drm] Samsung panel VRR stuck at %d Hz (hs=%d, want %u Hz); bouncing %s -> %s...\n",
                cur_vrr, hs, d->mode.vrefresh, alt_mode.name, d->mode.name);
        crtc.fb_id = d->bufs[1].fb_id;
        crtc.mode = alt_mode;
        xioctl(d->fd, DRM_IOCTL_MODE_SETCRTC, &crtc);
        usleep(50000);
        crtc.fb_id = d->bufs[0].fb_id;
        crtc.mode = d->mode;
        xioctl(d->fd, DRM_IOCTL_MODE_SETCRTC, &crtc);
        usleep(50000);
        cur_vrr = read_samsung_panel_vrr(&hs);
    }
    if (cur_vrr > 0) {
        set_samsung_vrr_lfd_fix(1);
        fprintf(stderr, "[oneos-ios-drm] Samsung panel VRR=%d Hz (hs=%d), LFD fix=1\n", cur_vrr, hs);
    }

    fprintf(stderr, "[oneos-ios-drm] Active DRM output: conn=%u crtc=%u mode=%ux%u@%uHz rotate_cw90=%d\n",
            d->conn_id, d->crtc_id, d->w, d->h, d->mode.vrefresh, d->rotate_cw90);
    return 0;
}

static void drm_present(kms_ctx_t *d, int buf_idx) {
    struct drm_mode_crtc crtc = {0};
    crtc.set_connectors_ptr = (uint64_t)(uintptr_t)&d->conn_id;
    crtc.count_connectors = 1;
    crtc.crtc_id = d->crtc_id;
    crtc.fb_id = d->bufs[buf_idx].fb_id;
    crtc.mode_valid = 1;
    crtc.mode = d->mode;
    xioctl(d->fd, DRM_IOCTL_MODE_SETCRTC, &crtc);

    struct drm_clip_rect clip = {0, 0, (unsigned short)d->w, (unsigned short)d->h};
    struct drm_mode_fb_dirty_cmd dirty = {0};
    dirty.fb_id = d->bufs[buf_idx].fb_id;
    dirty.num_clips = 1;
    dirty.clips_ptr = (uint64_t)(uintptr_t)&clip;
    xioctl(d->fd, DRM_IOCTL_MODE_DIRTYFB, &dirty);
    d->front = buf_idx;
}

static void drm_close(kms_ctx_t *d) {
    if (d->fd >= 0) {
        drm_destroy_buf(d->fd, &d->bufs[0]);
        drm_destroy_buf(d->fd, &d->bufs[1]);
        xioctl(d->fd, DRM_IOCTL_DROP_MASTER, NULL);
        close(d->fd);
        d->fd = -1;
    }
}

/* ==================== RFB 3.8 Client ==================== */

typedef struct {
    int fd;
    uint16_t w, h;
    uint32_t *fb; /* host-endian XRGB8888, w*h */
    pthread_mutex_t tx_lock;
} rfb_ctx_t;

static int recv_exact(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n > 0) {
        ssize_t r = recv(fd, p, n, 0);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int send_all(int fd, const void *buf, size_t n) {
    const uint8_t *p = buf;
    while (n > 0) {
        ssize_t w = send(fd, p, n, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static int rfb_connect(rfb_ctx_t *r, const char *host, int port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    int rcvbuf = 16 * 1024 * 1024;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, host, &addr.sin_addr);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }

    char ver[12];
    if (recv_exact(fd, ver, 12) < 0) goto fail;
    if (send_all(fd, "RFB 003.008\n", 12) < 0) goto fail;

    uint8_t ntypes = 0;
    if (recv_exact(fd, &ntypes, 1) < 0 || ntypes == 0) goto fail;
    uint8_t types[256];
    if (recv_exact(fd, types, ntypes) < 0) goto fail;
    uint8_t sec = 1; /* SecurityType None */
    if (send_all(fd, &sec, 1) < 0) goto fail;
    uint32_t sres = 1;
    if (recv_exact(fd, &sres, 4) < 0 || ntohl(sres) != 0) goto fail;

    uint8_t shared = 1;
    if (send_all(fd, &shared, 1) < 0) goto fail;
    uint8_t init[24];
    if (recv_exact(fd, init, 24) < 0) goto fail;
    uint16_t w = (uint16_t)((init[0] << 8) | init[1]);
    uint16_t h = (uint16_t)((init[2] << 8) | init[3]);
    uint32_t nlen = ((uint32_t)init[20] << 24) | ((uint32_t)init[21] << 16) |
                    ((uint32_t)init[22] << 8) | (uint32_t)init[23];
    if (nlen > 0) {
        char *name = malloc(nlen + 1);
        if (!name || recv_exact(fd, name, nlen) < 0) { free(name); goto fail; }
        free(name);
    }

    /* SetPixelFormat: 32bpp, depth 24, little-endian, true-color, R=16 G=8 B=0 (XRGB8888) */
    uint8_t spf[20] = {
        0, 0, 0, 0,
        32, 24, 0, 1,
        0, 255, 0, 255, 0, 255,
        16, 8, 0,
        0, 0, 0
    };
    if (send_all(fd, spf, sizeof(spf)) < 0) goto fail;

    /* SetEncodings: Raw (0), CopyRect (1), DesktopSize (-223) */
    uint8_t enc[16] = {2, 0, 0, 3,
                       0, 0, 0, 0,
                       0, 0, 0, 1,
                       0xff, 0xff, 0xff, 0x21};
    if (send_all(fd, enc, sizeof(enc)) < 0) goto fail;

    uint32_t *fb = calloc((size_t)w * (size_t)h, sizeof(uint32_t));
    if (!fb) goto fail;
    pthread_mutex_lock(&r->tx_lock);
    r->fd = fd;
    r->w = w;
    r->h = h;
    r->fb = fb;
    pthread_mutex_unlock(&r->tx_lock);
    fprintf(stderr, "[oneos-ios-drm] Connected RFB %s:%d (%ux%u)\n", host, port, w, h);
    return 0;

fail:
    close(fd);
    return -1;
}

static int rfb_request_update(rfb_ctx_t *r, bool incremental) {
    pthread_mutex_lock(&r->tx_lock);
    if (r->fd < 0) {
        pthread_mutex_unlock(&r->tx_lock);
        return -1;
    }
    uint8_t req[10] = {
        3, incremental ? 1 : 0,
        0, 0, 0, 0,
        (uint8_t)(r->w >> 8), (uint8_t)(r->w & 0xff),
        (uint8_t)(r->h >> 8), (uint8_t)(r->h & 0xff)
    };
    int rc = send_all(r->fd, req, sizeof(req));
    pthread_mutex_unlock(&r->tx_lock);
    return rc;
}

static void rfb_send_pointer(rfb_ctx_t *r, uint8_t mask, int x, int y) {
    pthread_mutex_lock(&r->tx_lock);
    if (r->fd < 0) {
        pthread_mutex_unlock(&r->tx_lock);
        return;
    }
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= r->w) x = r->w - 1;
    if (y >= r->h) y = r->h - 1;
    uint8_t msg[6] = {
        5, mask,
        (uint8_t)((x >> 8) & 0xff), (uint8_t)(x & 0xff),
        (uint8_t)((y >> 8) & 0xff), (uint8_t)(y & 0xff)
    };
    send_all(r->fd, msg, sizeof(msg));
    pthread_mutex_unlock(&r->tx_lock);
}

static void rfb_send_key(rfb_ctx_t *r, bool down, uint32_t sym) {
    if (sym == 0) return;
    pthread_mutex_lock(&r->tx_lock);
    if (r->fd < 0) {
        pthread_mutex_unlock(&r->tx_lock);
        return;
    }
    uint8_t msg[8] = {
        4, down ? 1 : 0, 0, 0,
        (uint8_t)((sym >> 24) & 0xff), (uint8_t)((sym >> 16) & 0xff),
        (uint8_t)((sym >> 8) & 0xff),  (uint8_t)(sym & 0xff)
    };
    send_all(r->fd, msg, sizeof(msg));
    pthread_mutex_unlock(&r->tx_lock);
}

/* Returns 1 if framebuffer updated, 0 if non-fb message, -1 on error */
static int rfb_read_msg(rfb_ctx_t *r) {
    uint8_t mtype = 0;
    if (recv_exact(r->fd, &mtype, 1) < 0) return -1;
    if (mtype == 0) { /* FramebufferUpdate */
        uint8_t hdr[3];
        if (recv_exact(r->fd, hdr, 3) < 0) return -1;
        uint16_t nrects = (uint16_t)((hdr[1] << 8) | hdr[2]);
        for (uint16_t i = 0; i < nrects; i++) {
            uint8_t rh[12];
            if (recv_exact(r->fd, rh, 12) < 0) return -1;
            uint16_t rx = (uint16_t)((rh[0] << 8) | rh[1]);
            uint16_t ry = (uint16_t)((rh[2] << 8) | rh[3]);
            uint16_t rw = (uint16_t)((rh[4] << 8) | rh[5]);
            uint16_t rh_h = (uint16_t)((rh[6] << 8) | rh[7]);
            int32_t enc = (int32_t)(((uint32_t)rh[8] << 24) | ((uint32_t)rh[9] << 16) |
                                    ((uint32_t)rh[10] << 8) | (uint32_t)rh[11]);
            if (enc == 0) { /* Raw */
                size_t row_bytes = (size_t)rw * 4;
                uint32_t *tmp = NULL;
                if (rx + rw > r->w || ry + rh_h > r->h) {
                    tmp = malloc(row_bytes);
                }
                for (uint16_t y = 0; y < rh_h; y++) {
                    if (!tmp) {
                        if (recv_exact(r->fd, &r->fb[(size_t)(ry + y) * r->w + rx], row_bytes) < 0)
                            return -1;
                    } else {
                        if (recv_exact(r->fd, tmp, row_bytes) < 0) { free(tmp); return -1; }
                    }
                }
                free(tmp);
            } else if (enc == 1) { /* CopyRect */
                uint8_t xy[4];
                if (recv_exact(r->fd, xy, 4) < 0) return -1;
                uint16_t sx = (uint16_t)((xy[0] << 8) | xy[1]);
                uint16_t sy = (uint16_t)((xy[2] << 8) | xy[3]);
                if (sx + rw <= r->w && sy + rh_h <= r->h && rx + rw <= r->w && ry + rh_h <= r->h) {
                    uint32_t *tmp = malloc((size_t)rw * rh_h * 4);
                    if (tmp) {
                        for (uint16_t y = 0; y < rh_h; y++)
                            memcpy(&tmp[(size_t)y * rw], &r->fb[(size_t)(sy + y) * r->w + sx], (size_t)rw * 4);
                        for (uint16_t y = 0; y < rh_h; y++)
                            memcpy(&r->fb[(size_t)(ry + y) * r->w + rx], &tmp[(size_t)y * rw], (size_t)rw * 4);
                        free(tmp);
                    }
                }
            } else if (enc == -223) { /* DesktopSize */
                free(r->fb);
                r->w = rw;
                r->h = rh_h;
                r->fb = calloc((size_t)r->w * (size_t)r->h, sizeof(uint32_t));
                fprintf(stderr, "[oneos-ios-drm] RFB resized to %ux%u\n", r->w, r->h);
            } else {
                fprintf(stderr, "WARN: unsupported RFB encoding %d\n", enc);
                return -1;
            }
        }
        return 1;
    } else if (mtype == 1) { /* SetColourMapEntries */
        uint8_t hdr[5];
        if (recv_exact(r->fd, hdr, 5) < 0) return -1;
        uint16_t nc = (uint16_t)((hdr[3] << 8) | hdr[4]);
        uint8_t skip[6];
        for (uint16_t i = 0; i < nc; i++) if (recv_exact(r->fd, skip, 6) < 0) return -1;
    } else if (mtype == 2) { /* Bell */
    } else if (mtype == 3) { /* ServerCutText */
        uint8_t hdr[7];
        if (recv_exact(r->fd, hdr, 7) < 0) return -1;
        uint32_t len = ((uint32_t)hdr[3] << 24) | ((uint32_t)hdr[4] << 16) |
                       ((uint32_t)hdr[5] << 8) | (uint32_t)hdr[6];
        uint8_t buf[256];
        while (len > 0) {
            size_t chunk = len > sizeof(buf) ? sizeof(buf) : len;
            if (recv_exact(r->fd, buf, chunk) < 0) return -1;
            len -= (uint32_t)chunk;
        }
    } else {
        return -1;
    }
    return 0;
}

/* ==================== Blit (direct or 90° CW landscape on portrait DSI-1) ==================== */

static void blit_to_drm(kms_ctx_t *d, const rfb_ctx_t *r) {
    int back = 1 - d->front;
    uint32_t *dst = d->bufs[back].map;
    uint32_t dst_stride = d->bufs[back].pitch / 4;
    uint32_t sw = r->w, sh = r->h;
    if (!sw || !sh || !r->fb) return;

    if (!d->rotate_cw90) {
        /* 1:1 / aspect-fit landscape onto external DP-1 / HDMI */
        uint32_t dw = d->w, dh = d->h;
        for (uint32_t dy = 0; dy < dh; dy++) {
            uint32_t sy = (uint32_t)((uint64_t)dy * sh / dh);
            const uint32_t *srow = &r->fb[(size_t)sy * sw];
            uint32_t *drow = &dst[(size_t)dy * dst_stride];
            for (uint32_t dx = 0; dx < dw; dx++) {
                uint32_t sx = (uint32_t)((uint64_t)dx * sw / dw);
                drow[dx] = srow[sx];
            }
        }
    } else {
        /* Portrait panel (w=1080, h=2340): landscape guest (sw x sh) rotated 90° CW.
           Panel top (dy=0) = guest left (sx=0); panel bottom (dy=h-1) = guest right (sx=sw-1).
           Panel right (dx=w-1) = guest top (sy=0); panel left (dx=0) = guest bottom (sy=sh-1). */
        uint32_t pw = d->w, ph = d->h;
        /* Precompute source Y for each panel X */
        uint32_t sy_lut[4096];
        for (uint32_t dx = 0; dx < pw && dx < 4096; dx++) {
            sy_lut[dx] = (uint32_t)((uint64_t)(pw - 1 - dx) * sh / pw);
        }
        for (uint32_t dy = 0; dy < ph; dy++) {
            uint32_t sx = (uint32_t)((uint64_t)dy * sw / ph);
            uint32_t *drow = &dst[(size_t)dy * dst_stride];
            for (uint32_t dx = 0; dx < pw; dx++) {
                drow[dx] = r->fb[(size_t)sy_lut[dx] * sw + sx];
            }
        }
    }
    drm_present(d, back);
}

/* ==================== evdev Input (touch, mouse, keyboard, Vol+/Vol-) ==================== */

#define MAX_EVDEVS 24
#define MAX_SLOTS  10

typedef enum { EV_NONE = 0, EV_TOUCH, EV_MOUSE, EV_KBD, EV_KEYS } ev_kind_t;

typedef struct {
    int fd;
    ev_kind_t kind;
    int32_t min_x, max_x, min_y, max_y;
    int slot;
    int32_t slot_id[MAX_SLOTS];
    int32_t slot_x[MAX_SLOTS];
    int32_t slot_y[MAX_SLOTS];
} ev_dev_t;

static bool test_bit(const uint8_t *bits, int bit) {
    return (bits[bit / 8] & (1u << (bit % 8))) != 0;
}

static uint32_t linux_key_to_x11(uint16_t code, bool shift) {
    static const char lower[60] = {
        [KEY_1]='1',[KEY_2]='2',[KEY_3]='3',[KEY_4]='4',[KEY_5]='5',
        [KEY_6]='6',[KEY_7]='7',[KEY_8]='8',[KEY_9]='9',[KEY_0]='0',
        [KEY_MINUS]='-',[KEY_EQUAL]='=',
        [KEY_Q]='q',[KEY_W]='w',[KEY_E]='e',[KEY_R]='r',[KEY_T]='t',[KEY_Y]='y',[KEY_U]='u',[KEY_I]='i',[KEY_O]='o',[KEY_P]='p',
        [KEY_LEFTBRACE]='[',[KEY_RIGHTBRACE]=']',
        [KEY_A]='a',[KEY_S]='s',[KEY_D]='d',[KEY_F]='f',[KEY_G]='g',[KEY_H]='h',[KEY_J]='j',[KEY_K]='k',[KEY_L]='l',
        [KEY_SEMICOLON]=';',[KEY_APOSTROPHE]='\'',[KEY_GRAVE]='`',[KEY_BACKSLASH]='\\',
        [KEY_Z]='z',[KEY_X]='x',[KEY_C]='c',[KEY_V]='v',[KEY_B]='b',[KEY_N]='n',[KEY_M]='m',
        [KEY_COMMA]=',',[KEY_DOT]='.',[KEY_SLASH]='/',[KEY_SPACE]=' '
    };
    static const char upper[60] = {
        [KEY_1]='!',[KEY_2]='@',[KEY_3]='#',[KEY_4]='$',[KEY_5]='%',
        [KEY_6]='^',[KEY_7]='&',[KEY_8]='*',[KEY_9]='(',[KEY_0]=')',
        [KEY_MINUS]='_',[KEY_EQUAL]='+',
        [KEY_Q]='Q',[KEY_W]='W',[KEY_E]='E',[KEY_R]='R',[KEY_T]='T',[KEY_Y]='Y',[KEY_U]='U',[KEY_I]='I',[KEY_O]='O',[KEY_P]='P',
        [KEY_LEFTBRACE]='{',[KEY_RIGHTBRACE]='}',
        [KEY_A]='A',[KEY_S]='S',[KEY_D]='D',[KEY_F]='F',[KEY_G]='G',[KEY_H]='H',[KEY_J]='J',[KEY_K]='K',[KEY_L]='L',
        [KEY_SEMICOLON]=':',[KEY_APOSTROPHE]='"',[KEY_GRAVE]='~',[KEY_BACKSLASH]='|',
        [KEY_Z]='Z',[KEY_X]='X',[KEY_C]='C',[KEY_V]='V',[KEY_B]='B',[KEY_N]='N',[KEY_M]='M',
        [KEY_COMMA]='<',[KEY_DOT]='>',[KEY_SLASH]='?',[KEY_SPACE]=' '
    };
    if (code < 60) {
        char c = shift ? upper[code] : lower[code];
        if (c) return (uint32_t)(unsigned char)c;
    }
    switch (code) {
        case KEY_ESC:       return 0xFF1B;
        case KEY_BACKSPACE: return 0xFF08;
        case KEY_TAB:       return 0xFF09;
        case KEY_ENTER:     return 0xFF0D;
        case KEY_LEFTCTRL:  return 0xFFE3;
        case KEY_RIGHTCTRL: return 0xFFE4;
        case KEY_LEFTSHIFT: return 0xFFE1;
        case KEY_RIGHTSHIFT:return 0xFFE2;
        case KEY_LEFTALT:   return 0xFFE9;
        case KEY_RIGHTALT:  return 0xFFEA;
        case KEY_LEFTMETA:  return 0xFFEB;
        case KEY_RIGHTMETA: return 0xFFEC;
        case KEY_CAPSLOCK:  return 0xFFE5;
        case KEY_UP:        return 0xFF52;
        case KEY_DOWN:      return 0xFF54;
        case KEY_LEFT:      return 0xFF51;
        case KEY_RIGHT:     return 0xFF53;
        case KEY_HOME:      return 0xFF50;
        case KEY_END:       return 0xFF57;
        case KEY_PAGEUP:    return 0xFF55;
        case KEY_PAGEDOWN:  return 0xFF56;
        case KEY_INSERT:    return 0xFF63;
        case KEY_DELETE:    return 0xFFFF;
        case KEY_F1:  return 0xFFBE; case KEY_F2:  return 0xFFBF;
        case KEY_F3:  return 0xFFC0; case KEY_F4:  return 0xFFC1;
        case KEY_F5:  return 0xFFC2; case KEY_F6:  return 0xFFC3;
        case KEY_F7:  return 0xFFC4; case KEY_F8:  return 0xFFC5;
        case KEY_F9:  return 0xFFC6; case KEY_F10: return 0xFFC7;
        case KEY_F11: return 0xFFC8; case KEY_F12: return 0xFFC9;
        default: return 0;
    }
}

static int open_evdevs(ev_dev_t *devs, int max_n) {
    int count = 0;
    for (int i = 0; i < 32 && count < max_n; i++) {
        char path[64];
        snprintf(path, sizeof(path), "/dev/input/event%d", i);
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;

        char name[128] = {0};
        ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name);
        uint8_t evbits[(EV_MAX + 7) / 8] = {0};
        uint8_t keybits[(KEY_MAX + 7) / 8] = {0};
        uint8_t absbits[(ABS_MAX + 7) / 8] = {0};
        uint8_t relbits[(REL_MAX + 7) / 8] = {0};
        ioctl(fd, EVIOCGBIT(0, sizeof(evbits)), evbits);
        ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(keybits)), keybits);
        ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(absbits)), absbits);
        ioctl(fd, EVIOCGBIT(EV_REL, sizeof(relbits)), relbits);

        ev_kind_t kind = EV_NONE;
        if (test_bit(evbits, EV_ABS) && test_bit(absbits, ABS_MT_POSITION_X)) {
            kind = EV_TOUCH;
        } else if (test_bit(evbits, EV_REL) && test_bit(relbits, REL_X) && test_bit(keybits, BTN_LEFT)) {
            kind = EV_MOUSE;
        } else if (test_bit(evbits, EV_KEY) && test_bit(keybits, KEY_A) && test_bit(keybits, KEY_ENTER)) {
            kind = EV_KBD;
        } else if (test_bit(evbits, EV_KEY) &&
                   (test_bit(keybits, KEY_VOLUMEUP) || test_bit(keybits, KEY_VOLUMEDOWN))) {
            kind = EV_KEYS;
        }

        if (kind == EV_NONE) { close(fd); continue; }

        ev_dev_t *e = &devs[count++];
        memset(e, 0, sizeof(*e));
        e->fd = fd;
        e->kind = kind;
        for (int s = 0; s < MAX_SLOTS; s++) e->slot_id[s] = -1;

        if (kind == EV_TOUCH) {
            struct input_absinfo ax = {0}, ay = {0};
            ioctl(fd, EVIOCGABS(ABS_MT_POSITION_X), &ax);
            ioctl(fd, EVIOCGABS(ABS_MT_POSITION_Y), &ay);
            e->min_x = ax.minimum; e->max_x = ax.maximum > ax.minimum ? ax.maximum : 1079;
            e->min_y = ay.minimum; e->max_y = ay.maximum > ay.minimum ? ay.maximum : 2339;
        }
        fprintf(stderr, "[oneos-ios-drm] Input %s: '%s' kind=%d\n", path, name, kind);
    }
    return count;
}

typedef struct {
    ev_dev_t *evdevs;
    int nev;
    rfb_ctx_t *rfb;
    bool rotate_cw90;
} input_thread_arg_t;

static void *input_thread_fn(void *arg) {
    input_thread_arg_t *in = (input_thread_arg_t *)arg;
    bool vol_up = false, vol_down = false;
    uint64_t chord_start = 0;
    bool shift_down = false;
    int cur_x = 540, cur_y = 1170;
    uint8_t btn_mask = 0;

    while (!g_stop) {
        struct pollfd pfds[MAX_EVDEVS];
        for (int i = 0; i < in->nev; i++) {
            pfds[i].fd = in->evdevs[i].fd;
            pfds[i].events = POLLIN;
            pfds[i].revents = 0;
        }
        int rc = poll(pfds, (nfds_t)in->nev, 20);
        if (rc < 0 && errno != EINTR) break;

        for (int i = 0; i < in->nev; i++) {
            if (!(pfds[i].revents & POLLIN)) continue;
            ev_dev_t *e = &in->evdevs[i];
            struct input_event ev;
            while (read(e->fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                if (ev.type == EV_KEY && ev.code == KEY_VOLUMEUP) {
                    vol_up = (ev.value != 0);
                    chord_start = (vol_up && vol_down) ? now_ms() : 0;
                } else if (ev.type == EV_KEY && ev.code == KEY_VOLUMEDOWN) {
                    vol_down = (ev.value != 0);
                    chord_start = (vol_up && vol_down) ? now_ms() : 0;
                }

                uint16_t rw = in->rfb->w, rh = in->rfb->h;
                if (in->rfb->fd < 0 || rw == 0 || rh == 0) continue;

                if (e->kind == EV_TOUCH) {
                    if (ev.type == EV_ABS) {
                        if (ev.code == ABS_MT_SLOT && ev.value >= 0 && ev.value < MAX_SLOTS)
                            e->slot = ev.value;
                        else if (ev.code == ABS_MT_TRACKING_ID)
                            e->slot_id[e->slot] = ev.value;
                        else if (ev.code == ABS_MT_POSITION_X)
                            e->slot_x[e->slot] = ev.value;
                        else if (ev.code == ABS_MT_POSITION_Y)
                            e->slot_y[e->slot] = ev.value;
                    } else if (ev.type == EV_SYN && ev.code == SYN_REPORT) {
                        int active = 0, first = -1;
                        for (int s = 0; s < MAX_SLOTS; s++) {
                            if (e->slot_id[s] >= 0) {
                                if (first < 0) first = s;
                                active++;
                            }
                        }
                        if (active > 0 && first >= 0) {
                            double nx = (double)(e->slot_x[first] - e->min_x) / (double)(e->max_x - e->min_x);
                            double ny = (double)(e->slot_y[first] - e->min_y) / (double)(e->max_y - e->min_y);
                            if (in->rotate_cw90) {
                                cur_x = (int)(ny * rw);
                                cur_y = (int)((1.0 - nx) * rh);
                            } else {
                                cur_x = (int)(nx * rw);
                                cur_y = (int)(ny * rh);
                            }
                            uint8_t m = (active >= 2) ? 4 : 1; /* 2 fingers = right click */
                            rfb_send_pointer(in->rfb, m, cur_x, cur_y);
                        } else {
                            rfb_send_pointer(in->rfb, 0, cur_x, cur_y);
                        }
                    }
                } else if (e->kind == EV_MOUSE) {
                    if (ev.type == EV_REL) {
                        if (ev.code == REL_X) cur_x += ev.value;
                        else if (ev.code == REL_Y) cur_y += ev.value;
                        else if (ev.code == REL_WHEEL && ev.value != 0) {
                            uint8_t wb = (ev.value > 0) ? 8 : 16;
                            rfb_send_pointer(in->rfb, btn_mask | wb, cur_x, cur_y);
                            rfb_send_pointer(in->rfb, btn_mask, cur_x, cur_y);
                        }
                    } else if (ev.type == EV_KEY) {
                        if (ev.code == BTN_LEFT)        btn_mask = ev.value ? (btn_mask | 1) : (btn_mask & ~1);
                        else if (ev.code == BTN_MIDDLE) btn_mask = ev.value ? (btn_mask | 2) : (btn_mask & ~2);
                        else if (ev.code == BTN_RIGHT)  btn_mask = ev.value ? (btn_mask | 4) : (btn_mask & ~4);
                    } else if (ev.type == EV_SYN && ev.code == SYN_REPORT) {
                        if (cur_x < 0) cur_x = 0; if (cur_x >= rw) cur_x = rw - 1;
                        if (cur_y < 0) cur_y = 0; if (cur_y >= rh) cur_y = rh - 1;
                        rfb_send_pointer(in->rfb, btn_mask, cur_x, cur_y);
                    }
                } else if (e->kind == EV_KBD && ev.type == EV_KEY) {
                    if (ev.code == KEY_LEFTSHIFT || ev.code == KEY_RIGHTSHIFT)
                        shift_down = (ev.value != 0);
                    if (ev.value == 0 || ev.value == 1 || ev.value == 2) {
                        uint32_t sym = linux_key_to_x11(ev.code, shift_down);
                        rfb_send_key(in->rfb, ev.value != 0, sym);
                    }
                }
            }
        }

        if (vol_up && vol_down && chord_start > 0 && (now_ms() - chord_start) >= 1500) {
            fprintf(stderr, "[oneos-ios-drm] Vol+ + Vol- chord detected -> returning to One UI!\n");
            g_stop = 1;
            break;
        }
    }
    return NULL;
}

static int run_kms_sentinel(const char *drm_dev, const char *lock_path, const char *ready_path,
                            const char *pid_path, const char *stop_cmd) {
    int lfd = open(lock_path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lfd < 0) {
        perror("open kms lock");
        return 1;
    }
    if (flock(lfd, LOCK_EX | LOCK_NB) < 0) {
        perror("flock kms lock");
        close(lfd);
        return 1;
    }

    /* Samsung HWC tears down DSI-1 CRTC (CRTC_ID -> 0) when stopped. Light up CRTC via SETCRTC
     * and drop DRM master (keeping fd/FB alive) so crosvm DisplayKms inherits an active 120Hz CRTC. */
    kms_ctx_t hold_drm = {.fd = -1};
    if (drm_init(&hold_drm, drm_dev, 0) == 0) {
        if (xioctl(hold_drm.fd, DRM_IOCTL_DROP_MASTER, NULL) < 0) {
            perror("DRM_IOCTL_DROP_MASTER (sentinel)");
        } else {
            fprintf(stderr, "[oneos-ios-sentinel] CRTC %u lit on conn %u (%ux%u@%uHz) and DRM master released for crosvm\n",
                    hold_drm.crtc_id, hold_drm.conn_id, hold_drm.w, hold_drm.h, hold_drm.mode.vrefresh);
        }
    } else {
        fprintf(stderr, "[oneos-ios-sentinel] Warning: could not pre-light CRTC on %s\n", drm_dev);
    }

    if (ready_path && ready_path[0]) {
        int rfd = open(ready_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (rfd >= 0) close(rfd);
    }

    ev_dev_t all[MAX_EVDEVS];
    int nall = open_evdevs(all, MAX_EVDEVS);
    ev_dev_t keys[MAX_EVDEVS];
    int nkeys = 0;
    for (int i = 0; i < nall; i++) {
        if (all[i].kind == EV_KEYS) {
            keys[nkeys++] = all[i];
        } else {
            close(all[i].fd);
        }
    }
    fprintf(stderr, "[oneos-ios-sentinel] Lock held on %s (%d key devices); hold Vol+ + Vol- 1.5s to return to One UI\n",
            lock_path, nkeys);

    bool vol_up = false, vol_down = false;
    uint64_t chord_start = 0;
    uint64_t last_pid_check = 0;
    pid_t watched_pid = 0;

    while (!g_stop) {
        struct pollfd pfds[MAX_EVDEVS];
        for (int i = 0; i < nkeys; i++) {
            pfds[i].fd = keys[i].fd;
            pfds[i].events = POLLIN;
            pfds[i].revents = 0;
        }
        int rc = poll(pfds, (nfds_t)nkeys, 100);
        if (rc < 0 && errno != EINTR) break;

        for (int i = 0; i < nkeys; i++) {
            if (!(pfds[i].revents & POLLIN)) continue;
            struct input_event ev;
            while (read(keys[i].fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                if (ev.type == EV_KEY && ev.code == KEY_VOLUMEUP) {
                    vol_up = (ev.value != 0);
                    chord_start = (vol_up && vol_down) ? now_ms() : 0;
                } else if (ev.type == EV_KEY && ev.code == KEY_VOLUMEDOWN) {
                    vol_down = (ev.value != 0);
                    chord_start = (vol_up && vol_down) ? now_ms() : 0;
                }
            }
        }

        uint64_t now = now_ms();
        if (vol_up && vol_down && chord_start > 0 && (now - chord_start) >= 1500) {
            fprintf(stderr, "[oneos-ios-sentinel] Vol+ + Vol- chord detected -> stopping VM and restoring One UI!\n");
            if (stop_cmd && stop_cmd[0]) {
                int s = system(stop_cmd);
                (void)s;
            }
            for (int w = 0; w < 40 && watched_pid > 0; w++) {
                if (kill(watched_pid, 0) != 0 && errno == ESRCH) break;
                usleep(100000);
            }
            break;
        }

        if (pid_path && pid_path[0] && (now - last_pid_check) >= 500) {
            last_pid_check = now;
            if (watched_pid <= 0) {
                FILE *pf = fopen(pid_path, "r");
                if (pf) {
                    int p = 0;
                    if (fscanf(pf, "%d", &p) == 1 && p > 1) watched_pid = (pid_t)p;
                    fclose(pf);
                }
            } else if (kill(watched_pid, 0) != 0 && errno == ESRCH) {
                fprintf(stderr, "[oneos-ios-sentinel] Watched VM pid %d exited -> restoring One UI!\n", (int)watched_pid);
                break;
            }
        }
    }

    for (int i = 0; i < nkeys; i++) close(keys[i].fd);
    drm_close(&hold_drm);
    flock(lfd, LOCK_UN);
    close(lfd);
    return 0;
}

int main(int argc, char **argv) {
    const char *host = "127.0.0.1";
    int port = 5900;
    const char *drm_dev = "/dev/dri/card0";
    int force_rotate = -1; /* -1=auto, 0=none, 1=cw90 */
    bool kms_sentinel = false;
    const char *lock_path = "/data/local/tmp/crosvm-kms.lock";
    const char *ready_path = NULL;
    const char *pid_path = NULL;
    const char *stop_cmd = NULL;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--host") && i + 1 < argc) host = argv[++i];
        else if (!strcmp(argv[i], "--port") && i + 1 < argc) port = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--drm") && i + 1 < argc) drm_dev = argv[++i];
        else if (!strcmp(argv[i], "--rotate") && i + 1 < argc) force_rotate = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--kms-sentinel")) kms_sentinel = true;
        else if (!strcmp(argv[i], "--lock") && i + 1 < argc) lock_path = argv[++i];
        else if (!strcmp(argv[i], "--ready-file") && i + 1 < argc) ready_path = argv[++i];
        else if (!strcmp(argv[i], "--pid-file") && i + 1 < argc) pid_path = argv[++i];
        else if (!strcmp(argv[i], "--stop-cmd") && i + 1 < argc) stop_cmd = argv[++i];
    }

    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    if (kms_sentinel) {
        return run_kms_sentinel(drm_dev, lock_path, ready_path, pid_path, stop_cmd);
    }

    kms_ctx_t drm;
    if (drm_init(&drm, drm_dev, force_rotate) < 0) return 1;

    ev_dev_t evdevs[MAX_EVDEVS];
    int nev = open_evdevs(evdevs, MAX_EVDEVS);

    rfb_ctx_t rfb = {.fd = -1, .w = 0, .h = 0, .fb = NULL};
    pthread_mutex_init(&rfb.tx_lock, NULL);

    input_thread_arg_t in_arg = {
        .evdevs = evdevs,
        .nev = nev,
        .rfb = &rfb,
        .rotate_cw90 = drm.rotate_cw90,
    };
    pthread_t in_tid;
    bool has_in_thread = (pthread_create(&in_tid, NULL, input_thread_fn, &in_arg) == 0);
    bool req_inflight = false;

    while (!g_stop) {
        if (rfb.fd < 0) {
            if (rfb_connect(&rfb, host, port) == 0) {
                req_inflight = (rfb_request_update(&rfb, false) == 0);
            } else {
                usleep(200000);
                continue;
            }
        }

        struct pollfd pfd = {.fd = rfb.fd, .events = POLLIN, .revents = 0};
        int rc = poll(&pfd, 1, 50);
        if (rc < 0 && errno != EINTR) break;

        if (pfd.revents & (POLLIN | POLLERR | POLLHUP)) {
            int mr = rfb_read_msg(&rfb);
            if (mr < 0) {
                pthread_mutex_lock(&rfb.tx_lock);
                close(rfb.fd);
                rfb.fd = -1;
                free(rfb.fb);
                rfb.fb = NULL;
                pthread_mutex_unlock(&rfb.tx_lock);
                req_inflight = false;
            } else if (mr == 1) {
                blit_to_drm(&drm, &rfb);
                req_inflight = (rfb_request_update(&rfb, true) == 0);
            }
        } else if (!req_inflight) {
            req_inflight = (rfb_request_update(&rfb, true) == 0);
        }
    }

    g_stop = 1;
    if (has_in_thread) pthread_join(in_tid, NULL);
    pthread_mutex_lock(&rfb.tx_lock);
    if (rfb.fd >= 0) close(rfb.fd);
    rfb.fd = -1;
    free(rfb.fb);
    rfb.fb = NULL;
    pthread_mutex_unlock(&rfb.tx_lock);
    pthread_mutex_destroy(&rfb.tx_lock);
    for (int i = 0; i < nev; i++) close(evdevs[i].fd);
    drm_close(&drm);
    return 0;
}
