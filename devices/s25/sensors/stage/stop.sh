#!/system/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): stops oneos_hw cleanly on return to One UI
# (turns torch LED off, stops vibrator, stops & closes IGnss).
OUT=${X400_HW_OUT:-/data/local/tmp/oneos/rootfs/run/x400-hw}
PIDF="$OUT/hw.host.pid"
if [ -f "$PIDF" ]; then
    P=$(cat "$PIDF" 2>/dev/null || true)
    if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then
        kill -TERM "$P" 2>/dev/null || true
        n=0
        while [ $n -lt 20 ] && kill -0 "$P" 2>/dev/null; do
            n=$((n + 1)); sleep 0.1
        done
        kill -KILL "$P" 2>/dev/null || true
    fi
    rm -f "$PIDF"
fi
rm -f "$OUT/hw.sock"
echo "sensors stop.sh: oneos_hw stopped"
