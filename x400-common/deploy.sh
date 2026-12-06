#!/bin/sh
# linux-x400 (unified multi-distro): deploys OneOS + unified x400-common scripts + distro-specific image/binaries.
# Usage: sh x400-common/deploy.sh <ubuntu|debian|arch|omarchy> [--scripts-only]
set -eu
DISTRO=${1:-}
[ -n "$DISTRO" ] || { echo "usage: $0 <ubuntu|debian|arch|omarchy> [--scripts-only]" >&2; exit 2; }
SCRIPTS_ONLY=0
[ "${2:-}" = "--scripts-only" ] && SCRIPTS_ONLY=1

ROOT=$(cd "$(dirname "$0")/.." && pwd)
COM="$ROOT/x400-common"
STAGE=/data/local/tmp/oneos
SERIAL="${ANDROID_SERIAL:-$(adb get-serialno 2>/dev/null)}"
export ANDROID_SERIAL="$SERIAL"
adb_() { adb -s "$SERIAL" "$@"; }
su_() { adb_ shell "su -c '$*'"; }

# Pick image (prefers EROFS if present, falls back to ext4) and distro profile
case "$DISTRO" in
    ubuntu)
        IMG="$ROOT/out/ubuntu-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/rootfs-plasma.ext4"
        BINS="$ROOT/out/ubuntu/bins"
        VIRTIO_SO="$ROOT/out/mesa-guest/libvulkan_virtio.so"
        USE_MESA25=1
        DISTRO_ENV="X400_DISTRO=ubuntu
X400_LIBDIR=/usr/lib/aarch64-linux-gnu
X400_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json
X400_MAXFR=zero
X400_NEED_SYNCFD_SHIM=1"
        ;;
    debian)
        IMG="$ROOT/out/debian-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/debian-rootfs.ext4"
        BINS="$ROOT/out/debian/bins"
        VIRTIO_SO="$ROOT/out/debian-mesa-guest/libvulkan_virtio.so"
        USE_MESA25=0
        DISTRO_ENV="X400_DISTRO=debian
X400_LIBDIR=/usr/lib/aarch64-linux-gnu
X400_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.json
X400_MAXFR=range
X400_NEED_SYNCFD_SHIM=1"
        ;;
    arch)
        IMG="$ROOT/out/arch-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/arch-rootfs.ext4"
        BINS="$ROOT/out/arch/bins"
        VIRTIO_SO=""   # Arch mesa-x400 builds patched libvulkan_virtio.so directly inside the image
        USE_MESA25=0
        DISTRO_ENV="X400_DISTRO=arch
X400_LIBDIR=/usr/lib
X400_VULKAN_ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
X400_MAXFR=90
X400_NEED_SYNCFD_SHIM=0"
        ;;
    omarchy)
        IMG="$ROOT/out/omarchy-rootfs.erofs"; [ -f "$IMG" ] || IMG="$ROOT/out/omarchy-rootfs.ext4"
        BINS="$ROOT/out/omarchy/bins"
        VIRTIO_SO=""
        USE_MESA25=0
        DISTRO_ENV="X400_DISTRO=omarchy
X400_DE=omarchy
X400_LIBDIR=/usr/lib
X400_MAXFR=90
X400_NEED_SYNCFD_SHIM=0"
        ;;
    *) echo "unknown distro: $DISTRO" >&2; exit 2 ;;
esac

VT=${X400_VT:-$ROOT/out/venus-build-import/virgl_test_server}
[ -f "$VT" ] || VT="$ROOT/out/venus-build/virgl_test_server"
REQ_BINS="$BINS/keys $BINS/pend $BINS/x400_kwin_input.so $BINS/libVkLayer_x400_drmid.so $BINS/VkLayer_x400_drmid.json"
if [ "$DISTRO" = omarchy ]; then
    REQ_BINS="$REQ_BINS $BINS/wlhost"
else
    REQ_BINS="$REQ_BINS $BINS/capture $BINS/inputd"
fi
for f in "$ROOT/out/display/x400-display.dex" "$ROOT/out/display/libx400display.so" "$VT" $REQ_BINS; do
    [ -f "$f" ] || { echo "missing $f (run build scripts first)" >&2; exit 1; }
done

[ "$(su_ id -u | tr -d '\r')" = 0 ] || { echo "no root on the tablet" >&2; exit 1; }
su_ "grep -q \" $STAGE/rootfs \" /proc/mounts && echo mounted" | grep -q mounted && { echo "a session is mounted ($STAGE/rootfs); return to One UI first" >&2; exit 1; }

