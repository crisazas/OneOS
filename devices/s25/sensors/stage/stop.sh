#!/system/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): stops oneos_hw cleanly on return to One UI
# (releases any touchscreen EVIOCGRAB, turns torch LED off, stops vibrator, stops & closes IGnss/NFC).
OUT=${X400_HW_OUT:-/data/local/tmp/oneos/rootfs/run/x400-hw}
PIDF="$OUT/hw.host.pid"
PIDS=""
if [ -f "$PIDF" ]; then
    P=$(cat "$PIDF" 2>/dev/null || true)
    [ -n "$P" ] && PIDS="$P"
    rm -f "$PIDF"
fi
for p in $(pidof oneos_hw 2>/dev/null || true); do
    PIDS="$PIDS $p"
done
for P in $PIDS; do
    if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then
        kill -TERM "$P" 2>/dev/null || true
    fi
done
n=0
while [ $n -lt 20 ] && pidof oneos_hw >/dev/null 2>&1; do
    n=$((n + 1)); sleep 0.1
done
for p in $(pidof oneos_hw 2>/dev/null || true); do
    kill -KILL "$p" 2>/dev/null || true
done
rm -f "$OUT/hw.sock"
chmod 0660 /dev/input/event7 2>/dev/null || true
echo "sensors stop.sh: oneos_hw stopped"
