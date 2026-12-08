#!/bin/sh
# Runs in the guest after Plasma is up (G0's session-inner.sh: `sh /tmp/x400/input/guest.sh &`). inputd itself is started by session-inner.sh.
[ -f /tmp/linux-device.env ] && . /tmp/linux-device.env
find_input_dev() {
  want=$1; fb=$2
  if [ -n "$want" ]; then
    for nf in /sys/class/input/event*/device/name; do
      [ -r "$nf" ] || continue
      if [ "$(cat "$nf" 2>/dev/null)" = "$want" ]; then
        ev=${nf#/sys/class/input/}; ev=${ev%%/*}
        [ -c "/dev/input/$ev" ] && { echo "/dev/input/$ev"; return 0; }
      fi
    done
  fi
  echo "$fb"
}
KEY_UP=$(find_input_dev "${INPUT_KEY_UP_NAME:-}" "${INPUT_KEY_UP:-}")
KEY_DOWN=$(find_input_dev "${INPUT_KEY_DOWN_NAME:-}" "${INPUT_KEY_DOWN:-}")
KEY_PWR=$(find_input_dev "${INPUT_KEY_PWR_NAME:-}" "${INPUT_KEY_PWR:-}")
ARGS=""
[ -n "$KEY_UP" ] && ARGS="$ARGS --up $KEY_UP"
[ -n "$KEY_DOWN" ] && ARGS="$ARGS --down $KEY_DOWN"
[ -n "$KEY_PWR" ] && ARGS="$ARGS --pwr $KEY_PWR"
[ -n "${BACKLIGHT_DIR:-}" ] && ARGS="$ARGS --bl $BACKLIGHT_DIR"
[ "${INPUT_KEYS_GRAB:-0}" = 1 ] && ARGS="$ARGS --grab"
# Keep side-keys daemon (Volume Up/Down + Power) alive for the entire Wayland session
: > /tmp/keys.log
while pidof kwin_wayland >/dev/null 2>&1 || pidof labwc >/dev/null 2>&1 || pidof cosmic-comp >/dev/null 2>&1; do
  /tmp/keys $ARGS >> /tmp/keys.log 2>&1
  pidof kwin_wayland >/dev/null 2>&1 || pidof labwc >/dev/null 2>&1 || pidof cosmic-comp >/dev/null 2>&1 || break
  sleep 1
done
