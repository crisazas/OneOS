#!/usr/bin/env python3
"""linux-x400: source-level Zink patches for upstream Mesa 25.0.7 (Arch mesa-x400).
Replaces both the binary hex patch (patch-zink-linear.py) and the LD_PRELOAD fd-leak shim
(libx400_syncfd.so) with clean, zero-overhead C source fixes in src/gallium/drivers/zink/zink_screen.c:
  1. Allow DRM_FORMAT_MOD_INVALID -> LINEAR for Venus (VK_DRIVER_ID_MESA_VENUS).
  2. Close the dup'd dma-buf fd immediately after DMA_BUF_IOCTL_EXPORT_SYNC_FILE (exact upstream
     Mesa 25.2 fix) and cache ENOTTY/ENOSYS so kernel 5.15 skips redundant GetMemoryFdKHR/ioctl
     syscalls on every frame.
"""
import pathlib
import re
import sys

if len(sys.argv) != 2:
    sys.exit("usage: patch-zink-src.py <path/to/mesa-25.0.7>")

p = pathlib.Path(sys.argv[1]) / "src/gallium/drivers/zink/zink_screen.c"
if not p.is_file():
    sys.exit(f"ERROR: {p} not found")

src = p.read_text()
changed = False

# 1. Enable can_do_invalid_linear_modifier for VK_DRIVER_ID_MESA_VENUS
if "/* x400: venus linear modifier */" not in src:
    pat_case = re.compile(r"(case\s+VK_DRIVER_ID_MESA_LLVMPIPE\s*:)")
    if pat_case.search(src):
        src, n = pat_case.subn(
            r"\1\n   case VK_DRIVER_ID_MESA_VENUS: /* x400: venus linear modifier */",
            src,
            count=1,
        )
        assert n == 1
        changed = True
        print("patch-zink-src: enabled can_do_invalid_linear_modifier for VK_DRIVER_ID_MESA_VENUS")
    else:
        sys.exit("ERROR: could not find VK_DRIVER_ID_MESA_LLVMPIPE case in zink_screen.c")
else:
    print("patch-zink-src: venus linear modifier patch already applied")

# 2. Fix dma-buf fd leak + cache ENOTTY/ENOSYS in zink_screen_export_dmabuf_semaphore
if "/* x400: close fd on EXPORT_SYNC_FILE */" not in src:
    old_block = """zink_screen_export_dmabuf_semaphore(struct zink_screen *screen, struct zink_resource *res)
{
   VkSemaphore sem = VK_NULL_HANDLE;
#if defined(HAVE_LIBDRM) && (DETECT_OS_LINUX || DETECT_OS_BSD)
   struct dma_buf_export_sync_file export = {"""
    new_block = """zink_screen_export_dmabuf_semaphore(struct zink_screen *screen, struct zink_resource *res)
{
   VkSemaphore sem = VK_NULL_HANDLE;
#if defined(HAVE_LIBDRM) && (DETECT_OS_LINUX || DETECT_OS_BSD)
   /* x400: close fd on EXPORT_SYNC_FILE */
   static bool x400_no_export_sync_file = false;
   if (unlikely(x400_no_export_sync_file))
      return VK_NULL_HANDLE;
   struct dma_buf_export_sync_file export = {"""
    if old_block not in src:
        sys.exit("ERROR: zink_screen_export_dmabuf_semaphore header not matched in zink_screen.c")
    src = src.replace(old_block, new_block, 1)

    old_ioctl = """   int ret = drmIoctl(fd, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &export);
   if (ret) {
      if (errno == ENOTTY || errno == EBADF || errno == ENOSYS) {
         assert(!"how did this fail?");
         return VK_NULL_HANDLE;
      } else {
         mesa_loge("MESA: failed to import sync file '%s'", strerror(errno));
         return VK_NULL_HANDLE;
      }
   }"""
    new_ioctl = """   int ret = drmIoctl(fd, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &export);
   int saved_errno = errno;
   close(fd);
   if (ret) {
      if (saved_errno == ENOTTY || saved_errno == ENOSYS) {
         x400_no_export_sync_file = true;
         return VK_NULL_HANDLE;
      } else if (saved_errno == EBADF) {
         return VK_NULL_HANDLE;
      } else {
         mesa_loge("MESA: failed to import sync file '%s'", strerror(saved_errno));
         return VK_NULL_HANDLE;
      }
   }"""
    if old_ioctl not in src:
        sys.exit("ERROR: DMA_BUF_IOCTL_EXPORT_SYNC_FILE block not matched in zink_screen.c")
    src = src.replace(old_ioctl, new_ioctl, 1)

    old_after = """   bool success = VKSCR(ImportSemaphoreFdKHR)(screen->dev, &sdi) == VK_SUCCESS;
   close(fd);
   if (!success) {"""
    new_after = """   bool success = VKSCR(ImportSemaphoreFdKHR)(screen->dev, &sdi) == VK_SUCCESS;
   if (!success) {"""
    if old_after not in src:
        sys.exit("ERROR: trailing close(fd) not matched in zink_screen_export_dmabuf_semaphore")
    src = src.replace(old_after, new_after, 1)
    changed = True
    print("patch-zink-src: fixed EXPORT_SYNC_FILE fd leak + ENOTTY fast-path in zink_screen_export_dmabuf_semaphore")
else:
    print("patch-zink-src: syncfd leak patch already applied")

if changed:
    p.write_text(src)

# 3. glibc >= 2.43 compatibility: <stdlib.h> defines once_flag / ONCE_FLAG_INIT / call_once (__once_flag_defined)
th = pathlib.Path(sys.argv[1]) / "src/c11/threads.h"
if th.is_file():
    ts = th.read_text()
    if "/* x400: glibc once_flag guard */" not in ts:
        ts = ts.replace(
            "typedef pthread_once_t  once_flag;\n#  define ONCE_FLAG_INIT PTHREAD_ONCE_INIT",
            "/* x400: glibc once_flag guard */\n#  ifndef __once_flag_defined\ntypedef pthread_once_t  once_flag;\n#    define ONCE_FLAG_INIT PTHREAD_ONCE_INIT\n#  endif",
            1,
        )
        ts = ts.replace(
            "void call_once(once_flag *, void (*)(void));",
            "#ifndef __once_flag_defined\nvoid call_once(once_flag *, void (*)(void));\n#endif",
            1,
        )
        th.write_text(ts)
        print("patch-zink-src: guarded once_flag/call_once in src/c11/threads.h for glibc >= 2.43")

tp = pathlib.Path(sys.argv[1]) / "src/c11/impl/threads_posix.c"
if tp.is_file():
    tps = tp.read_text()
    if "/* x400: glibc call_once guard */" not in tps:
        old_co = "void\ncall_once(once_flag *flag, void (*func)(void))\n{\n    pthread_once(flag, func);\n}"
        if old_co in tps:
            tps = tps.replace(
                old_co,
                "/* x400: glibc call_once guard */\n#ifndef __once_flag_defined\n" + old_co + "\n#endif",
                1,
            )
            tp.write_text(tps)
            print("patch-zink-src: guarded call_once in src/c11/impl/threads_posix.c for glibc >= 2.43")
