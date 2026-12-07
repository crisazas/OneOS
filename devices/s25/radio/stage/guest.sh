#!/bin/sh
# OneOS Linux (Galaxy S25 SM-S931B): guest-side Wi-Fi (NetworkManager + wpa_supplicant on wlan0/cnss_pci).
# Starts automatically when enable-wifi exists; `guest.sh stop` stops by PID file before returning to One UI.
G=${X400_RADIO_G:-/tmp/x400/radio}
RUN=/run/x400-radio
LOG=/tmp/x400-radio.log
log() { echo "$(date +%T) radio: $*" >> "$LOG"; }
on() { [ -f "$G/enable-$1" ] || [ -f "$RUN/enable-$1" ]; }
alive() { [ -f "$RUN/$1.pid" ] && kill -0 "$(cat "$RUN/$1.pid")" 2>/dev/null; }
stop_pid() { [ -f "$RUN/$1.pid" ] && kill "$2" "$(cat "$RUN/$1.pid")" 2>/dev/null; }

if [ "$1" = stop ]; then
  log "stop"
  stop_pid bluetoothd -TERM
  stop_pid nm -TERM
  sleep 1
  stop_pid wpa -TERM
  [ -f "$RUN/nm.pid" ] && ip addr flush dev wlan0 2>/dev/null
  rm -f "$RUN"/*.pid
  exit 0
fi

mkdir -p "$RUN" && chmod 700 "$RUN"
mkdir -p /etc/NetworkManager/system-connections /var/lib/NetworkManager /var/lib/bluetooth /run/NetworkManager /run/wpa_supplicant /run/dbus /run/udev/data
chmod 700 /etc/NetworkManager/system-connections /var/lib/bluetooth
[ -e /etc/resolv.conf ] || ln -sf /run/NetworkManager/resolv.conf /etc/resolv.conf

wait_bus() {
  n=0
  while [ $n -lt 100 ] && [ ! -S /run/dbus/system_bus_socket ]; do n=$((n + 1)); sleep 0.1; done
  [ -S /run/dbus/system_bus_socket ]
}

if on wifi && alive nm && alive wpa; then
  log "wifi: already running (wpa_supplicant $(cat "$RUN/wpa.pid"), NetworkManager $(cat "$RUN/nm.pid"))"
elif on wifi; then
  log "wifi: enabled"
  wait_bus || { log "wifi: no system bus, giving up"; exit 1; }
  export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket

  # Wait briefly for host.sh to finish exporting saved Wi-Fi networks and wlan_table
  n=0; while [ $n -lt 30 ] && [ ! -f "$RUN/ready" ]; do n=$((n + 1)); sleep 0.1; done

  WLAN_TABLE=$(tr -d ' \r\n' < "$RUN/wlan_table" 2>/dev/null || true)
  case "$WLAN_TABLE" in ''|*[!0-9]*) WLAN_TABLE=1044 ;; esac

  # Seed udev initialized entry for wlan0 so NetworkManager does not leave it "unmanaged (platform-init)"
  idx=$(cat /sys/class/net/wlan0/ifindex 2>/dev/null)
  [ -n "$idx" ] && printf 'I:%s\nE:INTERFACE=wlan0\nG:oneos\n' "$(( $(date +%s) * 1000000 ))" > "/run/udev/data/n$idx"

  # Clear stale Android IP/routes on wlan0 before NetworkManager takes over cleanly
  ip addr flush dev wlan0 2>/dev/null || true
  ip link set wlan0 up 2>/dev/null || true

  for f in "$RUN"/*.nmconnection; do
    [ -f "$f" ] && install -m 600 "$f" /etc/NetworkManager/system-connections/
  done

  sed "s/@WLAN_TABLE@/$WLAN_TABLE/g" "$G/conf/NetworkManager.conf" > /run/NetworkManager/s25.conf
  chmod 644 /run/NetworkManager/s25.conf

  wpa_supplicant -u -O /run/wpa_supplicant >> /tmp/wpa_supplicant.log 2>&1 &
  echo $! > "$RUN/wpa.pid"
  sleep 0.8
  NetworkManager --no-daemon --config=/run/NetworkManager/s25.conf --config-dir=/nonexistent --pid-file="$RUN/nm-own.pid" >> /tmp/NetworkManager.log 2>&1 &
  echo $! > "$RUN/nm.pid"
  log "wifi: wpa_supplicant $(cat "$RUN/wpa.pid"), NetworkManager $(cat "$RUN/nm.pid") (route-table=$WLAN_TABLE)"
fi
exit 0
