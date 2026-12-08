#!/bin/sh
# linux-x400: stages the Linux desktop guest for OneOS on the tablet. OneOS's own deploy (scripts/deploy-phone.sh) puts its session
# scripts in /data/local/tmp/oneos and the image as system.raw; then this replaces the two guest scripts with the Linux ones
# (x400-debian/oneos/guest_prepare.sh, guest_start.sh) and puts the desktop's helpers in $STAGE/x400. OneOS's scripts are not changed.
# Debian 13 port of x400/oneos/deploy.sh: image out/debian-rootfs.ext4, scripts from x400-debian/, no Mesa 25 tree. It does not start a session: run x400-debian/wait-oneui-ready.sh first (README).
# Usage: x400-debian/oneos/deploy.sh [--scripts-only]      (needs adb and root on the tablet; ANDROID_SERIAL picks the device)
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
DEB=$ROOT/x400-debian
STAGE=/data/local/tmp/oneos
IMG=$ROOT/out/debian-rootfs.ext4   # Debian: not rootfs-plasma.ext4
SERIAL="${ANDROID_SERIAL:-$(adb get-serialno 2>/dev/null)}"
export ANDROID_SERIAL="$SERIAL"
adb_() { adb -s "$SERIAL" "$@"; }
su_() { adb_ shell "su -c '$*'"; }
for f in "$ROOT/out/display/x400-display.dex" "$ROOT/out/display/libx400display.so" "$ROOT/out/debian-display/capture" \
         "$ROOT/x400/display/bin/inputd" "$ROOT/out/venus-build/virgl_test_server" "$ROOT/out/mesa25/root/x400layer/libx400_syncfd.so" \
         "$ROOT/out/mesa25/root/x400layer/libVkLayer_x400_drmid.so" "$ROOT/out/mesa25/root/x400layer/VkLayer_x400_drmid.json"; do
    [ -f "$f" ] || { echo "missing $f (build it first: x400/README.md)" >&2; exit 1; }
