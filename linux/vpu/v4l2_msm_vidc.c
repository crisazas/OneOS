/*
 * libv4l2_msm_vidc.so — Transparent V4L2-MMAP -> V4L2-DMABUF shim for Qualcomm
 * downstream msm_vidc hardware VPU (/dev/video32 decoder, /dev/video33 encoder).
 *
 * Why this exists:
 *   Qualcomm's Android/downstream msm_vidc kernel driver exposes standard V4L2 M2M
 *   hardware codecs (H.264, HEVC, VP9, AV1) on /dev/video32 (dec) and /dev/video33
 *   (enc), but:
 *     1. It does NOT support V4L2_MEMORY_MMAP allocations (returns -ENOMEM).
 *        It requires V4L2_MEMORY_DMABUF backed by /dev/dma_heap/system.
 *     2. It advertises Qualcomm UBWC compressed format (Q08C) at index 0 before
 *        standard NV12, causing generic V4L2 clients (FFmpeg, GStreamer) to fail
 *        format negotiation.
 *
 * This lightweight LD_PRELOAD library transparently intercepts /dev/video32 and
 * /dev/video33 so ANY standard Linux V4L2-M2M application (FFmpeg, GStreamer,
 * mpv, VLC, browsers) uses the real hardware VPU with zero app modifications.
 *
 * Cross-compile:
 *   aarch64-linux-gnu-gcc -O2 -shared -fPIC -Wall -Wextra \
 *     -o libv4l2_msm_vidc.so v4l2_msm_vidc.c -ldl -lpthread
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/dma-buf.h>
#include <linux/dma-heap.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#ifndef V4L2_PIX_FMT_Q08C
#define V4L2_PIX_FMT_Q08C v4l2_fourcc('Q', '0', '8', 'C')
#endif
#ifndef V4L2_PIX_FMT_AV1
#define V4L2_PIX_FMT_AV1 v4l2_fourcc('A', 'V', '0', '1')
#endif
#define V4L2_PIX_FMT_AV1_QCOM v4l2_fourcc('A', 'V', '1', '0')

#define MAX_VIDC_DEVS 32
#define MAX_VIDC_FDS  128
#define MAX_BUFS      32
#define FAKE_OFF_TAG  0x4D560000ULL /* 'MV' tag in bits 16..31 of offset? Use page-aligned high bits */
/* Offset layout (page-aligned, fits in 32-bit unsigned __u32 mem_offset!):
 *   bits 31..28: magic 0xA (non-zero, distinct from kernel offsets)
 *   bit  27:     queue (0 = OUT, 1 = CAP)
 *   bits 26..20: buffer index (0..31)
 *   bits 19..0:  0 (1 MB aligned, always page-aligned)
 */
#define MK_FAKE_OFF(q, idx) ((uint32_t)(0xA0000000U | (((uint32_t)(q) & 1U) << 27) | (((uint32_t)(idx) & 0x3FU) << 20)))
#define IS_FAKE_OFF(off)    (((uint64_t)(off) & 0xF0000000ULL) == 0xA0000000ULL && ((uint64_t)(off) & 0xFFFFFULL) == 0)
#define FAKE_OFF_Q(off)     ((int)(((uint32_t)(off) >> 27) & 1U))
#define FAKE_OFF_IDX(off)   ((int)(((uint32_t)(off) >> 20) & 0x3FU))

struct vidc_queue {
    int shimmed;                 /* 1 if client requested V4L2_MEMORY_MMAP */
    int streaming;               /* 1 between STREAMON and STREAMOFF */
    int queued;                  /* buffers currently owned by kernel */
    uint32_t sizeimage;          /* plane 0 sizeimage */
    int count;                   /* allocated dmabuf count */
    int dmabuf_fd[MAX_BUFS];
    size_t dmabuf_sz[MAX_BUFS];
};

struct vidc_fd {
    int in_use;
    int refcnt;
    int is_decoder;              /* 1 = /dev/video32 (decoder), 0 = /dev/video33 (encoder) */
    int draining;                /* 1 after VIDIOC_DECODER_CMD(STOP) / ENCODER_CMD(STOP) */
    int got_initial_sc;          /* 1 once initial SOURCE_CHANGE was observed on decoder */
    struct vidc_queue q[2];      /* 0 = OUT_MPLANE, 1 = CAP_MPLANE */
};

struct vidc_fdmap {
    int fd;
    struct vidc_fd *dev;
};

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static struct vidc_fd g_devs[MAX_VIDC_DEVS];
static struct vidc_fdmap g_fdmap[MAX_VIDC_FDS];
static int g_inited = 0;
static int g_heap_fd = -1;
static int g_debug = 0;

