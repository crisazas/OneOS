#!/bin/sh
# OneOS Linux (KDE Plasma Mobile on Arch Linux ARM aarch64):
# Single 100% reproducible entrypoint to build the entire Plasma Mobile stack from source:
#   1. Arch Linux ARM + KDE Plasma Mobile rootfs & direct-RW ext4 image (out/plasma-mobile-rootfs.ext4)
#   2. Guest aarch64 binaries (out/plasma-mobile/bins/: libv4l2_msm_vidc.so, x400-camsrc, bthci-pty,
#      x400-pwbridge, x400-sensord, drm_filter_virtual.so, keys, pend, Vulkan layer, ...)
#   3. Native Mesa Turnip KGSL Vulkan driver for Qualcomm Adreno (out/turnip/install/opt/turnip)
#   4. Patched FFmpeg n9.1 with V4L2-M2M DRM_PRIME zero-copy + PTS + AV1 (out/plasma-mobile/ffmpeg-v4l2)
#   5. Android NDK host bridges (oneos_bthci, x400-camd, fakesvc, sensormgr, x400-audiod, x400-loopdio)
#
# Usage:
#   sh linux/distros/plasma-mobile/build-all.sh [--skip-rootfs] [--rebuild-turnip] [--rebuild-ffmpeg] [--erofs]
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)

SKIP_ROOTFS=0
REBUILD_TURNIP=0
REBUILD_FFMPEG=0
REBUILD_LIBCAMERA=0
IMG_OPT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --skip-rootfs)       SKIP_ROOTFS=1 ;;
        --rebuild-turnip)    REBUILD_TURNIP=1 ;;
        --rebuild-ffmpeg)    REBUILD_FFMPEG=1 ;;
        --rebuild-libcamera) REBUILD_LIBCAMERA=1 ;;
        --erofs)             IMG_OPT="--erofs" ;;
        --ext4)              IMG_OPT="--ext4" ;;
        -h|--help)
            echo "usage: $0 [--skip-rootfs] [--rebuild-turnip] [--rebuild-ffmpeg] [--rebuild-libcamera] [--erofs|--ext4]" >&2
            exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

find_ndk() {
    if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
        echo "$ANDROID_NDK_HOME"; return 0
    fi
    for base in "${ANDROID_HOME:-/opt/android-sdk}" "$HOME/Android/Sdk" /opt/android-sdk; do
        if [ -d "$base/ndk" ]; then
            cand=$(ls -d "$base"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)
            [ -n "$cand" ] && [ -d "$cand" ] && { echo "$cand"; return 0; }
        fi
    done
    return 1
}

if [ "$SKIP_ROOTFS" = 0 ]; then
    echo "== [1/8] Building Plasma Mobile Arch Linux ARM rootfs + image"
    sh "$ROOT/linux/distros/plasma-mobile/build-rootfs.sh" $IMG_OPT
else
    echo "== [1/8] Skipping rootfs build (--skip-rootfs)"
fi

echo "== [2/8] Building Plasma Mobile guest binaries (out/plasma-mobile/bins/)"
sh "$ROOT/linux/common/build-guest-bins.sh" plasma-mobile

if [ "$REBUILD_TURNIP" = 1 ] || [ ! -f "$ROOT/out/turnip/install/opt/turnip/lib/libvulkan_freedreno.so" ]; then
    echo "== [3/8] Building Mesa Turnip KGSL Vulkan driver"
    sh "$ROOT/linux/turnip/build-turnip.sh"
else
    echo "== [3/8] Mesa Turnip KGSL already built (pass --rebuild-turnip to force)"
fi

if [ "$REBUILD_FFMPEG" = 1 ] || ! ls "$ROOT/out/plasma-mobile/ffmpeg-v4l2/usr/lib"/libavcodec.so.* >/dev/null 2>&1; then
    echo "== [4/8] Building patched VPU FFmpeg (V4L2-M2M DRM_PRIME + PTS + AV1)"
    bash "$ROOT/linux/vpu/build-ffmpeg-v4l2.sh" "$ROOT/out/plasma-mobile-rootfs"
