#!/system/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): runs on Android side as root in the session mount namespace.
# Exports One UI's saved Wi-Fi networks into NetworkManager keyfiles under /run/x400-radio (tmpfs)
# and detects Android netd's dynamic routing table ID for wlan0 (e.g. 1044 on S25).
STORE=${X400_RADIO_STORE:-/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml}
OUT=${X400_RADIO_OUT:-/data/local/tmp/oneos/rootfs/run/x400-radio}
BB=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    [ -x "$c" ] && { BB=$c; break; }
done
[ -n "$BB" ] || { echo "radio host.sh: no busybox"; exit 1; }
umask 077
mkdir -p "$OUT"
rm -f "$OUT"/*.nmconnection "$OUT"/ready "$OUT"/bt_addr "$OUT"/.records "$OUT"/wlan_table
mkdir -p "$OUT" && chmod 700 "$OUT" || { echo "radio host.sh: cannot create $OUT"; exit 1; }

# Detect Android netd's routing table number for wlan0 (falls back to 1044 on S25)
WLAN_TABLE=$($BB awk '$2 == "wlan0" { print $1; exit }' /data/misc/net/rt_tables 2>/dev/null)
case "$WLAN_TABLE" in
    ''|*[!0-9]*) WLAN_TABLE=1044 ;;
esac
printf '%s\n' "$WLAN_TABLE" > "$OUT/wlan_table"
echo "radio host.sh: wlan0 route-table=$WLAN_TABLE"

n=0
SEP=$(printf '\001')
if [ -r "$STORE" ]; then
    $BB awk -v SEP="$SEP" '
    function unq(s) { gsub(/&quot;/, "\"", s); gsub(/&apos;/, "\047", s); gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s); gsub(/&amp;/, "\\&", s); return s }
    /<Network>/ { inn = 1; ssid = ""; psk = ""; types = ""; recent = 0; hidden = 0; next }
    inn && /name="SSID"/ { s = $0; sub(/^[^>]*>/, "", s); sub(/<.*/, "", s); ssid = unq(s) }
    inn && /name="PreSharedKey"/ { s = $0; sub(/^[^>]*>/, "", s); sub(/<.*/, "", s); psk = unq(s) }
    inn && /name="SecurityType"/ { s = $0; sub(/.*value="/, "", s); sub(/".*/, "", s); types = types " " s }
    inn && /name="IsMostRecentlyConnected" value="true"/ { recent = 1 }
    inn && /name="HiddenSSID" value="true"/ { hidden = 1 }
    /<\/Network>/ { inn = 0; print ssid SEP psk SEP types SEP recent SEP hidden }
    ' "$STORE" > "$OUT/.records" 2>/dev/null
    while IFS="$SEP" read -r ssid psk types recent hidden; do
        [ -n "$ssid" ] || continue
        case "$ssid" in \"*\") ssid=${ssid#\"}; ssid=${ssid%\"} ;; *) continue ;; esac
        case "$types" in
            *" 2"*) km=wpa-psk ;;
            *" 4"*) km=sae ;;
            *" 0"*) km=none ;;
            *) continue ;;
        esac
        if [ "$km" != none ]; then
            case "$psk" in
                \"*\") psk=${psk#\"}; psk=${psk%\"} ;;
                *) [ ${#psk} -eq 64 ] || continue ;;
            esac
            [ ${#psk} -ge 8 ] || continue
        fi
        n=$((n + 1))
        id=$(printf '%s' "$ssid" | $BB md5sum | $BB cut -c1-32)
        uuid=$(printf '%s' "$id" | $BB sed 's/^\(........\)\(....\)\(....\)\(....\)\(............\).*/\1-\2-\3-\4-\5/')
        esc() { printf '%s' "$1" | $BB sed 's/\\/\\\\/g'; }
        f="$OUT/s25-android-$n.nmconnection"
        {
            echo "[connection]"
            printf '%s\n' "id=$(esc "$ssid")"
            echo "uuid=$uuid"
            echo "type=wifi"
            echo "interface-name=wlan0"
            echo "autoconnect=true"
            [ "$recent" = 1 ] && echo "autoconnect-priority=10"
            echo
            echo "[wifi]"
            echo "mode=infrastructure"
            printf '%s\n' "ssid=$(esc "$ssid")"
            [ "$hidden" = 1 ] && echo "hidden=true"
            if [ "$km" != none ]; then
                echo
                echo "[wifi-security]"
                echo "key-mgmt=$km"
                printf '%s\n' "psk=$(esc "$psk")"
            fi
            echo
            echo "[ipv4]"
            echo "method=auto"
            echo "route-table=$WLAN_TABLE"
            echo
            echo "[ipv6]"
            echo "method=auto"
            echo "route-table=$WLAN_TABLE"
        } > "$f"
        chmod 600 "$f"
        echo "radio host.sh: wrote $(basename "$f") (security $km)"
    done < "$OUT/.records"
    rm -f "$OUT/.records"
else
    echo "radio host.sh: $STORE not readable"
fi
[ -r /mnt/vendor/efs/bluetooth/bt_addr ] && { cp /mnt/vendor/efs/bluetooth/bt_addr "$OUT/bt_addr" && chmod 600 "$OUT/bt_addr" && echo "radio host.sh: Bluetooth address copied"; }
echo "radio host.sh: $n connection(s) in $OUT"
: > "$OUT/ready"

# Bluetooth AIDL HCI bridge (android.hardware.bluetooth.IBluetoothHci/default <-> $OUT/bthci.sock)
DIR=$(cd "$(dirname "$0")" && pwd)
if { [ -f "$DIR/enable-bt" ] || [ -f "$OUT/enable-bt" ]; } && [ -x "$DIR/oneos_bthci" ]; then
    # Wait briefly if Android's com.android.bluetooth is still tearing down
    n=0
    while [ $n -lt 20 ] && pidof com.android.bluetooth >/dev/null 2>&1; do
        n=$((n + 1)); sleep 0.1
    done
    rm -f "$OUT/bthci.sock" "$OUT/bthci.host.pid"
    "$DIR/oneos_bthci" --socket "$OUT/bthci.sock" </dev/null > "$OUT/bthci-host.log" 2>&1 &
    BTPID=$!
    echo "$BTPID" > "$OUT/bthci.host.pid"
    chmod 600 "$OUT/bthci.host.pid"
    echo "radio host.sh: oneos_bthci started ($BTPID) on $OUT/bthci.sock"
fi

# Cellular SIM + eSIM AIDL V3 RIL bridge (android.hardware.radio.* -> $OUT/ril.sock)
if { [ -f "$DIR/enable-cellular" ] || [ -f "$OUT/enable-cellular" ]; } && [ -x "$DIR/oneos_ril" ]; then
    rm -f "$OUT/ril.sock" "$OUT/ril.host.pid" "$OUT/telephony.db" "$OUT/sim-meta.txt"
    TDB=/data/user_de/0/com.android.providers.telephony/databases/telephony.db
    if [ -r "$TDB" ]; then
        cp "$TDB" "$OUT/telephony.db" && chmod 600 "$OUT/telephony.db"
        echo "radio host.sh: copied telephony.db for APN auto-seeding"
    fi
    # Samsung RILD's LoadSimOperator() reads gsm.sim.operator.numeric during IMS PDN setup;
    # if empty after a quick switch from One UI, pre-seed it from gsm.operator.numeric before oneos_ril starts.
    cur_sim_op=$(getprop gsm.sim.operator.numeric 2>/dev/null | tr -d '\r\n' || true)
    if [ -z "$cur_sim_op" ] || [ "$cur_sim_op" = "," ]; then
        net_op=$(getprop gsm.operator.numeric 2>/dev/null | tr -d '\r\n' || true)
        if [ -n "$net_op" ] && [ "$net_op" != "," ]; then
            setprop gsm.sim.operator.numeric "$net_op" 2>/dev/null || true
            echo "radio host.sh: pre-seeded gsm.sim.operator.numeric=$net_op"
        fi
    fi
    "$DIR/oneos_ril" --socket "$OUT/ril.sock" --pidfile "$OUT/ril.host.pid" </dev/null > "$OUT/ril-host.log" 2>&1 &
    RILPID=$!
    echo "$RILPID" > "$OUT/ril.host.pid"
    chmod 600 "$OUT/ril.host.pid"
    echo "radio host.sh: oneos_ril started ($RILPID) on $OUT/ril.sock"
fi

# Allow Wi-Fi Hotspot forwarding past Android's default `tetherctrl_FORWARD -j DROP`
# (inactive unless Linux enables net.ipv4.ip_forward=1 via 90-oneos-hotspot; cleaned up in stop.sh).
if [ -x /system/bin/iptables ]; then
    /system/bin/iptables -C tetherctrl_FORWARD -i wlan0 -j ACCEPT 2>/dev/null || \
        /system/bin/iptables -I tetherctrl_FORWARD 1 -i wlan0 -j ACCEPT 2>/dev/null || true
    /system/bin/iptables -C tetherctrl_FORWARD -o wlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
        /system/bin/iptables -I tetherctrl_FORWARD 1 -o wlan0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
fi
