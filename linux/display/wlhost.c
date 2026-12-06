// linux-x400: direct zero-copy Wayland host for nested compositors (e.g. cosmic-comp winit backend).
// Eliminates PipeWire screencast double-composition: receives zwp_linux_dmabuf_v1 buffers directly
// from the compositor and hands their dma-buf FDs straight to X400Display over fb.bin.sock (FDM_FRAME),
// while feeding multi-touch, S-Pen, keyboard cover, and trackpad directly via wl_seat.
#define _GNU_SOURCE
#include "fb.h"
#include "fdframe.h"
#include "xdg-shell-server-protocol.h"
#include "xdg-decoration-unstable-v1-server-protocol.h"
#include "linux-dmabuf-unstable-v1-server-protocol.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <math.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/timerfd.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-server-core.h>
#include <wayland-server-protocol.h>
#include <xkbcommon/xkbcommon.h>

#ifndef DRM_FORMAT_ABGR8888
#define DRM_FORMAT_ABGR8888 0x34324241u /* 'AB24' = RGBA8888 in memory */
#define DRM_FORMAT_XBGR8888 0x34324258u /* 'XB24' = RGBx8888 in memory */
#define DRM_FORMAT_ARGB8888 0x34325241u /* 'AR24' = BGRA8888 in memory */
#define DRM_FORMAT_XRGB8888 0x34325258u /* 'XR24' = BGRx8888 in memory */
#endif
#define DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE           0x0800000000000041ULL
#define DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE 0x0800000000000071ULL

static int W = 2112, H = 1320, HZ = 90, ROT = 1, GRAB = 0;
static const char *sock_name = "wayland-host";
static const char *fb_path = "/tmp/fb/fb.bin";
static const char *touch_path = "/dev/input/event8";
static const char *pen_path = "/dev/input/event10";
static const char *kbd_name = "Book Cover Keyboard";
static const char *pad_name = "sec_touchpad_pogo";

static struct wl_display *wl_dpy;
static struct wl_event_loop *ev_loop;
static struct fb_header *fb_hdr;
static int lsock = -1, csock = -1;
static struct wl_event_source *csock_src, *vsync_src, *hotplug_timer;
static int vsync_fd = -1;
static int vsync_armed = 0;
static uint32_t next_buf_id = 1;
static uint64_t frame_seq = 0, sent_frames = 0, replaced_frames = 0;
static uint32_t serial_counter = 1;
static struct timespec t_start, t_last_log;
static uint64_t log_frames = 0;

static uint32_t now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint32_t)((uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u);
}

static uint32_t next_serial(void) { return ++serial_counter; }

/* ---- Forward declarations ---- */
struct dmabuf_buf {
    uint32_t id;
    int fd;
    uint32_t width, height, stride, offset, format;
    uint64_t modifier;
    int sent;
    struct wl_resource *res;
};

struct frame_cb {
    struct wl_resource *res;
    struct wl_list link;
};

struct xsurface {
    struct wl_resource *res;
    struct wl_resource *xdg_surf;
    struct wl_resource *toplevel;
    struct wl_resource *pending_buf_res;
    struct dmabuf_buf *pending_dmabuf;
    int has_pending_buf;
    int is_toplevel;
    int configured;
    struct wl_list pending_cbs;
    struct wl_list active_cbs;
};

static struct xsurface *main_surf = NULL;
static struct dmabuf_buf *inflight = NULL;
static struct dmabuf_buf *pending_frame = NULL;
static struct dmabuf_buf *cached_last = NULL;

/* Track all live dmabufs so we can reset .sent if X400Display reconnects */
static struct dmabuf_buf *live_bufs[64];

static void track_buf_add(struct dmabuf_buf *b)
{
    for (int i = 0; i < 64; i++) if (!live_bufs[i]) { live_bufs[i] = b; return; }
}
static void track_buf_del(struct dmabuf_buf *b)
{
    for (int i = 0; i < 64; i++) if (live_bufs[i] == b) { live_bufs[i] = NULL; return; }
}

/* ---- X400Display socket (fdframe.h) ---- */
static void drop_client(void)
{
    if (csock_src) { wl_event_source_remove(csock_src); csock_src = NULL; }
    if (csock >= 0) { close(csock); csock = -1; }
    if (inflight) {
        if (inflight->res) wl_buffer_send_release(inflight->res);
        inflight = NULL;
    }
    if (pending_frame) {
        if (pending_frame->res) wl_buffer_send_release(pending_frame->res);
        pending_frame = NULL;
    }
    for (int i = 0; i < 64; i++) if (live_bufs[i]) live_bufs[i]->sent = 0;
    fprintf(stderr, "wlhost: display helper disconnected\n");
}

static int send_fd_frame(struct dmabuf_buf *b)
{
    if (csock < 0 || !b || b->fd < 0) return -1;
    int is_rgba = (b->format == DRM_FORMAT_ABGR8888 || b->format == DRM_FORMAT_XBGR8888);
    int is_afbc_ytr = (b->modifier == DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE);
    int is_afbc = (b->modifier == DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE);
    struct fd_msg m = {
        .type = FDM_FRAME,
        .id = b->id,
        .has_fd = !b->sent,
        .width = b->width,
        .height = b->height,
        .stride = b->stride ? b->stride : b->width * 4,
        .offset = b->offset,
        .mapoffset = 0,
        .maxsize = (b->stride ? b->stride : b->width * 4) * b->height,
        .flags = FDF_DMABUF | (is_rgba ? FDF_RGBA : 0) |
                 (is_afbc_ytr ? FDF_AFBC_YTR_SPLIT : (is_afbc ? FDF_AFBC : 0)),
        .seq = ++frame_seq,
    };
    struct iovec iov = { &m, sizeof m };
    char cb[CMSG_SPACE(sizeof(int))];
    memset(cb, 0, sizeof cb);
    struct msghdr mh = { .msg_iov = &iov, .msg_iovlen = 1 };
    if (m.has_fd) {
        mh.msg_control = cb;
        mh.msg_controllen = sizeof cb;
        struct cmsghdr *c = CMSG_FIRSTHDR(&mh);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &b->fd, sizeof(int));
    }
    if (sendmsg(csock, &mh, MSG_NOSIGNAL) != (ssize_t)sizeof m) return -1;
    b->sent = 1;
    inflight = b;
    sent_frames++;
    log_frames++;
    if (fb_hdr) __atomic_store_n(&fb_hdr->seq, frame_seq, __ATOMIC_RELEASE);
    if (log_frames >= 180) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double dt = (now.tv_sec - t_last_log.tv_sec) + (now.tv_nsec - t_last_log.tv_nsec) / 1e9;
        if (dt > 0.0) {
            fprintf(stderr, "wlhost: %llu frames, %.1f fps (%.1fs, replaced %llu, direct dma-buf %ux%u %s %s)\n",
                    (unsigned long long)sent_frames, log_frames / dt, dt,
                    (unsigned long long)replaced_frames, b->width, b->height,
                    is_rgba ? "RGBA" : "BGRA",
                    is_afbc_ytr ? "AFBC-YTR-SPLIT" : (is_afbc ? "AFBC" : "linear"));
        }
        t_last_log = now;
        log_frames = 0;
    }
    return 0;
}

static int on_display_reply(int fd, uint32_t mask, void *data)
{
    (void)data;
    if (mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) { drop_client(); return 0; }
    struct fd_reply r;
    ssize_t n = recv(fd, &r, sizeof r, MSG_DONTWAIT);
    if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) { drop_client(); return 0; }
    if (n != (ssize_t)sizeof r || r.type != FDM_DONE) return 0;
    if (inflight && inflight->id == r.id) {
        struct dmabuf_buf *done_buf = inflight;
        inflight = NULL;
        if (done_buf->res) wl_buffer_send_release(done_buf->res);
        if (pending_frame) {
            struct dmabuf_buf *p = pending_frame;
            pending_frame = NULL;
            if (send_fd_frame(p) < 0) {
                if (p->res) wl_buffer_send_release(p->res);
                drop_client();
            }
        }
        wl_display_flush_clients(wl_dpy);
    }
    return 0;
}

static int on_display_accept(int fd, uint32_t mask, void *data)
{
    (void)mask; (void)data;
    int c = accept4(fd, NULL, NULL, SOCK_CLOEXEC);
    if (c < 0) return 0;
    if (csock >= 0) drop_client();
    csock = c;
    csock_src = wl_event_loop_add_fd(ev_loop, csock, WL_EVENT_READABLE | WL_EVENT_ERROR | WL_EVENT_HANGUP,
                                     on_display_reply, NULL);
    fprintf(stderr, "wlhost: X400Display connected (direct zero-copy dma-buf path active)\n");
    if (cached_last && !inflight) {
        if (send_fd_frame(cached_last) < 0) drop_client();
    }
    return 0;
}

/* ---- 90 Hz vsync frame callback pacing ---- */
static void fire_surface_cbs(struct xsurface *s)
{
    uint32_t t = now_ms();
    struct frame_cb *cb, *tmp;
    wl_list_for_each_safe(cb, tmp, &s->active_cbs, link) {
        wl_list_remove(&cb->link);
        wl_resource_set_user_data(cb->res, NULL);
        wl_callback_send_done(cb->res, t);
        wl_resource_destroy(cb->res);
        free(cb);
    }
}

static uint64_t next_vsync_ns;
static uint32_t last_input_ms = 0;
static int idle_hz = 30;
static int touch_via_pointer = 1; /* cosmic-comp winit drops wl_touch; pointer mode gives instant 1-finger tap/drag + 2-finger scroll */

/* ---- Exynos Mali-G68 + Cortex-A78 big-core touch-boost (zero idle drain) ---- */
static int gpu_boost_fd = -1;
static int cpu_boost_fd = -1;
static int input_boosted = 0;
static int gpu_boost_khz = 455000;
static int gpu_base_khz = 221000;
static int cpu_boost_khz = 1536000;
static int cpu_base_khz = 533000;
static struct wl_event_source *gpu_boost_timer = NULL;

