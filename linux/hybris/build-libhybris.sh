#!/bin/sh
# linux-x400: reproducible build of libhybris (EGL/GLES + wayland-egl + GLVND + Mali quirks + Gralloc 4 compat)
# into out/hybris/install/opt/hybris against out/arch-rootfs.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HYB="$ROOT/linux/hybris"
DEVICE="${ONEOS_DEVICE:-x400}"
if [ "${1:-}" = "--device" ] && [ -n "${2:-}" ]; then
    DEVICE="$2"
fi
[ -f "$ROOT/devices/$DEVICE/device.env" ] && . "$ROOT/devices/$DEVICE/device.env"
MALI_QUIRKS_FLAG=""
[ "${HYBRIS_MALI_QUIRKS:-1}" = 1 ] && MALI_QUIRKS_FLAG="--enable-mali-quirks"
R="${ARCH_ROOTFS:-$ROOT/out/arch-rootfs}"
OUT="$ROOT/out/hybris"
SRC="$OUT/libhybris"
HDR="$OUT/android-headers"
INST="$OUT/install"

# 0. Pin commits for reproducibility
LIBHYBRIS_COMMIT="7079712"
HEADERS_COMMIT="217a38e"
[ -d "$R/usr/bin" ] || { echo "ERROR: $R not found (run linux/distros/arch/build-rootfs.sh first)" >&2; exit 1; }
if [ ! -d "$SRC/hybris" ]; then
    git clone https://github.com/libhybris/libhybris.git "$SRC"
    git -C "$SRC" checkout -q "$LIBHYBRIS_COMMIT"
fi
if [ ! -d "$HDR" ]; then
    git clone -b halium-16.0 https://github.com/Halium/android-headers.git "$HDR"
    git -C "$HDR" checkout -q "$HEADERS_COMMIT"
fi

# 1. Build Android bionic libui_compat_layer.so with NDK
NDKROOT=${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}
mkdir -p "$OUT/compat"
"$NDKROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang" \
    -shared -fPIC -O2 -Wall -o "$OUT/compat/libui_compat_layer.so" \
    "$HYB/ui_compat_layer.c" -lnativewindow

# 2. Build libhybris inside Arch chroot into /tmp/hybris-dest (clean, does not modify Arch rootfs)
umnt() {
    for m in dev/pts dev sys proc; do
        mountpoint -q "$R/$m" 2>/dev/null && { sudo umount -l "$R/$m" 2>/dev/null || true; }
    done
    sudo rm -f "$R/usr/bin/qemu-aarch64-static"
    return 0
}
trap umnt EXIT

sudo cp /usr/bin/qemu-aarch64-static "$R/usr/bin/"
for m in proc sys dev; do mountpoint -q "$R/$m" || sudo mount --bind "/$m" "$R/$m"; done
mountpoint -q "$R/dev/pts" || sudo mount --bind /dev/pts "$R/dev/pts"

WORK="$R/tmp/hybris-build"
sudo rm -rf "$WORK" "$R/tmp/hybris-dest"
sudo mkdir -p "$WORK" "$R/tmp/hybris-dest"
sudo cp -a "$SRC" "$WORK/libhybris"
sudo cp -a "$HDR" "$WORK/android-headers"
sudo cp "$HYB/test_mali_egl.c" "$WORK/"
sudo cp "$HYB/android17-hooks.patch" "$WORK/"
sudo cp "$HYB/egl-glvnd-surfaceless.patch" "$WORK/"
sudo cp "$HYB/wayland-dmabuf.patch" "$WORK/"
sudo cp "$HYB/wayland-buffer-age.patch" "$WORK/"
sudo cp "$HYB/hybris_gbm.c" "$HYB/gbm_backend_abi.h" "$WORK/"
sudo cp "$HYB/hybris_vk_icd.c" "$WORK/"

