#!/bin/sh
# Runs in the guest (G0's session-inner.sh: `sh /tmp/x400/sensors/guest.sh &` after KWin is up). Needs WAYLAND_DISPLAY and the session bus in the environment.
G=/tmp/x400/sensors
ACT=/run/x400-dbus-activation
mkdir -p /run/dbus "$ACT"
rm -f "$ACT"/*.service
cp /usr/share/dbus-1/system-services/org.freedesktop.PackageKit.service \
   /usr/share/dbus-1/system-services/org.freedesktop.PolicyKit1.service \
   /usr/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service \
   /usr/share/dbus-1/system-services/org.kde.powerdevil.*.service "$ACT/" 2>/dev/null || true
# polkit has no agent here to ask anyone: the desktop user already has sudo without a password (x400/user/stage/setup.sh), so it may do what polkit guards (pkexec, Discover installing, KSystemLog's launcher)
mkdir -p /etc/polkit-1/rules.d
printf '%s\n' '// x400: the desktop user has sudo without a password; there is no authentication agent in this session' 'polkit.addRule(function(action, subject) { if (subject.user == "x400") return polkit.Result.YES; });' > /etc/polkit-1/rules.d/49-x400.rules
chmod 644 /etc/polkit-1/rules.d/49-x400.rules
if ! [ -S /run/dbus/system_bus_socket ]; then
  dbus-daemon --config-file=$G/system-bus.conf --nofork --nopidfile > /tmp/sysbus.log 2>&1 &
  sleep 1
fi
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket
for up in /usr/libexec/upowerd /usr/lib/upowerd /usr/lib/aarch64-linux-gnu/upower/upowerd; do
  [ -x "$up" ] && { "$up" > /tmp/upowerd.log 2>&1 & break; }
done
[ -f /tmp/linux-device.env ] && . /tmp/linux-device.env

# Device-specific Flashlight QuickSetting override (e.g. Qualcomm PM8550 led:torch_0 + led:switch_0 on S25)
if [ -f "$G/flashlight-main.qml" ] && [ -x "$G/oneos-hwd" ] && [ -d /usr/share/plasma/quicksettings/org.kde.plasma.quicksetting.flashlight ]; then
  FL_OVR=/usr/local/share/plasma/quicksettings/org.kde.plasma.quicksetting.flashlight
  mkdir -p "$FL_OVR/contents/ui"
  cp -f /usr/share/plasma/quicksettings/org.kde.plasma.quicksetting.flashlight/metadata.json "$FL_OVR/metadata.json" 2>/dev/null || true
  cp -f "$G/flashlight-main.qml" "$FL_OVR/contents/ui/main.qml"
  chmod 644 "$FL_OVR/metadata.json" "$FL_OVR/contents/ui/main.qml" 2>/dev/null || true
fi

# Device-specific Auto-Brightness QuickSetting (TMD4914 ambient light sensor -> panel0-backlight)
if [ -f "$G/autobrightness-main.qml" ] && [ -f "$G/autobrightness-metadata.json" ] && [ -x "$G/oneos-hwd" ]; then
  AB_QS=/usr/local/share/plasma/quicksettings/org.kde.plasma.quicksetting.autobrightness
  mkdir -p "$AB_QS/contents/ui"
  cp -f "$G/autobrightness-metadata.json" "$AB_QS/metadata.json"
  cp -f "$G/autobrightness-main.qml" "$AB_QS/contents/ui/main.qml"
  chmod 644 "$AB_QS/metadata.json" "$AB_QS/contents/ui/main.qml" 2>/dev/null || true
fi

# Device-specific NFC QuickSetting (INfc/default NCI 2.0 tag scanner)
if [ -f "$G/nfc-main.qml" ] && [ -f "$G/nfc-metadata.json" ] && [ -x "$G/oneos-hwd" ]; then
  NFC_QS=/usr/local/share/plasma/quicksettings/org.kde.plasma.quicksetting.nfc
  mkdir -p "$NFC_QS/contents/ui"
  cp -f "$G/nfc-metadata.json" "$NFC_QS/metadata.json"
  cp -f "$G/nfc-main.qml" "$NFC_QS/contents/ui/main.qml"
  chmod 644 "$NFC_QS/metadata.json" "$NFC_QS/contents/ui/main.qml" 2>/dev/null || true
fi

# Install precision Wi-Fi Positioning helper (Apple WPS + IP fallback) for oneos-hwd GeoClue2
if [ -f "$G/oneos-wps-locate" ]; then
  install -m 755 "$G/oneos-wps-locate" /usr/local/bin/oneos-wps-locate 2>/dev/null || true
fi

# Install unified OneOS Settings (SIM, PIN/Fingerprint, Hardware) + DeX Touchpad app
NEED_SYC=0
mkdir -p /usr/local/share/oneos /usr/local/share/applications
for app in oneos-dex-pad oneos-settings; do
  if [ -f "$G/$app" ] && [ -f "$G/$app.qml" ]; then
    install -m 755 "$G/$app" "/usr/local/bin/$app" 2>/dev/null || true
    install -m 644 "$G/$app.qml" "/usr/local/share/oneos/$app.qml" 2>/dev/null || true
    if [ -f "$G/$app.desktop" ]; then
      if ! cmp -s "$G/$app.desktop" "/usr/local/share/applications/$app.desktop" 2>/dev/null; then
        install -m 644 "$G/$app.desktop" "/usr/local/share/applications/$app.desktop" 2>/dev/null || true
        NEED_SYC=1
      fi
    fi
  fi
done
# Remove legacy standalone desktop duplicates now merged into Ajustes OneOS
for old in oneos-security.desktop oneos-sim-manager.desktop; do
  if [ -f "/usr/local/share/applications/$old" ]; then
    rm -f "/usr/local/share/applications/$old"
    NEED_SYC=1
  fi
done
[ -f "$G/oneos-display-ctl" ] && install -m 755 "$G/oneos-display-ctl" /usr/local/bin/oneos-display-ctl 2>/dev/null || true
[ -f "$G/oneos-security-ctl" ] && install -m 755 "$G/oneos-security-ctl" /usr/local/bin/oneos-security-ctl 2>/dev/null || true
[ -f "$G/oneos-dex-session" ] && install -m 755 "$G/oneos-dex-session" /usr/local/bin/oneos-dex-session 2>/dev/null || true
[ -f "$G/oneos-dex-kbd" ] && install -m 755 "$G/oneos-dex-kbd" /usr/local/bin/oneos-dex-kbd 2>/dev/null || true
[ -f "$G/oneos-dex-dock" ] && install -m 755 "$G/oneos-dex-dock" /usr/local/bin/oneos-dex-dock 2>/dev/null || true
[ -f "$G/oneos-dex-dock-helper" ] && install -m 755 "$G/oneos-dex-dock-helper" /usr/local/bin/oneos-dex-dock-helper 2>/dev/null || true
[ -f "$G/oneos-dex-dock.qml" ] && install -m 644 "$G/oneos-dex-dock.qml" /usr/local/share/oneos/oneos-dex-dock.qml 2>/dev/null || true
if [ -x /usr/local/bin/oneos-settings ]; then
  ln -sf /usr/local/bin/oneos-settings /usr/local/bin/oneos-security 2>/dev/null || true
fi
if [ "$NEED_SYC" = 1 ] && command -v kbuildsycoca6 >/dev/null 2>&1; then
  ( sleep 4; setpriv --reuid=12000 --regid=12000 --init-groups env HOME=/home/x400 USER=x400 XDG_RUNTIME_DIR=/run/user/12000 XDG_MENU_PREFIX=plasma- XDG_DATA_DIRS=/usr/local/share:/usr/share DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus kbuildsycoca6 --noincremental >/dev/null 2>&1 || true ) &
fi

# Add subtle ultrasonic fingerprint target ring to Plasma Mobile LockScreen (visible ONLY when fp_enrolled > 0)
LS_QML=/usr/share/plasma/shells/org.kde.plasma.mobileshell/contents/lockscreen/LockScreen.qml
if [ -w "$LS_QML" ] && ! grep -q 'oneosFpIndicator' "$LS_QML" 2>/dev/null && command -v python3 >/dev/null 2>&1; then
  [ -f "$LS_QML.orig" ] || cp -p "$LS_QML" "$LS_QML.orig"
  python3 - "$LS_QML" <<'FPPY' 2>/dev/null || true
import sys
p = sys.argv[1]
s = open(p).read()
anchor = "            // scroll up icon"
snippet = """            // OneOS: Ultrasonic fingerprint sensor target ring (shown ONLY when 1+ fingerprints are enrolled)
            Item {
                id: oneosFpIndicator
                property int fpCount: 0
                visible: fpCount > 0 && opacity > 0.02
                opacity: Math.max(0, 1 - flickable.openFactor * 2.2)
                width: 66
                height: 66
                anchors.horizontalCenter: parent.horizontalCenter
                y: Math.round(parent.height * 0.77) - height / 2

                Component.onCompleted: {
                    var xhr = new XMLHttpRequest();
                    xhr.open("GET", "file:///run/x400-hw/fp_enrolled", true);
                    xhr.onreadystatechange = function() {
                        if (xhr.readyState === XMLHttpRequest.DONE && xhr.responseText) {
                            oneosFpIndicator.fpCount = parseInt(xhr.responseText.trim()) || 0;
                        }
                    };
                    xhr.send();
                }

                Rectangle {
                    anchors.fill: parent
                    radius: width / 2
                    color: "#33000000"
                    border.color: "#cc66e0ff"
                    border.width: 2

                    Kirigami.Icon {
                        source: "fingerprint"
                        anchors.centerIn: parent
                        width: 34
                        height: 34
                        color: "#e6ffffff"
                    }
                }
            }

            // scroll up icon"""
if anchor in s and "oneosFpIndicator" not in s:
    open(p, "w").write(s.replace(anchor, snippet, 1))
FPPY
fi

# Install Knox-KDP-safe PAM module (pam_oneos.so) and /etc/pam.d/kde for Plasma Mobile lockscreen
if [ -f "$G/pam_oneos.so" ] && [ -d /usr/lib/security ]; then
  install -m 755 "$G/pam_oneos.so" /usr/lib/security/pam_oneos.so 2>/dev/null || true
  [ -f /usr/bin/unix_chkpwd ] && chmod 0755 /usr/bin/unix_chkpwd 2>/dev/null || true
  if [ -d /etc/pam.d ]; then
    cat > /etc/pam.d/kde <<'PAMEOF'
#%PAM-1.0
auth       sufficient   pam_oneos.so
auth       required     pam_deny.so
account    required     pam_permit.so
password   sufficient   pam_oneos.so
password   required     pam_deny.so
session    required     pam_permit.so
PAMEOF
    chmod 644 /etc/pam.d/kde 2>/dev/null || true
  fi
fi

# Start guest hardware daemon (org.oneos.Hardware + GeoClue2 + login1 + Fprint on system bus,
# org.sigxcpu.Feedback + CallAudio on user session bus) when host oneos_hw socket is present.
if [ -x "$G/oneos-hwd" ]; then
  n=0; while [ $n -lt 30 ] && [ ! -S /run/x400-hw/hw.sock ]; do n=$((n + 1)); sleep 0.1; done
  if [ -S /run/x400-hw/hw.sock ]; then
    if ! ps -ef 2>/dev/null | grep -v grep | grep -q 'oneos-hwd --system'; then
      "$G/oneos-hwd" --system --socket /run/x400-hw/hw.sock </dev/null > /tmp/oneos-hwd-sys.log 2>&1 &
    fi
    U=${X400_USER:-x400}
    if [ "$U" != root ] && id -u "$U" >/dev/null 2>&1; then
      UIDN=$(id -u "$U")
      SBUS="unix:path=/run/user/$UIDN/bus"
      if ! ps -ef 2>/dev/null | grep -v grep | grep -q 'oneos-hwd --haptics'; then
        setpriv --reuid="$U" --regid="$U" --init-groups env \
          XDG_RUNTIME_DIR="/run/user/$UIDN" DBUS_SESSION_BUS_ADDRESS="$SBUS" \
          "$G/oneos-hwd" --haptics --socket /run/x400-hw/hw.sock </dev/null > /tmp/oneos-hwd-haptics.log 2>&1 &
      fi
    fi
  fi
fi

# --rotate: the display helper, capture and inputd follow KWin's output rotation (x400/display/ROTATION.md);
# DISPLAY_AUTO_ROTATE=0 / X400_ROTATE=0 disables our tablet rotation hook so Plasma Mobile / KScreen owns orientation.
ROT=${X400_ROTATE:-${DISPLAY_AUTO_ROTATE:-1}}
AX_ARGS=""
[ -n "${SENSOR_AXES:-}" ] && AX_ARGS="--axes $SENSOR_AXES"
if [ "$ROT" = 1 ]; then
  exec $G/x400-sensord $AX_ARGS --rotate --hook $G/x400-rotate-hook > /tmp/sensord.log 2>&1
elif [ -n "$AX_ARGS" ]; then
  exec $G/x400-sensord $AX_ARGS > /tmp/sensord.log 2>&1
else
  echo "x400-sensord: skipped (DISPLAY_AUTO_ROTATE=0 and SENSOR_AXES unset)" > /tmp/sensord.log
fi
