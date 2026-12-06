/* linux-x400: Minimal zero-copy GBM backend backed by Linux /dev/dma_heap/system.
 * Lets stock KWin 6.x (--virtual / PipeWire) allocate linear dma-buf render targets
 * and pair with libhybris EGL_KHR_platform_gbm on Mali-G68 without any DRM/KMSRO driver.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <linux/dma-heap.h>
#include <linux/dma-buf.h>
#include <gbm.h>
#include "gbm_backend_abi.h"

#ifndef DRM_FORMAT_MOD_LINEAR
#define DRM_FORMAT_MOD_LINEAR 0ULL
#endif
#ifndef DRM_FORMAT_MOD_INVALID
#define DRM_FORMAT_MOD_INVALID ((1ULL << 56) - 1)
#endif
/* ARM Mali-G68 AFBC 16x16|SPARSE (0x41) and 16x16|YTR|SPLIT|SPARSE (0x71) */
#ifndef DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE
#define DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE 0x0800000000000041ULL
#endif
#ifndef DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE
#define DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE 0x0800000000000071ULL
#endif

static int is_supported_afbc(uint64_t mod)
{
    return mod == DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE ||
           mod == DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE;
}

static int hybris_afbc_enabled(void)
{
    const char *v = getenv("HYBRIS_GBM_LINEAR");
    return !(v && v[0] == '1');
}

static const struct gbm_core *g_core;

struct hybris_gbm_device {
    struct gbm_device base;
    int heap_fd;
};

struct hybris_gbm_bo {
    struct gbm_bo base;
    int dmabuf_fd;
    size_t size;
    uint32_t offset;
    uint64_t modifier;
};

struct hybris_map_data {
    void *addr;
    size_t len;
    uint32_t flags;
};

static uint32_t canonical_fmt(uint32_t fmt)
{
    if (g_core && g_core->v0.format_canonicalize)
        return g_core->v0.format_canonicalize(fmt);
    if (fmt == GBM_BO_FORMAT_XRGB8888) return GBM_FORMAT_XRGB8888;
    if (fmt == GBM_BO_FORMAT_ARGB8888) return GBM_FORMAT_ARGB8888;
    return fmt;
}

static int fmt_bpp(uint32_t fmt)
{
    switch (canonical_fmt(fmt)) {
    case GBM_FORMAT_R8:
        return 1;
    case GBM_FORMAT_RGB565:
    case GBM_FORMAT_BGR565:
    case GBM_FORMAT_ARGB4444:
    case GBM_FORMAT_ABGR4444:
    case GBM_FORMAT_ARGB1555:
    case GBM_FORMAT_ABGR1555:
    case GBM_FORMAT_GR88:
        return 2;
    case GBM_FORMAT_RGB888:
    case GBM_FORMAT_BGR888:
        return 3;
    case GBM_FORMAT_XRGB8888:
    case GBM_FORMAT_ARGB8888:
    case GBM_FORMAT_XBGR8888:
    case GBM_FORMAT_ABGR8888:
    case GBM_FORMAT_RGBX8888:
    case GBM_FORMAT_RGBA8888:
    case GBM_FORMAT_BGRX8888:
    case GBM_FORMAT_BGRA8888:
    case GBM_FORMAT_XRGB2101010:
    case GBM_FORMAT_ARGB2101010:
    case GBM_FORMAT_XBGR2101010:
    case GBM_FORMAT_ABGR2101010:
        return 4;
    case GBM_FORMAT_XBGR16161616F:
    case GBM_FORMAT_ABGR16161616F:
    case GBM_FORMAT_XBGR16161616:
    case GBM_FORMAT_ABGR16161616:
        return 8;
    default:
        return 0;
    }
}

static int hybris_is_format_supported(struct gbm_device *gbm, uint32_t format, uint32_t usage)
{
    (void)gbm;
    (void)usage;
    return fmt_bpp(format) > 0;
}

static int hybris_get_format_modifier_plane_count(struct gbm_device *gbm, uint32_t format, uint64_t modifier)
{
    (void)gbm;
    if (fmt_bpp(format) <= 0) return -1;
    if (modifier == DRM_FORMAT_MOD_LINEAR || modifier == DRM_FORMAT_MOD_INVALID)
        return 1;
    if (hybris_afbc_enabled() && is_supported_afbc(modifier) && fmt_bpp(format) == 4)
        return 1;
    return -1;
}

