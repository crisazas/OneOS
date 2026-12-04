/*
 * linux-x400: Khronos Vulkan 1.3 ICD bridging Linux's stock libvulkan.so.1
 * directly to Android's Mali-G68 Vulkan HAL (HMI in vulkan.mali.so / libGLES_mali.so)
 * via libhybris, with zero-copy Wayland WSI (VK_KHR_surface, VK_KHR_wayland_surface,
 * VK_KHR_swapchain) backed by /dev/dma_heap/system + zwp_linux_dmabuf_v1.
 */
#define _GNU_SOURCE
#define VK_USE_PLATFORM_WAYLAND_KHR 1
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <dlfcn.h>
#include <sys/ioctl.h>
#include <linux/dma-heap.h>

#include <wayland-client.h>
#include "linux-dmabuf-unstable-v1-client-protocol.h"

#include <vulkan/vulkan.h>
#include <vulkan/vk_icd.h>

/* libhybris bionic loader hooks */
extern void *android_dlopen(const char *filename, int flag);
extern void *android_dlsym(void *handle, const char *symbol);

/* Minimal Android hardware.h / hwvulkan.h ABI definitions (64-bit) */
typedef struct hw_module_t hw_module_t;
typedef struct hw_device_t hw_device_t;

typedef struct hw_module_methods_t {
    int (*open)(const hw_module_t *module, const char *id, hw_device_t **device);
} hw_module_methods_t;

struct hw_module_t {
    uint32_t tag;
    uint16_t module_api_version;
    uint16_t hal_api_version;
    const char *id;
    const char *name;
    const char *author;
    hw_module_methods_t *methods;
    void *dso;
    uint64_t reserved[32 - 7];
};

struct hw_device_t {
    uint32_t tag;
    uint32_t version;
    hw_module_t *module;
    uint64_t reserved[12];
    int (*close)(hw_device_t *device);
};

typedef struct hwvulkan_device_t {
    hw_device_t common;
    PFN_vkEnumerateInstanceExtensionProperties EnumerateInstanceExtensionProperties;
    PFN_vkCreateInstance CreateInstance;
    PFN_vkGetInstanceProcAddr GetInstanceProcAddr;
} hwvulkan_device_t;

static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;
static hwvulkan_device_t *g_vkdev = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_heap_fd = -1;

/* Per-instance & per-device state tables */
typedef struct {
    VkInstance instance;
    PFN_vkEnumerateDeviceExtensionProperties enum_dev_exts;
    PFN_vkGetPhysicalDeviceMemoryProperties get_mem_props;
    PFN_vkCreateDevice create_device;
    PFN_vkDestroyInstance destroy_instance;
} inst_entry_t;

typedef struct {
    VkDevice device;
    VkPhysicalDevice phys_dev;
    VkInstance instance;
    VkQueue queue;
    PFN_vkGetDeviceProcAddr get_dev_proc;
    PFN_vkDestroyDevice destroy_device;
    PFN_vkGetDeviceQueue get_device_queue;
    PFN_vkCreateImage create_image;
    PFN_vkDestroyImage destroy_image;
    PFN_vkGetImageMemoryRequirements get_img_mem_req;
    PFN_vkAllocateMemory alloc_mem;
    PFN_vkFreeMemory free_mem;
    PFN_vkBindImageMemory bind_img_mem;
    PFN_vkQueueSubmit queue_submit;
    PFN_vkQueueWaitIdle queue_wait_idle;
    PFN_vkGetPhysicalDeviceMemoryProperties get_mem_props;
} dev_entry_t;

#define MAX_INSTS 16
#define MAX_DEVS  32
static inst_entry_t g_insts[MAX_INSTS];
static dev_entry_t  g_devs[MAX_DEVS];

static void init_mali_vulkan_hal(void)
{
    const char *candidates[] = {
        getenv("HYBRIS_LIBVULKAN_HAL"),
        "/vendor/lib64/hw/vulkan.mali.so",
        "/vendor/lib64/egl/libGLES_mali.so",
        "libGLES_mali.so",
        NULL
    };
    void *h = NULL;
    hw_module_t *hmi = NULL;
    for (int i = 0; i < 4; i++) {
        if (!candidates[i] || !candidates[i][0]) continue;
        h = android_dlopen(candidates[i], RTLD_LAZY);
        if (!h) continue;
        hmi = (hw_module_t *)android_dlsym(h, "HMI");
        if (hmi && hmi->methods && hmi->methods->open) break;
        hmi = NULL;
    }
    if (!hmi) {
        fprintf(stderr, "hybris_vk_icd: failed to locate Android Vulkan HAL HMI\n");
        return;
    }
    hw_device_t *dev = NULL;
    int rc = hmi->methods->open(hmi, "vk0", &dev);
    if (rc != 0 || !dev) {
        fprintf(stderr, "hybris_vk_icd: HMI->open(\"vk0\") failed (%d)\n", rc);
        return;
    }
    g_vkdev = (hwvulkan_device_t *)dev;
}

static inline hwvulkan_device_t *get_vkdev(void)
{
    pthread_once(&g_init_once, init_mali_vulkan_hal);
    return g_vkdev;
}

static int alloc_dmabuf(size_t size)
{
    pthread_mutex_lock(&g_lock);
    if (g_heap_fd < 0)
        g_heap_fd = open("/dev/dma_heap/system", O_RDONLY | O_CLOEXEC);
    int hfd = g_heap_fd;
    pthread_mutex_unlock(&g_lock);
    if (hfd < 0) return -1;
    struct dma_heap_allocation_data req;
    memset(&req, 0, sizeof(req));
    req.len = (size + 4095ULL) & ~4095ULL;
    req.fd_flags = O_RDWR | O_CLOEXEC;
    if (ioctl(hfd, DMA_HEAP_IOCTL_ALLOC, &req) < 0) return -1;
    return (int)req.fd;
}

