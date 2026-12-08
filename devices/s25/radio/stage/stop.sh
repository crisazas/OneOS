#!/system/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): runs on Android side during return to One UI.
# Stops oneos_bthci (calls IBluetoothHci::close()) and oneos_ril (calls deactivateDataCall
# on any Linux-owned CIDs) cleanly via SIGTERM before One UI resumes.
OUT=${X400_RADIO_OUT:-/data/local/tmp/oneos/rootfs/run/x400-radio}
stop_host_daemon() {
    PIDF="$OUT/$1.host.pid"
    if [ -f "$PIDF" ]; then
        P=$(cat "$PIDF" 2>/dev/null || true)
        if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then
            kill -TERM "$P" 2>/dev/null || true
            n=0
            while [ $n -lt 25 ] && kill -0 "$P" 2>/dev/null; do
                n=$((n + 1)); sleep 0.1
            done
            kill -KILL "$P" 2>/dev/null || true
        fi
        rm -f "$PIDF"
    fi
}
stop_host_daemon bthci
stop_host_daemon ril
if [ -x /system/bin/iptables ]; then
    /system/bin/iptables -D tetherctrl_FORWARD -i wlan0 -j ACCEPT 2>/dev/null || true
    /system/bin/iptables -D tetherctrl_FORWARD -o wlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
fi
echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
rm -f "$OUT/bthci.sock" "$OUT/ril.sock" "$OUT/telephony.db" "$OUT/sim-meta.txt"
echo "radio stop.sh: oneos_bthci and oneos_ril stopped"