static struct gbm_bo *hybris_bo_create(struct gbm_device *gbm,
                                       uint32_t width, uint32_t height,
                                       uint32_t format, uint32_t usage,
                                       const uint64_t *modifiers,
                                       const unsigned int count)
{
    struct hybris_gbm_device *dev = (struct hybris_gbm_device *)gbm;
    int bpp = fmt_bpp(format);
    if (bpp <= 0 || width == 0 || height == 0) {
        errno = EINVAL;
        return NULL;
    }
    uint64_t chosen_mod = DRM_FORMAT_MOD_LINEAR;
    if (count > 0 && modifiers) {
        int have_afbc_ytr = 0, have_afbc = 0, have_linear = 0;
        for (unsigned int i = 0; i < count; i++) {
            if (hybris_afbc_enabled() && bpp == 4 && width >= 64 && height >= 64 &&
                !(usage & GBM_BO_USE_LINEAR)) {
                if (modifiers[i] == DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE)
                    have_afbc_ytr = 1;
                else if (modifiers[i] == DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE)
                    have_afbc = 1;
            }
            if (modifiers[i] == DRM_FORMAT_MOD_LINEAR || modifiers[i] == DRM_FORMAT_MOD_INVALID) {
                have_linear = 1;
            }
        }
        if (have_afbc_ytr) chosen_mod = DRM_FORMAT_MOD_ARM_AFBC_16X16_YTR_SPLIT_SPARSE;
        else if (have_afbc) chosen_mod = DRM_FORMAT_MOD_ARM_AFBC_16X16_SPARSE;
        else if (have_linear) chosen_mod = DRM_FORMAT_MOD_LINEAR;
        else {
            errno = EINVAL;
            return NULL;
        }
    }

    /* 64-byte aligned stride + 16-row tile height + 4 KiB guard page
     * (matches Exynos Gralloc 4 padding required by Mali-G68 linear & AFBC 16x16) */
    uint32_t raw_stride = width * (uint32_t)bpp;
    uint32_t stride = (raw_stride + 63U) & ~63U;
    uint32_t aligned_h = (height + 15U) & ~15U;
    size_t sz;
    if (is_supported_afbc(chosen_mod)) {
        size_t mb_w = (width + 15U) / 16U;
        size_t mb_h = (height + 15U) / 16U;
        size_t hdr_sz = (mb_w * mb_h * 16U + 4095U) & ~(size_t)4095U;
        size_t body_sz = (mb_w * mb_h * 256U * (size_t)bpp + 4095U) & ~(size_t)4095U;
        sz = hdr_sz + body_sz + 4096U;
    } else {
        sz = (size_t)stride * (size_t)aligned_h + 4096U;
    }
    sz = (sz + 4095U) & ~(size_t)4095U;

    struct dma_heap_allocation_data alloc;
    memset(&alloc, 0, sizeof(alloc));
    alloc.len = sz;
    alloc.fd_flags = O_RDWR | O_CLOEXEC;
    if (ioctl(dev->heap_fd, DMA_HEAP_IOCTL_ALLOC, &alloc) < 0)
        return NULL;

    struct hybris_gbm_bo *bo = calloc(1, sizeof(*bo));
    if (!bo) {
        close((int)alloc.fd);
        errno = ENOMEM;
        return NULL;
    }
    bo->base.gbm = gbm;
    bo->base.v0.width = width;
    bo->base.v0.height = height;
    bo->base.v0.stride = stride;
    bo->base.v0.format = canonical_fmt(format);
    bo->base.v0.handle.u32 = (uint32_t)alloc.fd;
    bo->dmabuf_fd = (int)alloc.fd;
    bo->size = sz;
    bo->offset = 0;
    bo->modifier = chosen_mod;
    return &bo->base;
}

