#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: builds a self-contained, reproducible stage tarball (.tar.gz) matching
# `linux/common/deploy.sh --scripts-only` so `app-linux` (com.oneos.linux) can install
# or update the complete runtime on-device with zero PC / zero ADB.
#
# Usage:
#   sh linux/common/pack-stage.sh --device <id> --distro <distro> --output <file.tar.gz>
set -eu

DEVICE="${ONEOS_DEVICE:-s25}"
DISTRO="plasma-mobile"
OUTPUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --device) DEVICE=${2:-}; shift 2 ;;
        --distro) DISTRO=${2:-}; shift 2 ;;
        --output|-o) OUTPUT=${2:-}; shift 2 ;;
        -h|--help)
            echo "usage: $0 --device <id> --distro <distro> --output <file.tar.gz>" >&2
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done
[ -n "$OUTPUT" ] || { echo "ERROR: --output <file.tar.gz> is required" >&2; exit 2; }

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
COM="$ROOT/linux/common"
DEVDIR="$ROOT/devices/$DEVICE"
[ -f "$DEVDIR/device.env" ] || { echo "ERROR: missing device profile: $DEVDIR/device.env" >&2; exit 2; }
sh "$COM/check-device.sh" "$DEVDIR/device.env"
# shellcheck source=/dev/null
. "$DEVDIR/device.env"

case "$DISTRO" in
    plasma-mobile)
        BINS="$ROOT/out/plasma-mobile/bins"
        VIRTIO_SO=""
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=plasma-mobile
ONEOS_DE=kde
ONEOS_PLASMA_MOBILE=1
ONEOS_LIBDIR=/usr/lib
ONEOS_MAXFR=120
ONEOS_NEED_SYNCFD_SHIM=0"
        ;;
    omarchy)
        BINS="$ROOT/out/omarchy/bins"
        VIRTIO_SO=""
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=omarchy
ONEOS_DE=omarchy
ONEOS_LIBDIR=/usr/lib
ONEOS_MAXFR=90
ONEOS_NEED_SYNCFD_SHIM=0"
        ;;
    arch)
        BINS="$ROOT/out/arch/bins"
        VIRTIO_SO=""
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=arch
ONEOS_LIBDIR=/usr/lib
ONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
ONEOS_MAXFR=90
ONEOS_NEED_SYNCFD_SHIM=0"
        ;;
    debian)
        BINS="$ROOT/out/debian/bins"
        VIRTIO_SO="$ROOT/out/debian-mesa-guest/libvulkan_virtio.so"
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=debian
ONEOS_LIBDIR=/usr/lib/aarch64-linux-gnu
ONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json
ONEOS_MAXFR=range
ONEOS_NEED_SYNCFD_SHIM=1"
        ;;
    ubuntu)
        BINS="$ROOT/out/ubuntu/bins"
        VIRTIO_SO="$ROOT/out/mesa-guest/libvulkan_virtio.so"
        USE_MESA25=1
        DISTRO_ENV="ONEOS_DISTRO=ubuntu
ONEOS_LIBDIR=/usr/lib/aarch64-linux-gnu
ONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json
ONEOS_MAXFR=zero
ONEOS_NEED_SYNCFD_SHIM=1"
        ;;
    *) echo "ERROR: unknown distro: $DISTRO" >&2; exit 2 ;;
esac

HOST_OUT="$ROOT/out/host-bins"
sh "$COM/stamp-bins.sh" verify "$BINS"
sh "$COM/stamp-bins.sh" verify "$HOST_OUT"