static void sysfs_write_khz(int fd, int khz)
{
    if (fd < 0) return;
    char buf[32];
    int n = snprintf(buf, sizeof buf, "%d\n", khz);
    if (n > 0) {
        ssize_t r = pwrite(fd, buf, (size_t)n, 0);
        (void)r;
    }
}

static int on_gpu_boost_timeout(void *data)
{
    (void)data;
    if (input_boosted) {
        sysfs_write_khz(gpu_boost_fd, gpu_base_khz);
        sysfs_write_khz(cpu_boost_fd, cpu_base_khz);
        input_boosted = 0;
    }
    return 0;
}

static void gpu_boost_init(void)
{
    const char *en = getenv("X400_GPU_BOOST");
    if (!(en && en[0] == '0')) {
        const char *khz = getenv("X400_GPU_BOOST_KHZ");
        if (khz && atoi(khz) >= 221000) gpu_boost_khz = atoi(khz);
        gpu_boost_fd = open("/sys/kernel/gpu/gpu_min_clock", O_RDWR | O_CLOEXEC);
        if (gpu_boost_fd >= 0) {
            char buf[32] = {0};
            if (pread(gpu_boost_fd, buf, sizeof(buf) - 1, 0) > 0 && atoi(buf) > 0)
                gpu_base_khz = atoi(buf);
        }
    }
    const char *cen = getenv("X400_CPU_BOOST");
    if (!(cen && cen[0] == '0')) {
        const char *ckhz = getenv("X400_CPU_BOOST_KHZ");
        if (ckhz && atoi(ckhz) >= 533000) cpu_boost_khz = atoi(ckhz);
        cpu_boost_fd = open("/sys/devices/system/cpu/cpufreq/policy4/scaling_min_freq", O_RDWR | O_CLOEXEC);
        if (cpu_boost_fd >= 0) {
            char buf[32] = {0};
            if (pread(cpu_boost_fd, buf, sizeof(buf) - 1, 0) > 0 && atoi(buf) > 0)
                cpu_base_khz = atoi(buf);
        }
    }
    if (gpu_boost_fd >= 0 || cpu_boost_fd >= 0) {
        gpu_boost_timer = wl_event_loop_add_timer(ev_loop, on_gpu_boost_timeout, NULL);
        fprintf(stderr, "wlhost: touch-boost enabled (GPU %d->%d kHz, A78 %d->%d kHz, 1.5s hold)\n",
                gpu_base_khz, gpu_boost_fd >= 0 ? gpu_boost_khz : 0,
                cpu_base_khz, cpu_boost_fd >= 0 ? cpu_boost_khz : 0);
    }
}

static void note_input(void)
{
    uint32_t t = now_ms();
    int was_idle = (t - last_input_ms) >= 2500;
    last_input_ms = t;
    if (gpu_boost_timer) {
        if (!input_boosted) {
            sysfs_write_khz(gpu_boost_fd, gpu_boost_khz);
            sysfs_write_khz(cpu_boost_fd, cpu_boost_khz);
            input_boosted = 1;
        }
        wl_event_source_timer_update(gpu_boost_timer, 1500);
    }
    if (was_idle && vsync_armed && main_surf && !wl_list_empty(&main_surf->active_cbs)) {
        /* Wake immediately from 30 Hz idle pacing back to 90 Hz on first input event */
        struct itimerspec off = { {0, 0}, {0, 0} };
        timerfd_settime(vsync_fd, 0, &off, NULL);
        vsync_armed = 0;
        next_vsync_ns = 0;
        fire_surface_cbs(main_surf);
        wl_display_flush_clients(wl_dpy);
    }
}

