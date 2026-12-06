/* linux-x400: Tiny LD_PRELOAD shim for wlroots 0.20 compositors (labwc) on Mali-G68 libhybris.
 *
 * Mali-G68 EGL exposes ARM AFBC 16x16|SPARSE (0x0800000000000041) ONLY on RGBA/RGBX
 * formats (DRM_FORMAT_ABGR8888 / DRM_FORMAT_XBGR8888), NOT on BGRA/BGRX (ARGB8888 /
 * XRGB8888, which only have linear 0x0). Meanwhile SurfaceFlinger's Vulkan swapchain
 * is VK_FORMAT_R8G8B8A8_UNORM (RGBA).
 *
 * wlroots defaults output->render_format to DRM_FORMAT_XRGB8888, which forces both a
 * linear compositor framebuffer (~40% more DRAM bandwidth) and a Vulkan BGRA->RGBA
 * blit shader in X400Display. Overriding output state render_format to XBGR8888
 * unlocks end-to-end hardware AFBC + direct vkCmdCopyImage with zero struct-layout
 * dependencies (pure public wlroots C API).
 *
 * Disable with X400_WLR_RGBA=0.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define DRM_FORMAT_XRGB8888 0x34325258U /* 'X','R','2','4' */
#define DRM_FORMAT_ARGB8888 0x34325241U /* 'A','R','2','4' */
#define DRM_FORMAT_XBGR8888 0x34324258U /* 'X','B','2','4' */
#define DRM_FORMAT_ABGR8888 0x34324241U /* 'A','B','2','4' */

struct wlr_output_state;

typedef void (*init_fn)(struct wlr_output_state *);
typedef void (*set_fmt_fn)(struct wlr_output_state *, uint32_t);

static init_fn real_init;
static set_fmt_fn real_set_fmt;
static uint32_t default_fmt;
static int inited;

static void shim_init(void)
{
    if (inited) return;
    inited = 1;
    real_init = (init_fn)dlsym(RTLD_NEXT, "wlr_output_state_init");
    real_set_fmt = (set_fmt_fn)dlsym(RTLD_NEXT, "wlr_output_state_set_render_format");
    const char *env = getenv("X400_WLR_RGBA");
    if (env && env[0] == '0') {
        default_fmt = 0;
        return;
    }
    if (env && (env[0] == 'A' || env[0] == 'a'))
        default_fmt = DRM_FORMAT_ABGR8888;
    else
        default_fmt = DRM_FORMAT_XBGR8888;
    fprintf(stderr, "x400_wlr_rgba: output render_format -> %s (0x%08x)\n",
            default_fmt == DRM_FORMAT_ABGR8888 ? "ABGR8888" : "XBGR8888", default_fmt);
}

void wlr_output_state_init(struct wlr_output_state *state)
{
    shim_init();
    if (real_init) real_init(state);
    if (real_set_fmt && default_fmt) real_set_fmt(state, default_fmt);
}

void wlr_output_state_set_render_format(struct wlr_output_state *state, uint32_t format)
{
    shim_init();
    if (default_fmt) {
        if (format == DRM_FORMAT_XRGB8888) format = DRM_FORMAT_XBGR8888;
        else if (format == DRM_FORMAT_ARGB8888) format = DRM_FORMAT_ABGR8888;
    }
    if (real_set_fmt) real_set_fmt(state, format);
}
