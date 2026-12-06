# x400-arch: Arch Linux ARM (`aarch64`) + KDE Plasma 6 + Native Mali-G68 GPU (`libhybris`) on SM-X400

Reproducible Arch Linux ARM port built on top of the unified `x400-common/` runtime and `x400-hybris/` native Mali-G68 OpenGL ES 3.2 stack.

## Native Mali-G68 OpenGL ES 3.2 via `libhybris` (default)
Instead of translating OpenGL → Zink → Virtio-GPU Venus → host Vulkan (`x400vt`), Arch runs directly on Samsung's Android Mali-G68 driver (`libGLES_mali.so`, OpenGL ES 3.2 v1.r38p1) with zero-copy `zwp_linux_dmabuf_v1`:
- **`x400-hybris/build-libhybris.sh`**: builds pinned `libhybris` (`7079712`) + `android-headers` (`halium-16.0`, `217a38e`) + NDK Gralloc 4 `libui_compat_layer.so` (`-lnativewindow` only) + `hybris_gbm.so` (`GBM_BACKEND=hybris` over `/dev/dma_heap/system`) into `out/hybris/install/opt/hybris`.
- **Three versioned patches** (zero binary hex-patching):
  1. `x400-hybris/android17-hooks.patch`: Android 17 Bionic hooks (`__ctype_get_mb_cur_max`, `__cxa_thread_atexit_impl`, `__open_2`, `openat`), dynamic ARM64 W^X trampoline redirecting Bionic `__errno` & hidden `__set_errno_internal` to glibc, and runtime relocation of Mali's `TLS_SLOT_OPENGL_API` (`[tpidr_el0 + 24]`) to glibc aarch64's unused zero-initialized `tcbhead_t.__private` (`[tpidr_el0 + 8]`) so static `PT_TLS` apps like Firefox never collide.
  2. `x400-hybris/egl-glvnd-surfaceless.patch`: `EGL_PLATFORM_GBM_KHR` + `EGL_PLATFORM_SURFACELESS_MESA` + GLVND client extensions + `eglChooseConfig` `EGL_OPENGL_BIT` → `EGL_OPENGL_ES2_BIT` fallback for desktop-compiled Qt6 toolkits.
  3. `x400-hybris/wayland-dmabuf.patch`: zero-copy `zwp_linux_dmabuf_v1` buffer sharing in `eglplatform_wayland.so` (stock Arch KWin 6.8.3 + Qt6 + Firefox).
- **Fallback**: `X400_GPU=zink` (Mesa 25.0.7 Venus/Zink) and `X400_GPU=sw` (llvmpipe) remain supported.

## Legacy Venus/Zink fallback (`mesa-x400`)
- Samsung's Mali-G68 Vulkan driver (1.3.219, host side of Venus) does **not** expose `VK_EXT_robustness2` (`nullDescriptor`) or `VK_KHR_maintenance5`.
- Mesa ≥ 25.1 / 26.x Zink strictly requires both and refuses to initialize on this GPU.
- Instead of using a sidecar `/tmp/mesa25` copy of Debian packages (Ubuntu approach) or binary hex patches (Debian approach), `x400-arch` compiles **native Arch package `mesa-x400` (upstream Mesa 25.0.7, SHA256 pinned)** with source-level patches:
  1. All 5 Venus vtest dma-buf/sync patches (`vtest-import-fd`, `vtest-sync-export`, `vtest-sync-pool`, `vtest-image-modifier`, `vtest-wsi-stride`).
  2. Source fix for `can_do_invalid_linear_modifier` on `VK_DRIVER_ID_MESA_VENUS` (eliminates `patch-zink-linear.py`).
  3. Source fix for the `DMA_BUF_IOCTL_EXPORT_SYNC_FILE` fd leak in `zink_screen_export_dmabuf_semaphore` (eliminates `libx400_syncfd.so` `LD_PRELOAD` and its per-frame `dladdr()` overhead).
  4. Compiled with `-Dllvm=disabled` by default (Zink/Venus do not use LLVM, preventing rolling LLVM breaks and cutting build time/size) and protected via `IgnorePkg = mesa-x400 mesa vulkan-virtio` in `/etc/pacman.conf`.

## Arch-specific adaptations for Samsung's 5.15 Android kernel
- **`pacman` ≥ 7.0**: `DisableSandbox` is enabled in `/etc/pacman.conf` (kernel lacks `USER_NS`/Landlock) and user `alpm` is added to Android's `inet` group (`3003`) so `pacman` can open network sockets inside the tablet.
- **D-Bus without systemd PID 1**: installs `dbus` + `dbus-daemon-units` instead of `dbus-broker`.
- **Rolling KWin + S Pen**:
  - `x400-common/kwin-input-shim.c` dynamically extracts `Application::m_session` offset and `sizeof(LibinputBackend)` from `libkwin` at load time (no hardcoded offsets).
  - `/etc/pacman.d/hooks/99-x400-kwin-caps.hook` automatically strips `CAP_SYS_NICE` from `/usr/bin/kwin_wayland` after every `kwin` upgrade so `LD_PRELOAD` keeps working for user `x400`.
- **Native browsers**: includes native `firefox` (`aarch64`), no Snap required.
- **Storage & display optimizations**:
  - Packs a deterministic **EROFS (`lz4hc`)** image (`out/arch-rootfs.erofs`, ~1.5–2 GB instead of 6–8 GB ext4).
  - Enables `LOOP_SET_DIRECT_IO` (`x400-loopdio`) on both loops to avoid double page caching.
  - Zero-CPU-copy dma-buf display pipeline (`capture` → `X400Display` Vulkan transfer/blit with `vkCmdCopyImage` fast path when RGBA matches).

## Reproducible Build (on PC)
Prerequisites: `sudo`, `qemu-user-static`, `gcc-aarch64-linux-gnu`, `erofs-utils`, `curl`, `bsdtar` (or `tar`), `libvulkan-dev`, Android NDK 28.2 (`NDK=...`), Android SDK `build-tools` (`d8`).

```sh
# Build everything (host Venus + display + Arch rootfs EROFS + Arch guest binaries)
sh x400-arch/build-all.sh

# Build native Mali-G68 libhybris stack (automatically staged by deploy.sh)
sh x400-hybris/build-libhybris.sh

# Optional: pin Arch Linux ARM packages to a specific date snapshot for bit-identical builds
ARCH_SNAPSHOT_DATE=2026/11/24 sh x400-arch/build-all.sh
```

Outputs:
- `out/arch-rootfs.erofs` (plus `.sha256` and `out/arch-packages.lock`)
- `out/arch/bins/` (isolated Arch aarch64 guest binaries)
- `out/arch-build.sha256` (full artifact checksum manifest)

## Deploy & Switch Distros (on tablet, adb + root, One UI settled)
```sh
# Wait for One UI after a return/reboot
sh x400-debian/wait-oneui-ready.sh

# Deploy Arch (first time or after image rebuild)
sh x400-common/deploy.sh arch

# Start session
adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'

# Switch between parked distros (ubuntu | debian | arch) without manual mv commands
sh x400-common/switch-distro.sh arch
```