static int (*real_open)(const char *, int, ...) = NULL;
static int (*real_open64)(const char *, int, ...) = NULL;
static int (*real_openat)(int, const char *, int, ...) = NULL;
static int (*real_openat64)(int, const char *, int, ...) = NULL;
static int (*real_close)(int) = NULL;
static int (*real_dup)(int) = NULL;
static int (*real_dup2)(int, int) = NULL;
static int (*real_dup3)(int, int, int) = NULL;
static int (*real_fcntl)(int, int, ...) = NULL;
static int (*real_ioctl)(int, unsigned long, ...) = NULL;
static void *(*real_mmap)(void *, size_t, int, int, int, off_t) = NULL;
static void *(*real_mmap64)(void *, size_t, int, int, int, off64_t) = NULL;
static int (*real_poll)(struct pollfd *, nfds_t, int) = NULL;

#define VLOG(fmt, ...) do { if (g_debug) fprintf(stderr, "[v4l2_msm_vidc] " fmt "\n", ##__VA_ARGS__); } while (0)

static void ensure_init(void) {
    if (g_inited) return;
    real_open     = dlsym(RTLD_NEXT, "open");
    real_open64   = dlsym(RTLD_NEXT, "open64");
    real_openat   = dlsym(RTLD_NEXT, "openat");
    real_openat64 = dlsym(RTLD_NEXT, "openat64");
    real_close    = dlsym(RTLD_NEXT, "close");
    real_dup      = dlsym(RTLD_NEXT, "dup");
    real_dup2     = dlsym(RTLD_NEXT, "dup2");
    real_dup3     = dlsym(RTLD_NEXT, "dup3");
    real_fcntl    = dlsym(RTLD_NEXT, "fcntl");
    real_ioctl    = dlsym(RTLD_NEXT, "ioctl");
    real_mmap     = dlsym(RTLD_NEXT, "mmap");
    real_mmap64   = dlsym(RTLD_NEXT, "mmap64");
    real_poll     = dlsym(RTLD_NEXT, "poll");
    for (int i = 0; i < MAX_VIDC_DEVS; i++) {
        g_devs[i].in_use = 0;
        g_devs[i].refcnt = 0;
        for (int q = 0; q < 2; q++)
            for (int b = 0; b < MAX_BUFS; b++)
                g_devs[i].q[q].dmabuf_fd[b] = -1;
    }
    for (int i = 0; i < MAX_VIDC_FDS; i++) {
        g_fdmap[i].fd = -1;
        g_fdmap[i].dev = NULL;
    }
    const char *dbg = getenv("MSM_VIDC_DEBUG");
    if (dbg && dbg[0] == '1') g_debug = 1;
    g_inited = 1;
}

static int get_heap_fd_locked(void) {
    if (g_heap_fd >= 0) return g_heap_fd;
    int fd = real_open("/dev/dma_heap/system", O_RDONLY | O_CLOEXEC);
    if (fd < 0) fd = real_open("/dev/dma_heap/qcom,system", O_RDONLY | O_CLOEXEC);
    g_heap_fd = fd;
    return fd;
}

static int alloc_dmabuf_locked(size_t sz) {
    int h = get_heap_fd_locked();
    if (h < 0) return -1;
    size_t aligned = (sz + 4095UL) & ~4095UL;
    if (aligned < 4096UL) aligned = 4096UL;
    struct dma_heap_allocation_data d = {
        .len = aligned,
        .fd_flags = O_RDWR | O_CLOEXEC,
    };
    if (real_ioctl(h, DMA_HEAP_IOCTL_ALLOC, &d) < 0) return -1;
    return (int)d.fd;
}

static void sync_dmabuf(int dmabuf_fd, uint64_t flags) {
    if (dmabuf_fd < 0) return;
    struct dma_buf_sync s = { .flags = flags };
    (void)real_ioctl(dmabuf_fd, DMA_BUF_IOCTL_SYNC, &s);
}

static int qidx_of_type(uint32_t type) {
    if (type == V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE || type == V4L2_BUF_TYPE_VIDEO_OUTPUT) return 0;
    if (type == V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE || type == V4L2_BUF_TYPE_VIDEO_CAPTURE) return 1;
    return -1;
}

static void free_queue_bufs(struct vidc_queue *q) {
    for (int i = 0; i < MAX_BUFS; i++) {
        if (q->dmabuf_fd[i] >= 0) {
            real_close(q->dmabuf_fd[i]);
            q->dmabuf_fd[i] = -1;
            q->dmabuf_sz[i] = 0;
        }
    }
    q->count = 0;
    q->queued = 0;
    q->shimmed = 0;
}

static struct vidc_fdmap *find_map_locked(int fd) {
    if (fd < 0) return NULL;
    for (int i = 0; i < MAX_VIDC_FDS; i++)
        if (g_fdmap[i].fd == fd) return &g_fdmap[i];
    return NULL;
}

static struct vidc_fd *find_fd_locked(int fd) {
    struct vidc_fdmap *m = find_map_locked(fd);
    return m ? m->dev : NULL;
}

