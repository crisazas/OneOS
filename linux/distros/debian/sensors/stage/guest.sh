#!/bin/sh
# Runs in the guest (G0's session-inner.sh: `sh /tmp/x400/sensors/guest.sh &` after KWin is up). Needs WAYLAND_DISPLAY and the session bus in the environment.
G=/tmp/x400/sensors
ACT=/run/x400-dbus-activation
mkdir -p /run/dbus "$ACT"
rm -f "$ACT"/*.service
cp /usr/share/dbus-1/system-services/org.freedesktop.PackageKit.service /usr/share/dbus-1/system-services/org.freedesktop.PolicyKit1.service "$ACT/" 2>/dev/null || true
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
# --rotate: the display helper, capture and inputd follow KWin's output rotation (x400/display/ROTATION.md); X400_ROTATE=0 turns it off
if [ "${X400_ROTATE:-1}" = 1 ]; then
  exec $G/x400-sensord --rotate --hook $G/x400-rotate-hook > /tmp/sensord.log 2>&1
else
  exec $G/x400-sensord > /tmp/sensord.log 2>&1
fi
