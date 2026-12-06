/* linux-x400: minimal Android NDK libui_compat_layer.so for libhybris Gralloc 4.0 (Android 10-17).
 * Implements the 7 graphic_buffer_allocator_* / graphic_buffer_mapper_* symbols that libhybris/hybris/gralloc/gralloc.c
 * looks up when ANDROID_VERSION_MAJOR >= 10, backed directly by Android's AHardwareBuffer API (allocator@4.0 + mapper@4.0).
 * Build with NDK: aarch64-linux-android30-clang -shared -fPIC -O2 -Wall -o libui_compat_layer.so ui_compat_layer.c -landroid -lnativewindow
 */
#include <android/hardware_buffer.h>
#include <android/rect.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct native_handle {
   int version;
   int numFds;
   int numInts;
   int data[];
} native_handle_t;
typedef const native_handle_t *buffer_handle_t;
typedef int32_t status_t;
typedef int32_t PixelFormat;

enum { FROM_HANDLE_REGISTER = 2, FROM_HANDLE_CLONE = 3 };
extern const native_handle_t *AHardwareBuffer_getNativeHandle(const AHardwareBuffer *buffer);
extern int AHardwareBuffer_createFromHandle(const AHardwareBuffer_Desc *desc, const native_handle_t *handle,
                                            int32_t method, AHardwareBuffer **outBuffer);

#define MAX_AHB 512
static struct {
   buffer_handle_t handle;
   AHardwareBuffer *ahb;
   uint32_t stride;
   int32_t format;
} slots[MAX_AHB];
static pthread_mutex_t mtx = PTHREAD_MUTEX_INITIALIZER;

static int slot_put(buffer_handle_t h, AHardwareBuffer *a, uint32_t stride, int32_t fmt)
{
   pthread_mutex_lock(&mtx);
   for (int i = 0; i < MAX_AHB; i++) {
      if (!slots[i].ahb) {
         slots[i].handle = h;
         slots[i].ahb = a;
         slots[i].stride = stride;
         slots[i].format = fmt;
         pthread_mutex_unlock(&mtx);
         return 0;
      }
   }
   pthread_mutex_unlock(&mtx);
   return -ENOMEM;
}

static AHardwareBuffer *slot_find(buffer_handle_t h, uint32_t *stride, int32_t *fmt)
{
   pthread_mutex_lock(&mtx);
   for (int i = 0; i < MAX_AHB; i++) {
      if (slots[i].ahb && slots[i].handle == h) {
         if (stride) *stride = slots[i].stride;
         if (fmt) *fmt = slots[i].format;
         AHardwareBuffer *a = slots[i].ahb;
         pthread_mutex_unlock(&mtx);
         return a;
      }
   }
   pthread_mutex_unlock(&mtx);
   return NULL;
}

static AHardwareBuffer *slot_take(buffer_handle_t h)
{
   pthread_mutex_lock(&mtx);
   for (int i = 0; i < MAX_AHB; i++) {
      if (slots[i].ahb && slots[i].handle == h) {
         AHardwareBuffer *a = slots[i].ahb;
         slots[i].ahb = NULL;
         slots[i].handle = NULL;
         pthread_mutex_unlock(&mtx);
         return a;
      }
   }
   pthread_mutex_unlock(&mtx);
   return NULL;
}

static uint32_t ahb_format_from_hal(PixelFormat fmt)
{
   switch (fmt) {
   case 1: return AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM;
   case 2: return AHARDWAREBUFFER_FORMAT_R8G8B8X8_UNORM;
   case 3: return AHARDWAREBUFFER_FORMAT_R8G8B8_UNORM;
   case 4: return AHARDWAREBUFFER_FORMAT_R5G6B5_UNORM;
   case 5: return 5; /* HAL_PIXEL_FORMAT_BGRA_8888 */
   default: return (uint32_t)fmt;
   }
}