static struct gbm_bo *hybris_bo_import(struct gbm_device *gbm, uint32_t type,
                                       void *buffer, uint32_t usage)
{
    (void)usage;
    int fd = -1;
    uint32_t w = 0, h = 0, stride = 0, offset = 0, fmt = 0;
    uint64_t mod = DRM_FORMAT_MOD_LINEAR;

    if (type == GBM_BO_IMPORT_FD) {
        struct gbm_import_fd_data *d = (struct gbm_import_fd_data *)buffer;
        if (!d || d->fd < 0) { errno = EINVAL; return NULL; }
        fd = fcntl(d->fd, F_DUPFD_CLOEXEC, 0);
        w = d->width; h = d->height; stride = d->stride; fmt = d->format;
    } else if (type == GBM_BO_IMPORT_FD_MODIFIER) {
        struct gbm_import_fd_modifier_data *d = (struct gbm_import_fd_modifier_data *)buffer;
        if (!d || d->num_fds < 1 || d->fds[0] < 0) { errno = EINVAL; return NULL; }
        fd = fcntl(d->fds[0], F_DUPFD_CLOEXEC, 0);
        w = d->width; h = d->height; stride = d->strides[0]; offset = d->offsets[0];
        fmt = d->format; mod = d->modifier;
    } else {
        errno = ENOSYS;
        return NULL;
    }
    if (fd < 0) return NULL;

    struct hybris_gbm_bo *bo = calloc(1, sizeof(*bo));
    if (!bo) { close(fd); errno = ENOMEM; return NULL; }
    bo->base.gbm = gbm;
    bo->base.v0.width = w;
    bo->base.v0.height = h;
    bo->base.v0.stride = stride;
    bo->base.v0.format = canonical_fmt(fmt);
    bo->base.v0.handle.u32 = (uint32_t)fd;
    bo->dmabuf_fd = fd;
    bo->size = (size_t)offset + (size_t)stride * (size_t)h;
    bo->offset = offset;
    bo->modifier = mod;
    return &bo->base;
}

static void *hybris_bo_map(struct gbm_bo *_bo, uint32_t x, uint32_t y,
                           uint32_t width, uint32_t height, uint32_t flags,
                           uint32_t *stride, void **map_data)
{
    (void)width; (void)height;
    struct hybris_gbm_bo *bo = (struct hybris_gbm_bo *)_bo;
    int prot = PROT_READ | ((flags & GBM_BO_TRANSFER_WRITE) ? PROT_WRITE : 0);
    void *addr = mmap(NULL, bo->size, prot, MAP_SHARED, bo->dmabuf_fd, 0);
    if (addr == MAP_FAILED) return NULL;

    struct dma_buf_sync sync;
    sync.flags = DMA_BUF_SYNC_START |
                 ((flags & GBM_BO_TRANSFER_READ) ? DMA_BUF_SYNC_READ : 0) |
                 ((flags & GBM_BO_TRANSFER_WRITE) ? DMA_BUF_SYNC_WRITE : 0);
    if (!(sync.flags & (DMA_BUF_SYNC_READ | DMA_BUF_SYNC_WRITE)))
        sync.flags |= DMA_BUF_SYNC_RW;
    ioctl(bo->dmabuf_fd, DMA_BUF_IOCTL_SYNC, &sync);

    struct hybris_map_data *md = calloc(1, sizeof(*md));
    if (!md) { munmap(addr, bo->size); return NULL; }
    md->addr = addr;
    md->len = bo->size;
    md->flags = sync.flags & DMA_BUF_SYNC_RW;
    *map_data = md;
    if (stride) *stride = bo->base.v0.stride;
    int bpp = fmt_bpp(bo->base.v0.format);
    if (bpp <= 0) bpp = 4;
    return (uint8_t *)addr + bo->offset + (size_t)y * bo->base.v0.stride + (size_t)x * (size_t)bpp;
}

static void hybris_bo_unmap(struct gbm_bo *_bo, void *map_data)
{
    struct hybris_gbm_bo *bo = (struct hybris_gbm_bo *)_bo;
    struct hybris_map_data *md = (struct hybris_map_data *)map_data;
    if (!md) return;
    struct dma_buf_sync sync = { .flags = DMA_BUF_SYNC_END | md->flags };
    ioctl(bo->dmabuf_fd, DMA_BUF_IOCTL_SYNC, &sync);
    munmap(md->addr, md->len);
    free(md);
}

static int hybris_bo_write(struct gbm_bo *_bo, const void *buf, size_t count)
{
    struct hybris_gbm_bo *bo = (struct hybris_gbm_bo *)_bo;
    if (count > bo->size) count = bo->size;
    uint32_t stride = 0;
    void *md = NULL;
    void *p = hybris_bo_map(_bo, 0, 0, bo->base.v0.width, bo->base.v0.height,
                            GBM_BO_TRANSFER_WRITE, &stride, &md);
    if (!p) return -1;
    memcpy(p, buf, count);
    hybris_bo_unmap(_bo, md);
    return 0;
}

static int hybris_bo_get_fd(struct gbm_bo *_bo)
{
    struct hybris_gbm_bo *bo = (struct hybris_gbm_bo *)_bo;
    return fcntl(bo->dmabuf_fd, F_DUPFD_CLOEXEC, 0);
}

