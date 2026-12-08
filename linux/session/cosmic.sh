#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: COSMIC (System76) direct zero-copy Wayland launcher (wlhost -> X400Display).
# Sourced by linux/common/session-inner.sh after linux/session/common.sh.
# shellcheck disable=SC2154

echo "x400: desktop environment = COSMIC (direct zero-copy wlhost -> X400Display)" >> /tmp/gpu-choice.txt
rm -f "$XDG_RUNTIME_DIR/wayland-host" "$XDG_RUNTIME_DIR/wayland-host.lock" /tmp/fb/fb.bin /tmp/fb/fb.bin.sock
/tmp/wlhost --socket wayland-host --fb /tmp/fb/fb.bin --width "$DISP_W" --height "$DISP_H" --hz "$DISP_HZ" --rot "$DISP_ROT" \
  --touch "$TOUCH_DEV" $PEN_ARG --grab > /tmp/wlhost.log 2>&1 &
WLHOST_PID=$!
n=0; while [ $n -lt 50 ] && [ ! -S "$XDG_RUNTIME_DIR/wayland-host" ]; do sleep 0.1; n=$((n + 1)); done

grp sensors
grp radio
grp shortcuts
grp input

# Ensure COSMIC maps virtual winit touchscreen/input devices to WINIT-0 (workaround for upstream cosmic-comp #2687/#3351)
CC_CFG="$UH/.config/cosmic/com.system76.CosmicComp/v1"
mkdir -p "$CC_CFG"
if [ ! -f "$CC_CFG/input_default" ]; then
  printf '(state: Enabled, map_to_output: Some("WINIT-0"))\n' > "$CC_CFG/input_default"
fi
if [ ! -f "$CC_CFG/input_devices" ]; then
  printf '{"winit": (state: Enabled, map_to_output: Some("WINIT-0")), "Virtual Winit device": (state: Enabled, map_to_output: Some("WINIT-0"))}\n' > "$CC_CFG/input_devices"
fi
if [ ! -f "$CC_CFG/cursor_hide" ]; then
  printf '(idle_timeout: None, fullscreen_idle_timeout: None, while_typing: false, after_touch: false)\n' > "$CC_CFG/cursor_hide"
fi
[ "$U" != root ] && chown -R "$UIDN:$UIDN" "$UH/.config/cosmic" 2>/dev/null || true

# Pre-seed COSMIC output scale (default 150% = 1.5 -> 1408x880 logical) BEFORE cosmic-comp starts
CC_STATE="$UH/.local/state/cosmic-comp"
mkdir -p "$CC_STATE"
SC="${ONEOS_SCALE:-${DISPLAY_SCALE_COSMIC:-1.5}}"
if [ ! -f "$CC_STATE/outputs.ron" ]; then
  cat > "$CC_STATE/outputs.ron" <<OUTRON
(
    config: {
        [
            (
                connector: "WINIT-0",
                make: "COSMIC",
                model: "WINIT-0",
            ),
        ]: [
            (
                mode: ((${DISP_W}, ${DISP_H}), Some(60000)),
                vrr: r#true,
                scale: ${SC},
                transform: Flipped180,
                position: (0, 0),
                enabled: r#true,
                xwayland_primary: false,
            ),
        ],
    },
)
OUTRON
  echo "x400: pre-seeded COSMIC outputs.ron at ${SC}x" >> /tmp/gpu-choice.txt
fi
[ "$U" != root ] && chown -R "$UIDN:$UIDN" "$UH/.local/state" 2>/dev/null || true

# Start power-profiles-daemon on system D-Bus if installed (COSMIC Settings -> Power profiles backend)
if [ -S /run/dbus/system_bus_socket ] && [ -x /usr/lib/power-profiles-daemon ] && ! pidof power-profiles-daemon >/dev/null 2>&1; then
  /usr/lib/power-profiles-daemon > /tmp/ppd.log 2>&1 &
fi

# Optional COSMIC lockscreen bypass (set ONEOS_NO_LOCKSCREEN=1 to skip cosmic-greeter; enabled by default)
COSMIC_PATH="$PATH"
if [ "${ONEOS_NO_LOCKSCREEN:-0}" != 0 ]; then
  mkdir -p /tmp/x400-cosmic-bin
  printf '#!/bin/sh\nexec sleep 2147483647\n' > /tmp/x400-cosmic-bin/cosmic-greeter
  chmod 755 /tmp/x400-cosmic-bin/cosmic-greeter
  COSMIC_PATH="/tmp/x400-cosmic-bin:$PATH"
fi

COSMIC_LOG=/dev/null
[ -e /tmp/x400-debug ] && COSMIC_LOG=/tmp/cosmic-session.log
as_user env PATH="$COSMIC_PATH" WAYLAND_DISPLAY=wayland-host /usr/bin/cosmic-session > "$COSMIC_LOG" 2>&1 &
COSMIC_PID=$!

# Export cosmic-comp's Wayland socket to systemd --user + D-Bus so portals start cleanly
(
  n=0; CWD=""
  while [ $n -lt 100 ] && [ -z "$CWD" ]; do
    for s in "$XDG_RUNTIME_DIR"/wayland-[0-9]*; do
      [ -S "$s" ] && { CWD=$(basename "$s"); break; }
    done
    [ -n "$CWD" ] || { sleep 0.1; n=$((n + 1)); }
  done
  if [ -n "$CWD" ] && [ "$SD_USER" = 1 ]; then
    as_user env WAYLAND_DISPLAY="$CWD" systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP DCONF_PROFILE WGPU_BACKEND XCURSOR_THEME XCURSOR_SIZE 2>/dev/null || true
    command -v dbus-update-activation-environment >/dev/null && as_user env WAYLAND_DISPLAY="$CWD" dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP DCONF_PROFILE WGPU_BACKEND XCURSOR_THEME XCURSOR_SIZE 2>/dev/null || true
  fi
  if [ "${ONEOS_NO_LOCKSCREEN:-0}" = 0 ]; then
    n=0; while [ $n -lt 40 ] && ! pidof cosmic-greeter >/dev/null 2>&1; do sleep 0.25; n=$((n + 1)); done
    if pidof cosmic-greeter >/dev/null 2>&1; then
      while pidof cosmic-greeter >/dev/null 2>&1; do sleep 0.5; done
      sleep 0.5
      pkill -TERM -x cosmic-panel 2>/dev/null || true
    fi
  fi
) &

if [ "${RUNSECS:-60}" = 0 ]; then
  while kill -0 "$COSMIC_PID" 2>/dev/null && kill -0 "$WLHOST_PID" 2>/dev/null; do sleep 5; done
  echo "== cosmic-session/wlhost ended"; tail -n 25 /tmp/cosmic-session.log /tmp/wlhost.log
  exit 1
fi
sleep "${RUNSECS:-60}"
exit 0
