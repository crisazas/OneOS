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
#   sh linux/distros/plasma-mobile/build-all.sh [--skip-rootfs] [--rebuild-turnip] [--rebuild-ffmpeg] [--rebuild-libcamera] [--erofs|--ext4] [--gzip]
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)

SKIP_ROOTFS=0
REBUILD_TURNIP=0
REBUILD_FFMPEG=0
REBUILD_LIBCAMERA=0
IMG_OPT=""
GZIP_OPT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --skip-rootfs)       SKIP_ROOTFS=1 ;;
        --rebuild-turnip)    REBUILD_TURNIP=1 ;;
        --rebuild-ffmpeg)    REBUILD_FFMPEG=1 ;;
        --rebuild-libcamera) REBUILD_LIBCAMERA=1 ;;
        --erofs)             IMG_OPT="--erofs" ;;
        --ext4)              IMG_OPT="--ext4" ;;
        --gzip)              GZIP_OPT="--gzip" ;;
        -h|--help)
            echo "usage: $0 [--skip-rootfs] [--rebuild-turnip] [--rebuild-ffmpeg] [--rebuild-libcamera] [--erofs|--ext4] [--gzip]" >&2
            exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ "$SKIP_ROOTFS" = 0 ]; then
    echo "== [1/6] Building Plasma Mobile Arch Linux ARM rootfs + image"
    # shellcheck disable=SC2086
    sh "$ROOT/linux/distros/plasma-mobile/build-rootfs.sh" $IMG_OPT $GZIP_OPT
else
    echo "== [1/6] Skipping rootfs build (--skip-rootfs)"
fi

echo "== [2/6] Building Plasma Mobile guest binaries (out/plasma-mobile/bins/ + BUILD.stamp)"
sh "$ROOT/linux/common/build-guest-bins.sh" plasma-mobile

if [ "$REBUILD_TURNIP" = 1 ] || [ ! -f "$ROOT/out/turnip/install/opt/turnip/lib/libvulkan_freedreno.so" ]; then
    echo "== [3/6] Building Mesa Turnip KGSL Vulkan driver"
    sh "$ROOT/linux/turnip/build-turnip.sh"
else
    echo "== [3/6] Mesa Turnip KGSL already built (pass --rebuild-turnip to force)"
fi

if [ "$REBUILD_FFMPEG" = 1 ] || ! ls "$ROOT/out/plasma-mobile/ffmpeg-v4l2/usr/lib"/libavcodec.so.* >/dev/null 2>&1; then
    echo "== [4/6] Building patched VPU FFmpeg (V4L2-M2M DRM_PRIME + PTS + AV1)"
    bash "$ROOT/linux/vpu/build-ffmpeg-v4l2.sh" "$ROOT/out/plasma-mobile-rootfs"
else
    echo "== [4/6] Patched VPU FFmpeg already built (pass --rebuild-ffmpeg to force)"
fi

echo "== [5/6] Building Android NDK host daemons & loopdio (out/host-bins/ + BUILD.stamp)"
sh "$ROOT/linux/common/build-host-bins.sh"

LIBCAM_SO=$(find "$ROOT/out/plasma-mobile/libcamera/usr/lib" -maxdepth 1 -type f -name 'libcamera.so.*' 2>/dev/null | head -n 1 || true)
NEED_LIBCAM=0
if [ "$REBUILD_LIBCAMERA" = 1 ] || [ -z "$LIBCAM_SO" ]; then
    NEED_LIBCAM=1
elif [ -f "$ROOT/linux/services/camera/libcamera-oneos/oneos.cpp" ]; then
    src_mt=$(stat -c %Y "$ROOT/linux/services/camera/libcamera-oneos/oneos.cpp" 2>/dev/null || echo 0)
    bin_mt=$(stat -c %Y "$LIBCAM_SO" 2>/dev/null || echo 0)
    [ "$src_mt" -gt "$bin_mt" ] && NEED_LIBCAM=1
fi
if [ "$NEED_LIBCAM" = 1 ]; then
    echo "== [6/6] Building OneOS native libcamera pipeline handler"
    sh "$ROOT/linux/services/camera/build-libcamera.sh" plasma-mobile "$ROOT/out/plasma-mobile-rootfs"
    LIBCAM_SO=$(find "$ROOT/out/plasma-mobile/libcamera/usr/lib" -maxdepth 1 -type f -name 'libcamera.so.*' 2>/dev/null | head -n 1 || true)
else
    echo "== [6/6] OneOS native libcamera already built (pass --rebuild-libcamera to force)"
fi

sh "$ROOT/linux/common/stamp-bins.sh" verify "$ROOT/out/plasma-mobile/bins"
sh "$ROOT/linux/common/stamp-bins.sh" verify "$ROOT/out/host-bins"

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
    "$LIBCAM_SO" \
    "$ROOT/out/host-bins/oneos_bthci" \
    "$ROOT/out/host-bins/oneos_ril" \
    "$ROOT/out/host-bins/oneos_hw" \
    "$ROOT/out/host-bins/x400-camd" \
    "$ROOT/out/host-bins/fakesvc" \
    "$ROOT/out/host-bins/sensormgr" \
    "$ROOT/out/host-bins/x400-audiod" \
    "$ROOT/out/host-bins/x400-loopdio" \
    | tee "$ROOT/out/plasma-mobile-build.sha256"

echo ""
echo "Deploy to Galaxy S25 (in One UI, adb + root):"
echo "  sh linux/common/deploy.sh --device s25 --distro plasma-mobile"
echo "Start Plasma Mobile:"
echo "  adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'"