static inst_entry_t *find_inst(VkInstance inst)
{
    for (int i = 0; i < MAX_INSTS; i++)
        if (g_insts[i].instance == inst) return &g_insts[i];
    return NULL;
}

static dev_entry_t *find_dev(VkDevice dev)
{
    for (int i = 0; i < MAX_DEVS; i++)
        if (g_devs[i].device == dev) return &g_devs[i];
    return NULL;
}

static dev_entry_t *find_dev_by_queue(VkQueue q)
{
    for (int i = 0; i < MAX_DEVS; i++)
        if (g_devs[i].device && g_devs[i].queue == q) return &g_devs[i];
    for (int i = 0; i < MAX_DEVS; i++)
        if (g_devs[i].device) return &g_devs[i];
    return NULL;
}

/* ==================== Wayland Surface ==================== */
typedef struct {
    VkIcdSurfaceWayland base;
    struct wl_event_queue *queue;
    struct wl_display *dpy_wrapper;
    struct wl_surface *surf_wrapper;
    struct wl_registry *registry;
    struct zwp_linux_dmabuf_v1 *dmabuf;
} hybris_wl_surface_t;

static void reg_global(void *data, struct wl_registry *reg, uint32_t name,
                       const char *iface, uint32_t ver)
{
    hybris_wl_surface_t *s = (hybris_wl_surface_t *)data;
    if (strcmp(iface, "zwp_linux_dmabuf_v1") == 0) {
        uint32_t v = ver < 3 ? ver : 3;
        s->dmabuf = (struct zwp_linux_dmabuf_v1 *)
            wl_registry_bind(reg, name, &zwp_linux_dmabuf_v1_interface, v);
    }
}
static void reg_global_remove(void *data, struct wl_registry *reg, uint32_t name)
{ (void)data; (void)reg; (void)name; }

static const struct wl_registry_listener g_reg_listener = {
    reg_global, reg_global_remove
};

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkCreateWaylandSurfaceKHR(VkInstance instance,
                                 const VkWaylandSurfaceCreateInfoKHR *pCreateInfo,
                                 const VkAllocationCallbacks *pAllocator,
                                 VkSurfaceKHR *pSurface)
{
    (void)instance; (void)pAllocator;
    if (!pCreateInfo || !pSurface || !pCreateInfo->display || !pCreateInfo->surface)
        return VK_ERROR_INITIALIZATION_FAILED;

    hybris_wl_surface_t *s = (hybris_wl_surface_t *)calloc(1, sizeof(*s));
    if (!s) return VK_ERROR_OUT_OF_HOST_MEMORY;
    s->base.base.platform = VK_ICD_WSI_PLATFORM_WAYLAND;
    s->base.display = pCreateInfo->display;
    s->base.surface = pCreateInfo->surface;

    s->queue = wl_display_create_queue(s->base.display);
    s->dpy_wrapper = (struct wl_display *)wl_proxy_create_wrapper(s->base.display);
    wl_proxy_set_queue((struct wl_proxy *)s->dpy_wrapper, s->queue);
    s->surf_wrapper = (struct wl_surface *)wl_proxy_create_wrapper(s->base.surface);
    wl_proxy_set_queue((struct wl_proxy *)s->surf_wrapper, s->queue);
    s->registry = wl_display_get_registry(s->dpy_wrapper);
    wl_registry_add_listener(s->registry, &g_reg_listener, s);
    wl_display_roundtrip_queue(s->base.display, s->queue);

    if (!s->dmabuf) {
        fprintf(stderr, "hybris_vk_icd: compositor does not advertise zwp_linux_dmabuf_v1\n");
        wl_registry_destroy(s->registry);
        wl_proxy_wrapper_destroy(s->surf_wrapper);
        wl_proxy_wrapper_destroy(s->dpy_wrapper);
        wl_event_queue_destroy(s->queue);
        free(s);
        return VK_ERROR_INITIALIZATION_FAILED;
    }

    *pSurface = (VkSurfaceKHR)(uintptr_t)s;
    return VK_SUCCESS;
}

static VKAPI_ATTR void VKAPI_CALL
hybris_vkDestroySurfaceKHR(VkInstance instance, VkSurfaceKHR surface,
                           const VkAllocationCallbacks *pAllocator)
{
    (void)instance; (void)pAllocator;
    if (!surface) return;
    hybris_wl_surface_t *s = (hybris_wl_surface_t *)(uintptr_t)surface;
    if (s->dmabuf) zwp_linux_dmabuf_v1_destroy(s->dmabuf);
    if (s->registry) wl_registry_destroy(s->registry);
    if (s->surf_wrapper) wl_proxy_wrapper_destroy(s->surf_wrapper);
    if (s->dpy_wrapper) wl_proxy_wrapper_destroy(s->dpy_wrapper);
    if (s->queue) wl_event_queue_destroy(s->queue);
    free(s);
}

