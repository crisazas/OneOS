#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux (multi-device, multi-distro): deploys OneOS + linux/common scripts + device profile + distro image/binaries.
# Usage:
#   sh linux/common/deploy.sh [--device <id>] [--distro] <ubuntu|debian|arch|omarchy|plasma-mobile> [--scripts-only] [--allow-unstamped] [--build-host]
# Examples:
#   sh linux/common/deploy.sh --device s25 --distro plasma-mobile
#   sh linux/common/deploy.sh --device x400 --distro omarchy --scripts-only
set -eu
DEVICE="${ONEOS_DEVICE:-x400}"
DISTRO=""
SCRIPTS_ONLY=0
ALLOW_UNSTAMPED="${ONEOS_ALLOW_UNSTAMPED:-0}"
BUILD_HOST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --device) DEVICE=${2:-}; shift 2 ;;
        --distro) DISTRO=${2:-}; shift 2 ;;
        --scripts-only) SCRIPTS_ONLY=1; shift ;;
        --allow-unstamped) ALLOW_UNSTAMPED=1; shift ;;
        --build-host) BUILD_HOST=1; shift ;;
        -h|--help)
            echo "usage: $0 [--device <id>] [--distro] <ubuntu|debian|arch|omarchy|plasma-mobile> [--scripts-only] [--allow-unstamped] [--build-host]" >&2
            exit 0 ;;
        *)
            if [ -z "$DISTRO" ]; then DISTRO="$1"; else echo "unknown arg: $1" >&2; exit 2; fi
            shift ;;
    esac
done
[ -n "$DISTRO" ] || { echo "usage: $0 [--device <id>] <ubuntu|debian|arch|omarchy|plasma-mobile> [--scripts-only] [--build-host]" >&2; exit 2; }

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
COM="$ROOT/linux/common"
DEVDIR="$ROOT/devices/$DEVICE"
[ -f "$DEVDIR/device.env" ] || { echo "missing device profile: $DEVDIR/device.env" >&2; exit 2; }
sh "$COM/check-device.sh" "$DEVDIR/device.env"
. "$DEVDIR/device.env"
STAGE=/data/local/tmp/oneos
LSTAGE="$STAGE/linux"
SERIAL="${ANDROID_SERIAL:-$(adb get-serialno 2>/dev/null)}"
export ANDROID_SERIAL="$SERIAL"
adb_() { adb -s "$SERIAL" "$@"; }
# Pass commands over stdin to `su -c sh` so single/double quotes inside commands never break quoting
su_() { printf '%s\n' "$*" | adb_ shell su -c sh; }

# Pick image (prefers EROFS if present, falls back to ext4) and distro profile.
# ONEOS_MAXFR (legacy X400_MAXFR) controls the PipeWire screencast maxFramerate offer in capture.c (wlhost/virtual backend):
#   zero  - offer 0/1 to disable KWin 6.6+ scheduleRecord frame deferral (Ubuntu)
#   range - offer 1/1..1000/1 to overlap KWin 6.3's negotiated range (Debian 13)
#   omit  - omit maxFramerate from the PipeWire stream offer
#   <N>   - cap screencast framerate to N fps (e.g. 90, 120; ignored on direct DRM/KMS)
case "$DISTRO" in
    ubuntu)
        IMG="$ROOT/out/ubuntu-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/rootfs-plasma.ext4"
        BINS="$ROOT/out/ubuntu/bins"
        VIRTIO_SO="$ROOT/out/mesa-guest/libvulkan_virtio.so"
        USE_MESA25=1
        DISTRO_ENV="ONEOS_DISTRO=ubuntu
ONEOS_LIBDIR=/usr/lib/aarch64-linux-gnu
ONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json
ONEOS_MAXFR=zero
ONEOS_NEED_SYNCFD_SHIM=1"
        ;;
    debian)
        IMG="$ROOT/out/debian-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/debian-rootfs.ext4"
        BINS="$ROOT/out/debian/bins"
        VIRTIO_SO="$ROOT/out/debian-mesa-guest/libvulkan_virtio.so"
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=debian
ONEOS_LIBDIR=/usr/lib/aarch64-linux-gnu
ONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json
ONEOS_MAXFR=range
ONEOS_NEED_SYNCFD_SHIM=1"
        ;;
    arch)
        IMG="$ROOT/out/arch-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/arch-rootfs.ext4"
        BINS="$ROOT/out/arch/bins"
        VIRTIO_SO=""   # Arch mesa-x400 builds patched libvulkan_virtio.so directly inside the image
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=arch
ONEOS_LIBDIR=/usr/lib
ONEOS_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
ONEOS_MAXFR=90
ONEOS_NEED_SYNCFD_SHIM=0"
        ;;
    omarchy)
        IMG="$ROOT/out/omarchy-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/omarchy-rootfs.ext4"
        BINS="$ROOT/out/omarchy/bins"
        VIRTIO_SO=""
        USE_MESA25=0
        DISTRO_ENV="ONEOS_DISTRO=omarchy
