#!/system/bin/sh
# linux-x400 (unified multi-distro): guest_prepare.sh for Ubuntu, Debian, and Arch Linux ARM on OneOS.
# Supports both EROFS (lz4hc, ~1.5-2 GB) and ext4 images automatically, enables LOOP_SET_DIRECT_IO to avoid
# double page caching in RAM, and maintains per-distro persistent ext4 overlay layers.
STAGE="/data/local/tmp/oneos"
LSTAGE="$STAGE/linux"
[ -d "$LSTAGE" ] || LSTAGE="$STAGE/x400"
ROOTFS="$STAGE/rootfs"
if [ -z "$(readlink /proc/$$/ns/mnt 2>/dev/null)" ] || [ "$(readlink /proc/$$/ns/mnt 2>/dev/null)" != "$(readlink /proc/1/ns/mnt 2>/dev/null)" ]; then
    echo "ERROR: not in init's mount namespace; not starting the guest"
    exit 4
fi
BB=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    [ -x "$c" ] && { BB=$c; break; }
done
[ -n "$BB" ] && [ -x "$BB" ] || { echo "ERROR: no busybox at the root manager's paths; not starting the guest"; exit 4; }
[ -f "$STAGE/system.raw" ] || { echo "ERROR: no $STAGE/system.raw (the Linux image)"; exit 3; }

chcon u:object_r:apex_data_file:s0 "$STAGE/system.raw" 2>/dev/null
loop_ro() {
    d=$(stat -L -c '%t %T' "$1" 2>/dev/null) || return 1
    set -- $d
    [ "$(cat "/sys/dev/block/$(printf '%d:%d' "0x$1" "0x$2")/ro" 2>/dev/null)" = 1 ]
}
enable_dio() {
    [ "${ONEOS_LOOP_DIO:-${X400_LOOP_DIO:-1}}" = 0 ] && return 0
    [ -x "$LSTAGE/x400-loopdio" ] || return 0
    "$LSTAGE/x400-loopdio" "$1" 1 2>/dev/null && echo "Direct I/O enabled on $1" || true
}
mkdir -p "$ROOTFS" "$STAGE/data"
PERSIST="$STAGE/persist.img"; LOWER="$STAGE/lower"; PMNT="$STAGE/persist"
PERSIST_SIZE=${ONEOS_PERSIST_SIZE:-${X400_PERSIST_SIZE:-8G}}

free_loop() {
    _fl=$($BB losetup -f) || return 1
    _fn=${_fl##*loop}
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -b "$_fl" ] && { echo "$_fl"; return 0; }; sleep 0.2; done
    _fd=$(cat "/sys/block/loop$_fn/dev" 2>/dev/null); [ -n "$_fd" ] || _fd="7:$((_fn * 8))"
    $BB mknod "$_fl" b "${_fd%%:*}" "${_fd##*:}" 2>/dev/null
    [ -b "$_fl" ] && { echo "free_loop: made the node $_fl ($_fd) by hand" >&2; echo "$_fl"; return 0; }
    return 1
}
persist_off() { echo "WARNING: persistent layer off ($1): the root is read-only and nothing is kept"; PERSIST_ON=0; }

detect_img_fstype() {
    # EROFS superblock magic at byte offset 1024 is little-endian 0xe0f5e1e2 (bytes: e2 e1 f5 e0)
    magic=$($BB od -A n -t x1 -j 1024 -N 4 "$STAGE/system.raw" 2>/dev/null | tr -d ' \n')
    if [ "$magic" = "e2e1f5e0" ]; then
        echo "erofs"
    else
        echo "ext4"
    fi
}

attach_image() {
    $BB losetup -a | grep "system.raw" | cut -d: -f1 | while IFS= read -r l; do
        [ -n "$l" ] && $BB losetup -d "$l" 2>/dev/null || true
    done
    LOOP=$(free_loop) || { echo "ERROR: no free loop device"; exit 3; }
    $BB losetup -r "$LOOP" "$STAGE/system.raw" || { echo "ERROR: could not attach system.raw read-only ($LOOP)"; exit 3; }
    enable_dio "$LOOP"
    loop_ro "$LOOP" || echo "WARNING: could not confirm that $LOOP is read-only (sysfs)"
    FSTYPE=$(detect_img_fstype)
    echo "Using LOOP: $LOOP (read-only, fstype=$FSTYPE)"
    $BB mount -t "$FSTYPE" -o ro "$LOOP" "$1" || {
        echo "ERROR: could not mount $LOOP ($FSTYPE) on $1"
        $BB losetup -d "$LOOP"
        exit 3
    }
}