static VKAPI_ATTR VkBool32 VKAPI_CALL
hybris_vkGetPhysicalDeviceWaylandPresentationSupportKHR(VkPhysicalDevice pd,
                                                        uint32_t qfi,
                                                        struct wl_display *dpy)
{ (void)pd; (void)qfi; (void)dpy; return VK_TRUE; }

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkGetPhysicalDeviceSurfaceSupportKHR(VkPhysicalDevice pd, uint32_t qfi,
                                            VkSurfaceKHR surface, VkBool32 *pSupported)
{ (void)pd; (void)qfi; (void)surface; if (pSupported) *pSupported = VK_TRUE; return VK_SUCCESS; }

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkGetPhysicalDeviceSurfaceCapabilitiesKHR(VkPhysicalDevice pd, VkSurfaceKHR surface,
                                                 VkSurfaceCapabilitiesKHR *caps)
{
    (void)pd; (void)surface;
    if (!caps) return VK_ERROR_INITIALIZATION_FAILED;
    memset(caps, 0, sizeof(*caps));
    caps->minImageCount = 2;
    caps->maxImageCount = 6;
    caps->currentExtent.width = 0xFFFFFFFFu;
    caps->currentExtent.height = 0xFFFFFFFFu;
    caps->minImageExtent.width = 1;
    caps->minImageExtent.height = 1;
    caps->maxImageExtent.width = 8192;
    caps->maxImageExtent.height = 8192;
    caps->maxImageArrayLayers = 1;
    caps->supportedTransforms = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    caps->currentTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    caps->supportedCompositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR |
                                    VK_COMPOSITE_ALPHA_PRE_MULTIPLIED_BIT_KHR |
                                    VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR;
    caps->supportedUsageFlags = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
                                VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                                VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                                VK_IMAGE_USAGE_SAMPLED_BIT;
    return VK_SUCCESS;
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkGetPhysicalDeviceSurfaceFormatsKHR(VkPhysicalDevice pd, VkSurfaceKHR surface,
                                            uint32_t *pCount, VkSurfaceFormatKHR *pFormats)
{
    (void)pd; (void)surface;
    static const VkSurfaceFormatKHR fmts[] = {
        { VK_FORMAT_B8G8R8A8_SRGB,  VK_COLOR_SPACE_SRGB_NONLINEAR_KHR },
        { VK_FORMAT_B8G8R8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR },
        { VK_FORMAT_R8G8B8A8_SRGB,  VK_COLOR_SPACE_SRGB_NONLINEAR_KHR },
        { VK_FORMAT_R8G8B8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR },
    };
    const uint32_t n = sizeof(fmts) / sizeof(fmts[0]);
    if (!pFormats) { *pCount = n; return VK_SUCCESS; }
    uint32_t copy = (*pCount < n) ? *pCount : n;
    memcpy(pFormats, fmts, copy * sizeof(fmts[0]));
    *pCount = copy;
    return (copy < n) ? VK_INCOMPLETE : VK_SUCCESS;
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkGetPhysicalDeviceSurfacePresentModesKHR(VkPhysicalDevice pd, VkSurfaceKHR surface,
                                                 uint32_t *pCount, VkPresentModeKHR *pModes)
{
    (void)pd; (void)surface;
    static const VkPresentModeKHR modes[] = {
        VK_PRESENT_MODE_FIFO_KHR,
        VK_PRESENT_MODE_MAILBOX_KHR,
        VK_PRESENT_MODE_IMMEDIATE_KHR,
    };
    const uint32_t n = sizeof(modes) / sizeof(modes[0]);
    if (!pModes) { *pCount = n; return VK_SUCCESS; }
    uint32_t copy = (*pCount < n) ? *pCount : n;
    memcpy(pModes, modes, copy * sizeof(modes[0]));
    *pCount = copy;
    return (copy < n) ? VK_INCOMPLETE : VK_SUCCESS;
}

/* ==================== Wayland Swapchain ==================== */
#define MAX_SWAP_IMAGES 6

typedef struct {
    VkImage image;
    VkDeviceMemory memory;
    int dmabuf_fd;
    struct wl_buffer *wl_buffer;
    bool busy;
} swap_img_t;

typedef struct {
    dev_entry_t *dev;
    hybris_wl_surface_t *surf;
    uint32_t width;
    uint32_t height;
    VkPresentModeKHR present_mode;
    uint32_t count;
    uint32_t next_idx;
    swap_img_t imgs[MAX_SWAP_IMAGES];
    struct wl_callback *frame_cb;
    bool frame_pending;
} hybris_swapchain_t;

static void wl_buf_release(void *data, struct wl_buffer *buf)
{
    (void)buf;
    swap_img_t *img = (swap_img_t *)data;
    img->busy = false;
}
static const struct wl_buffer_listener g_buf_listener = { wl_buf_release };

static void wl_frame_done(void *data, struct wl_callback *cb, uint32_t time)
{
    (void)time;
    hybris_swapchain_t *sc = (hybris_swapchain_t *)data;
    wl_callback_destroy(cb);
    if (sc->frame_cb == cb) sc->frame_cb = NULL;
    sc->frame_pending = false;
}
static const struct wl_callback_listener g_frame_listener = { wl_frame_done };

static uint32_t vk_format_to_drm(VkFormat fmt, VkCompositeAlphaFlagBitsKHR alpha)
{
    bool opaque = (alpha == VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR);
    switch (fmt) {
    case VK_FORMAT_B8G8R8A8_UNORM:
    case VK_FORMAT_B8G8R8A8_SRGB:
        return opaque ? 0x34325258u /* XR24 */ : 0x34325241u /* AR24 */;
    case VK_FORMAT_R8G8B8A8_UNORM:
    case VK_FORMAT_R8G8B8A8_SRGB:
    default:
        return opaque ? 0x34324258u /* XB24 */ : 0x34324241u /* AB24 */;
    }
}

static uint32_t pick_mem_type(dev_entry_t *d, uint32_t type_bits)
{
    VkPhysicalDeviceMemoryProperties mp;
    memset(&mp, 0, sizeof(mp));
    d->get_mem_props(d->phys_dev, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if ((type_bits & (1u << i)) &&
            (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT))
            return i;
    }
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if (type_bits & (1u << i)) return i;
    }
    return 0;
}

static void destroy_swapchain_imgs(hybris_swapchain_t *sc)
{
    if (sc->frame_cb) {
        wl_callback_destroy(sc->frame_cb);
        sc->frame_cb = NULL;
        sc->frame_pending = false;
    }
    for (uint32_t i = 0; i < sc->count; i++) {
        swap_img_t *im = &sc->imgs[i];
        if (im->wl_buffer) { wl_buffer_destroy(im->wl_buffer); im->wl_buffer = NULL; }
        if (im->image) { sc->dev->destroy_image(sc->dev->device, im->image, NULL); im->image = VK_NULL_HANDLE; }
        if (im->memory) { sc->dev->free_mem(sc->dev->device, im->memory, NULL); im->memory = VK_NULL_HANDLE; }
        if (im->dmabuf_fd >= 0) { close(im->dmabuf_fd); im->dmabuf_fd = -1; }
    }
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkCreateSwapchainKHR(VkDevice device, const VkSwapchainCreateInfoKHR *ci,
                            const VkAllocationCallbacks *alloc, VkSwapchainKHR *pSwapchain)
{
    (void)alloc;
    dev_entry_t *d = find_dev(device);
    if (!d || !ci || !pSwapchain || !ci->surface)
        return VK_ERROR_INITIALIZATION_FAILED;

    hybris_wl_surface_t *s = (hybris_wl_surface_t *)(uintptr_t)ci->surface;
    hybris_swapchain_t *sc = (hybris_swapchain_t *)calloc(1, sizeof(*sc));
    if (!sc) return VK_ERROR_OUT_OF_HOST_MEMORY;
    sc->dev = d;
    sc->surf = s;
    sc->width = ci->imageExtent.width ? ci->imageExtent.width : 1;
    sc->height = ci->imageExtent.height ? ci->imageExtent.height : 1;
    sc->present_mode = ci->presentMode;
    sc->count = ci->minImageCount < 3 ? 3 : ci->minImageCount;
    if (sc->count > MAX_SWAP_IMAGES) sc->count = MAX_SWAP_IMAGES;
    for (uint32_t i = 0; i < MAX_SWAP_IMAGES; i++) sc->imgs[i].dmabuf_fd = -1;

    uint32_t stride = (sc->width * 4u + 63u) & ~63u;
    uint32_t aligned_h = (sc->height + 15u) & ~15u;
    size_t alloc_sz = (size_t)stride * (size_t)aligned_h + 4096u;
    uint32_t drm_fmt = vk_format_to_drm(ci->imageFormat, ci->compositeAlpha);

    for (uint32_t i = 0; i < sc->count; i++) {
        swap_img_t *im = &sc->imgs[i];
        VkSubresourceLayout plane = { 0, 0, stride, 0, 0 };
        VkImageDrmFormatModifierExplicitCreateInfoEXT drm_ci = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
            .pNext = NULL,
            .drmFormatModifier = 0, /* DRM_FORMAT_MOD_LINEAR */
            .drmFormatModifierPlaneCount = 1,
            .pPlaneLayouts = &plane,
        };
        VkExternalMemoryImageCreateInfo ext_ci = {
            .sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
            .pNext = &drm_ci,
            .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
        };
        VkImageCreateInfo ici = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .pNext = &ext_ci,
            .flags = 0,
            .imageType = VK_IMAGE_TYPE_2D,
            .format = ci->imageFormat,
            .extent = { sc->width, sc->height, 1 },
            .mipLevels = 1,
            .arrayLayers = ci->imageArrayLayers ? ci->imageArrayLayers : 1,
            .samples = VK_SAMPLE_COUNT_1_BIT,
            .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
            .usage = ci->imageUsage | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
            .sharingMode = ci->imageSharingMode,
            .queueFamilyIndexCount = ci->queueFamilyIndexCount,
            .pQueueFamilyIndices = ci->pQueueFamilyIndices,
            .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
        };
        VkResult r = d->create_image(device, &ici, NULL, &im->image);
        if (r != VK_SUCCESS) {
            fprintf(stderr, "hybris_vk_icd: vkCreateImage failed (%d) fmt=%d %ux%u\n",
                    r, ci->imageFormat, sc->width, sc->height);
            destroy_swapchain_imgs(sc); free(sc);
            return r;
        }
        VkMemoryRequirements req;
        memset(&req, 0, sizeof(req));
        d->get_img_mem_req(device, im->image, &req);
        size_t need = req.size > alloc_sz ? (size_t)req.size : alloc_sz;
        im->dmabuf_fd = alloc_dmabuf(need);
        if (im->dmabuf_fd < 0) {
            fprintf(stderr, "hybris_vk_icd: dma_heap alloc failed (%zu bytes)\n", need);
            destroy_swapchain_imgs(sc); free(sc);
            return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        }
        int imp_fd = fcntl(im->dmabuf_fd, F_DUPFD_CLOEXEC, 0);
        if (imp_fd < 0) {
            destroy_swapchain_imgs(sc); free(sc);
            return VK_ERROR_OUT_OF_HOST_MEMORY;
        }
        VkMemoryDedicatedAllocateInfo ded = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
            .pNext = NULL,
            .image = im->image,
            .buffer = VK_NULL_HANDLE,
        };
        VkImportMemoryFdInfoKHR imp = {
            .sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
            .pNext = &ded,
            .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
            .fd = imp_fd,
        };
        VkMemoryAllocateInfo mai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .pNext = &imp,
            .allocationSize = need,
            .memoryTypeIndex = pick_mem_type(d, req.memoryTypeBits),
        };
        r = d->alloc_mem(device, &mai, NULL, &im->memory);
        if (r != VK_SUCCESS) {
            close(imp_fd);
            fprintf(stderr, "hybris_vk_icd: vkAllocateMemory(dmabuf) failed (%d)\n", r);
            destroy_swapchain_imgs(sc); free(sc);
            return r;
        }
        r = d->bind_img_mem(device, im->image, im->memory, 0);
        if (r != VK_SUCCESS) {
            destroy_swapchain_imgs(sc); free(sc);
            return r;
        }
        struct zwp_linux_buffer_params_v1 *params =
            zwp_linux_dmabuf_v1_create_params(s->dmabuf);
        zwp_linux_buffer_params_v1_add(params, im->dmabuf_fd, 0, 0, stride, 0, 0);
        im->wl_buffer = zwp_linux_buffer_params_v1_create_immed(
            params, (int32_t)sc->width, (int32_t)sc->height, drm_fmt, 0);
        zwp_linux_buffer_params_v1_destroy(params);
        if (!im->wl_buffer) {
            destroy_swapchain_imgs(sc); free(sc);
            return VK_ERROR_OUT_OF_HOST_MEMORY;
        }
        wl_buffer_add_listener(im->wl_buffer, &g_buf_listener, im);
    }
    wl_display_flush(s->base.display);

    *pSwapchain = (VkSwapchainKHR)(uintptr_t)sc;
    return VK_SUCCESS;
}