ONEOS_DE=omarchy
ONEOS_LIBDIR=/usr/lib
ONEOS_MAXFR=90
ONEOS_NEED_SYNCFD_SHIM=0"
        ;;
    plasma-mobile)
        IMG="$ROOT/out/plasma-mobile-rootfs.ext4"; [ -f "$IMG" ] || IMG="$ROOT/out/plasma-mobile-rootfs.erofs"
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
    *) echo "unknown distro: $DISTRO" >&2; exit 2 ;;
esac

VT=${ONEOS_VT:-${X400_VT:-$ROOT/out/venus-build-import/virgl_test_server}}
[ -f "$VT" ] || VT="$ROOT/out/venus-build/virgl_test_server"
REQ_BINS="$BINS/keys $BINS/pend $BINS/x400_kwin_input.so $BINS/libVkLayer_x400_drmid.so $BINS/VkLayer_x400_drmid.json"
if [ "$DISTRO" = omarchy ]; then
    REQ_BINS="$REQ_BINS $BINS/wlhost"
elif [ "${DISPLAY_BACKEND:-wlhost}" != drm ]; then
    REQ_BINS="$REQ_BINS $BINS/capture $BINS/inputd"
fi
REQ_HOST=""
if [ "${DISPLAY_BACKEND:-wlhost}" != drm ]; then
    REQ_HOST="$REQ_HOST $ROOT/out/display/x400-display.dex $ROOT/out/display/libx400display.so"
fi
if [ "${GPU_BACKEND:-venus}" != turnip ] && [ "${GPU_BACKEND:-venus}" != hybris ] && [ "${GPU_BACKEND:-venus}" != hybris-mali ] && [ "${GPU_BACKEND:-venus}" != hybris-adreno ]; then
    REQ_HOST="$REQ_HOST $VT"
fi
for f in $REQ_HOST $REQ_BINS; do
    [ -f "$f" ] || { echo "missing $f (run build scripts first)" >&2; exit 1; }
done

# Verify build stamp for guest binaries so stale/unreproducible artifacts are caught before flashing
STAMP_FILE="$BINS/BUILD.stamp"
if [ -f "$STAMP_FILE" ]; then
    echo "verifying binary build stamp ($STAMP_FILE) ..."
    (cd "$BINS" && grep -E '^[0-9a-f]{64}  ' BUILD.stamp | sha256sum -c --quiet -) || {
        echo "ERROR: $STAMP_FILE checksum mismatch — rebuild with: sh linux/common/build-guest-bins.sh $DISTRO" >&2
        exit 1
    }
    stamp_rev=$(sed -n 's/^git_rev=//p' "$STAMP_FILE" | head -n 1)
    head_rev=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
    if [ -n "$stamp_rev" ] && [ "$stamp_rev" != "$head_rev" ]; then
        echo "WARNING: $BINS built at git rev $stamp_rev (current HEAD is $head_rev)" >&2
    fi
elif [ "$ALLOW_UNSTAMPED" = 1 ]; then
    echo "WARNING: $STAMP_FILE missing (continuing because --allow-unstamped was passed)" >&2
else
    echo "WARNING: $STAMP_FILE missing — run 'sh linux/common/build-guest-bins.sh $DISTRO' to stamp artifacts (or pass --allow-unstamped)" >&2
fi

# Optional explicit host-daemon build step (disabled by default so deploy stays pure/reproducible)
if [ "$BUILD_HOST" = 1 ]; then
    echo "building Android host daemons (--build-host) ..."
    sh "$COM/build-host-bins.sh"
fi

