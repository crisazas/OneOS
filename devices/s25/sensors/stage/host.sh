#!/system/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): Android-side hardware bridge for
# Vibrator (IVibrator AIDL V2), Rear Flashlight LED (PM8550 torch_0 + switch_0),
# and GNSS/GPS (IGnss AIDL V4).
OUT=${X400_HW_OUT:-/data/local/tmp/oneos/rootfs/run/x400-hw}
DIR=$(cd "$(dirname "$0")" && pwd)
[ -x "$DIR/oneos_hw" ] || exit 0
mkdir -p "$OUT" && chmod 755 "$OUT" || exit 1
rm -f "$OUT/hw.sock" "$OUT/hw.host.pid"
"$DIR/oneos_hw" --socket "$OUT/hw.sock" --pidfile "$OUT/hw.host.pid" </dev/null > "$OUT/hw-host.log" 2>&1 &
HWPID=$!
echo "$HWPID" > "$OUT/hw.host.pid"
chmod 600 "$OUT/hw.host.pid"
echo "sensors host.sh: oneos_hw started ($HWPID) on $OUT/hw.sock"