static VKAPI_ATTR void VKAPI_CALL
hybris_vkDestroySwapchainKHR(VkDevice device, VkSwapchainKHR swapchain,
                             const VkAllocationCallbacks *alloc)
{
    (void)device; (void)alloc;
    if (!swapchain) return;
    hybris_swapchain_t *sc = (hybris_swapchain_t *)(uintptr_t)swapchain;
    destroy_swapchain_imgs(sc);
    free(sc);
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkGetSwapchainImagesKHR(VkDevice device, VkSwapchainKHR swapchain,
                               uint32_t *pCount, VkImage *pImages)
{
    (void)device;
    hybris_swapchain_t *sc = (hybris_swapchain_t *)(uintptr_t)swapchain;
    if (!sc || !pCount) return VK_ERROR_INITIALIZATION_FAILED;
    if (!pImages) { *pCount = sc->count; return VK_SUCCESS; }
    uint32_t copy = (*pCount < sc->count) ? *pCount : sc->count;
    for (uint32_t i = 0; i < copy; i++) pImages[i] = sc->imgs[i].image;
    *pCount = copy;
    return (copy < sc->count) ? VK_INCOMPLETE : VK_SUCCESS;
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkAcquireNextImageKHR(VkDevice device, VkSwapchainKHR swapchain, uint64_t timeout,
                             VkSemaphore semaphore, VkFence fence, uint32_t *pImageIndex)
{
    (void)device; (void)timeout;
    hybris_swapchain_t *sc = (hybris_swapchain_t *)(uintptr_t)swapchain;
    if (!sc || !pImageIndex) return VK_ERROR_INITIALIZATION_FAILED;

    wl_display_dispatch_queue_pending(sc->surf->base.display, sc->surf->queue);
    int chosen = -1;
    for (int tries = 0; tries < 8 && chosen < 0; tries++) {
        for (uint32_t k = 0; k < sc->count; k++) {
            uint32_t idx = (sc->next_idx + k) % sc->count;
            if (!sc->imgs[idx].busy) { chosen = (int)idx; break; }
        }
        if (chosen < 0) {
            if (wl_display_dispatch_queue(sc->surf->base.display, sc->surf->queue) < 0)
                break;
        }
    }
    if (chosen < 0) chosen = (int)(sc->next_idx % sc->count);
    sc->imgs[chosen].busy = true;
    sc->next_idx = ((uint32_t)chosen + 1u) % sc->count;
    *pImageIndex = (uint32_t)chosen;

    if (semaphore != VK_NULL_HANDLE || fence != VK_NULL_HANDLE) {
        if (!sc->dev->queue && sc->dev->get_device_queue)
            sc->dev->get_device_queue(sc->dev->device, 0, 0, &sc->dev->queue);
        if (sc->dev->queue && sc->dev->queue_submit) {
            VkSubmitInfo si = {
                .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                .signalSemaphoreCount = (semaphore != VK_NULL_HANDLE) ? 1u : 0u,
                .pSignalSemaphores = (semaphore != VK_NULL_HANDLE) ? &semaphore : NULL,
            };
            sc->dev->queue_submit(sc->dev->queue, 1, &si, fence);
        }
    }
    return VK_SUCCESS;
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkAcquireNextImage2KHR(VkDevice device, const VkAcquireNextImageInfoKHR *info,
                              uint32_t *pImageIndex)
{
    if (!info) return VK_ERROR_INITIALIZATION_FAILED;
    return hybris_vkAcquireNextImageKHR(device, info->swapchain, info->timeout,
                                        info->semaphore, info->fence, pImageIndex);
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkQueuePresentKHR(VkQueue queue, const VkPresentInfoKHR *pi)
{
    if (!pi) return VK_ERROR_INITIALIZATION_FAILED;
    dev_entry_t *d = find_dev_by_queue(queue);
    if (d && d->queue_wait_idle) d->queue_wait_idle(queue);

    for (uint32_t i = 0; i < pi->swapchainCount; i++) {
        hybris_swapchain_t *sc = (hybris_swapchain_t *)(uintptr_t)pi->pSwapchains[i];
        uint32_t idx = pi->pImageIndices[i];
        if (!sc || idx >= sc->count) continue;

        if (sc->present_mode == VK_PRESENT_MODE_FIFO_KHR) {
            while (sc->frame_pending) {
                if (wl_display_dispatch_queue(sc->surf->base.display, sc->surf->queue) < 0)
                    break;
            }
            sc->frame_pending = true;
            sc->frame_cb = wl_surface_frame(sc->surf->surf_wrapper);
            wl_callback_add_listener(sc->frame_cb, &g_frame_listener, sc);
        }

        swap_img_t *im = &sc->imgs[idx];
        wl_surface_attach(sc->surf->surf_wrapper, im->wl_buffer, 0, 0);
        wl_surface_damage_buffer(sc->surf->surf_wrapper, 0, 0,
                                 (int32_t)sc->width, (int32_t)sc->height);
        wl_surface_commit(sc->surf->surf_wrapper);
        wl_display_flush(sc->surf->base.display);
        if (pi->pResults) pi->pResults[i] = VK_SUCCESS;
    }
    return VK_SUCCESS;
}

/* ==================== Instance / Device Wrappers ==================== */
static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkEnumerateInstanceExtensionProperties(const char *pLayerName,
                                              uint32_t *pCount,
                                              VkExtensionProperties *pProps)
{
    hwvulkan_device_t *dev = get_vkdev();
    if (!dev || !pCount) return VK_ERROR_INITIALIZATION_FAILED;
    if (pLayerName) { *pCount = 0; return VK_SUCCESS; }

    uint32_t base_n = 0;
    VkResult r = dev->EnumerateInstanceExtensionProperties(NULL, &base_n, NULL);
    if (r != VK_SUCCESS) return r;
    VkExtensionProperties *tmp = (VkExtensionProperties *)calloc(base_n + 2, sizeof(*tmp));
    if (!tmp) return VK_ERROR_OUT_OF_HOST_MEMORY;
    if (base_n > 0) dev->EnumerateInstanceExtensionProperties(NULL, &base_n, tmp);

    bool has_surf = false, has_wl = false;
    for (uint32_t i = 0; i < base_n; i++) {
        if (strcmp(tmp[i].extensionName, VK_KHR_SURFACE_EXTENSION_NAME) == 0) has_surf = true;
        if (strcmp(tmp[i].extensionName, VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME) == 0) has_wl = true;
    }
    uint32_t total = base_n;
    if (!has_surf) {
        strcpy(tmp[total].extensionName, VK_KHR_SURFACE_EXTENSION_NAME);
        tmp[total++].specVersion = 25;
    }
    if (!has_wl) {
        strcpy(tmp[total].extensionName, VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME);
        tmp[total++].specVersion = 6;
    }
    if (!pProps) {
        *pCount = total;
        free(tmp);
        return VK_SUCCESS;
    }
    uint32_t copy = (*pCount < total) ? *pCount : total;
    memcpy(pProps, tmp, copy * sizeof(*tmp));
    *pCount = copy;
    free(tmp);
    return (copy < total) ? VK_INCOMPLETE : VK_SUCCESS;
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkCreateInstance(const VkInstanceCreateInfo *ci,
                        const VkAllocationCallbacks *alloc,
                        VkInstance *pInstance)
{
    hwvulkan_device_t *dev = get_vkdev();
    if (!dev || !ci || !pInstance) return VK_ERROR_INITIALIZATION_FAILED;

    VkInstanceCreateInfo filtered = *ci;
    const char **exts = NULL;
    if (ci->enabledExtensionCount > 0 && ci->ppEnabledExtensionNames) {
        exts = (const char **)calloc(ci->enabledExtensionCount, sizeof(char *));
        uint32_t n = 0;
        for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) {
            const char *e = ci->ppEnabledExtensionNames[i];
            if (strcmp(e, VK_KHR_SURFACE_EXTENSION_NAME) == 0 ||
                strcmp(e, VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME) == 0)
                continue;
            exts[n++] = e;
        }
        filtered.enabledExtensionCount = n;
        filtered.ppEnabledExtensionNames = exts;
    }
    VkResult r = dev->CreateInstance(&filtered, alloc, pInstance);
    free(exts);
    if (r == VK_SUCCESS && *pInstance) {
        pthread_mutex_lock(&g_lock);
        for (int i = 0; i < MAX_INSTS; i++) {
            if (!g_insts[i].instance) {
                g_insts[i].instance = *pInstance;
                g_insts[i].enum_dev_exts = (PFN_vkEnumerateDeviceExtensionProperties)
                    dev->GetInstanceProcAddr(*pInstance, "vkEnumerateDeviceExtensionProperties");
                g_insts[i].get_mem_props = (PFN_vkGetPhysicalDeviceMemoryProperties)
                    dev->GetInstanceProcAddr(*pInstance, "vkGetPhysicalDeviceMemoryProperties");
                g_insts[i].create_device = (PFN_vkCreateDevice)
                    dev->GetInstanceProcAddr(*pInstance, "vkCreateDevice");
                g_insts[i].destroy_instance = (PFN_vkDestroyInstance)
                    dev->GetInstanceProcAddr(*pInstance, "vkDestroyInstance");
                break;
            }
        }
        pthread_mutex_unlock(&g_lock);
    }
    return r;
}

static VKAPI_ATTR void VKAPI_CALL
hybris_vkDestroyInstance(VkInstance instance, const VkAllocationCallbacks *alloc)
{
    PFN_vkDestroyInstance real = NULL;
    pthread_mutex_lock(&g_lock);
    inst_entry_t *ie = find_inst(instance);
    if (ie) { real = ie->destroy_instance; memset(ie, 0, sizeof(*ie)); }
    pthread_mutex_unlock(&g_lock);
    if (real) real(instance, alloc);
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkEnumerateDeviceExtensionProperties(VkPhysicalDevice pd, const char *pLayerName,
                                            uint32_t *pCount, VkExtensionProperties *pProps)
{
    if (!pCount) return VK_ERROR_INITIALIZATION_FAILED;
    if (pLayerName) { *pCount = 0; return VK_SUCCESS; }
    PFN_vkEnumerateDeviceExtensionProperties real = NULL;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_INSTS; i++)
        if (g_insts[i].enum_dev_exts) { real = g_insts[i].enum_dev_exts; break; }
    pthread_mutex_unlock(&g_lock);
    if (!real) return VK_ERROR_INITIALIZATION_FAILED;

    uint32_t base_n = 0;
    VkResult r = real(pd, NULL, &base_n, NULL);
    if (r != VK_SUCCESS) return r;
    VkExtensionProperties *tmp = (VkExtensionProperties *)calloc(base_n + 1, sizeof(*tmp));
    if (!tmp) return VK_ERROR_OUT_OF_HOST_MEMORY;
    if (base_n > 0) real(pd, NULL, &base_n, tmp);

    bool has_sc = false;
    for (uint32_t i = 0; i < base_n; i++)
        if (strcmp(tmp[i].extensionName, VK_KHR_SWAPCHAIN_EXTENSION_NAME) == 0) has_sc = true;
    uint32_t total = base_n;
    if (!has_sc) {
        strcpy(tmp[total].extensionName, VK_KHR_SWAPCHAIN_EXTENSION_NAME);
        tmp[total++].specVersion = 70;
    }
    if (!pProps) { *pCount = total; free(tmp); return VK_SUCCESS; }
    uint32_t copy = (*pCount < total) ? *pCount : total;
    memcpy(pProps, tmp, copy * sizeof(*tmp));
    *pCount = copy;
    free(tmp);
    return (copy < total) ? VK_INCOMPLETE : VK_SUCCESS;
}

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
hybris_vkGetDeviceProcAddr(VkDevice device, const char *pName)
{
    if (!pName) return NULL;
    if (strcmp(pName, "vkCreateSwapchainKHR") == 0) return (PFN_vkVoidFunction)hybris_vkCreateSwapchainKHR;
    if (strcmp(pName, "vkDestroySwapchainKHR") == 0) return (PFN_vkVoidFunction)hybris_vkDestroySwapchainKHR;
    if (strcmp(pName, "vkGetSwapchainImagesKHR") == 0) return (PFN_vkVoidFunction)hybris_vkGetSwapchainImagesKHR;
    if (strcmp(pName, "vkAcquireNextImageKHR") == 0) return (PFN_vkVoidFunction)hybris_vkAcquireNextImageKHR;
    if (strcmp(pName, "vkAcquireNextImage2KHR") == 0) return (PFN_vkVoidFunction)hybris_vkAcquireNextImage2KHR;
    if (strcmp(pName, "vkQueuePresentKHR") == 0) return (PFN_vkVoidFunction)hybris_vkQueuePresentKHR;
    if (strcmp(pName, "vkGetDeviceProcAddr") == 0) return (PFN_vkVoidFunction)hybris_vkGetDeviceProcAddr;

    dev_entry_t *d = find_dev(device);
    if (!d || !d->get_dev_proc) return NULL;
    if (strcmp(pName, "vkDestroyDevice") == 0) return (PFN_vkVoidFunction)d->destroy_device;
    return d->get_dev_proc(device, pName);
}

static VKAPI_ATTR void VKAPI_CALL
hybris_vkDestroyDevice(VkDevice device, const VkAllocationCallbacks *alloc)
{
    PFN_vkDestroyDevice real = NULL;
    pthread_mutex_lock(&g_lock);
    dev_entry_t *d = find_dev(device);
    if (d) { real = d->destroy_device; memset(d, 0, sizeof(*d)); }
    pthread_mutex_unlock(&g_lock);
    if (real) real(device, alloc);
}

static bool has_ext(const char **list, uint32_t n, const char *name)
{
    for (uint32_t i = 0; i < n; i++)
        if (strcmp(list[i], name) == 0) return true;
    return false;
}

static VKAPI_ATTR VkResult VKAPI_CALL
hybris_vkCreateDevice(VkPhysicalDevice pd, const VkDeviceCreateInfo *ci,
                      const VkAllocationCallbacks *alloc, VkDevice *pDevice)
{
    if (!ci || !pDevice) return VK_ERROR_INITIALIZATION_FAILED;
    inst_entry_t *ie = NULL;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_INSTS; i++)
        if (g_insts[i].create_device) { ie = &g_insts[i]; break; }
    pthread_mutex_unlock(&g_lock);
    if (!ie) return VK_ERROR_INITIALIZATION_FAILED;

    VkDeviceCreateInfo filtered = *ci;
    const char **exts = NULL;
    bool want_swapchain = false;
    if (ci->enabledExtensionCount > 0 && ci->ppEnabledExtensionNames) {
        exts = (const char **)calloc(ci->enabledExtensionCount + 5, sizeof(char *));
        uint32_t n = 0;
        for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) {
            const char *e = ci->ppEnabledExtensionNames[i];
            if (strcmp(e, VK_KHR_SWAPCHAIN_EXTENSION_NAME) == 0) {
                want_swapchain = true;
                continue;
            }
            exts[n++] = e;
        }
        if (want_swapchain) {
            static const char *needed[] = {
                VK_KHR_EXTERNAL_MEMORY_EXTENSION_NAME,
                VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,
                VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
                VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME,
                VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME,
            };
            for (size_t k = 0; k < sizeof(needed)/sizeof(needed[0]); k++) {
                if (!has_ext(exts, n, needed[k])) exts[n++] = needed[k];
            }
        }
        filtered.enabledExtensionCount = n;
        filtered.ppEnabledExtensionNames = exts;
    }

    VkResult r = ie->create_device(pd, &filtered, alloc, pDevice);
    free(exts);
    if (r == VK_SUCCESS && *pDevice) {
        hwvulkan_device_t *vkdev = get_vkdev();
        PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)
            vkdev->GetInstanceProcAddr(ie->instance, "vkGetDeviceProcAddr");
        pthread_mutex_lock(&g_lock);
        for (int i = 0; i < MAX_DEVS; i++) {
            if (!g_devs[i].device) {
                dev_entry_t *d = &g_devs[i];
                d->device = *pDevice;
                d->phys_dev = pd;
                d->instance = ie->instance;
                d->get_dev_proc = gdpa;
                d->get_mem_props = ie->get_mem_props;
                d->destroy_device = (PFN_vkDestroyDevice)gdpa(*pDevice, "vkDestroyDevice");
                d->get_device_queue = (PFN_vkGetDeviceQueue)gdpa(*pDevice, "vkGetDeviceQueue");
                d->create_image = (PFN_vkCreateImage)gdpa(*pDevice, "vkCreateImage");
                d->destroy_image = (PFN_vkDestroyImage)gdpa(*pDevice, "vkDestroyImage");
                d->get_img_mem_req = (PFN_vkGetImageMemoryRequirements)gdpa(*pDevice, "vkGetImageMemoryRequirements");
                d->alloc_mem = (PFN_vkAllocateMemory)gdpa(*pDevice, "vkAllocateMemory");
                d->free_mem = (PFN_vkFreeMemory)gdpa(*pDevice, "vkFreeMemory");
                d->bind_img_mem = (PFN_vkBindImageMemory)gdpa(*pDevice, "vkBindImageMemory");
                d->queue_submit = (PFN_vkQueueSubmit)gdpa(*pDevice, "vkQueueSubmit");
                d->queue_wait_idle = (PFN_vkQueueWaitIdle)gdpa(*pDevice, "vkQueueWaitIdle");
                break;
            }
        }
        pthread_mutex_unlock(&g_lock);
    }
    return r;
}

/* ==================== Khronos Loader ICD v5 Entrypoints ==================== */
__attribute__((visibility("default")))
VKAPI_ATTR VkResult VKAPI_CALL
vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t *pSupportedVersion)
{
    if (!pSupportedVersion) return VK_ERROR_INITIALIZATION_FAILED;
    if (*pSupportedVersion > 5) *pSupportedVersion = 5;
    return VK_SUCCESS;
}