HOST_OUT="$ROOT/out/host-bins"
if [ -f "$HOST_OUT/BUILD.stamp" ]; then
    echo "verifying host binary build stamp ($HOST_OUT/BUILD.stamp) ..."
    sh "$COM/stamp-bins.sh" verify "$HOST_OUT" || {
        echo "ERROR: $HOST_OUT/BUILD.stamp checksum mismatch — rebuild with: sh linux/common/build-host-bins.sh" >&2
        exit 1
    }
fi

# Helper: locate a prebuilt host binary (prefers stamped out/host-bins/, falls back to legacy service output)
find_host_bin() {
    name=$1; legacy=$2; src=$3
    bin=""
    if [ -f "$HOST_OUT/$name" ]; then
        bin="$HOST_OUT/$name"
    elif [ -f "$legacy" ]; then
        bin="$legacy"
    fi
    if [ -z "$bin" ]; then
        echo "ERROR: missing prebuilt host binary '$name' — build it first with: sh linux/common/build-host-bins.sh (or pass --build-host)" >&2
        return 1
    fi
    if [ -n "$src" ] && [ -f "$src" ]; then
        src_mt=$(stat -c %Y "$src" 2>/dev/null || echo 0)
        bin_mt=$(stat -c %Y "$bin" 2>/dev/null || echo 0)
        if [ "$src_mt" -gt "$bin_mt" ]; then
            echo "WARNING: $name is older than $src — rebuild with: sh linux/common/build-host-bins.sh" >&2
        fi
    fi
    printf '%s\n' "$bin"
}

[ "$(su_ id -u | tr -d '\r')" = 0 ] || { echo "no root on the device" >&2; exit 1; }
DEV_BB=$(su_ 'for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox /system/bin/busybox /vendor/bin/busybox; do [ -x "$c" ] && { echo "$c"; exit 0; }; done; command -v busybox 2>/dev/null || true' | tr -d '\r')
if [ -n "$DEV_BB" ]; then
    DEV_TAR="$DEV_BB tar"
else
    DEV_TAR="tar"
fi
su_ "grep -q ' $STAGE/rootfs ' /proc/mounts && echo mounted" | grep -q mounted && { echo "a session is mounted ($STAGE/rootfs); return to One UI first" >&2; exit 1; }