static void unmap_fd_locked(int fd, int do_streamoff) {
    struct vidc_fdmap *m = find_map_locked(fd);
    if (!m) return;
    struct vidc_fd *v = m->dev;
    m->fd = -1;
    m->dev = NULL;
    if (v && v->refcnt > 0) {
        v->refcnt--;
        if (v->refcnt == 0) {
            if (do_streamoff) {
                for (int q = 0; q < 2; q++) {
                    if (v->q[q].streaming) {
                        enum v4l2_buf_type bt = (q == 0) ? V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE : V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
                        (void)real_ioctl(fd, VIDIOC_STREAMOFF, &bt);
                        v->q[q].streaming = 0;
                    }
                    free_queue_bufs(&v->q[q]);
                }
            } else {
                for (int q = 0; q < 2; q++) free_queue_bufs(&v->q[q]);
            }
            v->in_use = 0;
            VLOG("closed fd=%d (last ref)", fd);
        } else {
            VLOG("closed fd=%d (remaining refs=%d)", fd, v->refcnt);
        }
    }
}

static void map_fd_locked(int fd, struct vidc_fd *dev) {
    if (fd < 0 || !dev) return;
    unmap_fd_locked(fd, 0);
    for (int i = 0; i < MAX_VIDC_FDS; i++) {
        if (g_fdmap[i].fd < 0) {
            g_fdmap[i].fd = fd;
            g_fdmap[i].dev = dev;
            dev->refcnt++;
            return;
        }
    }
}

static void maybe_track_fd(int fd, const char *path) {
    if (fd < 0 || !path) return;
    if (!strstr(path, "/video3")) return; /* fast path: only /dev/video32, /dev/video33 */
    struct stat st;
    if (fstat(fd, &st) < 0 || !S_ISCHR(st.st_mode) || major(st.st_rdev) != 81) return;
    struct v4l2_capability cap;
    memset(&cap, 0, sizeof cap);
    if (real_ioctl(fd, VIDIOC_QUERYCAP, &cap) < 0) return;
    if (strcmp((const char *)cap.driver, "msm_vidc_driver") != 0) return;

    int is_dec = (strstr((const char *)cap.card, "decoder") != NULL);
    pthread_mutex_lock(&g_mu);
    struct vidc_fd *slot = NULL;
    for (int i = 0; i < MAX_VIDC_DEVS; i++) {
        if (!g_devs[i].in_use) { slot = &g_devs[i]; break; }
    }
    if (slot) {
        memset(slot, 0, sizeof *slot);
        slot->in_use = 1;
        slot->is_decoder = is_dec;
        for (int q = 0; q < 2; q++)
            for (int b = 0; b < MAX_BUFS; b++)
                slot->q[q].dmabuf_fd[b] = -1;
        map_fd_locked(fd, slot);
        /* msm_vidc defaults decoder CAPTURE to proprietary Q08C (UBWC). Switch default to
         * standard NV12 immediately on open so apps like GStreamer that do OUT STREAMON
         * before CAP G_FMT/S_FMT never trigger a Q08C->NV12 DRC mismatch. */
        if (is_dec) {
            struct v4l2_format dfmt;
            memset(&dfmt, 0, sizeof dfmt);
            dfmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            if (real_ioctl(fd, VIDIOC_G_FMT, &dfmt) == 0 &&
                dfmt.fmt.pix_mp.pixelformat == V4L2_PIX_FMT_Q08C) {
                dfmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12;
                (void)real_ioctl(fd, VIDIOC_S_FMT, &dfmt);
            }
        }
        VLOG("tracked %s fd=%d (%s)", path, fd, is_dec ? "decoder" : "encoder");
    }
    pthread_mutex_unlock(&g_mu);
}

static void track_dup(int oldfd, int newfd) {
    if (newfd < 0 || oldfd == newfd) return;
    pthread_mutex_lock(&g_mu);
    struct vidc_fd *v = find_fd_locked(oldfd);
    if (v) {
        map_fd_locked(newfd, v);
        VLOG("dup %d -> %d (refs=%d)", oldfd, newfd, v->refcnt);
    } else {
        /* If newfd previously held a tracked fd (dup2/dup3), detach it */
        unmap_fd_locked(newfd, 0);
    }
    pthread_mutex_unlock(&g_mu);
}

int dup(int oldfd) {
    ensure_init();
    int nfd = real_dup(oldfd);
    if (nfd >= 0) track_dup(oldfd, nfd);
    return nfd;
}

int dup2(int oldfd, int newfd) {
    ensure_init();
    int r = real_dup2(oldfd, newfd);
    if (r >= 0) track_dup(oldfd, r);
    return r;
}

int dup3(int oldfd, int newfd, int flags) {
    ensure_init();
    int r = real_dup3(oldfd, newfd, flags);
    if (r >= 0) track_dup(oldfd, r);
    return r;
}

