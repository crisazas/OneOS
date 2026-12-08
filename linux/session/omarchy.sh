#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: Omarchy A (labwc + wlroots 0.20 + Quickshell) desktop launcher.
# Sourced by linux/common/session-inner.sh after linux/session/common.sh.
# shellcheck disable=SC2154

WLHOST_PID=""
SEATD_PID=""
if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
  echo "oneos-linux: desktop environment = Omarchy A (labwc + Quickshell, direct DRM/KMS on ${DISPLAY_DRM_DEV:-/dev/dri/card0}, GPU=$GPU_USED)" >> /tmp/gpu-choice.txt
  rm -f /run/seatd.sock /tmp/linux-drm-ready
  # Seed minimal udev database for libinput (Android has no systemd-udevd) so touchscreen opens on seat0
  mkdir -p /run/udev/data
  if [ -c "$TOUCH_DEV" ]; then
    TMN=$(stat -c '%t:%T' "$TOUCH_DEV" 2>/dev/null || true)
    if [ -n "$TMN" ]; then
      TMAJ=$((0x${TMN%%:*}))
      TMIN=$((0x${TMN##*:}))
      printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_TOUCHSCREEN=1\nE:ID_SEAT=seat0\n' > "/run/udev/data/c${TMAJ}:${TMIN}"
    fi
  fi
  if [ -x /usr/bin/seatd ]; then
    SEATD_VTBOUND=0 /usr/bin/seatd -u root -g video -l info > /tmp/seatd.log 2>&1 &
    SEATD_PID=$!
    n=0; while [ $n -lt 30 ] && [ ! -S /run/seatd.sock ]; do sleep 0.1; n=$((n + 1)); done
    grant_guest_dev /run/seatd.sock
    export LIBSEAT_BACKEND=seatd SEATD_SOCK=/run/seatd.sock
  fi
else
  echo "oneos-linux: desktop environment = Omarchy A (labwc + Quickshell, direct zero-copy wlhost --wl-touch -> X400Display)" >> /tmp/gpu-choice.txt
  rm -f "$XDG_RUNTIME_DIR/wayland-host" "$XDG_RUNTIME_DIR/wayland-host.lock" /tmp/fb/fb.bin /tmp/fb/fb.bin.sock
  # labwc is event-driven (0 idle commits), so --idle-hz keeps video playback smooth while idle CPU stays near 0%.
  /tmp/wlhost --socket wayland-host --fb /tmp/fb/fb.bin --width "$DISP_W" --height "$DISP_H" --hz "$DISP_HZ" --idle-hz "$DISP_HZ" --rot "$DISP_ROT" \
    --wl-touch --touch "$TOUCH_DEV" $PEN_ARG --grab > /tmp/wlhost.log 2>&1 &
  WLHOST_PID=$!
  n=0; while [ $n -lt 50 ] && [ ! -S "$XDG_RUNTIME_DIR/wayland-host" ]; do sleep 0.1; n=$((n + 1)); done
fi

grp sensors
grp radio
grp shortcuts
grp input

# Start upowerd on system D-Bus if installed so Omarchy's power/battery widget works
if [ -S /run/dbus/system_bus_socket ] && [ -x /usr/lib/upowerd ] && ! pidof upowerd >/dev/null 2>&1; then
  /usr/lib/upowerd > /tmp/upowerd.log 2>&1 &
fi

# Runtime directories expected by Orchard's labwc handover & readiness helpers
mkdir -p /run/omarchy-handover /run/omarchy-session
chown "$UIDN:$UIDN" /run/omarchy-handover /run/omarchy-session 2>/dev/null || true
chmod 755 /run/omarchy-handover /run/omarchy-session

# First-run theme (Jade Horse + wallpaper symlink so LockView draws & lifts startup cover) and maximized windows default
as_user /usr/libexec/arch-ipad-first-theme > /tmp/omarchy-first-theme.log 2>&1 || true
as_user /usr/bin/omarchy-toggle-maximize-windows --apply > /tmp/omarchy-max.log 2>&1 || true
if [ "${DISPLAY_AUTO_ROTATE:-1}" = 0 ] && [ -x /usr/bin/omarchy-rotation-lock ]; then
  as_user /usr/bin/omarchy-rotation-lock on > /dev/null 2>&1 || true
fi
export XDG_CONFIG_DIRS="$UH/.local/state/omarchy/xdg-config:/etc/xdg"

if [ "$GPU_USED" = sw ]; then
  export WLR_RENDERER=pixman QT_QUICK_BACKEND=software
elif [ "$GPU_USED" = turnip ]; then
  export WLR_RENDERER=${ONEOS_WLR_RENDERER:-vulkan}
  export QSG_RHI_BACKEND=vulkan
  unset QT_QUICK_BACKEND LIBGL_ALWAYS_SOFTWARE
  grep -q 'QT_QUICK_BACKEND=software' /usr/local/bin/qs 2>/dev/null && rm -f /usr/local/bin/qs
else
  export WLR_RENDERER=gles2
  unset QT_QUICK_BACKEND LIBGL_ALWAYS_SOFTWARE
  grep -q 'QT_QUICK_BACKEND=software' /usr/local/bin/qs 2>/dev/null && rm -f /usr/local/bin/qs
fi
if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
  export WLR_BACKENDS=drm,libinput
  export WLR_DRM_DEVICES=${DISPLAY_DRM_DEV:-/dev/dri/card0}
  export WLR_LIBINPUT_NO_DEVICES=1
else
  export WLR_BACKENDS=wayland
fi
export WLR_NO_HARDWARE_CURSORS=1
if [ "${ONEOS_NO_DIRECT_SCANOUT:-${X400_NO_DIRECT_SCANOUT:-0}}" = 1 ]; then
  export WLR_SCENE_DISABLE_DIRECT_SCANOUT=1
else
  unset WLR_SCENE_DISABLE_DIRECT_SCANOUT
fi
export QSG_USE_SIMPLE_ANIMATION_DRIVER=1

LABWC_LOG=/tmp/labwc.log
LABWC_PRELOAD=""
if [ "$GPU_USED" = hybris ] && [ "${ONEOS_WLR_RGBA:-${X400_WLR_RGBA:-1}}" != 0 ] && [ -f /tmp/x400_wlr_rgba.so ]; then
  LABWC_PRELOAD=/tmp/x400_wlr_rgba.so
fi
if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
  as_user /usr/bin/labwc -m > "$LABWC_LOG" 2>&1 &
elif [ -n "$LABWC_PRELOAD" ]; then
  as_user env WAYLAND_DISPLAY=wayland-host LD_PRELOAD="$LABWC_PRELOAD" /usr/bin/labwc -m > "$LABWC_LOG" 2>&1 &
else
  as_user env WAYLAND_DISPLAY=wayland-host /usr/bin/labwc -m > "$LABWC_LOG" 2>&1 &
fi
LABWC_PID=$!
renice -n -10 "$LABWC_PID" >/dev/null 2>&1 || true

# Wait for labwc's Wayland socket (wayland-0 / wayland-1) and export to systemd --user + D-Bus
(
  n=0; LWD=""
  while [ $n -lt 100 ] && [ -z "$LWD" ]; do
    for s in "$XDG_RUNTIME_DIR"/wayland-[0-9]*; do
      [ -S "$s" ] && { LWD=$(basename "$s"); break; }
    done
    [ -n "$LWD" ] || { sleep 0.1; n=$((n + 1)); }
  done
  if [ -n "$LWD" ]; then
    [ "${DISPLAY_BACKEND:-wlhost}" = drm ] && : > /tmp/linux-drm-ready
    if [ "$SD_USER" = 1 ]; then
      as_user env WAYLAND_DISPLAY="$LWD" systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP OMARCHY_PATH OMARCHY_TOUCH_MODE QT_QPA_PLATFORM QT_QPA_PLATFORMTHEME QT_QUICK_FRAME_SYNCHRONOUS_HOVER_INTERVAL QSG_USE_SIMPLE_ANIMATION_DRIVER VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER 2>/dev/null || true
      command -v dbus-update-activation-environment >/dev/null && as_user env WAYLAND_DISPLAY="$LWD" dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP OMARCHY_PATH OMARCHY_TOUCH_MODE QSG_USE_SIMPLE_ANIMATION_DRIVER VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER 2>/dev/null || true
    fi
    sleep 0.5
    if [ "${DISPLAY_BACKEND:-wlhost}" = drm ] && command -v wlr-randr >/dev/null; then
      for dis in ${DISPLAY_DRM_DISABLE:-}; do
        as_user env WAYLAND_DISPLAY="$LWD" wlr-randr --output "$dis" --off > /dev/null 2>&1 || true
      done
      if [ "${DISPLAY_AUTO_ROTATE:-1}" = 0 ]; then
        pkill -f arch-ipad-rotation 2>/dev/null || true
        as_user env WAYLAND_DISPLAY="$LWD" wlr-randr --output "${DISPLAY_DRM_OUTPUT:-DSI-1}" --on --transform normal --scale "${ONEOS_SCALE:-${DISPLAY_SCALE_OMARCHY:-3}}" > /tmp/x400-omarchy-scale.log 2>&1 || true
      else
        as_user env WAYLAND_DISPLAY="$LWD" wlr-randr --output "${DISPLAY_DRM_OUTPUT:-DSI-1}" --on --scale "${ONEOS_SCALE:-${DISPLAY_SCALE_OMARCHY:-3}}" > /tmp/x400-omarchy-scale.log 2>&1 || true
      fi
    else
      as_user env WAYLAND_DISPLAY="$LWD" /usr/local/bin/x400-omarchy-scale > /tmp/x400-omarchy-scale.log 2>&1 || true
    fi
    LABWC_PIDS=$(pidof labwc 2>/dev/null || true)
    [ -n "$LABWC_PIDS" ] && renice -n -10 -p $LABWC_PIDS >/dev/null 2>&1 || true
    if grep -q zram /proc/swaps 2>/dev/null; then
      echo 100 > /proc/sys/vm/swappiness 2>/dev/null || true
      echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true
    fi
    for xs in /tmp/.X11-unix/X[0-9]*; do
      [ -S "$xs" ] || continue
      XDISP=":${xs##*/X}"
      if [ "$SD_USER" = 1 ]; then
        as_user env DISPLAY="$XDISP" systemctl --user import-environment DISPLAY 2>/dev/null || true
        command -v dbus-update-activation-environment >/dev/null && as_user env DISPLAY="$XDISP" dbus-update-activation-environment --systemd DISPLAY 2>/dev/null || true
      fi
      break
    done
    sleep 2
    QS_PIDS=$(pidof qs 2>/dev/null || true)
    [ -n "$QS_PIDS" ] && renice -n -10 -p $QS_PIDS >/dev/null 2>&1 || true
  fi
) &

if [ "${RUNSECS:-60}" = 0 ]; then
  if [ -n "$WLHOST_PID" ]; then
    while kill -0 "$LABWC_PID" 2>/dev/null && kill -0 "$WLHOST_PID" 2>/dev/null; do sleep 5; done
    echo "== labwc/wlhost ended"; tail -n 30 /tmp/labwc.log /tmp/wlhost.log
  else
    while kill -0 "$LABWC_PID" 2>/dev/null; do sleep 5; done
    [ -n "$SEATD_PID" ] && kill "$SEATD_PID" 2>/dev/null || true
    echo "== labwc (DRM) ended"; tail -n 30 /tmp/labwc.log /tmp/seatd.log
  fi
  exit 1
fi
sleep "${RUNSECS:-60}"
exit 0