HELPERS="OneOSBootStatus.dex oneos_boot_icon.png zygote_exec OneOSEdmStub.dex oneos_btaudio OneOSOverlayDimen.dex"
OI=/data/local/tmp/oneos_incoming
adb_ shell "rm -rf $OI && mkdir -p $OI"
adb_ push "$ROOT"/switcher/assets/*.sh $(for h in $HELPERS; do printf "%s " "$ROOT/switcher/assets/$h"; done) \
         "$ROOT/x400/oneos/overlays/services_patched.jar" "$ROOT/x400/oneos/overlays/guards.txt" "$OI/" >/dev/null
su_ "mkdir -p $STAGE && chown 0:0 $STAGE && chmod 755 $STAGE && cp -f $OI/* $STAGE/ && chmod 755 $STAGE/*.sh $STAGE/zygote_exec $STAGE/oneos_btaudio && \
     chmod 644 $STAGE/OneOSBootStatus.dex $STAGE/oneos_boot_icon.png $STAGE/OneOSEdmStub.dex $STAGE/OneOSOverlayDimen.dex $STAGE/services_patched.jar $STAGE/guards.txt && \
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

INC=/data/local/tmp/x400_incoming
adb_ shell "rm -rf $INC && mkdir -p $INC"
TMPENV=$(mktemp)
printf '%s\n' "$DISTRO_ENV" > "$TMPENV"
adb_ push "$COM/guest_prepare.sh" "$COM/guest_start.sh" "$ROOT/x400/oneos/persist-reset.sh" \
         "$COM/session-inner.sh" "$ROOT/out/display/x400-display.dex" "$ROOT/out/display/libx400display.so" \
         "$ROOT/x400/display/display.sh" "$BINS/keys" "$BINS/pend" \
         "$BINS/x400_kwin_input.so" "$INC/" >/dev/null
for optb in capture inputd wlhost x400_wlr_rgba.so; do
    [ -f "$BINS/$optb" ] && adb_ push "$BINS/$optb" "$INC/$optb" >/dev/null
done
adb_ push "$TMPENV" "$INC/distro.env" >/dev/null
rm -f "$TMPENV"
adb_ push "$VT" "$INC/x400vt" >/dev/null
[ -f "$ROOT/out/display/x400-loopdio" ] && adb_ push "$ROOT/out/display/x400-loopdio" "$INC/x400-loopdio" >/dev/null
[ "$DISTRO" = debian ] && [ -f "$ROOT/out/debian-shims/x400_kwin_hz.so" ] && adb_ push "$ROOT/out/debian-shims/x400_kwin_hz.so" "$INC/" >/dev/null

su_ "cp -f $INC/guest_prepare.sh $INC/guest_start.sh $INC/persist-reset.sh $STAGE/ && chmod 755 $STAGE/guest_prepare.sh $STAGE/guest_start.sh $STAGE/persist-reset.sh && \
     mkdir -p $STAGE/x400 $STAGE/x400/lib && rm -f $STAGE/x400/libvulkan_virtio.so $STAGE/x400/libgallium.so $STAGE/x400/screencast.so $STAGE/x400/x400_kwin_hz.so && \
     cd $INC && cp -f * $STAGE/x400/ && rm -f $STAGE/x400/guest_prepare.sh $STAGE/x400/guest_start.sh $STAGE/x400/persist-reset.sh && \
     chmod 755 $STAGE/x400/* && chmod 644 $STAGE/x400/distro.env && chown -R 0:0 $STAGE/x400 && rm -rf $INC"

# Vulkan layer + optional syncfd shim
adb_ push "$BINS/libVkLayer_x400_drmid.so" "$BINS/VkLayer_x400_drmid.json" /data/local/tmp/ >/dev/null
[ -f "$BINS/libx400_syncfd.so" ] && adb_ push "$BINS/libx400_syncfd.so" /data/local/tmp/ >/dev/null
su_ "cd /data/local/tmp && mv -f libVkLayer_x400_drmid.so VkLayer_x400_drmid.json $STAGE/x400/lib/ && [ -f libx400_syncfd.so ] && mv -f libx400_syncfd.so $STAGE/x400/lib/ || true; chmod 644 $STAGE/x400/lib/* && chown -R 0:0 $STAGE/x400/lib"

# Optional patched libvulkan_virtio override (Ubuntu/Debian)
if [ -n "$VIRTIO_SO" ] && [ -f "$VIRTIO_SO" ]; then
    adb_ push "$VIRTIO_SO" /data/local/tmp/x400-virtio.tmp >/dev/null
    su_ "mv -f /data/local/tmp/x400-virtio.tmp $STAGE/x400/libvulkan_virtio.so && chmod 644 $STAGE/x400/libvulkan_virtio.so && chcon u:object_r:apex_data_file:s0 $STAGE/x400/libvulkan_virtio.so 2>/dev/null; chown 0:0 $STAGE/x400/libvulkan_virtio.so"
fi

# Optional Mesa 25 sidecar (Ubuntu only)
if [ "$USE_MESA25" = 1 ] && [ -d "$ROOT/out/mesa25/root" ]; then
    tar -C "$ROOT/out/mesa25/root" -cf /tmp/x400-mesa25.tar .
    adb_ push /tmp/x400-mesa25.tar /data/local/tmp/x400-mesa25.tar >/dev/null
    rm -f /tmp/x400-mesa25.tar
    su_ "rm -rf $STAGE/x400/mesa25 && mkdir -p $STAGE/x400/mesa25 && /data/adb/ksu/bin/busybox tar -C $STAGE/x400/mesa25 -xf /data/local/tmp/x400-mesa25.tar && rm -f /data/local/tmp/x400-mesa25.tar && chown -R 0:0 $STAGE/x400/mesa25"
else
    su_ "rm -rf $STAGE/x400/mesa25"
fi

# Optional native Mali-G68 libhybris stack (Arch / Omarchy)
if { [ "$DISTRO" = arch ] || [ "$DISTRO" = omarchy ]; } && [ -f "$ROOT/out/hybris/install/opt/hybris/lib/libEGL_libhybris.so.0" ]; then
    tar -C "$ROOT/out/hybris/install/opt/hybris" --exclude='*.c' --exclude='*.sh' --exclude='gdb.cmd' --exclude='*.py' -cf /tmp/x400-hybris.tar .
    adb_ push /tmp/x400-hybris.tar /data/local/tmp/x400-hybris.tar >/dev/null
    rm -f /tmp/x400-hybris.tar
    su_ "rm -rf $STAGE/x400/hybris && mkdir -p $STAGE/x400/hybris && /data/adb/ksu/bin/busybox tar -C $STAGE/x400/hybris -xf /data/local/tmp/x400-hybris.tar && rm -f /data/local/tmp/x400-hybris.tar && chown -R 0:0 $STAGE/x400/hybris && chmod -R a+rX $STAGE/x400/hybris"
    echo "libhybris native Mali-G68 staged"
else
    su_ "rm -rf $STAGE/x400/hybris"
fi

# Hardware groups: host binaries from x400/<group>/stage + guest binaries from out/<distro>/bins + unified setup.sh
for gn in audio camera input radio sensors shortcuts user; do
    gt=$(mktemp -d)
    [ -d "$ROOT/x400/$gn/stage" ] && cp -a "$ROOT/x400/$gn/stage/." "$gt/"
    case "$gn" in
        audio)
            [ -f "$BINS/x400-pwbridge" ] && cp -f "$BINS/x400-pwbridge" "$gt/"
            [ -f "$ROOT/x400/audio/out-android/x400-audiod" ] && cp -f "$ROOT/x400/audio/out-android/x400-audiod" "$gt/"
            ;;
        camera)  [ -f "$BINS/x400-camsrc" ] && cp -f "$BINS/x400-camsrc" "$gt/" ;;
        sensors) [ -f "$BINS/x400-sensord" ] && cp -f "$BINS/x400-sensord" "$gt/" ;;
        user)    cp -f "$COM/user-setup.sh" "$gt/setup.sh"; chmod 755 "$gt/setup.sh" ;;
    esac
    tar -C "$gt" -cf "/tmp/x400-group-$gn.tar" .
    rm -rf "$gt"
    adb_ push "/tmp/x400-group-$gn.tar" "/data/local/tmp/x400-group-$gn.tar" >/dev/null
    rm -f "/tmp/x400-group-$gn.tar"
    su_ "rm -rf $STAGE/x400/groups/$gn && mkdir -p $STAGE/x400/groups/$gn && /data/adb/ksu/bin/busybox tar -C $STAGE/x400/groups/$gn -xf /data/local/tmp/x400-group-$gn.tar && chown -R 0:0 $STAGE/x400/groups/$gn && chmod -R a+rX $STAGE/x400/groups/$gn && rm -f /data/local/tmp/x400-group-$gn.tar"
    echo "group $gn staged"
done

echo "Staged $DISTRO in $STAGE. Start with:"
echo "  adb shell su -c 'ONEOS_RETURN_MODE=inplace sh $STAGE/oneos_switch.sh'"