else
    echo "== [4/8] Patched VPU FFmpeg already built (pass --rebuild-ffmpeg to force)"
fi

echo "== [5/8] Building Android Bluetooth, Cellular & Hardware AIDL bridges (oneos_bthci + oneos_ril + oneos_hw)"
sh "$ROOT/linux/bluetooth/build.sh"
sh "$ROOT/linux/cellular/build.sh"
sh "$ROOT/linux/hw/build.sh"

echo "== [6/8] Building Android Camera (AIDL/HIDL) & Audio daemons"
sh "$ROOT/linux/services/camera/build.sh" android
sh "$ROOT/linux/services/audio/build-android.sh"

if [ "$REBUILD_LIBCAMERA" = 1 ] || ! ls "$ROOT/out/plasma-mobile/libcamera/usr/lib"/libcamera.so.* >/dev/null 2>&1 || \
   [ "$ROOT/linux/services/camera/libcamera-oneos/oneos.cpp" -nt "$ROOT/out/plasma-mobile/libcamera/usr/lib/libcamera.so.0.7.2" ]; then
    echo "== [7/8] Building OneOS native libcamera pipeline handler"
    sh "$ROOT/linux/services/camera/build-libcamera.sh" plasma-mobile "$ROOT/out/plasma-mobile-rootfs"
else
    echo "== [7/8] OneOS native libcamera already built (pass --rebuild-libcamera to force)"
fi

echo "== [8/8] Building Android Direct-IO loop helper (x400-loopdio)"
NDK_DIR=$(find_ndk) || { echo "ERROR: Android NDK not found (set ANDROID_NDK_HOME)" >&2; exit 1; }
mkdir -p "$ROOT/out/display"
"$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang" \
    -O2 -Wall -o "$ROOT/out/display/x400-loopdio" "$ROOT/linux/common/x400-loopdio.c"

echo "== Build complete. Artifact SHA256 manifest:"
sha256sum \
    "$ROOT/out/plasma-mobile/bins/libv4l2_msm_vidc.so" \
    "$ROOT/out/plasma-mobile/bins/x400-camsrc" \
    "$ROOT/out/plasma-mobile/bins/bthci-pty" \
    "$ROOT/out/plasma-mobile/bins/oneos-mm" \
    "$ROOT/out/plasma-mobile/bins/oneos-hwd" \
    "$ROOT/out/plasma-mobile/bins/pam_oneos.so" \
    "$ROOT/out/plasma-mobile/bins/oneos-privd" \
    "$ROOT/out/plasma-mobile/bins/oneos-privc" \
    "$ROOT/out/plasma-mobile/bins/x400-sensord" \
    "$ROOT/out/plasma-mobile/bins/x400-pwbridge" \
    "$ROOT/out/plasma-mobile/bins/drm_filter_virtual.so" \
    "$ROOT/out/turnip/install/opt/turnip/lib/libvulkan_freedreno.so" \
    "$ROOT/out/plasma-mobile/libcamera/usr/lib/libcamera.so.0.7.2" \
    "$ROOT/out/bluetooth/oneos_bthci" \
    "$ROOT/out/cellular/oneos_ril" \
    "$ROOT/out/hw/oneos_hw" \
    "$ROOT/out/camera/x400-camd" \
    "$ROOT/out/camera/fakesvc" \
    "$ROOT/out/camera/sensormgr" \
    "$ROOT/linux/services/audio/out-android/x400-audiod" \
    "$ROOT/out/display/x400-loopdio" \
    | tee "$ROOT/out/plasma-mobile-build.sha256"

echo ""
echo "Deploy to Galaxy S25 (in One UI, adb + root):"
echo "  sh linux/common/deploy.sh --device s25 --distro plasma-mobile"
echo "Start Plasma Mobile:"
echo "  adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'"