if grep -q " $ROOTFS " /proc/mounts; then
    echo "Rootfs already mounted"
elif [ "$(detect_img_fstype)" = "ext4" ] && { [ "${ONEOS_DIRECT_RW:-${X400_DIRECT_RW:-0}}" = 1 ] || [ -e "$LSTAGE/direct-rw" ]; }; then
    # Direct RW ext4 mode: single loop with Direct I/O, zero overlayfs, zero copy-up, 2.3x faster metadata I/O.
    [ -x /data/adb/ksud ] && /data/adb/ksud sepolicy patch "allow kernel apex_data_file file { read write }" >/dev/null 2>&1 || true
    $BB losetup -a | grep "system.raw" | cut -d: -f1 | while IFS= read -r l; do
        [ -n "$l" ] && $BB losetup -d "$l" 2>/dev/null || true
    done
    [ -x /system/bin/tune2fs ] && /system/bin/tune2fs -c 0 -i 0 -m 1 "$STAGE/system.raw" >/dev/null 2>&1 || true
    /system/bin/e2fsck -p "$STAGE/system.raw" > "$STAGE/system.fsck.log" 2>&1; rc=$?
    [ $rc -le 1 ] || { echo "ERROR: e2fsck of $STAGE/system.raw returned $rc (see $STAGE/system.fsck.log)"; exit 3; }
    LOOP=$(free_loop) || { echo "ERROR: no free loop device"; exit 3; }
    $BB losetup "$LOOP" "$STAGE/system.raw" || { echo "ERROR: could not attach $STAGE/system.raw RW ($LOOP)"; exit 3; }
    enable_dio "$LOOP"
    $BB mount -t ext4 -o noatime,commit=60,discard "$LOOP" "$ROOTFS" || $BB mount -t ext4 -o noatime "$LOOP" "$ROOTFS" || {
        echo "ERROR: could not mount $LOOP (ext4 RW) on $ROOTFS"
        $BB losetup -d "$LOOP"
        exit 3
    }
    chmod 755 "$ROOTFS" "$ROOTFS/usr" "$ROOTFS/usr/bin" "$ROOTFS/usr/lib" 2>/dev/null || true
    echo "Direct RW ext4 mounted on $ROOTFS ($LOOP, no overlayfs, $(df -h "$ROOTFS" | tail -n 1 | tr -s ' ' | cut -d' ' -f4) free)"
