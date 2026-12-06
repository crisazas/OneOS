#!/bin/sh
# linux-x400: cleanly switches the active parked distro on the tablet (ubuntu | debian | arch | omarchy)
# without manual mv commands. Parks current system.raw + persist.img under .<cur> and activates .<target>.
# Usage: sh linux/common/switch-distro.sh [--device <id>] <ubuntu|debian|arch|omarchy>
set -eu
DEVICE="${ONEOS_DEVICE:-x400}"
TARGET=""
while [ $# -gt 0 ]; do
    case "$1" in
        --device) DEVICE=${2:-}; shift 2 ;;
        *) TARGET="$1"; shift ;;
    esac
done
case "$TARGET" in
    ubuntu|debian|arch|omarchy) ;;
    *) echo "usage: $0 [--device <id>] <ubuntu|debian|arch|omarchy>" >&2; exit 2 ;;
esac
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
STAGE=/data/local/tmp/oneos
SERIAL="${ANDROID_SERIAL:-$(adb get-serialno 2>/dev/null)}"
export ANDROID_SERIAL="$SERIAL"
su_() { adb -s "$SERIAL" shell "su -c '$*'"; }

su_ "grep -q \" $STAGE/rootfs \" /proc/mounts && echo mounted" | grep -q mounted && {
    echo "ERROR: a Linux session is currently mounted; return to One UI first." >&2; exit 1
}

CUR=$(su_ "cat $STAGE/rootfs.distro 2>/dev/null || echo ubuntu" | tr -d '\r')
if [ "$CUR" = "$TARGET" ]; then
    echo "Active distro is already $TARGET; refreshing scripts only."
else
    su_ "[ -f $STAGE/system.raw.$TARGET ]" || { echo "ERROR: $STAGE/system.raw.$TARGET not found on tablet (deploy $TARGET first)" >&2; exit 1; }
    su_ "set -e
        mv -f $STAGE/system.raw $STAGE/system.raw.$CUR
        [ -f $STAGE/persist.img ] && mv -f $STAGE/persist.img $STAGE/persist.img.$CUR
        mv -f $STAGE/system.raw.$TARGET $STAGE/system.raw
        [ -f $STAGE/persist.img.$TARGET ] && mv -f $STAGE/persist.img.$TARGET $STAGE/persist.img || true
        echo $TARGET > $STAGE/rootfs.distro
        echo $TARGET > $STAGE/persist.distro
        sha256sum $STAGE/system.raw | cut -d' ' -f1 > $STAGE/rootfs.id
        chmod 644 $STAGE/rootfs.distro $STAGE/persist.distro $STAGE/rootfs.id"
    echo "Switched tablet storage: $CUR -> $TARGET"
fi
sh "$ROOT/linux/common/deploy.sh" --device "$DEVICE" --distro "$TARGET" --scripts-only
