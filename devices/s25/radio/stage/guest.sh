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
  n=0; while [ $n -lt 20 ] && alive bluetoothd; do n=$((n + 1)); sleep 0.1; done
  stop_pid btattach -TERM
  sleep 0.3
  stop_pid bthci-pty -TERM
  stop_pid nm -TERM
  sleep 1
  stop_pid volted -TERM
  n=0; while [ $n -lt 20 ] && alive volted; do n=$((n + 1)); sleep 0.1; done
  stop_pid mm -TERM
  n=0; while [ $n -lt 20 ] && alive mm; do n=$((n + 1)); sleep 0.1; done
  stop_pid wpa -TERM
  [ -f "$RUN/nm.pid" ] && ip addr flush dev wlan0 2>/dev/null
  rm -f "$RUN"/*.pid "$RUN/bthci.pty" "$RUN/sim-meta.txt"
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

  # Install Wi-Fi Hotspot policy-routing & NAT dispatcher hook for NetworkManager
  if [ -f "$G/90-oneos-hotspot" ]; then
    mkdir -p /etc/NetworkManager/dispatcher.d
    install -m 755 -o 0 -g 0 "$G/90-oneos-hotspot" /etc/NetworkManager/dispatcher.d/90-oneos-hotspot
  fi

  # Start cellular ModemManager1 bridge (oneos-mm) BEFORE NetworkManager so NM sees SIM + eSIM immediately
  if on cellular && ! alive mm; then
    # Install Dual-SIM CLI, Kirigami SIM Manager app, Mobile Data quicksetting override,
    # and Dual-SIM + RAT (5G/LTE/3G/E) status bar indicator (all BEFORE plasmashell starts).
    SIM_CONF=/home/x400/.config/oneos-sim.conf
    if [ ! -d /home/x400/.config ]; then
      mkdir -p /home/x400/.config
      chown 12000:12000 /home/x400 /home/x400/.config 2>/dev/null || true
    fi
    if [ ! -f "$SIM_CONF" ]; then
      printf 'data_slot=0\nvoice_slot=-1\nsms_slot=0\n' > "$SIM_CONF"
      chown 12000:12000 "$SIM_CONF" 2>/dev/null || true
      chmod 644 "$SIM_CONF" 2>/dev/null || true
    fi
    [ -f "$G/oneos-sim-ctl" ] && install -m 755 "$G/oneos-sim-ctl" /usr/local/bin/oneos-sim-ctl
    if [ -f "$G/oneos-sim-manager" ] && [ -f "$G/oneos-sim-manager.qml" ]; then
      mkdir -p /usr/local/share/oneos /usr/local/share/applications
      install -m 755 "$G/oneos-sim-manager" /usr/local/bin/oneos-sim-manager
      install -m 644 "$G/oneos-sim-manager.qml" /usr/local/share/oneos/oneos-sim-manager.qml
      if [ -f "$G/oneos-sim-manager.desktop" ]; then
        if ! cmp -s "$G/oneos-sim-manager.desktop" /usr/local/share/applications/oneos-sim-manager.desktop 2>/dev/null; then
          install -m 644 "$G/oneos-sim-manager.desktop" /usr/local/share/applications/oneos-sim-manager.desktop
          touch "$RUN/need-ksycoca"
        fi
      fi
    fi
    if [ -f "$G/mobiledata-main.qml" ] && [ -d /usr/share/plasma/quicksettings/org.kde.plasma.quicksetting.mobiledata ]; then
      MD_OVR=/usr/local/share/plasma/quicksettings/org.kde.plasma.quicksetting.mobiledata
      mkdir -p "$MD_OVR/contents/ui"
      cp -f /usr/share/plasma/quicksettings/org.kde.plasma.quicksetting.mobiledata/metadata.json "$MD_OVR/metadata.json" 2>/dev/null || true
      install -m 644 "$G/mobiledata-main.qml" "$MD_OVR/contents/ui/main.qml"
    fi
    MS_QML=/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell
    if [ -f "$G/SignalStrengthIndicator.qml" ] && [ -f "$MS_QML/SignalStrengthIndicator.qml" ]; then
      [ -f "$MS_QML/SignalStrengthIndicator.qml.orig" ] || cp -p "$MS_QML/SignalStrengthIndicator.qml" "$MS_QML/SignalStrengthIndicator.qml.orig"
      install -m 644 "$G/SignalStrengthIndicator.qml" "$MS_QML/SignalStrengthIndicator.qml"
    fi
    if [ -f "$MS_QML/StatusBar.qml" ] && command -v python3 >/dev/null 2>&1; then
      [ -f "$MS_QML/StatusBar.qml.orig" ] || cp -p "$MS_QML/StatusBar.qml" "$MS_QML/StatusBar.qml.orig"
      python3 -c '
p = "/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/StatusBar.qml"
s = open(p).read()
old = """                    MobileShell.SignalStrengthIndicator {
                        showLabel: false
                        visible: root.showTime
                        internetIndicator: internetIndicatorItem
                        implicitHeight: mainRow.rowHeight
                        Layout.preferredWidth: height
                    }"""
new = old.replace("Layout.preferredWidth: height", "Layout.preferredWidth: implicitWidth")
if old in s:
    open(p, "w").write(s.replace(old, new, 1))
' 2>/dev/null || true
    fi
    # Ensure GNOME Calls shows the SIM selector when voice_slot=-1 (default)
    if grep -q '^voice_slot=-1' "$SIM_CONF" 2>/dev/null; then
      setpriv --reuid=12000 --regid=12000 --init-groups env HOME=/home/x400 XDG_RUNTIME_DIR=/run/user/12000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus \
        gsettings set org.gnome.Calls auto-use-default-origins false 2>/dev/null || true
    fi

    if [ -f "$RUN/telephony.db" ] && [ -f "$G/seed-cellular-apns.py" ] && command -v python3 >/dev/null 2>&1; then
      python3 "$G/seed-cellular-apns.py" "$WLAN_TABLE" >> "$LOG" 2>&1 || true
    fi
    n=0; while [ $n -lt 50 ] && [ ! -S "$RUN/ril.sock" ]; do n=$((n + 1)); sleep 0.1; done
    if [ -S "$RUN/ril.sock" ] && [ -x "$G/oneos-mm" ]; then
      "$G/oneos-mm" --socket "$RUN/ril.sock" --volte-socket "$RUN/volte.sock" </dev/null >> /tmp/oneos-mm.log 2>&1 &
      echo $! > "$RUN/mm.pid"
      sleep 0.8
      log "cellular: oneos-mm $(cat "$RUN/mm.pid") on $RUN/ril.sock"
      if [ -x "$G/oneos-volted" ] && command -v python3 >/dev/null 2>&1; then
        python3 "$G/oneos-volted" --ril-socket "$RUN/ril.sock" --socket "$RUN/volte.sock" --slots 0,1 </dev/null >> /tmp/oneos-volted.log 2>&1 &
        echo $! > "$RUN/volted.pid"
        log "cellular: oneos-volted $(cat "$RUN/volted.pid") started (Dual-SIM VoLTE + IMS SMS)"
      fi
    else
      log "cellular: ril.sock or oneos-mm missing"
    fi
  fi

  sed "s/@WLAN_TABLE@/$WLAN_TABLE/g" "$G/conf/NetworkManager.conf" > /run/NetworkManager/s25.conf
  chmod 644 /run/NetworkManager/s25.conf

  wpa_supplicant -u -O /run/wpa_supplicant >> /tmp/wpa_supplicant.log 2>&1 &
  echo $! > "$RUN/wpa.pid"
  sleep 0.8
  NetworkManager --no-daemon --config=/run/NetworkManager/s25.conf --config-dir=/nonexistent --pid-file="$RUN/nm-own.pid" >> /tmp/NetworkManager.log 2>&1 &
  echo $! > "$RUN/nm.pid"
  log "wifi: wpa_supplicant $(cat "$RUN/wpa.pid"), NetworkManager $(cat "$RUN/nm.pid") (route-table=$WLAN_TABLE)"
  if [ -f "$RUN/need-ksycoca" ] && command -v kbuildsycoca6 >/dev/null 2>&1; then
    rm -f "$RUN/need-ksycoca"
    ( sleep 4; setpriv --reuid=12000 --regid=12000 --init-groups env HOME=/home/x400 USER=x400 XDG_RUNTIME_DIR=/run/user/12000 XDG_MENU_PREFIX=plasma- XDG_DATA_DIRS=/usr/local/share:/usr/share DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus kbuildsycoca6 --noincremental >/dev/null 2>&1 || true ) &
  fi
fi

if on bt && alive bluetoothd && alive btattach && alive bthci-pty; then
  log "bt: already running (bthci-pty $(cat "$RUN/bthci-pty.pid"), btattach $(cat "$RUN/btattach.pid"), bluetoothd $(cat "$RUN/bluetoothd.pid"))"
elif on bt; then
  log "bt: enabled"
  wait_bus || { log "bt: no system bus, giving up"; exit 1; }
  export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket

  # Wait for Android-side oneos_bthci Unix socket
  n=0; while [ $n -lt 50 ] && [ ! -S "$RUN/bthci.sock" ]; do n=$((n + 1)); sleep 0.1; done
  if [ ! -S "$RUN/bthci.sock" ]; then
    log "bt: $RUN/bthci.sock did not appear (is oneos_bthci running on Android?)"
  elif [ ! -x "$G/bthci-pty" ]; then
    log "bt: $G/bthci-pty missing"
  else
    rm -f "$RUN/bthci.pty"
    "$G/bthci-pty" --socket "$RUN/bthci.sock" --pty-file "$RUN/bthci.pty" </dev/null >> /tmp/bthci-pty.log 2>&1 &
    echo $! > "$RUN/bthci-pty.pid"
    n=0; while [ $n -lt 50 ] && [ ! -s "$RUN/bthci.pty" ]; do n=$((n + 1)); sleep 0.1; done
    PTY=$(tr -d '\r\n' < "$RUN/bthci.pty" 2>/dev/null || true)
    if [ -z "$PTY" ]; then
      log "bt: bthci-pty created no pty"
      stop_pid bthci-pty -TERM
    else
      btattach -B "$PTY" -P h4 </dev/null >> /tmp/btattach.log 2>&1 &
      echo $! > "$RUN/btattach.pid"
      n=0; while [ $n -lt 50 ] && [ ! -d /sys/class/bluetooth/hci0 ]; do n=$((n + 1)); sleep 0.1; done
      install -m 644 "$G/conf/bluetooth-main.conf" /run/x400-bluetooth-main.conf
      BTD=""
      for b in /usr/lib/bluetooth/bluetoothd /usr/libexec/bluetooth/bluetoothd; do
        [ -x "$b" ] && { BTD=$b; break; }
      done
      if [ -n "$BTD" ]; then
        "$BTD" -n -f /run/x400-bluetooth-main.conf </dev/null >> /tmp/bluetoothd.log 2>&1 &
        echo $! > "$RUN/bluetoothd.pid"
      fi
      log "bt: bthci-pty $(cat "$RUN/bthci-pty.pid") on $PTY, btattach $(cat "$RUN/btattach.pid"), bluetoothd $(cat "$RUN/bluetoothd.pid" 2>/dev/null || echo none), hci0=$([ -d /sys/class/bluetooth/hci0 ] && echo up || echo missing)"
    fi
  fi
fi
exit 0