else
    PERSIST_ON=1
    [ "${ONEOS_PERSIST:-${X400_PERSIST:-1}}" = 0 ] && persist_off "ONEOS_PERSIST=0"
    if [ $PERSIST_ON = 1 ]; then
        mkdir -p "$LOWER" "$PMNT"
        DWANT=$(cat "$STAGE/rootfs.distro" 2>/dev/null); [ -n "$DWANT" ] || DWANT=ubuntu
        if [ -f "$PERSIST" ]; then
            DHAVE=$(cat "$STAGE/persist.distro" 2>/dev/null); [ -n "$DHAVE" ] || DHAVE=ubuntu
            if [ "$DHAVE" != "$DWANT" ]; then
                T=$(date +%s)
                mv "$PERSIST" "$PERSIST.old-$DHAVE-$T" && echo "Persistent layer of $DHAVE moved to $PERSIST.old-$DHAVE-$T (this image is $DWANT); a new one is made"
            fi
        fi
        attach_image "$LOWER"
        if [ ! -f "$PERSIST" ]; then
            # Sparse ext4 with 1% root reserve (-m 1) and no periodic forced fsck
            $BB truncate -s "$PERSIST_SIZE" "$PERSIST" && /system/bin/mke2fs -t ext4 -m 1 -F -q -L x400persist "$PERSIST" && {
                [ -x /system/bin/tune2fs ] && /system/bin/tune2fs -c 0 -i 0 "$PERSIST" >/dev/null 2>&1 || true
                echo "Persistent layer created: $PERSIST ($PERSIST_SIZE, sparse)"
            } || { rm -f "$PERSIST"; persist_off "could not create $PERSIST"; }
        elif [ -x /system/bin/tune2fs ]; then
            /system/bin/tune2fs -c 0 -i 0 -m 1 "$PERSIST" >/dev/null 2>&1 || true
        fi
    fi
    if [ $PERSIST_ON = 1 ]; then
        echo "$DWANT" > "$STAGE/persist.distro"
        chcon u:object_r:apex_data_file:s0 "$PERSIST" 2>/dev/null
        /system/bin/e2fsck -p "$PERSIST" > "$STAGE/persist.fsck.log" 2>&1; rc=$?
        [ $rc -le 1 ] || persist_off "e2fsck of $PERSIST returned $rc (see $STAGE/persist.fsck.log)"
    fi
    if [ $PERSIST_ON = 1 ]; then
        ok=0
        for try in 1 2 3; do
            PL=$(free_loop) && $BB losetup "$PL" "$PERSIST" && {
                enable_dio "$PL"
                $BB mount -t ext4 -o noatime,commit=30,discard "$PL" "$PMNT" || $BB mount -t ext4 -o noatime "$PL" "$PMNT"
            } && { ok=1; break; }
            [ -n "$PL" ] && $BB losetup -d "$PL" 2>/dev/null
            echo "persistent layer: attempt $try failed ($PL)"; sleep 1
        done
        [ $ok = 1 ] || { echo "ERROR: could not mount $PERSIST (3 attempts): not starting a session with no persistence; X400_PERSIST=0 asks for a read-only root"; exit 3; }
    fi
    if [ $PERSIST_ON = 1 ]; then
        mkdir -p "$PMNT/up" "$PMNT/work"
        WANT=$(cat "$STAGE/rootfs.id" 2>/dev/null)
        HAVE=$(cat "$PMNT/image.id" 2>/dev/null)
        if [ -n "$HAVE" ] && [ -n "$WANT" ] && [ "$HAVE" != "$WANT" ]; then
            persist_off "the layer was made over another image ($HAVE, now $WANT): run persist-reset.sh"
        fi
    fi
    if [ $PERSIST_ON = 1 ]; then
        [ -n "$WANT" ] && [ -z "$HAVE" ] && echo "$WANT" > "$PMNT/image.id"
        $BB mount -t overlay overlay -o "lowerdir=$LOWER,upperdir=$PMNT/up,workdir=$PMNT/work" "$ROOTFS" ||
            persist_off "the overlay was refused ($($BB dmesg | $BB tail -n 1 | cut -c1-120))"
    fi
    if [ $PERSIST_ON = 0 ]; then
        for m in "$PMNT" "$LOWER"; do grep -q " $m " /proc/mounts && $BB umount "$m" 2>/dev/null; done
        $BB losetup -a | grep -E "persist.img" | cut -d: -f1 | while IFS= read -r l; do
            [ -n "$l" ] && $BB losetup -d "$l" 2>/dev/null || true
        done
        attach_image "$ROOTFS"
    else
        chmod 755 "$ROOTFS" "$ROOTFS/usr" "$ROOTFS/usr/bin" "$ROOTFS/usr/lib" 2>/dev/null || true
        echo "Persistent layer: $(du -sk "$PMNT/up" | cut -f1) KB written so far, $(df -k "$PMNT" | tail -n 1 | tr -s ' ' | cut -d' ' -f4) KB free in it"
    fi
fi
[ -x "$ROOTFS/usr/bin/kwin_wayland" ] || [ -x "$ROOTFS/usr/bin/cosmic-comp" ] || [ -x "$ROOTFS/usr/bin/labwc" ] || { echo "ERROR: $ROOTFS has no kwin_wayland/cosmic-comp/labwc: not the Linux desktop image"; exit 3; }
echo "Linux guest image mounted at $ROOTFS ($(. "$ROOTFS/etc/os-release" 2>/dev/null; echo "${PRETTY_NAME:-Linux}"); $(grep -q " $ROOTFS overlay" /proc/mounts && echo "persistent overlay" || (grep -q " $ROOTFS ext4 .*rw" /proc/mounts && echo "direct RW ext4" || echo "read-only, nothing kept")))"
exit 0