# Note: GCC 16 + halium-16.0 headers need _Nullable/_Nonnull/_Null_unspecified defined as empty (Clang annotations)
# Note: Arch Vulkan 1.4.363+ gates VK_NV_cuda_kernel_launch behind VK_ENABLE_BETA_EXTENSIONS
sudo chroot "$R" /usr/bin/env LC_ALL=C MALI_QUIRKS_FLAG="$MALI_QUIRKS_FLAG" sh -c '
    set -eu
    cd /tmp/hybris-build/libhybris
    patch -p1 < /tmp/hybris-build/android17-hooks.patch
    patch -p1 < /tmp/hybris-build/egl-glvnd-surfaceless.patch
    patch -p1 < /tmp/hybris-build/wayland-dmabuf.patch
    patch -p1 < /tmp/hybris-build/wayland-buffer-age.patch
    cd hybris
    # Generate zwp_linux_dmabuf_v1 client protocol for eglplatform_wayland and vulkanplatform_wayland
    wayland-scanner client-header /usr/share/wayland-protocols/unstable/linux-dmabuf/linux-dmabuf-unstable-v1.xml platforms/wayland/linux-dmabuf-unstable-v1-client-protocol.h
    wayland-scanner private-code /usr/share/wayland-protocols/unstable/linux-dmabuf/linux-dmabuf-unstable-v1.xml platforms/wayland/linux-dmabuf-unstable-v1-protocol.c
    cp platforms/wayland/linux-dmabuf-unstable-v1-client-protocol.h egl/platforms/wayland/
    cp platforms/wayland/linux-dmabuf-unstable-v1-protocol.c egl/platforms/wayland/
    cp platforms/wayland/linux-dmabuf-unstable-v1-client-protocol.h vulkan/platforms/wayland/
    cp platforms/wayland/linux-dmabuf-unstable-v1-protocol.c vulkan/platforms/wayland/
    sed -i "s|eglplatform_wayland_la_SOURCES = |eglplatform_wayland_la_SOURCES = linux-dmabuf-unstable-v1-protocol.c |" egl/platforms/wayland/Makefile.am
    sed -i "s|vulkanplatform_wayland_la_SOURCES = |vulkanplatform_wayland_la_SOURCES = linux-dmabuf-unstable-v1-protocol.c |" vulkan/platforms/wayland/Makefile.am
    sed -i "s/#if VK_HEADER_VERSION >= 269/#if VK_HEADER_VERSION >= 269 \&\& defined(VK_NV_cuda_kernel_launch)/" vulkan/vulkan.c
    NOCONFIGURE=1 ./autogen.sh
    export CFLAGS="-O2 -D_GNU_SOURCE -D_Nullable= -D_Nonnull= -D_Null_unspecified= -DVK_ENABLE_BETA_EXTENSIONS -Wno-error"
    export CXXFLAGS="-O2 -D_GNU_SOURCE -D_Nullable= -D_Nonnull= -D_Null_unspecified= -DVK_ENABLE_BETA_EXTENSIONS -DHYBRIS_NO_SERVER_SIDE_BUFFERS -Wno-error"
    ./configure \
        --prefix=/opt/hybris \
        --enable-arch=arm64 \
        --enable-wayland \
        --enable-glvnd \
        $MALI_QUIRKS_FLAG \
        --enable-property-cache \
        --with-default-egl-platform=wayland \
        --with-android-headers=/tmp/hybris-build/android-headers \
        --with-default-hybris-ld-library-path=/vendor/lib64/egl:/vendor/lib64/hw:/vendor/lib64:/system/lib64:/apex/com.android.runtime/lib64/bionic:/opt/hybris/compat
    HYBRIS_SUBDIRS="include common properties hardware ui gralloc libsync platforms egl glesv1 glesv2 vulkan"
    for d in $HYBRIS_SUBDIRS; do
        make -C "$d" -j$(nproc)
    done
    for d in $HYBRIS_SUBDIRS; do
        make -C "$d" DESTDIR=/tmp/hybris-dest install
    done
    # Use full library path in GLVND ICD JSON so LD_LIBRARY_PATH is never needed (avoids shadowing libvulkan.so.1)
    sed -i "s|\"libEGL_libhybris.so.0\"|\"/opt/hybris/lib/libEGL_libhybris.so.0\"|" /tmp/hybris-dest/opt/hybris/share/glvnd/egl_vendor.d/10_libhybris.json
    # Build minimal dma-heap GBM backend for KWin 6.x
    mkdir -p /tmp/hybris-dest/opt/hybris/lib/gbm
    gcc -O2 -Wall -fPIC -shared -I/tmp/hybris-build /tmp/hybris-build/hybris_gbm.c -lgbm \
        -o /tmp/hybris-dest/opt/hybris/lib/gbm/hybris_gbm.so
    # Build Khronos Vulkan 1.3 ICD wrapping Mali-G68 HAL + zero-copy Wayland WSI (zwp_linux_dmabuf_v1)
    mkdir -p /tmp/hybris-dest/opt/hybris/share/vulkan/icd.d
    gcc -O2 -Wall -fPIC -shared -Wl,-z,nodelete \
        -I/tmp/hybris-build/libhybris/hybris/egl/platforms/wayland \
        /tmp/hybris-build/hybris_vk_icd.c \
        /tmp/hybris-build/libhybris/hybris/egl/platforms/wayland/linux-dmabuf-unstable-v1-protocol.c \
        -L/tmp/hybris-dest/opt/hybris/lib -Wl,-rpath,/opt/hybris/lib \
        -lhybris-common -lwayland-client -lpthread -ldl \
        -o /tmp/hybris-dest/opt/hybris/lib/libvulkan_hybris_icd.so
    cat > /tmp/hybris-dest/opt/hybris/share/vulkan/icd.d/hybris_mali_icd.json << "VKEOF"
{
    "file_format_version": "1.0.0",
    "ICD": {
        "library_path": "/opt/hybris/lib/libvulkan_hybris_icd.so",
        "api_version": "1.3.219"
    }
}
VKEOF
    # Build PoC test binary linked against system GLVND EGL + GLESv2 (dispatches to libEGL_libhybris.so.0)
    mkdir -p /tmp/hybris-dest/opt/hybris/bin
    gcc -O2 -Wall /tmp/hybris-build/test_mali_egl.c \
        -I/tmp/hybris-dest/opt/hybris/include \
        -lEGL -lGLESv2 \
        -o /tmp/hybris-dest/opt/hybris/bin/test_mali_egl
'

rm -rf "$INST"
sudo cp -a "$R/tmp/hybris-dest" "$INST"
sudo cp -a "$OUT/compat" "$INST/opt/hybris/compat"
sudo chown -R "$(id -u):$(id -g)" "$INST"
sudo rm -rf "$WORK" "$R/tmp/hybris-dest"
echo "== libhybris built into $INST/opt/hybris"
ls -la "$INST/opt/hybris/lib" "$INST/opt/hybris/compat" "$INST/opt/hybris/bin"
