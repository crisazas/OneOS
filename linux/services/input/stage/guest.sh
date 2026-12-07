#!/bin/sh
# Runs in the guest after Plasma is up (G0's session-inner.sh: `sh /tmp/x400/input/guest.sh &`). inputd itself is started by session-inner.sh.
[ -f /tmp/linux-device.env ] && . /tmp/linux-device.env
ARGS=""
[ -n "${INPUT_KEY_UP:-}" ] && ARGS="$ARGS --up $INPUT_KEY_UP"
[ -n "${INPUT_KEY_DOWN:-}" ] && ARGS="$ARGS --down $INPUT_KEY_DOWN"
[ -n "${INPUT_KEY_PWR:-}" ] && ARGS="$ARGS --pwr $INPUT_KEY_PWR"
[ -n "${BACKLIGHT_DIR:-}" ] && ARGS="$ARGS --bl $BACKLIGHT_DIR"
[ "${INPUT_KEYS_GRAB:-0}" = 1 ] && ARGS="$ARGS --grab"
exec /tmp/keys $ARGS > /tmp/keys.log 2>&1