__attribute__((visibility("default")))
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetInstanceProcAddr(VkInstance instance, const char *pName)
{
    hwvulkan_device_t *dev = get_vkdev();
    if (!dev || !pName) return NULL;

    if (strcmp(pName, "vkEnumerateInstanceExtensionProperties") == 0)
        return (PFN_vkVoidFunction)hybris_vkEnumerateInstanceExtensionProperties;
    if (strcmp(pName, "vkCreateInstance") == 0)
        return (PFN_vkVoidFunction)hybris_vkCreateInstance;
    if (strcmp(pName, "vkGetInstanceProcAddr") == 0)
        return (PFN_vkVoidFunction)vk_icdGetInstanceProcAddr;

    if (!instance)
        return dev->GetInstanceProcAddr(NULL, pName);

    if (strcmp(pName, "vkDestroyInstance") == 0)
        return (PFN_vkVoidFunction)hybris_vkDestroyInstance;
    if (strcmp(pName, "vkEnumerateDeviceExtensionProperties") == 0)
        return (PFN_vkVoidFunction)hybris_vkEnumerateDeviceExtensionProperties;
    if (strcmp(pName, "vkCreateDevice") == 0)
        return (PFN_vkVoidFunction)hybris_vkCreateDevice;
    if (strcmp(pName, "vkDestroyDevice") == 0)
        return (PFN_vkVoidFunction)hybris_vkDestroyDevice;
    if (strcmp(pName, "vkGetDeviceProcAddr") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetDeviceProcAddr;

    /* Wayland WSI surface + swapchain */
    if (strcmp(pName, "vkCreateWaylandSurfaceKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkCreateWaylandSurfaceKHR;
    if (strcmp(pName, "vkDestroySurfaceKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkDestroySurfaceKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceWaylandPresentationSupportKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceWaylandPresentationSupportKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfaceSupportKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfaceSupportKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfaceCapabilitiesKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfaceFormatsKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfaceFormatsKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfacePresentModesKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfacePresentModesKHR;
    if (strcmp(pName, "vkCreateSwapchainKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkCreateSwapchainKHR;
    if (strcmp(pName, "vkDestroySwapchainKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkDestroySwapchainKHR;
    if (strcmp(pName, "vkGetSwapchainImagesKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetSwapchainImagesKHR;
    if (strcmp(pName, "vkAcquireNextImageKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkAcquireNextImageKHR;
    if (strcmp(pName, "vkAcquireNextImage2KHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkAcquireNextImage2KHR;
    if (strcmp(pName, "vkQueuePresentKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkQueuePresentKHR;

    return dev->GetInstanceProcAddr(instance, pName);
}

__attribute__((visibility("default")))
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetPhysicalDeviceProcAddr(VkInstance instance, const char *pName)
{
    if (!instance || !pName) return NULL;
    if (strcmp(pName, "vkGetPhysicalDeviceWaylandPresentationSupportKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceWaylandPresentationSupportKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfaceSupportKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfaceSupportKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfaceCapabilitiesKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfaceFormatsKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfaceFormatsKHR;
    if (strcmp(pName, "vkGetPhysicalDeviceSurfacePresentModesKHR") == 0)
        return (PFN_vkVoidFunction)hybris_vkGetPhysicalDeviceSurfacePresentModesKHR;
    if (strcmp(pName, "vkEnumerateDeviceExtensionProperties") == 0)
        return (PFN_vkVoidFunction)hybris_vkEnumerateDeviceExtensionProperties;
    if (strcmp(pName, "vkCreateDevice") == 0)
        return (PFN_vkVoidFunction)hybris_vkCreateDevice;
    hwvulkan_device_t *dev = get_vkdev();
    return dev ? dev->GetInstanceProcAddr(instance, pName) : NULL;
}