find_host_bin() {
    name=$1; legacy=$2
    if [ -f "$HOST_OUT/$name" ]; then
        printf '%s\n' "$HOST_OUT/$name"
    elif [ -f "$legacy" ]; then
        printf '%s\n' "$legacy"
    else
        echo "ERROR: missing prebuilt host binary '$name' — run: sh linux/common/build-host-bins.sh" >&2
        return 1
    fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/stage"
LSTAGE="$STAGE/linux"
mkdir -p "$STAGE" "$LSTAGE" "$LSTAGE/lib" "$LSTAGE/groups"

# 1. Switcher scripts & helpers (top-level /data/local/tmp/oneos/)
cp -f "$ROOT"/switcher/assets/*.sh "$STAGE/"
HELPERS="OneOSBootStatus.dex oneos_boot_icon.png zygote_exec OneOSEdmStub.dex oneos_btaudio OneOSOverlayDimen.dex"
for h in $HELPERS; do
    cp -f "$ROOT/switcher/assets/$h" "$STAGE/"
done
for ov in services_patched.jar guards.txt; do
    [ -f "$DEVDIR/overlays/$ov" ] && cp -f "$DEVDIR/overlays/$ov" "$STAGE/"
done
chmod 755 "$STAGE"/*.sh "$STAGE/zygote_exec" "$STAGE/oneos_btaudio"
chmod 644 "$STAGE/OneOSBootStatus.dex" "$STAGE/oneos_boot_icon.png" \
          "$STAGE/OneOSEdmStub.dex" "$STAGE/OneOSOverlayDimen.dex"
for ov in services_patched.jar guards.txt; do
    [ -f "$STAGE/$ov" ] && chmod 644 "$STAGE/$ov"
done

# 2. Core linux/common scripts & guest binaries
cp -f "$COM/guest_prepare.sh" "$COM/guest_start.sh" "$COM/persist-reset.sh" "$STAGE/"
chmod 755 "$STAGE/guest_prepare.sh" "$STAGE/guest_start.sh" "$STAGE/persist-reset.sh"

cp -f "$COM/session-inner.sh" "$ROOT/linux/display/display.sh" "$LSTAGE/"
cp -f "$DEVDIR/device.env" "$LSTAGE/device.env"
printf '%s\n' "$DISTRO_ENV" > "$LSTAGE/distro.env"
[ -f "$BINS/BUILD.stamp" ] && cp -f "$BINS/BUILD.stamp" "$LSTAGE/BUILD.stamp"

for b in keys pend capture inputd wlhost oneos-privd oneos-privc; do
    [ -f "$BINS/$b" ] && cp -f "$BINS/$b" "$LSTAGE/$b" && chmod 755 "$LSTAGE/$b"
done
for l in x400_kwin_input.so x400_wlr_rgba.so drm_filter_virtual.so libv4l2_msm_vidc.so; do
    [ -f "$BINS/$l" ] && cp -f "$BINS/$l" "$LSTAGE/$l" && chmod 644 "$LSTAGE/$l"
done
if [ -f "$HOST_OUT/x400-loopdio" ]; then
    cp -f "$HOST_OUT/x400-loopdio" "$LSTAGE/x400-loopdio" && chmod 755 "$LSTAGE/x400-loopdio"
elif [ -f "$ROOT/out/display/x400-loopdio" ]; then
    cp -f "$ROOT/out/display/x400-loopdio" "$LSTAGE/x400-loopdio" && chmod 755 "$LSTAGE/x400-loopdio"
fi
[ -f "$ROOT/out/display/x400-display.dex" ] && cp -f "$ROOT/out/display/x400-display.dex" "$LSTAGE/" && chmod 644 "$LSTAGE/x400-display.dex"
[ -f "$ROOT/out/display/libx400display.so" ] && cp -f "$ROOT/out/display/libx400display.so" "$LSTAGE/" && chmod 644 "$LSTAGE/libx400display.so"
chmod 755 "$LSTAGE/session-inner.sh" "$LSTAGE/display.sh"
chmod 644 "$LSTAGE/device.env" "$LSTAGE/distro.env" "$LSTAGE/BUILD.stamp"

# 3. Session modules + QML patches
if [ -d "$ROOT/linux/session" ]; then
    mkdir -p "$LSTAGE/session"
    tar -C "$ROOT/linux/session" --exclude='__pycache__' -cf - . | tar -C "$LSTAGE/session" -xf -
    chmod -R a+rX "$LSTAGE/session"
fi

# 4. Vulkan layer + optional syncfd shim
cp -f "$BINS/libVkLayer_x400_drmid.so" "$BINS/VkLayer_x400_drmid.json" "$LSTAGE/lib/"
[ -f "$BINS/libx400_syncfd.so" ] && cp -f "$BINS/libx400_syncfd.so" "$LSTAGE/lib/"
chmod 644 "$LSTAGE/lib"/*

# 5. Optional Turnip KGSL Vulkan driver
if [ "${GPU_BACKEND:-}" = turnip ] && [ -f "$ROOT/out/turnip/install/opt/turnip/lib/libvulkan_freedreno.so" ]; then
    mkdir -p "$LSTAGE/turnip"
    tar -C "$ROOT/out/turnip/install/opt/turnip" -cf - . | tar -C "$LSTAGE/turnip" -xf -
    chmod -R a+rX "$LSTAGE/turnip"
fi

# 6. Optional patched VPU FFmpeg (Qualcomm msm_vidc)
VPU_FFMPEG="$ROOT/out/$DISTRO/ffmpeg-v4l2/usr"
if [ -d "$VPU_FFMPEG/lib" ] && ls "$VPU_FFMPEG/lib"/libavcodec.so.* >/dev/null 2>&1; then
    mkdir -p "$LSTAGE/vpu-ffmpeg"
    tar -C "$VPU_FFMPEG" -cf - lib bin | tar -C "$LSTAGE/vpu-ffmpeg" -xf -
    chmod -R a+rX "$LSTAGE/vpu-ffmpeg"
fi

# 7. Optional OneOS native libcamera pipeline handler
ONEOS_LIBCAM="$ROOT/out/$DISTRO/libcamera/usr"
if [ -d "$ONEOS_LIBCAM/lib" ] && ls "$ONEOS_LIBCAM/lib"/libcamera.so.* >/dev/null 2>&1; then
    mkdir -p "$LSTAGE/libcamera"
    tar -C "$ONEOS_LIBCAM" -cf - lib | tar -C "$LSTAGE/libcamera" -xf -
    chmod -R a+rX "$LSTAGE/libcamera"
fi

# 8. Hardware groups (exact same merge as deploy.sh)
for gn in audio camera input radio sensors shortcuts user; do
    gt="$LSTAGE/groups/$gn"
    mkdir -p "$gt"
    [ -d "$ROOT/linux/services/$gn/stage" ] && cp -a "$ROOT/linux/services/$gn/stage/." "$gt/"
    [ -d "$DEVDIR/$gn/stage" ] && cp -a "$DEVDIR/$gn/stage/." "$gt/"
    case "$gn" in
        audio)
            [ -f "$BINS/x400-pwbridge" ] && cp -f "$BINS/x400-pwbridge" "$gt/"
            cp -f "$(find_host_bin x400-audiod "$ROOT/linux/services/audio/out-android/x400-audiod")" "$gt/"
            ;;
        camera)
            for cb in x400-camd fakesvc sensormgr; do
                cp -f "$(find_host_bin "$cb" "$ROOT/out/camera/$cb")" "$gt/"
            done
            [ -f "$BINS/x400-camsrc" ] && cp -f "$BINS/x400-camsrc" "$gt/"
            ;;
        input)
            rm -f "$gt/keys"
            ;;
        radio)
            if [ -f "$BINS/bthci-pty" ]; then
                cp -f "$BINS/bthci-pty" "$gt/"
            elif [ -f "$ROOT/out/bluetooth/bthci-pty" ]; then
                cp -f "$ROOT/out/bluetooth/bthci-pty" "$gt/"
            fi
            cp -f "$(find_host_bin oneos_bthci "$ROOT/out/bluetooth/oneos_bthci")" "$gt/"
            if [ -f "$ROOT/linux/cellular/build.sh" ]; then
                cp -f "$(find_host_bin oneos_ril "$ROOT/out/cellular/oneos_ril")" "$gt/"
            fi
            [ -f "$BINS/oneos-mm" ] && cp -f "$BINS/oneos-mm" "$gt/"
            ;;
        sensors)
            [ -f "$BINS/x400-sensord" ] && cp -f "$BINS/x400-sensord" "$gt/"
            [ -f "$BINS/oneos-hwd" ] && cp -f "$BINS/oneos-hwd" "$gt/"
            [ -f "$BINS/pam_oneos.so" ] && cp -f "$BINS/pam_oneos.so" "$gt/"
            if [ -f "$gt/host.sh" ] && [ -f "$ROOT/linux/hw/build.sh" ]; then
                cp -f "$(find_host_bin oneos_hw "$ROOT/out/hw/oneos_hw")" "$gt/"
            fi
            ;;
        user)
            cp -f "$COM/user-setup.sh" "$gt/setup.sh"
            chmod 755 "$gt/setup.sh"
            ;;
    esac
    find "$gt" -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
    find "$gt" -name '*.pyc' -delete 2>/dev/null || true
    chmod -R a+rX "$gt"
done

GIT_REV=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
BUILT_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$LSTAGE/stage.manifest" <<EOF
device=$DEVICE
distro=$DISTRO
git_rev=$GIT_REV
built_utc=$BUILT_UTC
EOF
chmod 644 "$LSTAGE/stage.manifest"

mkdir -p "$(dirname "$OUTPUT")"
tar -C "$STAGE" --numeric-owner --owner=0 --group=0 -czf "$OUTPUT" .
sha256sum "$OUTPUT" > "$OUTPUT.sha256"
echo "== Packed stage bundle: $OUTPUT ($(du -h "$OUTPUT" | cut -f1), git=$GIT_REV)"
cat "$OUTPUT.sha256"