__attribute__((visibility("default")))
status_t graphic_buffer_allocator_allocate(uint32_t width, uint32_t height,
                                           PixelFormat format, uint32_t layerCount,
                                           uint64_t usage, buffer_handle_t *handle,
                                           uint32_t *stride, uint64_t graphicBufferId,
                                           const char *requestorName)
{
   (void)graphicBufferId; (void)requestorName;
   if (!handle || !stride) return -EINVAL;
   AHardwareBuffer_Desc d = {
      .width = width,
      .height = height,
      .layers = layerCount ? layerCount : 1,
      .format = ahb_format_from_hal(format),
      .usage = usage ? usage : (AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE | AHARDWAREBUFFER_USAGE_GPU_FRAMEBUFFER),
   };
   AHardwareBuffer *ahb = NULL;
   int r = AHardwareBuffer_allocate(&d, &ahb);
   if (r != 0 || !ahb) return r ? r : -ENOMEM;
   AHardwareBuffer_Desc got;
   AHardwareBuffer_describe(ahb, &got);
   buffer_handle_t nh = AHardwareBuffer_getNativeHandle(ahb);
   if (!nh) { AHardwareBuffer_release(ahb); return -EINVAL; }
   if (slot_put(nh, ahb, got.stride, format) != 0) { AHardwareBuffer_release(ahb); return -ENOMEM; }
   *handle = nh;
   *stride = got.stride;
   return 0;
}

__attribute__((visibility("default")))
status_t graphic_buffer_allocator_free(buffer_handle_t handle)
{
   AHardwareBuffer *ahb = slot_take(handle);
   if (ahb) AHardwareBuffer_release(ahb);
   return 0;
}

__attribute__((visibility("default")))
status_t graphic_buffer_mapper_import_buffer(buffer_handle_t rawHandle,
                                             uint32_t width, uint32_t height,
                                             uint32_t layerCount, PixelFormat format,
                                             uint64_t usage, uint32_t stride,
                                             buffer_handle_t *outHandle)
{
   if (!rawHandle || !outHandle) return -EINVAL;
   AHardwareBuffer_Desc d = {
      .width = width,
      .height = height,
      .layers = layerCount ? layerCount : 1,
      .format = ahb_format_from_hal(format),
      .usage = usage,
      .stride = stride,
   };
   AHardwareBuffer *ahb = NULL;
   int r = AHardwareBuffer_createFromHandle(&d, rawHandle, FROM_HANDLE_CLONE, &ahb);
   if (r != 0)
      r = AHardwareBuffer_createFromHandle(&d, rawHandle, FROM_HANDLE_REGISTER, &ahb);
   if (r != 0 || !ahb) return r ? r : -EINVAL;
   buffer_handle_t nh = AHardwareBuffer_getNativeHandle(ahb);
   if (!nh) { AHardwareBuffer_release(ahb); return -EINVAL; }
   slot_put(nh, ahb, stride, format);
   *outHandle = nh;
   return 0;
}

__attribute__((visibility("default")))
status_t graphic_buffer_mapper_import_buffer_no_size(buffer_handle_t rawHandle, buffer_handle_t *outHandle)
{
   return graphic_buffer_mapper_import_buffer(rawHandle, 1, 1, 1, 1, 0, 1, outHandle);
}

__attribute__((visibility("default")))
status_t graphic_buffer_mapper_free_buffer(buffer_handle_t handle)
{
   AHardwareBuffer *ahb = slot_take(handle);
   if (ahb) AHardwareBuffer_release(ahb);
   return 0;
}

__attribute__((visibility("default")))
status_t graphic_buffer_mapper_lock(buffer_handle_t handle, uint32_t usage,
                                    const ARect *bounds, void **vaddr,
                                    int32_t *outBytesPerPixel, int32_t *outBytesPerStride)
{
   uint32_t stride = 0; int32_t fmt = 1;
   AHardwareBuffer *ahb = slot_find(handle, &stride, &fmt);
   if (!ahb) return -EINVAL;
   int r = AHardwareBuffer_lock(ahb, usage, -1, bounds, vaddr);
   if (r == 0) {
      int bpp = (fmt == 4) ? 2 : (fmt == 3) ? 3 : 4;
      if (outBytesPerPixel) *outBytesPerPixel = bpp;
      if (outBytesPerStride) *outBytesPerStride = (int32_t)stride * bpp;
   }
   return r;
}

__attribute__((visibility("default")))
status_t graphic_buffer_mapper_unlock(buffer_handle_t handle)
{
   AHardwareBuffer *ahb = slot_find(handle, NULL, NULL);
   if (!ahb) return -EINVAL;
   return AHardwareBuffer_unlock(ahb, NULL);
}