done
# The same copy OneOS's scripts/deploy-phone.sh makes of its session scripts and helpers (switcher/assets/*.sh and its HELPERS list,
# same owner and modes), and the image as system.raw. Not through deploy-phone.sh itself: its "plain umount" lint refuses
# OneOS 0.5.34's own guest_prepare.sh:5423-5439 (not used here: the Linux guest_prepare.sh replaces it) and oneos_switch.sh:55
# (inside a string written to the logcat wrapper, not run), so it stops before pushing anything.
HELPERS="OneOSBootStatus.dex oneos_boot_icon.png zygote_exec OneOSEdmStub.dex oneos_btaudio OneOSOverlayDimen.dex"
OI=/data/local/tmp/oneos_incoming
[ "$(su_ id -u | tr -d '\r')" = 0 ] || { echo "no root on the tablet" >&2; exit 1; }
DEV_BB=$(su_ 'for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox /system/bin/busybox /vendor/bin/busybox; do [ -x "$c" ] && { echo "$c"; exit 0; }; done; command -v busybox 2>/dev/null || true' | tr -d '\r')
if [ -n "$DEV_BB" ]; then DEV_TAR="$DEV_BB tar"; else DEV_TAR="tar"; fi
su_ "grep -q \" $STAGE/rootfs \" /proc/mounts && echo mounted" | grep -q mounted && { echo "a session is mounted ($STAGE/rootfs); return to One UI first" >&2; exit 1; }
adb_ shell "rm -rf $OI && mkdir -p $OI"
adb_ push "$ROOT"/switcher/assets/*.sh $(for h in $HELPERS; do printf "%s " "$ROOT/switcher/assets/$h"; done) \
         "$ROOT/x400/oneos/overlays/services_patched.jar" "$ROOT/x400/oneos/overlays/guards.txt" "$OI/" >/dev/null
su_ "mkdir -p $STAGE && chown 0:0 $STAGE && chmod 755 $STAGE && cp -f $OI/* $STAGE/ && chmod 755 $STAGE/*.sh $STAGE/zygote_exec $STAGE/oneos_btaudio && \
     chmod 644 $STAGE/OneOSBootStatus.dex $STAGE/oneos_boot_icon.png $STAGE/OneOSEdmStub.dex $STAGE/OneOSOverlayDimen.dex $STAGE/services_patched.jar $STAGE/guards.txt && \
     chown -R 0:0 $STAGE && rm -rf $OI"
if [ "$1" != --scripts-only ]; then
    [ -f "$IMG" ] || { echo "missing $IMG (x400-debian/build-rootfs.sh)" >&2; exit 1; }
    want=$(stat -c %s "$IMG")
    have=$(su_ "stat -c %s $STAGE/system.raw 2>/dev/null" | tr -d '\r')
    # the size alone is not enough: a rebuilt image of the same size (rootfs-extras.sh keeps SIZE) is a different image
    [ "$have" = "$want" ] && [ "$(su_ "cat $STAGE/rootfs.id 2>/dev/null" | tr -d '\r')" != "$(sha256sum "$IMG" | cut -d' ' -f1)" ] && have=changed
    if [ "$have" != "$want" ]; then
        adb_ push "$IMG" /data/local/tmp/x400-system.raw.tmp >/dev/null
        su_ "mv -f /data/local/tmp/x400-system.raw.tmp $STAGE/system.raw && chown 0:0 $STAGE/system.raw && chmod 644 $STAGE/system.raw"
    fi
    got=$(su_ "sha256sum $STAGE/system.raw" | cut -d' ' -f1 | tr -d '\r')
    [ "$got" = "$(sha256sum "$IMG" | cut -d' ' -f1)" ] || { echo "system.raw checksum mismatch on the tablet" >&2; exit 1; }
    su_ "echo $got > $STAGE/rootfs.id && chmod 644 $STAGE/rootfs.id"
    # the distro marker: guest_prepare.sh does not reuse persist.img across distros
    su_ "echo debian > $STAGE/rootfs.distro && chmod 644 $STAGE/rootfs.distro"
    echo "system.raw verified ($got)"
fi
INC=/data/local/tmp/x400_incoming
KEYS=""; for k in keys pend; do [ -f "$ROOT/out/input/$k" ] && KEYS="$KEYS $k"; done
# KWin 6.3.6's shims (x400-debian/input/build.sh), pushed directly from out/debian-shims so out/input/x400_kwin_input.so (Ubuntu) is never overwritten
[ -f "$ROOT/out/debian-shims/x400_kwin_input.so" ] && [ -f "$ROOT/out/debian-shims/x400_kwin_hz.so" ] || { echo "missing out/debian-shims (sh x400-debian/input/build.sh)" >&2; exit 1; }
SHIM_FILES="$ROOT/out/debian-shims/x400_kwin_input.so $ROOT/out/debian-shims/x400_kwin_hz.so"
SHIM_NAMES="x400_kwin_input.so x400_kwin_hz.so"
adb_ shell "mkdir -p $INC"
adb_ push "$DEB/oneos/guest_prepare.sh" "$DEB/oneos/guest_start.sh" "$DEB/oneos/persist-reset.sh" "$INC/" >/dev/null
adb_ push "$ROOT/out/display/x400-display.dex" "$ROOT/out/display/libx400display.so" "$ROOT/x400/display/display.sh" \
         "$ROOT/out/debian-display/capture" "$ROOT/x400/display/bin/inputd" $(for k in $KEYS; do echo "$ROOT/out/input/$k"; done) $SHIM_FILES "$DEB/phone/session-inner.sh" \
         "$DEB/phone/cpu-sample.sh" "$INC/" >/dev/null
# the server with VCMD_RESOURCE_IMPORT_FD (x400/venus/vtest-import.patch) when it was built, else the plain one
VT=$ROOT/out/venus-build-import/virgl_test_server; [ -f "$VT" ] || VT=$ROOT/out/venus-build/virgl_test_server
# X400_VT=<path> uses another server binary (for instance the one built with the VKR_TRACE prints)
[ -n "${X400_VT:-}" ] && VT=$X400_VT
adb_ push "$VT" "$INC/x400vt" >/dev/null
# the guest's libvulkan_virtio with the dma-buf import (x400-debian/venus/guest-mesa/build.sh, Mesa 25.0.7), if built
if [ -f "$ROOT/out/debian-mesa-guest/libvulkan_virtio.so" ]; then
    adb_ push "$ROOT/out/debian-mesa-guest/libvulkan_virtio.so" "$INC/libvulkan_virtio.so" >/dev/null
    su_ "mkdir -p $STAGE/x400 && cp -f $INC/libvulkan_virtio.so $STAGE/x400/libvulkan_virtio.so && chmod 644 $STAGE/x400/libvulkan_virtio.so && chcon u:object_r:apex_data_file:s0 $STAGE/x400/libvulkan_virtio.so"
else
    # the stage is shared with the Ubuntu build: its Mesa 26 libvulkan_virtio must not be bound over Debian's Mesa 25
    su_ "rm -f $STAGE/x400/libvulkan_virtio.so"
    echo "WARNING: no out/debian-mesa-guest/libvulkan_virtio.so (x400-debian/venus/guest-mesa/build.sh): the guest keeps Debian's own, without the dma-buf import" >&2
fi
su_ "cp -f $INC/guest_prepare.sh $INC/guest_start.sh $INC/persist-reset.sh $STAGE/ && chmod 755 $STAGE/guest_prepare.sh $STAGE/guest_start.sh $STAGE/persist-reset.sh && \
     mkdir -p $STAGE/x400 && cd $INC && cp -f x400-display.dex libx400display.so display.sh capture inputd $KEYS $SHIM_NAMES session-inner.sh cpu-sample.sh x400vt $STAGE/x400/ && \
     chmod 755 $STAGE/x400/* && chown -R 0:0 $STAGE/x400 $STAGE/guest_prepare.sh $STAGE/guest_start.sh $STAGE/persist-reset.sh && rm -rf $INC"
# the patched libgallium (x400-debian/patch-zink-linear.py applied to out/debian-rootfs's copy): bound by guest_start.sh over the image's own
LG=$(ls "$ROOT"/out/debian-rootfs/usr/lib/aarch64-linux-gnu/libgallium-25.0.7-*.so 2>/dev/null | head -1)
if [ -n "$LG" ] && [ "$(python3 -c "import struct,sys; print(hex(struct.unpack_from('<I', open(sys.argv[1],'rb').read(), 0xcf42a4)[0]))" "$LG")" = 0xd503201f ]; then
    adb_ push "$LG" /data/local/tmp/x400-libgallium.tmp >/dev/null
    su_ "mkdir -p $STAGE/x400 && mv -f /data/local/tmp/x400-libgallium.tmp $STAGE/x400/libgallium.so && chmod 644 $STAGE/x400/libgallium.so && chcon u:object_r:apex_data_file:s0 $STAGE/x400/libgallium.so 2>/dev/null; chown 0:0 $STAGE/x400/libgallium.so"
    echo "libgallium patched staged"
else
    echo "NOTE: libgallium is not patched (sudo python3 x400-debian/patch-zink-linear.py <libgallium>): Zink will refuse INVALID-modifier dmabufs" >&2
fi
# KWin's screencast plugin without the max_framerate deferral (x400-debian/patch-kwin-screencast.py), bound by guest_start.sh
SCP="$ROOT/out/debian-rootfs/usr/lib/aarch64-linux-gnu/qt6/plugins/kwin/plugins/screencast.so"
if [ -f "$SCP" ]; then
    python3 "$DEB/patch-kwin-screencast.py" "$SCP" "$ROOT/out/debian-shims/screencast.so" >/dev/null && {
    adb_ push "$ROOT/out/debian-shims/screencast.so" /data/local/tmp/x400-sc.tmp >/dev/null
    su_ "mkdir -p $STAGE/x400 && mv -f /data/local/tmp/x400-sc.tmp $STAGE/x400/screencast.so && chmod 644 $STAGE/x400/screencast.so && chcon u:object_r:apex_data_file:s0 $STAGE/x400/screencast.so 2>/dev/null; chown 0:0 $STAGE/x400/screencast.so"
    echo "screencast.so patched staged"; }
fi
# what each hardware group ships (x400/HARDWARE.md): x400/<group>/stage/ (binaries) with x400-debian/<group>/stage/ (scripts) over it, to $STAGE/x400/groups/<group>/
for gd in "$DEB"/*/stage; do
    [ -d "$gd" ] || continue; gn=$(basename "$(dirname "$gd")")
    gt=$(mktemp -d); [ -d "$ROOT/x400/$gn/stage" ] && cp -a "$ROOT/x400/$gn/stage/." "$gt/"; cp -a "$gd/." "$gt/"
    tar -C "$gt" -cf /tmp/x400-group-$gn.tar . && adb_ push /tmp/x400-group-$gn.tar /data/local/tmp/x400-group-$gn.tar >/dev/null
    rm -rf "$gt"
    su_ "rm -rf $STAGE/x400/groups/$gn && mkdir -p $STAGE/x400/groups/$gn && $DEV_TAR -C $STAGE/x400/groups/$gn -xf /data/local/tmp/x400-group-$gn.tar && chown -R 0:0 $STAGE/x400/groups/$gn && chmod -R a+rX $STAGE/x400/groups/$gn && rm -f /data/local/tmp/x400-group-$gn.tar"
    rm -f /tmp/x400-group-$gn.tar; echo "group $gn staged"