HELPERS="OneOSBootStatus.dex oneos_boot_icon.png zygote_exec OneOSEdmStub.dex oneos_btaudio OneOSOverlayDimen.dex"
OI=/data/local/tmp/oneos_incoming
adb_ shell "rm -rf $OI && mkdir -p $OI"
adb_ push "$ROOT"/switcher/assets/*.sh "$OI/" >/dev/null
for h in $HELPERS; do
    adb_ push "$ROOT/switcher/assets/$h" "$OI/" >/dev/null
done
for ov in services_patched.jar guards.txt; do
    [ -f "$DEVDIR/overlays/$ov" ] && adb_ push "$DEVDIR/overlays/$ov" "$OI/" >/dev/null
done
su_ "mkdir -p $STAGE && chown 0:0 $STAGE && chmod 755 $STAGE && cp -f $OI/* $STAGE/ && chmod 755 $STAGE/*.sh $STAGE/zygote_exec $STAGE/oneos_btaudio && \
     chmod 644 $STAGE/OneOSBootStatus.dex $STAGE/oneos_boot_icon.png $STAGE/OneOSEdmStub.dex $STAGE/OneOSOverlayDimen.dex && \
     for ov in services_patched.jar guards.txt; do [ -f $STAGE/\$ov ] && chmod 644 $STAGE/\$ov || true; done && \
     chown -R 0:0 $STAGE && rm -rf $OI"

if [ "$SCRIPTS_ONLY" = 0 ]; then
    [ -f "$IMG" ] || { echo "missing $IMG" >&2; exit 1; }
    want_sha=$(sha256sum "$IMG" | cut -d' ' -f1)
    want_sz=$(stat -c %s "$IMG")
    have_sz=$(su_ "stat -c %s $STAGE/system.raw 2>/dev/null" | tr -d '\r')
    have_sha=$(su_ "cat $STAGE/rootfs.id 2>/dev/null" | tr -d '\r')
    if [ "$have_sz" != "$want_sz" ] || [ "$have_sha" != "$want_sha" ]; then
        echo "pushing $IMG ($(du -h "$IMG" | cut -f1)) ..."
        adb_ push "$IMG" /data/local/tmp/x400-system.raw.tmp >/dev/null
        su_ "mv -f /data/local/tmp/x400-system.raw.tmp $STAGE/system.raw && chown 0:0 $STAGE/system.raw && chmod 644 $STAGE/system.raw"
    fi
    got=$(su_ "sha256sum $STAGE/system.raw" | cut -d' ' -f1 | tr -d '\r')
    [ "$got" = "$want_sha" ] || { echo "system.raw checksum mismatch on the tablet" >&2; exit 1; }
    su_ "echo $got > $STAGE/rootfs.id && chmod 644 $STAGE/rootfs.id"
    su_ "echo $DISTRO > $STAGE/rootfs.distro && chmod 644 $STAGE/rootfs.distro"
    echo "system.raw verified ($DISTRO, $got)"
fi

INC=/data/local/tmp/linux_incoming
adb_ shell "rm -rf $INC && mkdir -p $INC"
TMPENV=$(mktemp)
printf '%s\n' "$DISTRO_ENV" > "$TMPENV"
adb_ push "$COM/guest_prepare.sh" "$COM/guest_start.sh" "$COM/persist-reset.sh" \
         "$COM/session-inner.sh" "$DEVDIR/device.env" \
         "$ROOT/linux/display/display.sh" "$BINS/keys" "$BINS/pend" \
         "$BINS/x400_kwin_input.so" "$INC/" >/dev/null
[ -f "$ROOT/out/display/x400-display.dex" ] && adb_ push "$ROOT/out/display/x400-display.dex" "$INC/" >/dev/null
[ -f "$ROOT/out/display/libx400display.so" ] && adb_ push "$ROOT/out/display/libx400display.so" "$INC/" >/dev/null
for optb in capture inputd wlhost oneos-privd oneos-privc x400_wlr_rgba.so drm_filter_virtual.so libv4l2_msm_vidc.so; do
    [ -f "$BINS/$optb" ] && adb_ push "$BINS/$optb" "$INC/$optb" >/dev/null
done
adb_ push "$TMPENV" "$INC/distro.env" >/dev/null
rm -f "$TMPENV"
[ -f "$VT" ] && adb_ push "$VT" "$INC/x400vt" >/dev/null
[ -f "$ROOT/out/display/x400-loopdio" ] && adb_ push "$ROOT/out/display/x400-loopdio" "$INC/x400-loopdio" >/dev/null
[ "$DISTRO" = debian ] && [ -f "$ROOT/out/debian-shims/x400_kwin_hz.so" ] && adb_ push "$ROOT/out/debian-shims/x400_kwin_hz.so" "$INC/" >/dev/null
[ -f "$STAMP_FILE" ] && adb_ push "$STAMP_FILE" "$INC/BUILD.stamp" >/dev/null

# Preserve user-toggled flags from legacy $STAGE/x400 if migrating in-place.
# Explicit allowlists ensure only intended scripts/binaries become executable in $LSTAGE.
su_ "mkdir -p $LSTAGE $LSTAGE/lib && \
     if [ -d $STAGE/x400 ] && [ ! -L $STAGE/x400 ]; then \
         for mk in direct-rw de kwin-perf kwin-gdb debug eds no-pen-tablet plasma-mobile; do \
             [ -e $STAGE/x400/\$mk ] && [ ! -e $LSTAGE/\$mk ] && cp -a $STAGE/x400/\$mk $LSTAGE/\$mk || true; \
         done; \
     fi && \
     cp -f $INC/guest_prepare.sh $INC/guest_start.sh $INC/persist-reset.sh $STAGE/ && \
     chmod 755 $STAGE/guest_prepare.sh $STAGE/guest_start.sh $STAGE/persist-reset.sh && \
     rm -f $LSTAGE/libvulkan_virtio.so $LSTAGE/libgallium.so $LSTAGE/screencast.so $LSTAGE/x400_kwin_hz.so && \
     for f in session-inner.sh display.sh keys pend capture inputd wlhost x400vt x400-loopdio oneos-privd oneos-privc; do \
         [ -f $INC/\$f ] && cp -f $INC/\$f $LSTAGE/\$f && chmod 755 $LSTAGE/\$f || true; \
     done && \
     for f in x400_kwin_input.so x400_kwin_hz.so x400_wlr_rgba.so drm_filter_virtual.so libv4l2_msm_vidc.so libx400display.so x400-display.dex distro.env device.env BUILD.stamp; do \
         [ -f $INC/\$f ] && cp -f $INC/\$f $LSTAGE/\$f && chmod 644 $LSTAGE/\$f || true; \
     done && \
     chown -R 0:0 $LSTAGE && rm -rf $INC"

# Modular session modules + versioned QML patches (linux/session/ -> $LSTAGE/session/)
if [ -d "$ROOT/linux/session" ]; then
    tar -C "$ROOT/linux/session" --exclude='__pycache__' -cf /tmp/linux-session.tar .
    adb_ push /tmp/linux-session.tar /data/local/tmp/linux-session.tar >/dev/null
    rm -f /tmp/linux-session.tar
    su_ "rm -rf $LSTAGE/session && mkdir -p $LSTAGE/session && $DEV_TAR -C $LSTAGE/session -xf /data/local/tmp/linux-session.tar && rm -f /data/local/tmp/linux-session.tar && chown -R 0:0 $LSTAGE/session && chmod -R a+rX $LSTAGE/session"
    echo "session modules staged ($LSTAGE/session)"
fi

# Vulkan layer + optional syncfd shim
adb_ push "$BINS/libVkLayer_x400_drmid.so" "$BINS/VkLayer_x400_drmid.json" /data/local/tmp/ >/dev/null
[ -f "$BINS/libx400_syncfd.so" ] && adb_ push "$BINS/libx400_syncfd.so" /data/local/tmp/ >/dev/null
su_ "cd /data/local/tmp && mv -f libVkLayer_x400_drmid.so VkLayer_x400_drmid.json $LSTAGE/lib/ && [ -f libx400_syncfd.so ] && mv -f libx400_syncfd.so $LSTAGE/lib/ || true; chmod 644 $LSTAGE/lib/* && chown -R 0:0 $LSTAGE/lib"

# Optional patched libvulkan_virtio override (Ubuntu/Debian)
if [ -n "$VIRTIO_SO" ] && [ -f "$VIRTIO_SO" ]; then
    adb_ push "$VIRTIO_SO" /data/local/tmp/x400-virtio.tmp >/dev/null
    su_ "mv -f /data/local/tmp/x400-virtio.tmp $LSTAGE/libvulkan_virtio.so && chmod 644 $LSTAGE/libvulkan_virtio.so && chcon u:object_r:apex_data_file:s0 $LSTAGE/libvulkan_virtio.so 2>/dev/null; chown 0:0 $LSTAGE/libvulkan_virtio.so"
fi

# Optional Mesa 25 sidecar (Ubuntu only)
if [ "$USE_MESA25" = 1 ] && [ -d "$ROOT/out/mesa25/root" ]; then
    tar -C "$ROOT/out/mesa25/root" -cf /tmp/x400-mesa25.tar .
    adb_ push /tmp/x400-mesa25.tar /data/local/tmp/x400-mesa25.tar >/dev/null
    rm -f /tmp/x400-mesa25.tar
    su_ "rm -rf $LSTAGE/mesa25 && mkdir -p $LSTAGE/mesa25 && $DEV_TAR -C $LSTAGE/mesa25 -xf /data/local/tmp/x400-mesa25.tar && rm -f /data/local/tmp/x400-mesa25.tar && chown -R 0:0 $LSTAGE/mesa25"
else
    su_ "rm -rf $LSTAGE/mesa25"
fi

# Optional native Turnip KGSL Vulkan stack (Qualcomm Adreno)
if [ "${GPU_BACKEND:-}" = turnip ] && [ -f "$ROOT/out/turnip/install/opt/turnip/lib/libvulkan_freedreno.so" ]; then
    tar -C "$ROOT/out/turnip/install/opt/turnip" -cf /tmp/linux-turnip.tar .
    adb_ push /tmp/linux-turnip.tar /data/local/tmp/linux-turnip.tar >/dev/null
    rm -f /tmp/linux-turnip.tar
    su_ "rm -rf $LSTAGE/turnip && mkdir -p $LSTAGE/turnip && $DEV_TAR -C $LSTAGE/turnip -xf /data/local/tmp/linux-turnip.tar && rm -f /data/local/tmp/linux-turnip.tar && chown -R 0:0 $LSTAGE/turnip && chmod -R a+rX $LSTAGE/turnip"
    echo "Mesa Turnip KGSL Vulkan stack staged ($DEVICE)"
else
    su_ "rm -rf $LSTAGE/turnip"
fi

# Optional patched FFmpeg V4L2-M2M DRM_PRIME + AV1 libraries (Qualcomm msm_vidc hardware VPU)
VPU_FFMPEG="$ROOT/out/$DISTRO/ffmpeg-v4l2/usr"
if [ -d "$VPU_FFMPEG/lib" ] && ls "$VPU_FFMPEG/lib"/libavcodec.so.* >/dev/null 2>&1; then
    tar -C "$VPU_FFMPEG" -cf /tmp/linux-vpu-ffmpeg.tar lib bin
    adb_ push /tmp/linux-vpu-ffmpeg.tar /data/local/tmp/linux-vpu-ffmpeg.tar >/dev/null
    rm -f /tmp/linux-vpu-ffmpeg.tar
    su_ "rm -rf $LSTAGE/vpu-ffmpeg && mkdir -p $LSTAGE/vpu-ffmpeg && $DEV_TAR -C $LSTAGE/vpu-ffmpeg -xf /data/local/tmp/linux-vpu-ffmpeg.tar && rm -f /data/local/tmp/linux-vpu-ffmpeg.tar && chown -R 0:0 $LSTAGE/vpu-ffmpeg && chmod -R a+rX $LSTAGE/vpu-ffmpeg"
    echo "Patched VPU FFmpeg (V4L2-M2M DRM_PRIME + AV1) staged ($DISTRO)"
else
    su_ "rm -rf $LSTAGE/vpu-ffmpeg"
fi

# Optional OneOS native libcamera pipeline handler (enables plasma-camera & libcamera apps over x400-camd)
ONEOS_LIBCAM="$ROOT/out/$DISTRO/libcamera/usr"
if [ -d "$ONEOS_LIBCAM/lib" ] && ls "$ONEOS_LIBCAM/lib"/libcamera.so.* >/dev/null 2>&1; then
    tar -C "$ONEOS_LIBCAM" -cf /tmp/linux-libcamera.tar lib
    adb_ push /tmp/linux-libcamera.tar /data/local/tmp/linux-libcamera.tar >/dev/null
    rm -f /tmp/linux-libcamera.tar
    su_ "rm -rf $LSTAGE/libcamera && mkdir -p $LSTAGE/libcamera && $DEV_TAR -C $LSTAGE/libcamera -xf /data/local/tmp/linux-libcamera.tar && rm -f /data/local/tmp/linux-libcamera.tar && chown -R 0:0 $LSTAGE/libcamera && chmod -R a+rX $LSTAGE/libcamera"
    echo "OneOS native libcamera (oneos pipeline handler) staged ($DISTRO)"
else
    su_ "rm -rf $LSTAGE/libcamera"
fi

# Optional native libhybris stack (Arch / Omarchy on non-Turnip devices)
if [ "${GPU_BACKEND:-}" != turnip ] && { [ "$DISTRO" = arch ] || [ "$DISTRO" = omarchy ]; } && [ -f "$ROOT/out/hybris/install/opt/hybris/lib/libEGL_libhybris.so.0" ]; then
    tar -C "$ROOT/out/hybris/install/opt/hybris" --exclude='*.c' --exclude='*.sh' --exclude='gdb.cmd' --exclude='*.py' -cf /tmp/x400-hybris.tar .
    adb_ push /tmp/x400-hybris.tar /data/local/tmp/x400-hybris.tar >/dev/null
    rm -f /tmp/x400-hybris.tar
    su_ "rm -rf $LSTAGE/hybris && mkdir -p $LSTAGE/hybris && $DEV_TAR -C $LSTAGE/hybris -xf /data/local/tmp/x400-hybris.tar && rm -f /data/local/tmp/x400-hybris.tar && chown -R 0:0 $LSTAGE/hybris && chmod -R a+rX $LSTAGE/hybris"
    echo "libhybris native stack staged ($GPU_BACKEND)"
else
    su_ "rm -rf $LSTAGE/hybris"
fi

# Hardware groups: merge shared linux/services/<group>/stage + device overrides devices/<id>/<group>/stage + prebuilt binaries
for gn in audio camera input radio sensors shortcuts user; do
    gt=$(mktemp -d)
    [ -d "$ROOT/linux/services/$gn/stage" ] && cp -a "$ROOT/linux/services/$gn/stage/." "$gt/"
    [ -d "$DEVDIR/$gn/stage" ] && cp -a "$DEVDIR/$gn/stage/." "$gt/"
    case "$gn" in
        audio)
            [ -f "$BINS/x400-pwbridge" ] && cp -f "$BINS/x400-pwbridge" "$gt/"
            hb=$(find_host_bin x400-audiod "$ROOT/linux/services/audio/out-android/x400-audiod" "$ROOT/linux/services/audio/x400-audiod.c")
            cp -f "$hb" "$gt/"
            ;;
        camera)
            for cb_spec in \
                "x400-camd:$ROOT/out/camera/x400-camd:$ROOT/linux/services/camera/camd.c" \
                "fakesvc:$ROOT/out/camera/fakesvc:$ROOT/linux/services/camera/probe/fakesvc.c" \
                "sensormgr:$ROOT/out/camera/sensormgr:$ROOT/linux/services/camera/probe/sensormgr.cpp"; do
                cb_name=${cb_spec%%:*}
                cb_rest=${cb_spec#*:}
                cb_leg=${cb_rest%%:*}
                cb_src=${cb_rest#*:}
                hb=$(find_host_bin "$cb_name" "$cb_leg" "$cb_src")
                cp -f "$hb" "$gt/"
            done
            [ -f "$BINS/x400-camsrc" ] && cp -f "$BINS/x400-camsrc" "$gt/"
            ;;
        radio)
            if [ -f "$BINS/bthci-pty" ]; then
                cp -f "$BINS/bthci-pty" "$gt/"
            elif [ -f "$ROOT/out/bluetooth/bthci-pty" ]; then
                cp -f "$ROOT/out/bluetooth/bthci-pty" "$gt/"
            fi
            hb=$(find_host_bin oneos_bthci "$ROOT/out/bluetooth/oneos_bthci" "$ROOT/linux/bluetooth/oneos_bthci.cpp")
            cp -f "$hb" "$gt/"
            if [ -f "$ROOT/linux/cellular/build.sh" ]; then
                hb=$(find_host_bin oneos_ril "$ROOT/out/cellular/oneos_ril" "$ROOT/linux/cellular/oneos_ril.cpp")
                cp -f "$hb" "$gt/"
            fi
            [ -f "$BINS/oneos-mm" ] && cp -f "$BINS/oneos-mm" "$gt/"
            ;;
        sensors)
            [ -f "$BINS/x400-sensord" ] && cp -f "$BINS/x400-sensord" "$gt/"
            [ -f "$BINS/oneos-hwd" ] && cp -f "$BINS/oneos-hwd" "$gt/"
            [ -f "$BINS/pam_oneos.so" ] && cp -f "$BINS/pam_oneos.so" "$gt/"
            if [ -f "$gt/host.sh" ] && [ -f "$ROOT/linux/hw/build.sh" ]; then
                hb=$(find_host_bin oneos_hw "$ROOT/out/hw/oneos_hw" "$ROOT/linux/hw/oneos_hw.cpp")
                cp -f "$hb" "$gt/"
            fi
            ;;
        user)    cp -f "$COM/user-setup.sh" "$gt/setup.sh"; chmod 755 "$gt/setup.sh" ;;
    esac
    if [ -n "$(ls -A "$gt")" ]; then
        tar -C "$gt" --exclude='__pycache__' --exclude='*.pyc' -cf "/tmp/linux-group-$gn.tar" .
        rm -rf "$gt"
        adb_ push "/tmp/linux-group-$gn.tar" "/data/local/tmp/linux-group-$gn.tar" >/dev/null
        rm -f "/tmp/linux-group-$gn.tar"
        su_ "rm -rf $LSTAGE/groups/$gn && mkdir -p $LSTAGE/groups/$gn && $DEV_TAR -C $LSTAGE/groups/$gn -xf /data/local/tmp/linux-group-$gn.tar && chown -R 0:0 $LSTAGE/groups/$gn && chmod -R a+rX $LSTAGE/groups/$gn && rm -f /data/local/tmp/linux-group-$gn.tar"
        echo "group $gn staged"
    else
        rm -rf "$gt"
        su_ "rm -rf $LSTAGE/groups/$gn"
    fi
done

echo "Staged $DISTRO for device $DEVICE (${DEVICE_NAME:-$DEVICE}) in $STAGE. Start with:"
echo "  adb shell su -c 'ONEOS_RETURN_MODE=inplace sh $STAGE/oneos_switch.sh'"