int fcntl(int fd, int cmd, ...) {
    ensure_init();
    va_list ap;
    va_start(ap, cmd);
    unsigned long arg = va_arg(ap, unsigned long);
    va_end(ap);
    int r = real_fcntl(fd, cmd, arg);
    if (r >= 0 && (cmd == F_DUPFD || cmd == F_DUPFD_CLOEXEC))
        track_dup(fd, r);
    return r;
}

int open(const char *path, int flags, ...) {
    ensure_init();
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap);
    }
    int fd = real_open(path, flags, mode);
    if (fd >= 0) maybe_track_fd(fd, path);
    return fd;
}

int open64(const char *path, int flags, ...) {
    ensure_init();
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap);
    }
    int fd = real_open64 ? real_open64(path, flags, mode) : real_open(path, flags, mode);
    if (fd >= 0) maybe_track_fd(fd, path);
    return fd;
}

int openat(int dirfd, const char *path, int flags, ...) {
    ensure_init();
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap);
    }
    int fd = real_openat(dirfd, path, flags, mode);
    if (fd >= 0) maybe_track_fd(fd, path);
    return fd;
}

int openat64(int dirfd, const char *path, int flags, ...) {
    ensure_init();
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap);
    }
    int fd = real_openat64 ? real_openat64(dirfd, path, flags, mode) : real_openat(dirfd, path, flags, mode);
    if (fd >= 0) maybe_track_fd(fd, path);
    return fd;
}

int close(int fd) {
    ensure_init();
    pthread_mutex_lock(&g_mu);
    unmap_fd_locked(fd, 1);
    pthread_mutex_unlock(&g_mu);
    return real_close(fd);
}

static void *do_mmap(void *addr, size_t length, int prot, int flags, int fd, off64_t offset, int is64) {
    if (IS_FAKE_OFF(offset)) {
        int dmabuf_fd = -1;
        pthread_mutex_lock(&g_mu);
        struct vidc_fd *v = find_fd_locked(fd);
        if (v) {
            int qi = FAKE_OFF_Q(offset);
            int bi = FAKE_OFF_IDX(offset);
            if (qi >= 0 && qi < 2 && bi >= 0 && bi < v->q[qi].count)
                dmabuf_fd = v->q[qi].dmabuf_fd[bi];
        }
        pthread_mutex_unlock(&g_mu);
        if (dmabuf_fd >= 0) {
            void *p = is64 && real_mmap64
                ? real_mmap64(addr, length, prot, flags, dmabuf_fd, 0)
                : real_mmap(addr, length, prot, flags, dmabuf_fd, 0);
            VLOG("mmap fd=%d q=%d idx=%d dmabuf=%d len=%zu -> %p",
                 fd, FAKE_OFF_Q(offset), FAKE_OFF_IDX(offset), dmabuf_fd, length, p);
            return p;
        }
    }
    return is64 && real_mmap64
        ? real_mmap64(addr, length, prot, flags, fd, offset)
        : real_mmap(addr, length, prot, flags, fd, (off_t)offset);
}

void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
    ensure_init();
    return do_mmap(addr, length, prot, flags, fd, (off64_t)offset, 0);
}

void *mmap64(void *addr, size_t length, int prot, int flags, int fd, off64_t offset) {
    ensure_init();
    return do_mmap(addr, length, prot, flags, fd, offset, 1);
}

/* Wait briefly (~2ms typical, 150ms max) for Qualcomm msm_vidc's initial
 * V4L2_EVENT_SOURCE_CHANGE after OUT STREAMON + first QBUF. Doing this before
 * G_FMT(CAP) / CAP STREAMON ensures:
 *  - GStreamer gets the real parsed resolution (not default 384x256) on G_FMT(CAP)
 *  - FFmpeg/GStreamer exit (DRC INPUT_PAUSE) cleanly without needing CMD_START */
static void wait_initial_source_change(int fd) {
    pthread_mutex_lock(&g_mu);
    struct vidc_fd *v = find_fd_locked(fd);
    int wait_sc = (v && v->is_decoder && !v->got_initial_sc && v->q[0].streaming && v->q[0].queued > 0);
    pthread_mutex_unlock(&g_mu);
    if (!wait_sc) return;

    struct pollfd pf = { .fd = fd, .events = POLLPRI };
    if (real_poll(&pf, 1, 150) > 0 && (pf.revents & POLLPRI)) {
        struct v4l2_event ev;
        /* Poll with 0ms timeout before each DQEVENT so blocking fds (GStreamer) never hang */
        do {
            memset(&ev, 0, sizeof ev);
            if (real_ioctl(fd, VIDIOC_DQEVENT, &ev) != 0) break;
            if (ev.type == V4L2_EVENT_SOURCE_CHANGE) {
                pthread_mutex_lock(&g_mu);
                v = find_fd_locked(fd);
                if (v) v->got_initial_sc = 1;
                pthread_mutex_unlock(&g_mu);
                VLOG("consumed initial SOURCE_CHANGE (fd=%d)", fd);
            }
            pf.revents = 0;
        } while (real_poll(&pf, 1, 0) > 0 && (pf.revents & POLLPRI));
    }
}