done
# Debian has Mesa 25.0.7 itself (no $STAGE/x400/mesa25): only Vulkan layer x400_drmid and the syncfd shim go in $STAGE/x400/lib, bound at /usr/local/lib/x400 by guest_start.sh
LAYER=$ROOT/out/mesa25/root/x400layer
su_ "rm -rf $STAGE/x400/mesa25 && mkdir -p $STAGE/x400/lib"
adb_ push "$LAYER/libVkLayer_x400_drmid.so" "$LAYER/VkLayer_x400_drmid.json" "$LAYER/libx400_syncfd.so" /data/local/tmp/ >/dev/null
su_ "cd /data/local/tmp && cp -f libVkLayer_x400_drmid.so VkLayer_x400_drmid.json libx400_syncfd.so $STAGE/x400/lib/ && chmod 644 $STAGE/x400/lib/* && chown -R 0:0 $STAGE/x400/lib && rm -f libVkLayer_x400_drmid.so VkLayer_x400_drmid.json libx400_syncfd.so"
su_ "ls -la $STAGE/x400; sha256sum $STAGE/guest_prepare.sh $STAGE/guest_start.sh"
echo "staged the Linux guest in $STAGE; start a session with:"
echo "  x400-debian/wait-oneui-ready.sh   (One UI must be settled first), then"
echo "  adb shell su -c 'ONEOS_RETURN_MODE=inplace sh $STAGE/oneos_switch.sh'"