static int hybris_bo_get_planes(struct gbm_bo *_bo)
{
    (void)_bo;
    return 1;
}

static union gbm_bo_handle hybris_bo_get_handle(struct gbm_bo *_bo, int plane)
{
    union gbm_bo_handle h;
    h.s32 = (plane == 0) ? ((struct hybris_gbm_bo *)_bo)->dmabuf_fd : -1;
    return h;
}

static int hybris_bo_get_plane_fd(struct gbm_bo *_bo, int plane)
{
    if (plane != 0) { errno = EINVAL; return -1; }
    return hybris_bo_get_fd(_bo);
}

static uint32_t hybris_bo_get_stride(struct gbm_bo *_bo, int plane)
{
    return (plane == 0) ? _bo->v0.stride : 0;
}

static uint32_t hybris_bo_get_offset(struct gbm_bo *_bo, int plane)
{
    return (plane == 0) ? ((struct hybris_gbm_bo *)_bo)->offset : 0;
}

static uint64_t hybris_bo_get_modifier(struct gbm_bo *_bo)
{
    return ((struct hybris_gbm_bo *)_bo)->modifier;
}

static void hybris_bo_destroy(struct gbm_bo *_bo)
{
    struct hybris_gbm_bo *bo = (struct hybris_gbm_bo *)_bo;
    if (bo->dmabuf_fd >= 0) close(bo->dmabuf_fd);
    free(bo);
}

static void hybris_device_destroy(struct gbm_device *gbm)
{
    struct hybris_gbm_device *dev = (struct hybris_gbm_device *)gbm;
    if (dev->heap_fd >= 0) close(dev->heap_fd);
    free(dev);
}

static struct gbm_device *hybris_create_device(int fd, uint32_t gbm_backend_version)
{
    /* Prefer system-uncached (GPU write-combined, zero CPU cache coherency overhead on Exynos Mali-G68) */
    int heap_fd = open("/dev/dma_heap/system-uncached", O_RDONLY | O_CLOEXEC);
    if (heap_fd < 0)
        heap_fd = open("/dev/dma_heap/system-uncached", O_RDWR | O_CLOEXEC);
    if (heap_fd < 0)
        heap_fd = open("/dev/dma_heap/system", O_RDONLY | O_CLOEXEC);
    if (heap_fd < 0)
        heap_fd = open("/dev/dma_heap/system", O_RDWR | O_CLOEXEC);
    if (heap_fd < 0)
        return NULL;

    struct hybris_gbm_device *dev = calloc(1, sizeof(*dev));
    if (!dev) {
        close(heap_fd);
        return NULL;
    }
    dev->heap_fd = heap_fd;
    dev->base.dummy = gbm_create_device;
    dev->base.v0.backend_version = gbm_backend_version;
    dev->base.v0.fd = fd;
    dev->base.v0.name = "hybris";
    dev->base.v0.destroy = hybris_device_destroy;
    dev->base.v0.is_format_supported = hybris_is_format_supported;
    dev->base.v0.get_format_modifier_plane_count = hybris_get_format_modifier_plane_count;
    dev->base.v0.bo_create = hybris_bo_create;
    dev->base.v0.bo_import = hybris_bo_import;
    dev->base.v0.bo_map = hybris_bo_map;
    dev->base.v0.bo_unmap = hybris_bo_unmap;
    dev->base.v0.bo_write = hybris_bo_write;
    dev->base.v0.bo_get_fd = hybris_bo_get_fd;
    dev->base.v0.bo_get_planes = hybris_bo_get_planes;
    dev->base.v0.bo_get_handle = hybris_bo_get_handle;
    dev->base.v0.bo_get_plane_fd = hybris_bo_get_plane_fd;
    dev->base.v0.bo_get_stride = hybris_bo_get_stride;
    dev->base.v0.bo_get_offset = hybris_bo_get_offset;
    dev->base.v0.bo_get_modifier = hybris_bo_get_modifier;
    dev->base.v0.bo_destroy = hybris_bo_destroy;
    return &dev->base;
}

static const struct gbm_backend hybris_gbm_backend = {
    .v0 = {
        .backend_version = GBM_BACKEND_ABI_VERSION,
        .backend_name = "hybris",
        .create_device = hybris_create_device,
    },
};

__attribute__((visibility("default")))
const struct gbm_backend *gbmint_get_backend(const struct gbm_core *core)
{
    g_core = core;
    return &hybris_gbm_backend;
}
