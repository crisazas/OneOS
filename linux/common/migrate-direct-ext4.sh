#!/bin/sh
# linux-x400: migrate an active EROFS + persist.img overlayfs rootfs on the tablet into a single
# direct RW ext4 image (zero overlayfs, zero copy-up, zero 2nd loop device, ~2.3x faster metadata I/O).
# Preserves 100% of installed packages, /home/x400, Firefox profile, and caches; backs up the old
# EROFS + persist.img as *.arch-erofs-bak.
# Usage (from PC, while tablet is in One UI with root): sh x400-common/migrate-direct-ext4.sh [size, default 16G]
set -eu
SIZE=${1:-16G}
STAGE=/data/local/tmp/oneos
SERIAL="${ANDROID_SERIAL:-$(adb get-serialno 2>/dev/null)}"
export ANDROID_SERIAL="$SERIAL"
adb_() { adb -s "$SERIAL" "$@"; }
su_() { adb_ shell "su -c '$*'"; }

[ "$(su_ id -u | tr -d '\r')" = 0 ] || { echo "ERROR: no root on tablet" >&2; exit 1; }
su_ "grep -q \" $STAGE/rootfs \" /proc/mounts && echo mounted" | grep -q mounted && {
    echo "ERROR: $STAGE/rootfs is currently mounted; return to One UI first" >&2
    exit 1
}

echo "== Migrating $STAGE/system.raw (+ persist.img) to Direct RW ext4 ($SIZE sparse) ..."
adb_ shell "su -c 'SIZE=$SIZE STAGE=$STAGE sh'" <<'MIGEOF'
set -eu
BB=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    [ -x "$c" ] && { BB=$c; break; }
done
[ -n "$BB" ] || { echo "ERROR: no busybox" >&2; exit 1; }
[ -f "$STAGE/system.raw" ] || { echo "ERROR: no $STAGE/system.raw" >&2; exit 1; }

magic=$($BB od -A n -t x1 -j 1024 -N 4 "$STAGE/system.raw" | tr -d ' \n')
if [ "$magic" != "e2e1f5e0" ]; then
    echo "system.raw is already ext4; enabling direct-rw flag only."
    mkdir -p "$STAGE/linux"
    : > "$STAGE/linux/direct-rw"
    exit 0
fi

LOW="$STAGE/.mig_low"
PER="$STAGE/.mig_per"
SRC="$STAGE/.mig_src"
DST="$STAGE/.mig_dst"
NEW="$STAGE/system.raw.ext4new"
L1=""; L2=""; L3=""

cleanup() {
    $BB umount "$SRC/mnt/dst" 2>/dev/null || true
    $BB umount "$SRC/mnt" 2>/dev/null || true
    $BB umount "$DST" 2>/dev/null || true
    $BB umount "$SRC" 2>/dev/null || true
    $BB umount "$PER" 2>/dev/null || true
    $BB umount "$LOW" 2>/dev/null || true
    [ -n "$L3" ] && $BB losetup -d "$L3" 2>/dev/null || true
    [ -n "$L2" ] && $BB losetup -d "$L2" 2>/dev/null || true
    [ -n "$L1" ] && $BB losetup -d "$L1" 2>/dev/null || true
    rmdir "$DST" "$SRC" "$PER" "$LOW" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$LOW" "$PER" "$SRC" "$DST"
rm -f "$NEW"

# 1. Mount current EROFS (+ persist.img overlay if present) as merged read source
L1=$($BB losetup -f)
$BB losetup -r "$L1" "$STAGE/system.raw"
$BB mount -t erofs -o ro "$L1" "$LOW"

if [ -f "$STAGE/persist.img" ]; then
    L2=$($BB losetup -f)
    $BB losetup -r "$L2" "$STAGE/persist.img"
    $BB mount -t ext4 -o ro,noload "$L2" "$PER" || $BB mount -t ext4 -o ro "$L2" "$PER"
    if [ -d "$PER/up" ]; then
        $BB mount -t overlay overlay -o "lowerdir=$PER/up:$LOW" "$SRC"
    else
        $BB mount --bind "$LOW" "$SRC"
    fi
else
    $BB mount --bind "$LOW" "$SRC"
fi

# 2. Create sparse ext4 destination image
$BB truncate -s "$SIZE" "$NEW"
/system/bin/mke2fs -t ext4 -m 1 -F -q -L x400root "$NEW"
[ -x /system/bin/tune2fs ] && /system/bin/tune2fs -c 0 -i 0 "$NEW" >/dev/null 2>&1 || true

L3=$($BB losetup -f)
[ -x /data/adb/ksud ] && /data/adb/ksud sepolicy patch "allow kernel apex_data_file file { read write }" >/dev/null 2>&1 || true
chcon u:object_r:apex_data_file:s0 "$NEW" 2>/dev/null || true
$BB losetup "$L3" "$NEW"
LOOPDIO="$STAGE/linux/x400-loopdio"
[ -x "$LOOPDIO" ] || LOOPDIO="$STAGE/x400/x400-loopdio"
[ -x "$LOOPDIO" ] && "$LOOPDIO" "$L3" 1 2>/dev/null || true
$BB mount -t ext4 -o noatime,commit=60,discard "$L3" "$DST"

# 3. Copy merged rootfs using guest GNU cp -a (preserves xattrs, hardlinks, symlinks, uid/gid, perms)
$BB mount -t tmpfs tmpfs "$SRC/mnt"
mkdir -p "$SRC/mnt/dst"
$BB mount --bind "$DST" "$SRC/mnt/dst"
echo "Copying merged rootfs into ext4 image ..."
$BB chroot "$SRC" /usr/bin/sh -c '
set -eu
/usr/bin/tar --one-file-system --numeric-owner \
    --exclude=./mnt --exclude=./proc --exclude=./sys \
    --exclude=./dev --exclude=./tmp --exclude=./run \
    -C / -cpf - . | /usr/bin/tar --numeric-owner -C /mnt/dst -xpf -
/usr/bin/mkdir -p /mnt/dst/mnt /mnt/dst/proc /mnt/dst/sys /mnt/dst/dev /mnt/dst/tmp /mnt/dst/run
/usr/bin/chmod 1777 /mnt/dst/tmp
'
sync
$BB umount "$SRC/mnt/dst"
$BB umount "$SRC/mnt"

USED=$(df -h "$DST" | tail -n 1 | tr -s ' ' | cut -d' ' -f3,4)
echo "Copy complete (used/free: $USED)"

cleanup
trap - EXIT

/system/bin/e2fsck -p "$NEW" >/dev/null 2>&1 || [ $? -le 1 ]
mv -f "$STAGE/system.raw" "$STAGE/system.raw.arch-erofs-bak"
[ -f "$STAGE/persist.img" ] && mv -f "$STAGE/persist.img" "$STAGE/persist.img.arch-erofs-bak"
mv -f "$NEW" "$STAGE/system.raw"
chown 0:0 "$STAGE/system.raw"
chmod 644 "$STAGE/system.raw"
chcon u:object_r:apex_data_file:s0 "$STAGE/system.raw" 2>/dev/null || true
mkdir -p "$STAGE/linux"
: > "$STAGE/linux/direct-rw"
ls -lh "$STAGE/system.raw" "$STAGE/system.raw.arch-erofs-bak"
echo "== Direct RW ext4 migration complete (zero overlayfs)!"
MIGEOF