/* Query current sizeimage for a queue via VIDIOC_G_FMT */
static uint32_t query_sizeimage(int fd, uint32_t buf_type) {
    struct v4l2_format fmt;
    memset(&fmt, 0, sizeof fmt);
    fmt.type = buf_type;
    if (real_ioctl(fd, VIDIOC_G_FMT, &fmt) == 0) {
        if (fmt.fmt.pix_mp.plane_fmt[0].sizeimage > 0)
            return fmt.fmt.pix_mp.plane_fmt[0].sizeimage;
    }
    return 0;
}

int ioctl(int fd, unsigned long req, ...) {
    ensure_init();
    va_list ap;
    va_start(ap, req);
    void *arg = va_arg(ap, void *);
    va_end(ap);

    pthread_mutex_lock(&g_mu);
    struct vidc_fd *v = find_fd_locked(fd);
    int is_tracked = (v != NULL);
    int is_dec = v ? v->is_decoder : 0;
    pthread_mutex_unlock(&g_mu);

    if (!is_tracked) return real_ioctl(fd, req, arg);

    /* 1. Hide proprietary Q08C (UBWC) from ENUM_FMT so clients negotiate standard NV12 */
    if (req == VIDIOC_ENUM_FMT && arg) {
        struct v4l2_fmtdesc *f = (struct v4l2_fmtdesc *)arg;
        int raw_queue = (is_dec && f->type == V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE) ||
                        (!is_dec && f->type == V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE);
        if (raw_queue) {
            uint32_t orig_idx = f->index;
            /* Probe raw indices skipping Q08C */
            uint32_t seen = 0;
            for (uint32_t ri = 0; ri < 32; ri++) {
                struct v4l2_fmtdesc tmp;
                memset(&tmp, 0, sizeof tmp);
                tmp.index = ri;
                tmp.type = f->type;
                if (real_ioctl(fd, VIDIOC_ENUM_FMT, &tmp) < 0) {
                    errno = EINVAL;
                    return -1;
                }
                if (tmp.pixelformat == V4L2_PIX_FMT_Q08C) continue;
                if (seen == orig_idx) {
                    *f = tmp;
                    f->index = orig_idx;
                    return 0;
                }
                seen++;
            }
            errno = EINVAL;
            return -1;
        }
        int er = real_ioctl(fd, req, arg);
        if (er == 0 && f->pixelformat == V4L2_PIX_FMT_AV1_QCOM)
            f->pixelformat = V4L2_PIX_FMT_AV1;
        return er;
    }

    /* 2. Track sizeimage on S_FMT / G_FMT / TRY_FMT */
    if ((req == VIDIOC_S_FMT || req == VIDIOC_G_FMT || req == VIDIOC_TRY_FMT) && arg) {
        struct v4l2_format *fmt = (struct v4l2_format *)arg;
        int qi = qidx_of_type(fmt->type);
        int translated_av1 = 0;
        /* If a client tries Q08C on decoder capture, coerce to NV12; map standard AV01 -> Qualcomm AV10 */
        if (req == VIDIOC_S_FMT || req == VIDIOC_TRY_FMT) {
            int raw_queue = (is_dec && qi == 1) || (!is_dec && qi == 0);
            if (raw_queue && fmt->fmt.pix_mp.pixelformat == V4L2_PIX_FMT_Q08C)
                fmt->fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12;
            if (is_dec && qi == 0 && fmt->fmt.pix_mp.pixelformat == V4L2_PIX_FMT_AV1) {
                fmt->fmt.pix_mp.pixelformat = V4L2_PIX_FMT_AV1_QCOM;
                translated_av1 = 1;
            }
        }
        if (req == VIDIOC_G_FMT && is_dec && qi == 1)
            wait_initial_source_change(fd);
        int r = real_ioctl(fd, req, arg);
        /* msm_vidc defaults decoder CAPTURE to proprietary Q08C (UBWC); GStreamer & VLC
         * call G_FMT before S_FMT and abort on unknown Q08C. Transparently switch to NV12. */
        if (r == 0 && req == VIDIOC_G_FMT && ((is_dec && qi == 1) || (!is_dec && qi == 0)) &&
            fmt->fmt.pix_mp.pixelformat == V4L2_PIX_FMT_Q08C) {
            fmt->fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12;
            (void)real_ioctl(fd, VIDIOC_S_FMT, fmt);
            r = real_ioctl(fd, VIDIOC_G_FMT, fmt);
        }
        if (r == 0 && (translated_av1 || (is_dec && qi == 0 && fmt->fmt.pix_mp.pixelformat == V4L2_PIX_FMT_AV1_QCOM)))
            fmt->fmt.pix_mp.pixelformat = V4L2_PIX_FMT_AV1;
        if (r == 0 && qi >= 0 && req != VIDIOC_TRY_FMT) {
            uint32_t sz = fmt->fmt.pix_mp.plane_fmt[0].sizeimage;
            if (sz > 0) {
                pthread_mutex_lock(&g_mu);
                v = find_fd_locked(fd);
                if (v) v->q[qi].sizeimage = sz;
                pthread_mutex_unlock(&g_mu);
                VLOG("FMT(%s) q=%d %ux%u fourcc=%.4s sizeimage=%u",
                     req == VIDIOC_S_FMT ? "S" : "G", qi,
                     fmt->fmt.pix_mp.width, fmt->fmt.pix_mp.height,
                     (char *)&fmt->fmt.pix_mp.pixelformat, sz);
            }
        }
        return r;
    }

    /* 3. REQBUFS: translate V4L2_MEMORY_MMAP -> V4L2_MEMORY_DMABUF + dma_heap alloc */
    if (req == VIDIOC_REQBUFS && arg) {
        struct v4l2_requestbuffers *rb = (struct v4l2_requestbuffers *)arg;
        int qi = qidx_of_type(rb->type);
        if (qi >= 0 && rb->memory == V4L2_MEMORY_MMAP) {
            struct v4l2_requestbuffers krb = *rb;
            krb.memory = V4L2_MEMORY_DMABUF;
            if (krb.count > MAX_BUFS) krb.count = MAX_BUFS;
            int r = real_ioctl(fd, VIDIOC_REQBUFS, &krb);
            if (r < 0) return r;

            pthread_mutex_lock(&g_mu);
            v = find_fd_locked(fd);
            if (v) {
                free_queue_bufs(&v->q[qi]);
                if (krb.count > 0) {
                    uint32_t sz = query_sizeimage(fd, rb->type);
                    if (sz == 0) sz = v->q[qi].sizeimage;
                    if (sz == 0) sz = (qi == 0) ? (4 * 1024 * 1024) : (2 * 1024 * 1024);
                    v->q[qi].sizeimage = sz;
                    int ok = 1;
                    for (uint32_t i = 0; i < krb.count && i < MAX_BUFS; i++) {
                        int dfd = alloc_dmabuf_locked(sz);
                        if (dfd < 0) { ok = 0; break; }
                        v->q[qi].dmabuf_fd[i] = dfd;
                        v->q[qi].dmabuf_sz[i] = (sz + 4095UL) & ~4095UL;
                        v->q[qi].count = (int)(i + 1);
                    }
                    if (!ok) {
                        free_queue_bufs(&v->q[qi]);
                        struct v4l2_requestbuffers zero = krb;
                        zero.count = 0;
                        (void)real_ioctl(fd, VIDIOC_REQBUFS, &zero);
                        pthread_mutex_unlock(&g_mu);
                        errno = ENOMEM;
                        return -1;
                    }
                    v->q[qi].shimmed = 1;
                    VLOG("REQBUFS q=%d MMAP->DMABUF count=%u sz=%u", qi, krb.count, sz);
                }
            }
            pthread_mutex_unlock(&g_mu);
            rb->count = krb.count;
            rb->capabilities = krb.capabilities;
            return 0;
        }
        return real_ioctl(fd, req, arg);
    }

    /* 4. QUERYBUF: return fake mmap offset backed by our dmabuf */
    if (req == VIDIOC_QUERYBUF && arg) {
        struct v4l2_buffer *b = (struct v4l2_buffer *)arg;
        int qi = qidx_of_type(b->type);
        pthread_mutex_lock(&g_mu);
        v = find_fd_locked(fd);
        int sh = (v && qi >= 0 && v->q[qi].shimmed && b->index < (uint32_t)v->q[qi].count);
        size_t dsz = sh ? v->q[qi].dmabuf_sz[b->index] : 0;
        pthread_mutex_unlock(&g_mu);
        if (sh) {
            uint32_t orig_mem = b->memory;
            b->memory = V4L2_MEMORY_DMABUF;
            int r = real_ioctl(fd, VIDIOC_QUERYBUF, b);
            b->memory = orig_mem;
            if (r == 0 && b->m.planes && b->length >= 1) {
                b->m.planes[0].length = (uint32_t)dsz;
                b->m.planes[0].m.mem_offset = MK_FAKE_OFF(qi, b->index);
                b->m.planes[0].data_offset = 0;
            }
            return r;
        }
        return real_ioctl(fd, req, arg);
    }

    /* 5. QBUF: inject dmabuf fd + cache sync */
    if (req == VIDIOC_QBUF && arg) {
        struct v4l2_buffer *b = (struct v4l2_buffer *)arg;
        int qi = qidx_of_type(b->type);
        pthread_mutex_lock(&g_mu);
        v = find_fd_locked(fd);
        int sh = (v && qi >= 0 && v->q[qi].shimmed && b->index < (uint32_t)v->q[qi].count);
        int dfd = sh ? v->q[qi].dmabuf_fd[b->index] : -1;
        size_t dsz = sh ? v->q[qi].dmabuf_sz[b->index] : 0;
        pthread_mutex_unlock(&g_mu);
        if (sh && b->m.planes && b->length >= 1) {
            /* Flush CPU writes on OUTPUT / finish CPU reads on CAPTURE before handing buffer to VPU */
            if (qi == 0)
                sync_dmabuf(dfd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE);
            else
                sync_dmabuf(dfd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ);
            struct v4l2_plane saved_pl = b->m.planes[0];
            uint32_t orig_mem = b->memory;
            b->memory = V4L2_MEMORY_DMABUF;
            b->m.planes[0].m.fd = dfd;
            b->m.planes[0].length = (uint32_t)dsz;
            int r = real_ioctl(fd, VIDIOC_QBUF, b);
            int err = errno;
            if (r == 0) {
                pthread_mutex_lock(&g_mu);
                v = find_fd_locked(fd);
                if (v) v->q[qi].queued++;
                pthread_mutex_unlock(&g_mu);
            }
            VLOG("QBUF q=%d idx=%u bytes=%u flags=0x%x -> r=%d (err=%d)", qi, b->index, b->m.planes[0].bytesused, b->flags, r, r < 0 ? err : 0);
            b->memory = orig_mem;
            b->m.planes[0].m.mem_offset = saved_pl.m.mem_offset;
            errno = err;
            return r;
        }
        return real_ioctl(fd, req, arg);
    }

    /* 6. DQBUF: sync cache for CPU read + auto-requeue empty non-LAST invisible frames + restore MMAP metadata */
    if (req == VIDIOC_DQBUF && arg) {
        struct v4l2_buffer *b = (struct v4l2_buffer *)arg;
        int qi = qidx_of_type(b->type);
        pthread_mutex_lock(&g_mu);
        v = find_fd_locked(fd);
        int sh = (v && qi >= 0 && v->q[qi].shimmed);
        pthread_mutex_unlock(&g_mu);
        if (sh) {
            uint32_t orig_mem = b->memory;
            int r = -1, err = 0;
            for (int attempt = 0; attempt < 64; attempt++) {
                b->memory = V4L2_MEMORY_DMABUF;
                r = real_ioctl(fd, VIDIOC_DQBUF, b);
                err = errno;
                if (r == 0 || err != EAGAIN)
                    VLOG("DQBUF q=%d idx=%u bytes=%u flags=0x%x -> r=%d (err=%d)", qi, b->index, (b->m.planes && b->length) ? b->m.planes[0].bytesused : 0, b->flags, r, r < 0 ? err : 0);
                if (r != 0) break;

                /* Per V4L2 stateful decoder spec, a CAPTURE buffer with bytesused==0
                 * and without V4L2_BUF_FLAG_LAST during normal playback (not draining)
                 * carries no displayable frame (e.g. AV1 invisible alt-ref frame).
                 * Re-queue it immediately so no client ever displays stale pixels. */
                if (is_dec && qi == 1 && b->m.planes && b->length >= 1 &&
                    b->m.planes[0].bytesused == 0
#ifdef V4L2_BUF_FLAG_LAST
                    && !(b->flags & V4L2_BUF_FLAG_LAST)
#endif
                    ) {
                    int draining = 0, dfd = -1;
                    size_t dsz = 0;
                    pthread_mutex_lock(&g_mu);
                    v = find_fd_locked(fd);
                    if (v) {
                        draining = v->draining;
                        if (!draining && b->index < (uint32_t)v->q[1].count) {
                            dfd = v->q[1].dmabuf_fd[b->index];
                            dsz = v->q[1].dmabuf_sz[b->index];
                        }
                    }
                    pthread_mutex_unlock(&g_mu);
                    if (!draining && dfd >= 0) {
                        struct v4l2_plane qpl;
                        struct v4l2_buffer qb;
                        memset(&qpl, 0, sizeof qpl);
                        memset(&qb, 0, sizeof qb);
                        qb.type = b->type;
                        qb.memory = V4L2_MEMORY_DMABUF;
                        qb.index = b->index;
                        qb.length = 1;
                        qb.m.planes = &qpl;
                        qpl.m.fd = dfd;
                        qpl.length = (uint32_t)dsz;
                        int qr = real_ioctl(fd, VIDIOC_QBUF, &qb);
                        VLOG("DQBUF q=1 idx=%u bytes=0 invisible -> auto-requeue r=%d", b->index, qr);
                        if (qr == 0)
                            continue;
                    }
                }
                break;
            }
            b->memory = orig_mem;
            if (r == 0 && b->m.planes && b->length >= 1) {
                int dfd = -1;
                size_t dsz = 0;
                pthread_mutex_lock(&g_mu);
                v = find_fd_locked(fd);
                if (v) {
                    if (v->q[qi].queued > 0) v->q[qi].queued--;
                    if (b->index < (uint32_t)v->q[qi].count) {
                        dfd = v->q[qi].dmabuf_fd[b->index];
                        dsz = v->q[qi].dmabuf_sz[b->index];
                    }
                }
                pthread_mutex_unlock(&g_mu);
                if (qi == 1)
                    sync_dmabuf(dfd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ);
                else
                    sync_dmabuf(dfd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE);
                b->m.planes[0].m.mem_offset = MK_FAKE_OFF(qi, b->index);
                if (dsz > 0) b->m.planes[0].length = (uint32_t)dsz;
            }
            errno = err;
            return r;
        }
        return real_ioctl(fd, req, arg);
    }

    /* 6b. EXPBUF: export our underlying dmabuf fd directly for zero-copy V4L2-DRM / Wayland / WebRender */
    if (req == VIDIOC_EXPBUF && arg) {
        struct v4l2_exportbuffer *eb = (struct v4l2_exportbuffer *)arg;
        int qi = qidx_of_type(eb->type);
        pthread_mutex_lock(&g_mu);
        v = find_fd_locked(fd);
        int dfd = -1;
        if (v && qi >= 0 && v->q[qi].shimmed && eb->index < (uint32_t)v->q[qi].count)
            dfd = v->q[qi].dmabuf_fd[eb->index];
        pthread_mutex_unlock(&g_mu);
        if (dfd >= 0) {
            int nfd = (eb->flags & O_CLOEXEC) ? fcntl(dfd, F_DUPFD_CLOEXEC, 0) : dup(dfd);
            if (nfd < 0) return -1;
            eb->fd = nfd;
            VLOG("EXPBUF q=%d idx=%u -> fd=%d (dup of %d)", qi, eb->index, nfd, dfd);
            return 0;
        }
        return real_ioctl(fd, req, arg);
    }

    /* 7. Track STREAMON / STREAMOFF and handle Qualcomm msm_vidc initial DRC cleanly */
    if ((req == VIDIOC_STREAMON || req == VIDIOC_STREAMOFF) && arg) {
        enum v4l2_buf_type bt = *(enum v4l2_buf_type *)arg;
        int qi = qidx_of_type(bt);
        if (req == VIDIOC_STREAMON && is_dec && qi == 0) {
            /* Ensure V4L2_EVENT_SOURCE_CHANGE is subscribed before OUT starts */
            struct v4l2_event_subscription sub = { .type = V4L2_EVENT_SOURCE_CHANGE };
            (void)real_ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub);
        }
        if (req == VIDIOC_STREAMON && is_dec && qi == 1)
            wait_initial_source_change(fd);
        int r = real_ioctl(fd, req, arg);
        VLOG("%s q=%d -> r=%d (err=%d)", req == VIDIOC_STREAMON ? "STREAMON" : "STREAMOFF", qi, r, r < 0 ? errno : 0);
        if (r == 0 && qi >= 0) {
            pthread_mutex_lock(&g_mu);
            v = find_fd_locked(fd);
            if (v) {
                v->q[qi].streaming = (req == VIDIOC_STREAMON);
                if (req == VIDIOC_STREAMOFF) {
                    v->q[qi].queued = 0;
                    if (qi == 0)
                        v->draining = 0;
                }
            }
            pthread_mutex_unlock(&g_mu);
        }
        return r;
    }

    if (req == VIDIOC_DQEVENT && arg) {
        int r = real_ioctl(fd, req, arg);
        if (r == 0) {
            struct v4l2_event *ev = (struct v4l2_event *)arg;
            if (ev->type == V4L2_EVENT_SOURCE_CHANGE) {
                pthread_mutex_lock(&g_mu);
                v = find_fd_locked(fd);
                if (v) v->got_initial_sc = 1;
                pthread_mutex_unlock(&g_mu);
                VLOG("client DQEVENT SOURCE_CHANGE");
            }
        }
        return r;
    }

    if (req == VIDIOC_DECODER_CMD && arg) {
        struct v4l2_decoder_cmd *cmd = (struct v4l2_decoder_cmd *)arg;
        int r = real_ioctl(fd, req, arg);
        if (r == 0) {
            pthread_mutex_lock(&g_mu);
            v = find_fd_locked(fd);
            if (v) v->draining = (cmd->cmd == V4L2_DEC_CMD_STOP);
            pthread_mutex_unlock(&g_mu);
        }
        return r;
    }

    if (req == VIDIOC_ENCODER_CMD && arg) {
        struct v4l2_encoder_cmd *cmd = (struct v4l2_encoder_cmd *)arg;
        int r = real_ioctl(fd, req, arg);
        if (r == 0) {
            pthread_mutex_lock(&g_mu);
            v = find_fd_locked(fd);
            if (v) v->draining = (cmd->cmd == V4L2_ENC_CMD_STOP);
            pthread_mutex_unlock(&g_mu);
        }
        return r;
    }

    return real_ioctl(fd, req, arg);
}

int poll(struct pollfd *fds, nfds_t nfds, int timeout) {
    ensure_init();
    return real_poll(fds, nfds, timeout);
}