static void arm_vsync(void)
{
    if (vsync_fd < 0 || vsync_armed) return;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t now = (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    uint32_t cur_ms = now_ms();
    int target_hz = (cur_ms - last_input_ms < 2500 || idle_hz <= 0 || idle_hz >= HZ) ? HZ : idle_hz;
    uint64_t period = 1000000000ULL / (uint64_t)target_hz;
    if (next_vsync_ns == 0 || now >= next_vsync_ns + 4 * period) {
        next_vsync_ns = now + period;
    } else if (next_vsync_ns <= now) {
        uint64_t missed = (now - next_vsync_ns) / period + 1;
        next_vsync_ns += missed * period;
    }
    struct itimerspec its = {
        .it_value = { (time_t)(next_vsync_ns / 1000000000ULL), (long)(next_vsync_ns % 1000000000ULL) }
    };
    timerfd_settime(vsync_fd, TFD_TIMER_ABSTIME, &its, NULL);
    vsync_armed = 1;
}

static int on_vsync_tick(int fd, uint32_t mask, void *data)
{
    (void)mask; (void)data;
    uint64_t exp = 0;
    if (read(fd, &exp, sizeof exp) < 0) return 0;
    vsync_armed = 0;
    if (main_surf && !wl_list_empty(&main_surf->active_cbs)) {
        fire_surface_cbs(main_surf);
        wl_display_flush_clients(wl_dpy);
    }
    return 0;
}

/* ---- zwp_linux_dmabuf_v1 ---- */
static void dmabuf_buf_destroy_res(struct wl_resource *res)
{
    struct dmabuf_buf *b = wl_resource_get_user_data(res);
    if (!b) return;
    if (b == inflight) inflight = NULL;
    if (b == pending_frame) pending_frame = NULL;
    if (b == cached_last) cached_last = NULL;
    if (csock >= 0 && b->sent) {
        struct fd_msg m = { .type = FDM_DROP, .id = b->id };
        if (send(csock, &m, sizeof m, MSG_NOSIGNAL) != (ssize_t)sizeof m) drop_client();
    }
    track_buf_del(b);
    if (b->fd >= 0) close(b->fd);
    free(b);
}

static void dmabuf_buf_destroy_req(struct wl_client *client, struct wl_resource *res)
{
    (void)client;
    wl_resource_destroy(res);
}

static const struct wl_buffer_interface dmabuf_buffer_impl = {
    .destroy = dmabuf_buf_destroy_req,
};

struct dmabuf_params {
    int fd;
    uint32_t offset, stride;
    uint64_t modifier;
    int has_plane0;
};

static void params_destroy_res(struct wl_resource *res)
{
    struct dmabuf_params *p = wl_resource_get_user_data(res);
    if (!p) return;
    if (p->fd >= 0) close(p->fd);
    free(p);
}

static void params_destroy_req(struct wl_client *c, struct wl_resource *res)
{ (void)c; wl_resource_destroy(res); }

static void params_add(struct wl_client *c, struct wl_resource *res, int32_t fd,
                       uint32_t plane_idx, uint32_t offset, uint32_t stride,
                       uint32_t mod_hi, uint32_t mod_lo)
{
    (void)c;
    struct dmabuf_params *p = wl_resource_get_user_data(res);
    if (plane_idx == 0 && !p->has_plane0) {
        p->fd = fd;
        p->offset = offset;
        p->stride = stride;
        p->modifier = ((uint64_t)mod_hi << 32) | mod_lo;
        p->has_plane0 = 1;
    } else {
        close(fd);
    }
}

static struct dmabuf_buf *params_make_buf(struct wl_client *c, struct wl_resource *res,
                                          uint32_t id, int32_t w, int32_t h,
                                          uint32_t format, uint32_t flags)
{
    (void)flags;
    struct dmabuf_params *p = wl_resource_get_user_data(res);
    if (!p->has_plane0 || p->fd < 0 || w <= 0 || h <= 0) return NULL;
    struct dmabuf_buf *b = calloc(1, sizeof *b);
    if (!b) return NULL;
    b->id = next_buf_id++;
    b->fd = p->fd;
    p->fd = -1;
    b->width = (uint32_t)w;
    b->height = (uint32_t)h;
    b->stride = p->stride;
    b->offset = p->offset;
    b->format = format;
    b->modifier = p->modifier;
    b->res = wl_resource_create(c, &wl_buffer_interface, 1, id);
    wl_resource_set_implementation(b->res, &dmabuf_buffer_impl, b, dmabuf_buf_destroy_res);
    track_buf_add(b);
    return b;
}

static void params_create(struct wl_client *c, struct wl_resource *res,
                          int32_t w, int32_t h, uint32_t format, uint32_t flags)
{
    struct dmabuf_buf *b = params_make_buf(c, res, 0, w, h, format, flags);
    if (b) zwp_linux_buffer_params_v1_send_created(res, b->res);
    else zwp_linux_buffer_params_v1_send_failed(res);
}

static void params_create_immed(struct wl_client *c, struct wl_resource *res,
                                uint32_t buffer_id, int32_t w, int32_t h,
                                uint32_t format, uint32_t flags)
{
    if (!params_make_buf(c, res, buffer_id, w, h, format, flags)) {
        wl_resource_post_error(res, ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER,
                               "invalid dmabuf params");
    }
}

static const struct zwp_linux_buffer_params_v1_interface dmabuf_params_impl = {
    .destroy = params_destroy_req,
    .add = params_add,
    .create = params_create,
    .create_immed = params_create_immed,
};

static void dmabuf_destroy(struct wl_client *c, struct wl_resource *res)
{ (void)c; wl_resource_destroy(res); }

static void dmabuf_create_params(struct wl_client *c, struct wl_resource *res, uint32_t id)
{
    struct dmabuf_params *p = calloc(1, sizeof *p);
    p->fd = -1;
    struct wl_resource *pr = wl_resource_create(c, &zwp_linux_buffer_params_v1_interface,
                                                wl_resource_get_version(res), id);
    wl_resource_set_implementation(pr, &dmabuf_params_impl, p, params_destroy_res);
}

static const struct zwp_linux_dmabuf_v1_interface dmabuf_impl = {
    .destroy = dmabuf_destroy,
    .create_params = dmabuf_create_params,
};

static void bind_dmabuf(struct wl_client *c, void *data, uint32_t ver, uint32_t id)
{
    (void)data;
    if (ver > 3) ver = 3;
    struct wl_resource *r = wl_resource_create(c, &zwp_linux_dmabuf_v1_interface, ver, id);
    wl_resource_set_implementation(r, &dmabuf_impl, NULL, NULL);
    /* Advertise both RGBA (ABGR8888/XBGR8888) and BGRA (ARGB8888/XRGB8888 — required by
     * wlroots wlr_output default render_format XRGB8888) with ARM AFBC 16x16|SPARSE + LINEAR. */
    static const uint32_t fmts[] = {
        DRM_FORMAT_ABGR8888, DRM_FORMAT_XBGR8888,
        DRM_FORMAT_ARGB8888, DRM_FORMAT_XRGB8888,
    };
    const uint64_t afbc = DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE;
    for (size_t i = 0; i < sizeof(fmts) / sizeof(fmts[0]); i++) {
        zwp_linux_dmabuf_v1_send_format(r, fmts[i]);
        if (ver >= 3) {
            zwp_linux_dmabuf_v1_send_modifier(r, fmts[i], (uint32_t)(afbc >> 32), (uint32_t)(afbc & 0xffffffffu));
            zwp_linux_dmabuf_v1_send_modifier(r, fmts[i], 0, 0);
        }
    }
}

/* ---- wl_compositor / wl_surface / wl_region ---- */
static void region_destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void region_noop(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h)
{ (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }
static const struct wl_region_interface region_impl = {
    .destroy = region_destroy, .add = region_noop, .subtract = region_noop,
};

static void send_toplevel_configure(struct xsurface *s)
{
    if (!s->toplevel || !s->xdg_surf) return;
    struct wl_array states;
    wl_array_init(&states);
    uint32_t *st = wl_array_add(&states, 2 * sizeof(uint32_t));
    st[0] = XDG_TOPLEVEL_STATE_FULLSCREEN;
    st[1] = XDG_TOPLEVEL_STATE_ACTIVATED;
    xdg_toplevel_send_configure(s->toplevel, W, H, &states);
    wl_array_release(&states);
    xdg_surface_send_configure(s->xdg_surf, next_serial());
    s->configured = 1;
}

/* Forward decl for seat focus */
static void seat_focus_surface(struct xsurface *s);

static void surf_destroy_res(struct wl_resource *res)
{
    struct xsurface *s = wl_resource_get_user_data(res);
    if (!s) return;
    if (main_surf == s) main_surf = NULL;
    struct frame_cb *cb, *tmp;
    wl_list_for_each_safe(cb, tmp, &s->pending_cbs, link) { wl_list_remove(&cb->link); free(cb); }
    wl_list_for_each_safe(cb, tmp, &s->active_cbs, link) { wl_list_remove(&cb->link); free(cb); }
    free(s);
}
static void surf_destroy_req(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void surf_attach(struct wl_client *c, struct wl_resource *r, struct wl_resource *buf, int32_t x, int32_t y)
{
    (void)c; (void)x; (void)y;
    struct xsurface *s = wl_resource_get_user_data(r);
    s->pending_buf_res = buf;
    s->has_pending_buf = 1;
    if (buf && wl_resource_instance_of(buf, &wl_buffer_interface, &dmabuf_buffer_impl))
        s->pending_dmabuf = wl_resource_get_user_data(buf);
    else
        s->pending_dmabuf = NULL;
}
static void surf_damage(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h)
{ (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }
static void cb_destroy_res(struct wl_resource *r)
{
    struct frame_cb *cb = wl_resource_get_user_data(r);
    if (cb) { wl_list_remove(&cb->link); free(cb); }
}
static void surf_frame(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    struct xsurface *s = wl_resource_get_user_data(r);
    struct frame_cb *cb = calloc(1, sizeof *cb);
    cb->res = wl_resource_create(c, &wl_callback_interface, 1, id);
    wl_resource_set_implementation(cb->res, NULL, cb, cb_destroy_res);
    wl_list_insert(s->pending_cbs.prev, &cb->link);
}
static void surf_set_region(struct wl_client *c, struct wl_resource *r, struct wl_resource *reg)
{ (void)c; (void)r; (void)reg; }
static void surf_set_transform(struct wl_client *c, struct wl_resource *r, int32_t t) { (void)c; (void)r; (void)t; }
static void surf_set_scale(struct wl_client *c, struct wl_resource *r, int32_t sc) { (void)c; (void)r; (void)sc; }
static void surf_offset(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y) { (void)c; (void)r; (void)x; (void)y; }

static void surf_commit(struct wl_client *c, struct wl_resource *r)
{
    (void)c;
    struct xsurface *s = wl_resource_get_user_data(r);
    wl_list_insert_list(s->active_cbs.prev, &s->pending_cbs);
    wl_list_init(&s->pending_cbs);

    if (s->is_toplevel && !s->configured) {
        send_toplevel_configure(s);
        seat_focus_surface(s);
    }

    if (!s->has_pending_buf) {
        if (!s->is_toplevel) fire_surface_cbs(s);
        else if (!wl_list_empty(&s->active_cbs)) arm_vsync();
        return;
    }
    s->has_pending_buf = 0;

    struct wl_resource *bres = s->pending_buf_res;
    struct dmabuf_buf *db = s->pending_dmabuf;
    s->pending_buf_res = NULL;
    s->pending_dmabuf = NULL;

    if (!s->is_toplevel) {
        if (bres) wl_buffer_send_release(bres);
        fire_surface_cbs(s);
        return;
    }

    if (db) {
        if (csock >= 0) {
            cached_last = db;
            if (!inflight) {
                if (send_fd_frame(db) < 0) {
                    wl_buffer_send_release(db->res);
                    drop_client();
                }
            } else {
                if (pending_frame && pending_frame->res) {
                    wl_buffer_send_release(pending_frame->res);
                    replaced_frames++;
                }
                pending_frame = db;
            }
        } else {
            /* Before X400Display connects, release the previous buffer and bump fb_hdr->seq so guest_start launches X400Display */
            if (cached_last && cached_last != db && cached_last->res)
                wl_buffer_send_release(cached_last->res);
            cached_last = db;
            if (fb_hdr) {
                fb_hdr->width = db->width;
                fb_hdr->height = db->height;
                fb_hdr->stride = db->stride;
                __atomic_store_n(&fb_hdr->seq, ++frame_seq, __ATOMIC_RELEASE);
            }
            if (frame_seq == 1) {
                fprintf(stderr, "wlhost: first dmabuf frame %ux%u (seq %llu) waiting for X400Display\n",
                        db->width, db->height, (unsigned long long)frame_seq);
            }
        }
    } else if (bres) {
        /* SHM fallback buffer: release immediately so winit never stalls */
        wl_buffer_send_release(bres);
    }
    if (!wl_list_empty(&s->active_cbs)) arm_vsync();
}

static const struct wl_surface_interface surf_impl = {
    .destroy = surf_destroy_req,
    .attach = surf_attach,
    .damage = surf_damage,
    .frame = surf_frame,
    .set_opaque_region = surf_set_region,
    .set_input_region = surf_set_region,
    .commit = surf_commit,
    .set_buffer_transform = surf_set_transform,
    .set_buffer_scale = surf_set_scale,
    .damage_buffer = surf_damage,
    .offset = surf_offset,
};

static void comp_create_surface(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    struct xsurface *s = calloc(1, sizeof *s);
    wl_list_init(&s->pending_cbs);
    wl_list_init(&s->active_cbs);
    s->res = wl_resource_create(c, &wl_surface_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(s->res, &surf_impl, s, surf_destroy_res);
}
static void comp_create_region(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    (void)r;
    struct wl_resource *reg = wl_resource_create(c, &wl_region_interface, 1, id);
    wl_resource_set_implementation(reg, &region_impl, NULL, NULL);
}
static const struct wl_compositor_interface comp_impl = {
    .create_surface = comp_create_surface,
    .create_region = comp_create_region,
};
static void bind_compositor(struct wl_client *c, void *data, uint32_t ver, uint32_t id)
{
    (void)data;
    if (ver > 5) ver = 5;
    struct wl_resource *r = wl_resource_create(c, &wl_compositor_interface, ver, id);
    wl_resource_set_implementation(r, &comp_impl, NULL, NULL);
}

/* ---- wl_output ---- */
static struct wl_resource *output_res = NULL;
static void output_destroy_res(struct wl_resource *r) { if (output_res == r) output_res = NULL; }
static void output_release(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static const struct wl_output_interface output_impl = { .release = output_release };
static void bind_output(struct wl_client *c, void *data, uint32_t ver, uint32_t id)
{
    (void)data;
    if (ver > 3) ver = 3;
    struct wl_resource *r = wl_resource_create(c, &wl_output_interface, ver, id);
    wl_resource_set_implementation(r, &output_impl, NULL, output_destroy_res);
    output_res = r;
    wl_output_send_geometry(r, 0, 0, 232, 145, WL_OUTPUT_SUBPIXEL_NONE, "Samsung", "SM-X400", WL_OUTPUT_TRANSFORM_NORMAL);
    wl_output_send_mode(r, WL_OUTPUT_MODE_CURRENT | WL_OUTPUT_MODE_PREFERRED, W, H, HZ * 1000);
    if (ver >= 2) {
        wl_output_send_scale(r, 1);
        wl_output_send_done(r);
    }
    if (main_surf && main_surf->res && wl_resource_get_client(main_surf->res) == c) {
        wl_surface_send_enter(main_surf->res, r);
    }
}

/* ---- xdg_wm_base / xdg_surface / xdg_toplevel ---- */
static void toplevel_destroy_res(struct wl_resource *r)
{
    struct xsurface *s = wl_resource_get_user_data(r);
    if (s && s->toplevel == r) s->toplevel = NULL;
}
static void toplevel_destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void toplevel_set_parent(struct wl_client *c, struct wl_resource *r, struct wl_resource *p) { (void)c; (void)r; (void)p; }
static void toplevel_set_str(struct wl_client *c, struct wl_resource *r, const char *s) { (void)c; (void)r; (void)s; }
static void toplevel_menu(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t ser, int32_t x, int32_t y)
{ (void)c; (void)r; (void)seat; (void)ser; (void)x; (void)y; }
static void toplevel_move(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t ser)
{ (void)c; (void)r; (void)seat; (void)ser; }
static void toplevel_resize(struct wl_client *c, struct wl_resource *r, struct wl_resource *seat, uint32_t ser, uint32_t edges)
{ (void)c; (void)r; (void)seat; (void)ser; (void)edges; }
static void toplevel_size(struct wl_client *c, struct wl_resource *r, int32_t w, int32_t h) { (void)c; (void)r; (void)w; (void)h; }
static void toplevel_noop(struct wl_client *c, struct wl_resource *r) { (void)c; (void)r; }
static void toplevel_fullscreen(struct wl_client *c, struct wl_resource *r, struct wl_resource *out)
{
    (void)c; (void)out;
    struct xsurface *s = wl_resource_get_user_data(r);
    if (s) send_toplevel_configure(s);
}
static const struct xdg_toplevel_interface toplevel_impl = {
    .destroy = toplevel_destroy,
    .set_parent = toplevel_set_parent,
    .set_title = toplevel_set_str,
    .set_app_id = toplevel_set_str,
    .show_window_menu = toplevel_menu,
    .move = toplevel_move,
    .resize = toplevel_resize,
    .set_max_size = toplevel_size,
    .set_min_size = toplevel_size,
    .set_maximized = toplevel_noop,
    .unset_maximized = toplevel_noop,
    .set_fullscreen = toplevel_fullscreen,
    .unset_fullscreen = toplevel_noop,
    .set_minimized = toplevel_noop,
};

static void xdgsurf_destroy_res(struct wl_resource *r)
{
    struct xsurface *s = wl_resource_get_user_data(r);
    if (s && s->xdg_surf == r) s->xdg_surf = NULL;
}
static void xdgsurf_destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void xdgsurf_get_toplevel(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    struct xsurface *s = wl_resource_get_user_data(r);
    s->is_toplevel = 1;
    main_surf = s;
    s->toplevel = wl_resource_create(c, &xdg_toplevel_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(s->toplevel, &toplevel_impl, s, toplevel_destroy_res);
    fprintf(stderr, "wlhost: toplevel created (configuring %dx%d @ %d Hz fullscreen)\n", W, H, HZ);
}
static void xdgsurf_get_popup(struct wl_client *c, struct wl_resource *r, uint32_t id,
                              struct wl_resource *parent, struct wl_resource *pos)
{ (void)c; (void)r; (void)id; (void)parent; (void)pos; }
static void xdgsurf_geom(struct wl_client *c, struct wl_resource *r, int32_t x, int32_t y, int32_t w, int32_t h)
{ (void)c; (void)r; (void)x; (void)y; (void)w; (void)h; }
static void xdgsurf_ack(struct wl_client *c, struct wl_resource *r, uint32_t ser) { (void)c; (void)r; (void)ser; }
static const struct xdg_surface_interface xdgsurf_impl = {
    .destroy = xdgsurf_destroy,
    .get_toplevel = xdgsurf_get_toplevel,
    .get_popup = xdgsurf_get_popup,
    .set_window_geometry = xdgsurf_geom,
    .ack_configure = xdgsurf_ack,
};

static void wmbase_destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void wmbase_pos(struct wl_client *c, struct wl_resource *r, uint32_t id) { (void)c; (void)r; (void)id; }
static void wmbase_get_xdg_surface(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *surf_res)
{
    struct xsurface *s = wl_resource_get_user_data(surf_res);
    s->xdg_surf = wl_resource_create(c, &xdg_surface_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(s->xdg_surf, &xdgsurf_impl, s, xdgsurf_destroy_res);
}
static void wmbase_pong(struct wl_client *c, struct wl_resource *r, uint32_t ser) { (void)c; (void)r; (void)ser; }
static const struct xdg_wm_base_interface wmbase_impl = {
    .destroy = wmbase_destroy,
    .create_positioner = wmbase_pos,
    .get_xdg_surface = wmbase_get_xdg_surface,
    .pong = wmbase_pong,
};
static void bind_wmbase(struct wl_client *c, void *data, uint32_t ver, uint32_t id)
{
    (void)data;
    if (ver > 2) ver = 2;
    struct wl_resource *r = wl_resource_create(c, &xdg_wm_base_interface, ver, id);
    wl_resource_set_implementation(r, &wmbase_impl, NULL, NULL);
}

/* ---- zxdg_decoration_manager_v1 (forces Server-Side Decorations so winit draws NO titlebar!) ---- */
static void dec_destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void dec_set_mode(struct wl_client *c, struct wl_resource *r, uint32_t mode)
{ (void)c; (void)mode; zxdg_toplevel_decoration_v1_send_configure(r, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE); }
static void dec_unset_mode(struct wl_client *c, struct wl_resource *r)
{ (void)c; zxdg_toplevel_decoration_v1_send_configure(r, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE); }
static const struct zxdg_toplevel_decoration_v1_interface dec_impl = {
    .destroy = dec_destroy, .set_mode = dec_set_mode, .unset_mode = dec_unset_mode,
};
static void decmgr_destroy(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void decmgr_get(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *tl)
{
    (void)r; (void)tl;
    struct wl_resource *d = wl_resource_create(c, &zxdg_toplevel_decoration_v1_interface, 1, id);
    wl_resource_set_implementation(d, &dec_impl, NULL, NULL);
    zxdg_toplevel_decoration_v1_send_configure(d, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
}
static const struct zxdg_decoration_manager_v1_interface decmgr_impl = {
    .destroy = decmgr_destroy, .get_toplevel_decoration = decmgr_get,
};
static void bind_decmgr(struct wl_client *c, void *data, uint32_t ver, uint32_t id)
{
    (void)data; (void)ver;
    struct wl_resource *r = wl_resource_create(c, &zxdg_decoration_manager_v1_interface, 1, id);
    wl_resource_set_implementation(r, &decmgr_impl, NULL, NULL);
}

/* ---- wl_seat (touch + pointer + keyboard) ---- */
static struct wl_resource *touch_res = NULL;
static struct wl_resource *pointer_res = NULL;
static struct wl_resource *kbd_res = NULL;
static int pointer_entered = 0, kbd_entered = 0;

static struct xkb_context *xkb_ctx = NULL;
static struct xkb_keymap *xkb_map = NULL;
static struct xkb_state *xkb_st = NULL;
static int keymap_fd = -1;
static size_t keymap_size = 0;

static void init_xkb(void)
{
    xkb_ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (!xkb_ctx) return;
    const char *layout = getenv("XKB_DEFAULT_LAYOUT");
    struct xkb_rule_names names = { .layout = (layout && layout[0]) ? layout : "es" };
    xkb_map = xkb_keymap_new_from_names(xkb_ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (!xkb_map) xkb_map = xkb_keymap_new_from_names(xkb_ctx, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (!xkb_map) return;
    xkb_st = xkb_state_new(xkb_map);
    char *s = xkb_keymap_get_as_string(xkb_map, XKB_KEYMAP_FORMAT_TEXT_V1);
    if (!s) return;
    keymap_size = strlen(s) + 1;
    keymap_fd = memfd_create("x400-keymap", MFD_CLOEXEC);
    if (keymap_fd >= 0) {
        if (ftruncate(keymap_fd, (off_t)keymap_size) == 0) {
            void *p = mmap(NULL, keymap_size, PROT_READ | PROT_WRITE, MAP_SHARED, keymap_fd, 0);
            if (p != MAP_FAILED) { memcpy(p, s, keymap_size); munmap(p, keymap_size); }
        }
    }
    free(s);
}

static void seat_focus_surface(struct xsurface *s)
{
    if (!s || !s->res) return;
    if (output_res && wl_resource_get_client(output_res) == wl_resource_get_client(s->res)) {
        static struct wl_resource *entered_surf = NULL;
        if (entered_surf != s->res) {
            wl_surface_send_enter(s->res, output_res);
            entered_surf = s->res;
        }
    }
    if (pointer_res && !pointer_entered) {
        wl_pointer_send_enter(pointer_res, next_serial(), s->res, wl_fixed_from_int(W / 2), wl_fixed_from_int(H / 2));
        if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
        pointer_entered = 1;
    }
    if (kbd_res && !kbd_entered) {
        struct wl_array keys;
        wl_array_init(&keys);
        wl_keyboard_send_enter(kbd_res, next_serial(), s->res, &keys);
        wl_array_release(&keys);
        if (xkb_st) {
            wl_keyboard_send_modifiers(kbd_res, next_serial(),
                xkb_state_serialize_mods(xkb_st, XKB_STATE_MODS_DEPRESSED),
                xkb_state_serialize_mods(xkb_st, XKB_STATE_MODS_LATCHED),
                xkb_state_serialize_mods(xkb_st, XKB_STATE_MODS_LOCKED),
                xkb_state_serialize_layout(xkb_st, XKB_STATE_LAYOUT_EFFECTIVE));
        }
        kbd_entered = 1;
    }
}

static void ptr_set_cursor(struct wl_client *c, struct wl_resource *r, uint32_t ser, struct wl_resource *s, int32_t x, int32_t y)
{
    (void)c; (void)r; (void)ser;
    static int cur_logs = 0;
    if (cur_logs < 8) {
        fprintf(stderr, "wlhost: ptr_set_cursor surf=%p hot=(%d,%d)\n", (void *)s, x, y);
        cur_logs++;
    }
}
static void res_release(struct wl_client *c, struct wl_resource *r) { (void)c; wl_resource_destroy(r); }
static void ptr_destroy_res(struct wl_resource *r) { if (pointer_res == r) { pointer_res = NULL; pointer_entered = 0; } }
static void kbd_destroy_res(struct wl_resource *r) { if (kbd_res == r) { kbd_res = NULL; kbd_entered = 0; } }
static void touch_destroy_res(struct wl_resource *r) { if (touch_res == r) touch_res = NULL; }

static const struct wl_pointer_interface ptr_impl = { .set_cursor = ptr_set_cursor, .release = res_release };
static const struct wl_keyboard_interface kbd_impl = { .release = res_release };
static const struct wl_touch_interface touch_impl = { .release = res_release };

static void seat_get_pointer(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    pointer_res = wl_resource_create(c, &wl_pointer_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(pointer_res, &ptr_impl, NULL, ptr_destroy_res);
    pointer_entered = 0;
    if (main_surf) seat_focus_surface(main_surf);
}
static void seat_get_keyboard(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    uint32_t v = wl_resource_get_version(r);
    kbd_res = wl_resource_create(c, &wl_keyboard_interface, v, id);
    wl_resource_set_implementation(kbd_res, &kbd_impl, NULL, kbd_destroy_res);
    kbd_entered = 0;
    if (keymap_fd >= 0)
        wl_keyboard_send_keymap(kbd_res, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, keymap_fd, (uint32_t)keymap_size);
    if (v >= 4) wl_keyboard_send_repeat_info(kbd_res, 25, 600);
    if (main_surf) seat_focus_surface(main_surf);
}
static void seat_get_touch(struct wl_client *c, struct wl_resource *r, uint32_t id)
{
    touch_res = wl_resource_create(c, &wl_touch_interface, wl_resource_get_version(r), id);
    wl_resource_set_implementation(touch_res, &touch_impl, NULL, touch_destroy_res);
    fprintf(stderr, "wlhost: client bound wl_touch (v%u)\n", wl_resource_get_version(r));
}
static const struct wl_seat_interface seat_impl = {
    .get_pointer = seat_get_pointer,
    .get_keyboard = seat_get_keyboard,
    .get_touch = seat_get_touch,
    .release = res_release,
};
static void bind_seat(struct wl_client *c, void *data, uint32_t ver, uint32_t id)
{
    (void)data;
    if (ver > 7) ver = 7;
    struct wl_resource *r = wl_resource_create(c, &wl_seat_interface, ver, id);
    wl_resource_set_implementation(r, &seat_impl, NULL, NULL);
    if (ver >= 2) wl_seat_send_name(r, "seat0");
    uint32_t caps = WL_SEAT_CAPABILITY_POINTER | WL_SEAT_CAPABILITY_KEYBOARD;
    if (!touch_via_pointer) caps |= WL_SEAT_CAPABILITY_TOUCH;
    wl_seat_send_capabilities(r, caps);
}

/* ---- Direct evdev input (touch, S-Pen, keyboard cover, trackpad) ---- */
struct evdev {
    int fd;
    int xmax, ymax;
    struct wl_event_source *src;
};
static struct evdev ev_touch = { .fd = -1 }, ev_pen = { .fd = -1 }, ev_kbd = { .fd = -1 }, ev_pad = { .fd = -1 };
static double ptr_x = 1056.0, ptr_y = 660.0;

static void map_coords(int x, int y, int xmax, int ymax, double *ox, double *oy)
{
    double fx = (double)x / (xmax ? xmax : 1), fy = (double)y / (ymax ? ymax : 1);
    switch (ROT) {
    case 1:  *ox = fy * (W - 1); *oy = (1.0 - fx) * (H - 1); break;
    case 3:  *ox = (1.0 - fy) * (W - 1); *oy = fx * (H - 1); break;
    case 2:  *ox = (1.0 - fx) * (W - 1); *oy = (1.0 - fy) * (H - 1); break;
    default: *ox = fx * (W - 1); *oy = fy * (H - 1); break;
    }
}

static int open_evdev(const char *path, int grab, struct evdev *d)
{
    d->fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (d->fd < 0) return -1;
    struct input_absinfo a;
    d->xmax = d->ymax = 0;
    if (ioctl(d->fd, EVIOCGABS(ABS_MT_POSITION_X), &a) == 0 && a.maximum > 0) d->xmax = a.maximum;
    else if (ioctl(d->fd, EVIOCGABS(ABS_X), &a) == 0) d->xmax = a.maximum;
    if (ioctl(d->fd, EVIOCGABS(ABS_MT_POSITION_Y), &a) == 0 && a.maximum > 0) d->ymax = a.maximum;
    else if (ioctl(d->fd, EVIOCGABS(ABS_Y), &a) == 0) d->ymax = a.maximum;
    if (grab) ioctl(d->fd, EVIOCGRAB, 1);
    fprintf(stderr, "wlhost: opened %s (%dx%d%s)\n", path, d->xmax, d->ymax, grab ? ", grabbed" : "");
    return 0;
}

/* Touchscreen (MT protocol B): default wl_pointer mode (1-finger tap/drag + 2-finger smooth scroll), or native wl_touch via --wl-touch */
struct mt_slot { int x, y, tracking, active, dirty, ended; };
static struct mt_slot mt_slots[16];
static int mt_cur = 0;
static int touch_logged = 0;
static int touch_btn_down = 0;
static int touch_scroll_have = 0;
static double touch_scroll_lx = 0.0, touch_scroll_ly = 0.0;

static char power_path[256] = "/tmp/fb/power";
static uint32_t power_check_ms = 0;
static int screen_off_cached = 0;

static int screen_is_off(void)
{
    uint32_t t = now_ms();
    if (t - power_check_ms < 60) return screen_off_cached;
    power_check_ms = t;
    int fd = open(power_path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { screen_off_cached = 0; return 0; }
    char c = '2';
    ssize_t n = read(fd, &c, 1);
    close(fd);
    screen_off_cached = (n == 1 && c == '0') ? 1 : 0;
    return screen_off_cached;
}

/* ---- Bottom-edge swapped gesture (Omarchy): short swipe -> Launcher (live follow), long swipe -> Overview ---- */
enum bs_state_t { BS_IDLE = 0, BS_ARMED, BS_ACTIVE };
static int bs_enabled = 1;       /* opt-out: X400_BOTTOM_SWIPE_SWAP=0 */
static enum bs_state_t bs_state = BS_IDLE;
static int bs_slot = -1;
static double bs_x0 = 0.0, bs_y0 = 0.0;
static double bs_last_y = 0.0, bs_vel = 0.0; /* px/ms upward */
static uint32_t bs_last_t = 0;
static int bs_sock = -1;
static double bs_last_p = -1.0;
static char bs_rdir[256] = "";

static void bs_init(void)
{
    const char *en = getenv("X400_BOTTOM_SWIPE_SWAP");
    if (en && en[0] == '0') bs_enabled = 0;
    const char *rd = getenv("XDG_RUNTIME_DIR");
    if (rd && rd[0]) snprintf(bs_rdir, sizeof bs_rdir, "%s", rd);
    if (bs_enabled && !touch_via_pointer && bs_rdir[0]) {
        fprintf(stderr, "wlhost: bottom-swipe swapped enabled (short->launcher, long>=29%%->overview, dir=%s)\n", bs_rdir);
    }
}

static int bs_file_exists(const char *name)
{
    if (!bs_rdir[0]) return 0;
    char p[320];
    snprintf(p, sizeof p, "%s/%s", bs_rdir, name);
    return access(p, F_OK) == 0;
}

static int bs_overlay_open(void)
{
    return bs_file_exists("omarchy-control-center-open") ||
           bs_file_exists("omarchy-notification-center-open") ||
           bs_file_exists("omarchy-launcher-open") ||
           bs_file_exists("omarchy-lock-open") ||
           bs_file_exists("omarchy-overview-open");
}

static void bs_send_line(const char *line)
{
    if (bs_sock < 0) return;
    size_t len = strlen(line);
    (void)send(bs_sock, line, len, MSG_NOSIGNAL);
}

static void bs_connect_sock(void)
{
    if (bs_sock >= 0 || !bs_rdir[0]) return;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s/omarchy-launcher-follow.sock", bs_rdir);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) == 0 || errno == EINPROGRESS) {
        bs_sock = fd;
        bs_last_p = -1.0;
    } else {
        close(fd);
    }
}

static void bs_close_sock(void)
{
    if (bs_sock >= 0) {
        close(bs_sock);
        bs_sock = -1;
    }
    bs_last_p = -1.0;
}

static void bs_try_arm(int slot, double x, double y, uint32_t t)
{
    if (!bs_enabled || !bs_rdir[0]) return;
    if (y < (double)H - 44.0) return;
    if (!bs_file_exists("omarchy-launcher-follow.sock")) return;
    if (bs_overlay_open()) return;
    bs_state = BS_ARMED;
    bs_slot = slot;
    bs_x0 = x;
    bs_y0 = y;
    bs_last_y = y;
    bs_last_t = t;
    bs_vel = 0.0;
}

static void bs_update_vel(double y, uint32_t t)
{
    if (t > bs_last_t) {
        double v = (bs_last_y - y) / (double)(t - bs_last_t);
        bs_vel = bs_vel * 0.5 + v * 0.5;
    }
    bs_last_y = y;
    bs_last_t = t;
}

/* Returns: 1 = committed upward swipe, -1 = disarmed (horizontal/downward), 0 = still armed */
static int bs_check_commit(double x, double y, uint32_t t)
{
    bs_update_vel(y, t);
    double dy = bs_y0 - y;
    double dx = fabs(x - bs_x0);
    if (dx > 36.0 && dx > dy) return -1;
    if (dy >= 24.0 && dy > dx * 1.15) return 1;
    return 0;
}

static void bs_motion(double x, double y, uint32_t t)
{
    (void)x;
    bs_update_vel(y, t);
    bs_connect_sock();
    if (bs_sock < 0) return;
    double dy = bs_y0 - y;
    double frac = dy / (double)(H > 0 ? H : 1320);
    double p;
    if (frac < 0.29) {
        /* Short swipe zone: Launcher follows finger smoothly up to 1.0 by ~18% height */
        p = (frac - 0.02) / 0.16;
    } else {
        /* Long swipe zone (>= 29%): Launcher recedes so user clearly sees Overview threshold */
        p = 1.0 - (frac - 0.29) / 0.09;
    }
    if (p < 0.0) p = 0.0;
    if (p > 1.0) p = 1.0;
    if (bs_last_p < 0.0 || fabs(p - bs_last_p) >= 0.008 ||
        (p == 0.0 && bs_last_p != 0.0) || (p == 1.0 && bs_last_p != 1.0)) {
        char buf[32];
        snprintf(buf, sizeof buf, "p %.3f\n", p);
        bs_send_line(buf);
        bs_last_p = p;
    }
}

static void bs_abort(void)
{
    if (bs_state == BS_ACTIVE) {
        bs_send_line("end 0\n");
        bs_close_sock();
    }
    bs_state = BS_IDLE;
    bs_slot = -1;
}

static void bs_finish(void)
{
    double dy = bs_y0 - bs_last_y;
    double frac = dy / (double)(H > 0 ? H : 1320);
    if (frac >= 0.29) {
        /* Long swipe -> Multitasking (Overview) */
        bs_send_line("overview\n");
    } else if (frac >= 0.06 || (dy >= 40.0 && bs_vel >= 0.40)) {
        /* Short swipe -> App Launcher */
        bs_send_line("end 1\n");
    } else {
        /* Cancelled / dragged back to bottom edge */
        bs_send_line("end 0\n");
    }
    bs_close_sock();
    bs_state = BS_IDLE;
    bs_slot = -1;
}

static int on_touch_ev(int fd, uint32_t mask, void *data)
{
    (void)mask; (void)data;
    struct input_event evs[64];
    ssize_t n = read(fd, evs, sizeof evs);
    if (n <= 0) return 0;
    if (screen_is_off()) return 0;
    note_input();
    int cnt = (int)(n / sizeof evs[0]);
    for (int k = 0; k < cnt; k++) {
        struct input_event *e = &evs[k];
        if (e->type == EV_ABS) {
            struct mt_slot *s = &mt_slots[mt_cur];
            if (e->code == ABS_MT_SLOT) { if (e->value >= 0 && e->value < 16) mt_cur = e->value; }
            else if (e->code == ABS_MT_TRACKING_ID) { if (e->value < 0) s->ended = 1; else { s->tracking = 1; s->dirty = 1; } }
            else if (e->code == ABS_MT_POSITION_X) { s->x = e->value; s->dirty = 1; }
            else if (e->code == ABS_MT_POSITION_Y) { s->y = e->value; s->dirty = 1; }
        } else if (e->type == EV_SYN && e->code == SYN_REPORT) {
            if (!main_surf || !main_surf->res || (!touch_res && !pointer_res)) {
                for (int i = 0; i < 16; i++) if (mt_slots[i].ended) memset(&mt_slots[i], 0, sizeof mt_slots[i]);
                continue;
            }
            seat_focus_surface(main_surf);
            uint32_t t = now_ms();
            int any = 0;
            if (!touch_via_pointer && touch_res) {
                int ntrack = 0;
                for (int i = 0; i < 16; i++)
                    if (mt_slots[i].tracking && !mt_slots[i].ended) ntrack++;
                if (ntrack > 1 && bs_state != BS_IDLE) bs_abort();

                for (int i = 0; i < 16; i++) {
                    struct mt_slot *s = &mt_slots[i];
                    if (s->ended) {
                        if (bs_state == BS_ACTIVE && i == bs_slot) {
                            bs_finish();
                            memset(s, 0, sizeof *s);
                            continue;
                        }
                        if (bs_state == BS_ARMED && i == bs_slot) {
                            bs_state = BS_IDLE;
                            bs_slot = -1;
                        }
                        if (s->active) { wl_touch_send_up(touch_res, next_serial(), t, i); any = 1; }
                        memset(s, 0, sizeof *s);
                    } else if (s->tracking && s->dirty) {
                        double x, y;
                        map_coords(s->x, s->y, ev_touch.xmax, ev_touch.ymax, &x, &y);
                        if (bs_state == BS_ACTIVE && i == bs_slot) {
                            bs_motion(x, y, t);
                            s->dirty = 0;
                            continue;
                        }
                        if (!s->active) {
                            if (!touch_logged) {
                                fprintf(stderr, "wlhost: first touch down slot=%d (%.0f,%.0f) via wl_touch\n", i, x, y);
                                touch_logged = 1;
                            }
                            if (bs_state == BS_IDLE && ntrack == 1)
                                bs_try_arm(i, x, y, t);
                            wl_touch_send_down(touch_res, next_serial(), t, main_surf->res, i,
                                               wl_fixed_from_double(x), wl_fixed_from_double(y));
                            s->active = 1;
                        } else {
                            if (bs_state == BS_ARMED && i == bs_slot) {
                                int cr = bs_check_commit(x, y, t);
                                if (cr == 1) {
                                    bs_state = BS_ACTIVE;
                                    wl_touch_send_cancel(touch_res);
                                    wl_display_flush_clients(wl_dpy);
                                    s->active = 0;
                                    s->dirty = 0;
                                    bs_motion(x, y, t);
                                    continue;
                                } else if (cr == -1) {
                                    bs_state = BS_IDLE;
                                    bs_slot = -1;
                                }
                            }
                            wl_touch_send_motion(touch_res, t, i, wl_fixed_from_double(x), wl_fixed_from_double(y));
                        }
                        s->dirty = 0;
                        any = 1;
                    }
                }
                if (any) { wl_touch_send_frame(touch_res); wl_display_flush_clients(wl_dpy); }
            } else if (pointer_res) {
                /* Direct wl_pointer touch: 1-finger tap/drag, 2-finger smooth scroll */
                int ntrack = 0, first_idx = -1;
                double sumx = 0.0, sumy = 0.0;
                for (int i = 0; i < 16; i++) {
                    if (mt_slots[i].ended) { memset(&mt_slots[i], 0, sizeof mt_slots[i]); continue; }
                    if (mt_slots[i].tracking) {
                        double x, y;
                        map_coords(mt_slots[i].x, mt_slots[i].y, ev_touch.xmax, ev_touch.ymax, &x, &y);
                        if (first_idx < 0) first_idx = i;
                        sumx += x; sumy += y;
                        ntrack++;
                    }
                }
                if (ntrack == 0) {
                    if (touch_btn_down) {
                        wl_pointer_send_button(pointer_res, next_serial(), t, BTN_LEFT, WL_POINTER_BUTTON_STATE_RELEASED);
                        if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
                        touch_btn_down = 0;
                        any = 1;
                    }
                    touch_scroll_have = 0;
                } else if (ntrack >= 2) {
                    /* Two fingers on screen -> release click if held, emit smooth scroll */
                    if (touch_btn_down) {
                        wl_pointer_send_button(pointer_res, next_serial(), t, BTN_LEFT, WL_POINTER_BUTTON_STATE_RELEASED);
                        touch_btn_down = 0;
                        any = 1;
                    }
                    double cx = sumx / ntrack, cy = sumy / ntrack;
                    if (touch_scroll_have) {
                        double dx = cx - touch_scroll_lx, dy = cy - touch_scroll_ly;
                        if (dx != 0.0 || dy != 0.0) {
                            uint32_t ver = wl_resource_get_version(pointer_res);
                            if (ver >= 5) wl_pointer_send_axis_source(pointer_res, WL_POINTER_AXIS_SOURCE_FINGER);
                            /* Natural touch scroll: drag finger UP (dy < 0) -> scroll content DOWN (+axis) */
                            if (dy != 0.0) wl_pointer_send_axis(pointer_res, t, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_double(-dy * 0.45));
                            if (dx != 0.0) wl_pointer_send_axis(pointer_res, t, WL_POINTER_AXIS_HORIZONTAL_SCROLL, wl_fixed_from_double(-dx * 0.45));
                            if (ver >= 5) wl_pointer_send_frame(pointer_res);
                            any = 1;
                        }
                    }
                    touch_scroll_lx = cx; touch_scroll_ly = cy; touch_scroll_have = 1;
                } else if (first_idx >= 0) {
                    struct mt_slot *s = &mt_slots[first_idx];
                    touch_scroll_have = 0;
                    if (s->dirty || !touch_btn_down) {
                        map_coords(s->x, s->y, ev_touch.xmax, ev_touch.ymax, &ptr_x, &ptr_y);
                        wl_pointer_send_motion(pointer_res, t, wl_fixed_from_double(ptr_x), wl_fixed_from_double(ptr_y));
                        if (!touch_btn_down) {
                            if (!touch_logged) {
                                fprintf(stderr, "wlhost: first touch down (%.0f,%.0f) via wl_pointer\n", ptr_x, ptr_y);
                                touch_logged = 1;
                            }
                            wl_pointer_send_button(pointer_res, next_serial(), t, BTN_LEFT, WL_POINTER_BUTTON_STATE_PRESSED);
                            touch_btn_down = 1;
                        }
                        if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
                        s->dirty = 0;
                        any = 1;
                    }
                }
                if (any) wl_display_flush_clients(wl_dpy);
            }
        }
    }
    return 0;
}

/* S-Pen -> wl_pointer */
static struct { int x, y, lx, ly, down, btn, stylus, rubber, prox, seen_tool, dirty; } pen;

static int on_pen_ev(int fd, uint32_t mask, void *data)
{
    (void)mask; (void)data;
    struct input_event evs[64];
    ssize_t n = read(fd, evs, sizeof evs);
    if (n <= 0) return 0;
    note_input();
    int cnt = (int)(n / sizeof evs[0]);
    for (int k = 0; k < cnt; k++) {
        struct input_event *e = &evs[k];
        if (e->type == EV_ABS) {
            if (e->code == ABS_X) { pen.x = e->value; pen.dirty = 1; }
            else if (e->code == ABS_Y) { pen.y = e->value; pen.dirty = 1; }
        } else if (e->type == EV_KEY) {
            switch (e->code) {
            case BTN_TOOL_PEN: pen.seen_tool = 1; pen.prox = e->value ? 1 : (pen.rubber ? 1 : 0); if (!e->value) pen.dirty = 0; break;
            case BTN_TOOL_RUBBER: pen.seen_tool = 1; pen.rubber = e->value; pen.prox = e->value ? 1 : 0; break;
            case BTN_STYLUS: pen.stylus = e->value; break;
            case BTN_TOUCH:
                if (pointer_res && main_surf) {
                    seat_focus_surface(main_surf);
                    uint32_t t = now_ms();
                    if (e->value && !pen.down) {
                        pen.btn = pen.rubber ? BTN_MIDDLE : pen.stylus ? BTN_RIGHT : BTN_LEFT;
                        pen.down = 1;
                        if (pen.dirty) {
                            map_coords(pen.x, pen.y, ev_pen.xmax, ev_pen.ymax, &ptr_x, &ptr_y);
                            wl_pointer_send_motion(pointer_res, t, wl_fixed_from_double(ptr_x), wl_fixed_from_double(ptr_y));
                            pen.lx = pen.x; pen.ly = pen.y; pen.dirty = 0;
                        }
                        wl_pointer_send_button(pointer_res, next_serial(), t, pen.btn, WL_POINTER_BUTTON_STATE_PRESSED);
                        if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
                        wl_display_flush_clients(wl_dpy);
                    } else if (!e->value && pen.down) {
                        wl_pointer_send_button(pointer_res, next_serial(), t, pen.btn, WL_POINTER_BUTTON_STATE_RELEASED);
                        if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
                        pen.down = 0;
                        wl_display_flush_clients(wl_dpy);
                    }
                }
                break;
            }
        } else if (e->type == EV_SYN && e->code == SYN_REPORT) {
            if (pen.dirty && (pen.prox || pen.down || !pen.seen_tool) && (pen.x != pen.lx || pen.y != pen.ly)) {
                if (pointer_res && main_surf) {
                    seat_focus_surface(main_surf);
                    map_coords(pen.x, pen.y, ev_pen.xmax, ev_pen.ymax, &ptr_x, &ptr_y);
                    wl_pointer_send_motion(pointer_res, now_ms(), wl_fixed_from_double(ptr_x), wl_fixed_from_double(ptr_y));
                    if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
                    wl_display_flush_clients(wl_dpy);
                }
                pen.lx = pen.x; pen.ly = pen.y;
            }
            pen.dirty = 0;
        }
    }
    return 0;
}

/* Keyboard cover -> wl_keyboard */
static int on_kbd_ev(int fd, uint32_t mask, void *data)
{
    (void)data;
    if (mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) {
        if (ev_kbd.src) { wl_event_source_remove(ev_kbd.src); ev_kbd.src = NULL; }
        close(ev_kbd.fd); ev_kbd.fd = -1;
        return 0;
    }
    struct input_event evs[32];
    ssize_t n = read(fd, evs, sizeof evs);
    if (n <= 0) return 0;
    note_input();
    int cnt = (int)(n / sizeof evs[0]);
    for (int k = 0; k < cnt; k++) {
        struct input_event *e = &evs[k];
        if (e->type != EV_KEY || e->value < 0 || e->value > 1) continue;
        if (!kbd_res || !main_surf) continue;
        seat_focus_surface(main_surf);
        wl_keyboard_send_key(kbd_res, next_serial(), now_ms(), e->code,
                             e->value ? WL_KEYBOARD_KEY_STATE_PRESSED : WL_KEYBOARD_KEY_STATE_RELEASED);
        if (xkb_st) {
            enum xkb_state_component changed = xkb_state_update_key(xkb_st, e->code + 8,
                                                                    e->value ? XKB_KEY_DOWN : XKB_KEY_UP);
            if (changed & (XKB_STATE_MODS_EFFECTIVE | XKB_STATE_LAYOUT_EFFECTIVE)) {
                wl_keyboard_send_modifiers(kbd_res, next_serial(),
                    xkb_state_serialize_mods(xkb_st, XKB_STATE_MODS_DEPRESSED),
                    xkb_state_serialize_mods(xkb_st, XKB_STATE_MODS_LATCHED),
                    xkb_state_serialize_mods(xkb_st, XKB_STATE_MODS_LOCKED),
                    xkb_state_serialize_layout(xkb_st, XKB_STATE_LAYOUT_EFFECTIVE));
            }
        }
        wl_display_flush_clients(wl_dpy);
    }
    return 0;
}

/* Cover trackpad -> wl_pointer (ported from inputd.c: 3-finger MT B, tap-to-click, tap-and-drag, 2-finger scroll) */
#define PAD_TAP_HOLD_MS 300
#define PAD_EDGE_X 45
#define PAD_EDGE_Y 90
#define PAD_TAP_MIN_MS 12
struct pad_finger { int x, y, lx, ly, known, have, active; };
static struct {
    struct pad_finger f[3];
    int slot, prevn, multi, btnused, down[2];
    double travel;
    uint32_t t0;
    int hold, dragging;
} pad;
static double pad_gain = 2.3, scroll_gain = 0.55;
static struct wl_event_source *pad_hold_timer = NULL;

static void pad_send_btn(uint32_t code, int pressed)
{
    if (!pointer_res || !main_surf) return;
    seat_focus_surface(main_surf);
    wl_pointer_send_button(pointer_res, next_serial(), now_ms(), code,
                           pressed ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
    if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
    wl_display_flush_clients(wl_dpy);
}

static void pad_hold_release(void)
{
    if (pad.hold) pad_send_btn(BTN_LEFT, 0);
    pad.hold = pad.dragging = 0;
    if (pad_hold_timer) wl_event_source_timer_update(pad_hold_timer, 0);
}

static int on_pad_hold_timer(void *data)
{
    (void)data;
    if (pad.hold && !pad.dragging) pad_hold_release();
    return 0;
}

static int on_pad_ev(int fd, uint32_t mask, void *data)
{
    (void)data;
    if (mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) {
        for (int i = 0; i < 2; i++) if (pad.down[i]) { pad_send_btn(BTN_LEFT + (uint32_t)i, 0); pad.down[i] = 0; }
        pad_hold_release();
        memset(&pad, 0, sizeof pad);
        if (ev_pad.src) { wl_event_source_remove(ev_pad.src); ev_pad.src = NULL; }
        close(ev_pad.fd); ev_pad.fd = -1;
        return 0;
    }
    struct input_event evs[64];
    ssize_t n = read(fd, evs, sizeof evs);
    if (n <= 0) return 0;
    note_input();
    int cnt = (int)(n / sizeof evs[0]);
    for (int k = 0; k < cnt; k++) {
        struct input_event *e = &evs[k];
        struct pad_finger *f = &pad.f[pad.slot];
        if (e->type == EV_ABS) {
            if (e->code == ABS_MT_SLOT) { if (e->value >= 0 && e->value < 3) pad.slot = e->value; }
            else if (e->code == ABS_MT_TRACKING_ID) { f->active = e->value >= 0; f->known = f->have = 0; }
            else if (e->code == ABS_MT_POSITION_X) { f->x = e->value; f->known |= 1; }
            else if (e->code == ABS_MT_POSITION_Y) { f->y = e->value; f->known |= 2; }
        } else if (e->type == EV_KEY && (e->code == BTN_LEFT || e->code == BTN_RIGHT)) {
            int i = e->code - BTN_LEFT;
            if (e->value) pad_hold_release();
            pad_send_btn(e->code, e->value ? 1 : 0);
            pad.down[i] = e->value ? 1 : 0;
            if (e->value) pad.btnused = 1;
        } else if (e->type == EV_SYN && e->code == SYN_REPORT) {
            uint32_t ms = now_ms();
            int nf = 0, mcnt = 0;
            double dx = 0.0, dy = 0.0;
            for (int i = 0; i < 3; i++) if (pad.f[i].active) nf++;
            if (nf != pad.prevn) {
                if (pad.prevn == 0 && nf > 0) {
                    pad.t0 = ms; pad.travel = 0.0; pad.multi = 0;
                    if (!pad.down[0] && !pad.down[1]) pad.btnused = 0;
                    if (pad.hold) {
                        pad.dragging = 1;
                        if (pad_hold_timer) wl_event_source_timer_update(pad_hold_timer, 0);
                    }
                }
                if (nf > 1) pad.multi = 1;
                if (nf == 0 && pad.prevn == 1) {
                    uint32_t dur = ms - pad.t0;
                    int ok = !pad.multi && !pad.btnused && dur >= PAD_TAP_MIN_MS && dur < 250 && pad.travel < 60.0;
                    if (pad.dragging) {
                        if (dur < PAD_TAP_MIN_MS && !pad.multi && pad.travel < 60.0) {
                            pad.dragging = 0;
                            if (pad_hold_timer) wl_event_source_timer_update(pad_hold_timer, PAD_TAP_HOLD_MS);
                        } else if (ok) {
                            pad_hold_release();
                            pad_send_btn(BTN_LEFT, 1);
                            pad_send_btn(BTN_LEFT, 0);
                        } else {
                            struct pad_finger *lf = &pad.f[pad.slot];
                            int edge = pad.travel > 0 && (lf->x < PAD_EDGE_X || lf->x > 819 - PAD_EDGE_X || lf->y < PAD_EDGE_Y || lf->y > 1559 - PAD_EDGE_Y);
                            if (edge) {
                                pad.dragging = 0;
                                if (pad_hold_timer) wl_event_source_timer_update(pad_hold_timer, PAD_TAP_HOLD_MS);
                            } else {
                                pad_hold_release();
                            }
                        }
                    } else if (ok) {
                        pad_send_btn(BTN_LEFT, 1);
                        pad.hold = 1; pad.dragging = 0;
                        if (pad_hold_timer) wl_event_source_timer_update(pad_hold_timer, PAD_TAP_HOLD_MS);
                    }
                } else if (nf == 0 && pad.prevn == 2 && !pad.btnused && (ms - pad.t0) >= PAD_TAP_MIN_MS && (ms - pad.t0) < 250 && pad.travel < 60.0) {
                    /* Two-finger tap = right click */
                    pad_send_btn(BTN_RIGHT, 1);
                    pad_send_btn(BTN_RIGHT, 0);
                }
                for (int i = 0; i < 3; i++) pad.f[i].have = 0;
                pad.prevn = nf;
            }
            for (int i = 0; i < 3; i++) {
                struct pad_finger *g = &pad.f[i];
                if (!g->active || g->known != 3) continue;
                if (g->have) { dx += g->x - g->lx; dy += g->y - g->ly; mcnt++; }
                g->lx = g->x; g->ly = g->y; g->have = 1;
            }
            if (mcnt == 0 || (dx == 0.0 && dy == 0.0) || !pointer_res || !main_surf) continue;
            dx /= mcnt; dy /= mcnt;
            pad.travel += (dx < 0 ? -dx : dx) + (dy < 0 ? -dy : dy);
            /* Cover trackpad is fixed in landscape: +Y is screen right, -X is screen down */
            double sx = dy, sy = -dx;
            seat_focus_surface(main_surf);
            if (nf == 1) {
                double spd = (sx < 0 ? -sx : sx) + (sy < 0 ? -sy : sy);
                double accel = 1.0 + (spd * 0.035 > 1.2 ? 1.2 : spd * 0.035);
                ptr_x += sx * pad_gain * accel;
                ptr_y += sy * pad_gain * accel;
                if (ptr_x < 0) ptr_x = 0;
                if (ptr_x > W - 1) ptr_x = W - 1;
                if (ptr_y < 0) ptr_y = 0;
                if (ptr_y > H - 1) ptr_y = H - 1;
                wl_pointer_send_motion(pointer_res, ms, wl_fixed_from_double(ptr_x), wl_fixed_from_double(ptr_y));
                if (wl_resource_get_version(pointer_res) >= 5) wl_pointer_send_frame(pointer_res);
                wl_display_flush_clients(wl_dpy);
            } else if (nf == 2) {
                uint32_t ver = wl_resource_get_version(pointer_res);
                if (ver >= 5) wl_pointer_send_axis_source(pointer_res, WL_POINTER_AXIS_SOURCE_FINGER);
                if (sy != 0.0) wl_pointer_send_axis(pointer_res, ms, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_double(sy * scroll_gain));
                if (sx != 0.0) wl_pointer_send_axis(pointer_res, ms, WL_POINTER_AXIS_HORIZONTAL_SCROLL, wl_fixed_from_double(sx * scroll_gain));
                if (ver >= 5) wl_pointer_send_frame(pointer_res);
                wl_display_flush_clients(wl_dpy);
            }
        }
    }
    return 0;
}

static int find_input_by_name(const char *want, char *out, size_t outsz)
{
    FILE *f = fopen("/proc/bus/input/devices", "r");
    if (!f) return -1;
    char line[256];
    int match = 0;
    while (fgets(line, sizeof line, f)) {
        if (line[0] == '\n') { match = 0; continue; }
        if (line[0] == 'N' && strstr(line, want)) match = 1;
        if (match && line[0] == 'H') {
            char *ev = strstr(line, "event");
            if (ev) {
                int num = atoi(ev + 5);
                snprintf(out, outsz, "/dev/input/event%d", num);
                fclose(f);
                return 0;
            }
        }
    }
    fclose(f);
    return -1;
}

static int on_hotplug_timer(void *data)
{
    (void)data;
    char p[64];
    if (ev_kbd.fd < 0 && kbd_name && find_input_by_name(kbd_name, p, sizeof p) == 0) {
        if (open_evdev(p, GRAB, &ev_kbd) == 0)
            ev_kbd.src = wl_event_loop_add_fd(ev_loop, ev_kbd.fd, WL_EVENT_READABLE | WL_EVENT_ERROR | WL_EVENT_HANGUP, on_kbd_ev, NULL);
    }
    if (ev_pad.fd < 0 && pad_name && find_input_by_name(pad_name, p, sizeof p) == 0) {
        if (open_evdev(p, GRAB, &ev_pad) == 0)
            ev_pad.src = wl_event_loop_add_fd(ev_loop, ev_pad.fd, WL_EVENT_READABLE | WL_EVENT_ERROR | WL_EVENT_HANGUP, on_pad_ev, NULL);
    }
    if (hotplug_timer) wl_event_source_timer_update(hotplug_timer, 2000);
    return 0;
}

static int on_sig(int sig, void *data)
{
    (void)sig; (void)data;
    wl_display_terminate(wl_dpy);
    return 0;
}

int main(int argc, char **argv)
{
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--socket") && i + 1 < argc) sock_name = argv[++i];
        else if (!strcmp(argv[i], "--fb") && i + 1 < argc) fb_path = argv[++i];
        else if (!strcmp(argv[i], "--width") && i + 1 < argc) W = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--height") && i + 1 < argc) H = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--hz") && i + 1 < argc) HZ = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--rot") && i + 1 < argc) ROT = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--touch") && i + 1 < argc) touch_path = argv[++i];
        else if (!strcmp(argv[i], "--pen") && i + 1 < argc) pen_path = argv[++i];
        else if (!strcmp(argv[i], "--grab")) GRAB = 1;
        else if (!strcmp(argv[i], "--wl-touch") || !strcmp(argv[i], "--native-touch")) touch_via_pointer = 0;
        else if (!strcmp(argv[i], "--pointer-touch")) touch_via_pointer = 1;
        else if (!strcmp(argv[i], "--idle-hz") && i + 1 < argc) idle_hz = atoi(argv[++i]);
    }
    if (HZ < 30 || HZ > 144) HZ = 90;
    clock_gettime(CLOCK_MONOTONIC, &t_start);
    t_last_log = t_start;

    /* Create fb.bin header so guest_start.sh sees seq > 0 on first frame */
    int fbfd = open(fb_path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (fbfd >= 0) {
        if (ftruncate(fbfd, FB_PIXELS) == 0) {
            fb_hdr = mmap(NULL, FB_PIXELS, PROT_READ | PROT_WRITE, MAP_SHARED, fbfd, 0);
            if (fb_hdr != MAP_FAILED) {
                memset(fb_hdr, 0, FB_PIXELS);
                fb_hdr->magic = FB_MAGIC;
                fb_hdr->width = (uint32_t)W;
                fb_hdr->height = (uint32_t)H;
                fb_hdr->stride = (uint32_t)W * 4;
            } else {
                fb_hdr = NULL;
            }
        }
        close(fbfd);
    }

    /* Listen on fb.bin.sock for X400Display */
    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s.sock", fb_path);
    unlink(sa.sun_path);
    lsock = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    if (lsock < 0 || bind(lsock, (struct sockaddr *)&sa, sizeof sa) || listen(lsock, 1)) {
        perror("wlhost: fb.bin.sock");
        return 1;
    }
    chmod(sa.sun_path, 0666);

    init_xkb();

    wl_dpy = wl_display_create();
    if (!wl_dpy) { fprintf(stderr, "wlhost: wl_display_create failed\n"); return 1; }
    ev_loop = wl_display_get_event_loop(wl_dpy);

    if (wl_display_add_socket(wl_dpy, sock_name) != 0) {
        fprintf(stderr, "wlhost: failed to bind Wayland socket %s\n", sock_name);
        return 1;
    }
    const char *rdir = getenv("XDG_RUNTIME_DIR");
    if (rdir) {
        char sp[256];
        snprintf(sp, sizeof sp, "%s/%s", rdir, sock_name);
        chmod(sp, 0666);
    }

    wl_display_init_shm(wl_dpy);
    wl_global_create(wl_dpy, &wl_compositor_interface, 5, NULL, bind_compositor);
    wl_global_create(wl_dpy, &wl_output_interface, 3, NULL, bind_output);
    wl_global_create(wl_dpy, &xdg_wm_base_interface, 2, NULL, bind_wmbase);
    wl_global_create(wl_dpy, &zxdg_decoration_manager_v1_interface, 1, NULL, bind_decmgr);
    wl_global_create(wl_dpy, &zwp_linux_dmabuf_v1_interface, 3, NULL, bind_dmabuf);
    wl_global_create(wl_dpy, &wl_seat_interface, 7, NULL, bind_seat);

    wl_event_loop_add_fd(ev_loop, lsock, WL_EVENT_READABLE, on_display_accept, NULL);

    /* 90 Hz vsync one-shot timer (armed only when frame callbacks are pending -> 0% idle CPU) */
    vsync_fd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    vsync_src = wl_event_loop_add_fd(ev_loop, vsync_fd, WL_EVENT_READABLE, on_vsync_tick, NULL);

    /* Direct evdev input */
    if (touch_path && strcmp(touch_path, "none") != 0 && open_evdev(touch_path, GRAB, &ev_touch) == 0)
        ev_touch.src = wl_event_loop_add_fd(ev_loop, ev_touch.fd, WL_EVENT_READABLE, on_touch_ev, NULL);
    if (pen_path && strcmp(pen_path, "none") != 0 && open_evdev(pen_path, GRAB, &ev_pen) == 0)
        ev_pen.src = wl_event_loop_add_fd(ev_loop, ev_pen.fd, WL_EVENT_READABLE, on_pen_ev, NULL);

    setpriority(PRIO_PROCESS, 0, -10);
    gpu_boost_init();
    bs_init();
    hotplug_timer = wl_event_loop_add_timer(ev_loop, on_hotplug_timer, NULL);
    wl_event_source_timer_update(hotplug_timer, 500);
    pad_hold_timer = wl_event_loop_add_timer(ev_loop, on_pad_hold_timer, NULL);
    wl_event_loop_add_signal(ev_loop, SIGTERM, on_sig, NULL);
    wl_event_loop_add_signal(ev_loop, SIGINT, on_sig, NULL);

    fprintf(stderr, "wlhost: listening on %s (%dx%d @ %d Hz, idle=%d Hz, touch=%s) -> %s.sock\n",
            sock_name, W, H, HZ, idle_hz, touch_via_pointer ? "wl_pointer" : "wl_touch", fb_path);
    wl_display_run(wl_dpy);

    if (input_boosted) {
        sysfs_write_khz(gpu_boost_fd, gpu_base_khz);
        sysfs_write_khz(cpu_boost_fd, cpu_base_khz);
    }
    if (gpu_boost_fd >= 0) close(gpu_boost_fd);
    if (cpu_boost_fd >= 0) close(cpu_boost_fd);
    bs_close_sock();
    drop_client();
    if (ev_touch.fd >= 0) close(ev_touch.fd);
    if (ev_pen.fd >= 0) close(ev_pen.fd);
    if (ev_kbd.fd >= 0) close(ev_kbd.fd);
    if (ev_pad.fd >= 0) close(ev_pad.fd);
    if (vsync_fd >= 0) close(vsync_fd);
    if (lsock >= 0) close(lsock);
    wl_display_destroy(wl_dpy);
    return 0;
}
