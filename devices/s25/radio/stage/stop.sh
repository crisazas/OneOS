#!/system/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): runs on Android side during return to One UI.
# Stops oneos_bthci cleanly via SIGTERM so it calls IBluetoothHci::close() before
# One UI's com.android.bluetooth restarts.
OUT=${X400_RADIO_OUT:-/data/local/tmp/oneos/rootfs/run/x400-radio}
PIDF="$OUT/bthci.host.pid"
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
rm -f "$OUT/bthci.sock"
echo "radio stop.sh: oneos_bthci stopped"
