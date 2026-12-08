#!/bin/sh
# OneOS Linux (multi-device, multi-distro): runs inside the chroot (as root).
# Supports Ubuntu, Debian, Arch, and Omarchy via /tmp/linux-device.env and /tmp/x400-distro.env.
[ -f /tmp/linux-device.env ] && . /tmp/linux-device.env
[ -f /tmp/x400-distro.env ] && . /tmp/x400-distro.env

DISP_W=${DISPLAY_WIDTH:-2112}
DISP_H=${DISPLAY_HEIGHT:-1320}
DISP_HZ=${X400_HZ:-${DISPLAY_HZ:-90}}
DISP_ROT=${DISPLAY_ROTATION:-1}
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
TOUCH_DEV=$(find_input_dev "${INPUT_TOUCH_NAME:-}" "${INPUT_TOUCH:-/dev/input/event8}")
PEN_DEV=$(find_input_dev "${INPUT_PEN_NAME:-}" "${INPUT_PEN:-/dev/input/event10}")
DEV_HAS_PEN=${HAS_PEN:-1}
PEN_ARG=""
[ "$DEV_HAS_PEN" = 1 ] && [ -n "$PEN_DEV" ] && PEN_ARG="--pen $PEN_DEV"

U=${X400_USER:-x400}
if [ "$U" != root ] && [ -f /tmp/x400/user/setup.sh ] && PATH=/usr/bin:/usr/sbin:/bin:/sbin sh /tmp/x400/user/setup.sh > /tmp/x400-user.log 2>&1; then
  UH=/home/$U; UIDN=$(id -u "$U")
else
  U=root; UH=/root; UIDN=0
fi
[ "$U" != root ] && chmod 666 /tmp/.virgl_test* 2>/dev/null
as_user() { if [ "$U" = root ]; then "$@"; else setpriv --reuid="$U" --regid="$U" --init-groups "$@"; fi; }

DE=${X400_DE:-}
[ -z "$DE" ] && [ -f /tmp/x400-de ] && DE=$(tr -d ' \r\n' < /tmp/x400-de)
[ -z "$DE" ] && [ ! -x /usr/bin/kwin_wayland ] && [ -x /usr/bin/labwc ] && [ -d /usr/share/omarchy ] && DE=omarchy
[ -z "$DE" ] && [ ! -x /usr/bin/kwin_wayland ] && [ -x /usr/bin/cosmic-session ] && DE=cosmic
[ -z "$DE" ] && DE=kde

LANG_DEF=C.UTF-8
locale -a 2>/dev/null | grep -qi '^en_US\.utf-\?8$' && LANG_DEF=en_US.UTF-8
export PATH=/usr/local/bin:/usr/bin:/bin TMPDIR=/tmp
export SHELL=/bin/bash HOME=$UH USER=$U LOGNAME=$U XDG_RUNTIME_DIR=/run/user/$UIDN LANG=${X400_LANG:-$LANG_DEF} XDG_SESSION_TYPE=wayland
export XKB_DEFAULT_LAYOUT=${X400_KBD_LAYOUT:-es}
export XDG_DATA_DIRS=/usr/local/share:/usr/share XDG_CONFIG_DIRS=/etc/xdg QML_XHR_ALLOW_FILE_READ=1
if [ "$DE" = omarchy ] && [ -x /usr/bin/labwc ] && { [ "${DISPLAY_BACKEND:-wlhost}" = drm ] || [ -x /tmp/wlhost ]; }; then
  export OMARCHY_PATH=/usr/share/omarchy OMARCHY_TOUCH_MODE=1
  export XDG_CURRENT_DESKTOP=labwc XDG_SESSION_DESKTOP=labwc
  export QT_QPA_PLATFORM=wayland QT_QPA_PLATFORMTHEME=gtk3
  export QT_QUICK_FRAME_SYNCHRONOUS_HOVER_INTERVAL=-1
  export MOZ_ENABLE_WAYLAND=1 GDK_BACKEND=wayland,x11 _JAVA_AWT_WM_NONREPARENTING=1
  [ "${X400_NO_LOCKSCREEN:-0}" = 0 ] && export OMARCHY_START_LOCKED=1
  unset KDE_FULL_SESSION KDE_SESSION_VERSION XDG_MENU_PREFIX QSG_NO_DEPTH_BUFFER QSG_NO_STENCIL_BUFFER
elif [ "$DE" = cosmic ] && [ -x /usr/bin/cosmic-session ] && [ -x /tmp/wlhost ]; then
  export XDG_CURRENT_DESKTOP=COSMIC XDG_SESSION_DESKTOP=COSMIC
  export _JAVA_AWT_WM_NONREPARENTING=1 GDK_BACKEND=wayland,x11 MOZ_ENABLE_WAYLAND=1
  export QT_QPA_PLATFORM="wayland;xcb" QT_AUTO_SCREEN_SCALE_FACTOR=1 QT_ENABLE_HIGHDPI_SCALING=1
  export DCONF_PROFILE=/usr/share/dconf/profile/cosmic
  export XCURSOR_THEME=${X400_CURSOR_THEME:-breeze_cursors} XCURSOR_SIZE=${X400_CURSOR_SIZE:-24}
  export WGPU_BACKEND=${X400_WGPU_BACKEND:-vulkan}
  unset KDE_FULL_SESSION KDE_SESSION_VERSION XDG_MENU_PREFIX
else
  DE=kde
  export XDG_CURRENT_DESKTOP=KDE KDE_FULL_SESSION=true XDG_MENU_PREFIX=plasma- KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
fi

# Auto-detect Virtio-GPU Venus Vulkan ICD (Arch uses virtio_icd.aarch64.json, Debian/Ubuntu use virtio_icd.json)
VICD=${X400_VULKAN_ICD:-}
if [ -z "$VICD" ]; then
  for c in /usr/share/vulkan/icd.d/virtio_icd.aarch64.json /usr/share/vulkan/icd.d/virtio_icd.json; do
    [ -f "$c" ] && { VICD=$c; break; }
  done
fi
export VK_DRIVER_FILES=${VICD:-/usr/share/vulkan/icd.d/virtio_icd.json}
export VN_DEBUG=vtest VN_PERF=no_fence_feedback,no_semaphore_feedback,no_query_feedback

# Layer path: /tmp/x400/lib (Debian/Arch) or /tmp/mesa25/x400layer (Ubuntu sidecar)
M=/tmp/x400/lib
[ -d "$M" ] || M=/tmp/mesa25/x400layer

hybris_env() {
  unset VK_LAYER_PATH VK_INSTANCE_LAYERS LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __GLX_VENDOR_LIBRARY_NAME
  unset LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER EGL_PLATFORM
  export __EGL_VENDOR_LIBRARY_FILENAMES=/opt/hybris/share/glvnd/egl_vendor.d/10_libhybris.json
  HYBRIS_VK_ICD=${GPU_VK_ICD:-/opt/hybris/share/vulkan/icd.d/hybris_mali_icd.json}
  if [ -f "$HYBRIS_VK_ICD" ]; then
    export VK_DRIVER_FILES="$HYBRIS_VK_ICD"
  fi
  export GBM_BACKEND=hybris
  export GBM_BACKENDS_PATH=/opt/hybris/lib/gbm
  export HYBRIS_LIBGLESV1=/opt/hybris/lib/libGLESv1_CM_libhybris.so.1
  export HYBRIS_LIBGLESV2=/opt/hybris/lib/libGLESv2_libhybris.so.2
  export LIBEGL=${GPU_EGL_LIB:-libGLES_mali.so}
  export LIBGLESV2=${GPU_GLESV2_LIB:-libGLES_mali.so}
  export HYBRIS_LD_LIBRARY_PATH=/vendor/lib64/egl:/vendor/lib64/hw:/vendor/lib64:/system/lib64:/apex/com.android.runtime/lib64/bionic:/opt/hybris/compat
  # Rely on kernel dma-buf implicit sync (dma_resv) instead of blocking CPU
  # on sync_wait(fenceFd, -1) in WaylandNativeWindow::queueBuffer.
  export HYBRIS_NO_SYNC_WAIT=${HYBRIS_NO_SYNC_WAIT:-1}
  export KWIN_PERSISTENT_VBO=0
  export KWIN_NO_TIMER_QUERY=1
  export KWIN_DISABLE_VULKAN=1
  export QT_OPENGL=es2
  export QSG_RHI_BACKEND=opengl
  export MOZ_ENABLE_WAYLAND=1 MOZ_USE_XINPUT2=1
}

zink_env() {
  unset GBM_BACKEND HYBRIS_LIBGLESV1 HYBRIS_LIBGLESV2 LIBEGL LIBGLESV2 HYBRIS_LD_LIBRARY_PATH KWIN_PERSISTENT_VBO KWIN_NO_TIMER_QUERY KWIN_DISABLE_VULKAN QT_OPENGL
  if [ -d /tmp/mesa25/usr/lib/aarch64-linux-gnu ]; then
    # Ubuntu sidecar Mesa 25.0.7
    export LD_LIBRARY_PATH=/tmp/mesa25/usr/lib/aarch64-linux-gnu
    export LIBGL_DRIVERS_PATH=/tmp/mesa25/usr/lib/aarch64-linux-gnu/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=/tmp/mesa25/usr/share/glvnd/egl_vendor.d/50_mesa.json
    export GBM_BACKENDS_PATH=/tmp/mesa25/usr/lib/aarch64-linux-gnu/gbm
  fi
  export MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink __GLX_VENDOR_LIBRARY_NAME=mesa
  export VK_LAYER_PATH=$M VK_INSTANCE_LAYERS=VK_LAYER_x400_drmid
  if [ -e /tmp/x400-eds ]; then export X400_NO_EDS=0; else export X400_NO_EDS=${X400_NO_EDS:-1}; fi
  unset LIBGL_ALWAYS_SOFTWARE EGL_PLATFORM
}

turnip_env() {
  unset VK_LAYER_PATH VK_INSTANCE_LAYERS LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_FILENAMES GBM_BACKEND GBM_BACKENDS_PATH
  unset HYBRIS_LIBGLESV1 HYBRIS_LIBGLESV2 LIBEGL LIBGLESV2 HYBRIS_LD_LIBRARY_PATH KWIN_PERSISTENT_VBO KWIN_NO_TIMER_QUERY KWIN_DISABLE_VULKAN QT_OPENGL
  unset LIBGL_ALWAYS_SOFTWARE EGL_PLATFORM
  export VK_DRIVER_FILES=${GPU_VK_ICD:-/opt/turnip/share/vulkan/icd.d/freedreno_icd.aarch64.json}
  export MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink __GLX_VENDOR_LIBRARY_NAME=mesa
  # Keep KWin on native Turnip Vulkan; plasmashell overrides to opengl (Zink->Turnip) to avoid 128MB/window VMA slabs.
  export QSG_RHI_BACKEND=${ONEOS_QSG_RHI_BACKEND:-vulkan}
  export MOZ_ENABLE_WAYLAND=1 MOZ_USE_XINPUT2=1 MOZ_DISABLE_RDD_SANDBOX=1
}

sw_env() {
  unset VK_LAYER_PATH VK_INSTANCE_LAYERS LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_FILENAMES GBM_BACKEND GBM_BACKENDS_PATH __GLX_VENDOR_LIBRARY_NAME
  unset HYBRIS_LIBGLESV1 HYBRIS_LIBGLESV2 LIBEGL LIBGLESV2 HYBRIS_LD_LIBRARY_PATH KWIN_PERSISTENT_VBO KWIN_NO_TIMER_QUERY KWIN_DISABLE_VULKAN QT_OPENGL
  export LIBGL_ALWAYS_SOFTWARE=1 MESA_LOADER_DRIVER_OVERRIDE=llvmpipe GALLIUM_DRIVER=llvmpipe
}

GPU_USED=sw
case "${X400_GPU:-auto}" in
  sw) sw_env ;;
  turnip) turnip_env; GPU_USED=turnip ;;
  hybris) hybris_env; GPU_USED=hybris ;;
  zink) zink_env; GPU_USED=zink ;;
  *)
    if [ -e /tmp/linux-turnip ] && [ -f /opt/turnip/lib/libvulkan_freedreno.so ]; then
      turnip_env
      if as_user timeout 10 vulkaninfo --summary > /tmp/vkprobe.log 2>&1 && grep -q -i 'turnip' /tmp/vkprobe.log; then
        GPU_USED=turnip
      fi
    fi
    if [ "$GPU_USED" = sw ] && [ -e /tmp/x400-hybris ] && [ -f /opt/hybris/lib/libEGL_libhybris.so.0 ]; then
      hybris_env
      as_user env EGL_PLATFORM=null timeout 10 eglinfo -B > /tmp/eglprobe.log 2>&1
      if grep -q -i -E "${GPU_EGL_PROBE_MATCH:-Mali|Adreno}" /tmp/eglprobe.log; then
        GPU_USED=hybris
      fi
    fi
    if [ "$GPU_USED" = sw ] && [ -S /tmp/.virgl_test ]; then
      zink_env
      as_user timeout 40 eglinfo -B > /tmp/eglprobe.log 2>&1
      if awk '/^GBM platform:/ {g=1; next} /platform:/ {g=0} g' /tmp/eglprobe.log | grep -q -i 'renderer.*zink'; then
        GPU_USED=zink
      else
        sw_env
      fi
    elif [ "$GPU_USED" = sw ]; then
      sw_env
    fi ;;
esac

echo "x400: desktop GPU = $GPU_USED (distro=${X400_DISTRO:-unknown}, icd=$VK_DRIVER_FILES)" > /tmp/gpu-choice.txt
if [ "$GPU_USED" = zink ]; then
  as_user timeout 40 vulkaninfo > /tmp/vulkaninfo.log 2>&1
  { echo "== vulkan dma-buf extensions"; grep -o -E 'VK_(KHR_external_memory_fd|EXT_external_memory_dma_buf|EXT_queue_family_foreign|EXT_image_drm_format_modifier|KHR_external_semaphore_fd)' /tmp/vulkaninfo.log | sort -u; echo "== end"; } >> /tmp/gpu-choice.txt
fi
cat /tmp/eglprobe.log >> /tmp/gpu-choice.txt 2>/dev/null

export KWIN_COMPOSE=${KWIN_COMPOSE:-O2}
if [ "${X400_QUICK:-gpu}" = software ] || [ "$GPU_USED" = sw ]; then export QT_QUICK_BACKEND=software; else unset QT_QUICK_BACKEND; fi
[ "$DE" = kde ] && export KDE_SESSION_VERSION=6 KDE_APPLICATIONS_AS_SCOPE=0

# Auto-detect KDE libexec directory (Arch: /usr/lib, Debian/Ubuntu: /usr/lib/aarch64-linux-gnu/libexec or /usr/libexec)
L=""
for d in /usr/lib/aarch64-linux-gnu/libexec /usr/libexec /usr/lib; do
  [ -x "$d/kglobalacceld" ] && { L=$d; break; }
done
[ -n "$L" ] || L=/usr/lib

mkdir -p "$XDG_RUNTIME_DIR" && chown "$U:$U" "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"
mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix
rm -f "$XDG_RUNTIME_DIR"/wayland-x400* /tmp/fb/fb.bin

# Start system D-Bus early (before systemd --user, pipewire, and kwin) so system bus services are available immediately
if [ -f /tmp/x400/sensors/system-bus.conf ] && [ ! -S /run/dbus/system_bus_socket ] && command -v dbus-daemon >/dev/null; then
  mkdir -p /run/dbus /run/x400-dbus-activation /etc/polkit-1/rules.d
  cp /usr/share/dbus-1/system-services/org.freedesktop.PackageKit.service \
     /usr/share/dbus-1/system-services/org.freedesktop.PolicyKit1.service \
     /usr/share/dbus-1/system-services/org.freedesktop.nm_dispatcher.service \
     /usr/share/dbus-1/system-services/org.kde.powerdevil.*.service /run/x400-dbus-activation/ 2>/dev/null || true
  printf '%s\n' '// x400: the desktop user has sudo without a password; there is no authentication agent in this session' \
    'polkit.addRule(function(action, subject) { if (subject.user == "x400") return polkit.Result.YES; });' > /etc/polkit-1/rules.d/49-x400.rules
  chmod 644 /etc/polkit-1/rules.d/49-x400.rules
  dbus-daemon --config-file=/tmp/x400/sensors/system-bus.conf --nofork --nopidfile > /tmp/sysbus.log 2>&1 &
  n=0; while [ $n -lt 20 ] && [ ! -S /run/dbus/system_bus_socket ]; do sleep 0.1; n=$((n + 1)); done
fi
[ -S /run/dbus/system_bus_socket ] && export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket

# Real systemd --user inside delegated cgroup v2 namespace (enables COSMIC, portals, PipeWire/WirePlumber units)
SD_USER=0
if [ "${X400_SYSTEMD_USER:-1}" != 0 ] && [ "$U" != root ] && [ -x /usr/lib/systemd/systemd ] && [ -f /sys/fs/cgroup/cgroup.procs ]; then
  chown "$UIDN:$UIDN" /sys/fs/cgroup /sys/fs/cgroup/cgroup.procs /sys/fs/cgroup/cgroup.threads /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || true
  mkdir -p /run/systemd/system
  export DBUS_SESSION_BUS_ADDRESS=unix:path="$XDG_RUNTIME_DIR/bus"
  as_user /usr/lib/systemd/systemd --user --log-target=console --log-level=warning > /tmp/systemd-user.log 2>&1 &
  n=0; while [ $n -lt 50 ] && { [ ! -S "$XDG_RUNTIME_DIR/systemd/private" ] || [ ! -S "$XDG_RUNTIME_DIR/bus" ]; }; do sleep 0.1; n=$((n + 1)); done
  if [ -S "$XDG_RUNTIME_DIR/systemd/private" ] && [ -S "$XDG_RUNTIME_DIR/bus" ]; then
    SD_USER=1
    # Arch's systemd --user ships dbus-broker.service, which can fail inside Android's cgroup/mount namespace
    # leaving dbus.socket accepting nothing (Connection refused). Verify the bus actually responds and fall back
    # to classic dbus-daemon --session on the same $XDG_RUNTIME_DIR/bus path before KWin/Plasma start.
    BUS_OK=0
    if command -v dbus-send >/dev/null 2>&1; then
      as_user dbus-send --session --dest=org.freedesktop.DBus --type=method_call --print-reply /org/freedesktop/DBus org.freedesktop.DBus.GetId >/dev/null 2>&1 && BUS_OK=1
    elif command -v qdbus6 >/dev/null 2>&1; then
      as_user qdbus6 >/dev/null 2>&1 && BUS_OK=1
    else
      BUS_OK=1
    fi
    if [ "$BUS_OK" = 0 ] && command -v dbus-daemon >/dev/null 2>&1; then
      # Runtime-mask dbus.socket & dbus-broker.service before reloading so later `systemctl --user start pipewire.service`
      # does not reactivate dbus.socket and unlink/clobber our working /run/user/$UID/bus socket.
      mkdir -p "$XDG_RUNTIME_DIR/systemd/user"
      ln -sf /dev/null "$XDG_RUNTIME_DIR/systemd/user/dbus.socket"
      ln -sf /dev/null "$XDG_RUNTIME_DIR/systemd/user/dbus-broker.service"
      chown -R "$UIDN:$UIDN" "$XDG_RUNTIME_DIR/systemd/user" 2>/dev/null || true
      as_user systemctl --user stop dbus.socket dbus-broker.service 2>/dev/null || true
      as_user systemctl --user daemon-reload 2>/dev/null || true
      rm -f "$XDG_RUNTIME_DIR/bus"
      as_user dbus-daemon --session --address=unix:path="$XDG_RUNTIME_DIR/bus" --fork --nopidfile
      n=0; while [ $n -lt 20 ] && [ ! -S "$XDG_RUNTIME_DIR/bus" ]; do sleep 0.1; n=$((n + 1)); done
      echo "x400: session D-Bus switched from failed dbus-broker to dbus-daemon" >> /tmp/gpu-choice.txt
    fi
    as_user systemctl --user import-environment PATH HOME USER LOGNAME SHELL LANG XDG_RUNTIME_DIR XDG_SESSION_TYPE XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP OMARCHY_PATH OMARCHY_TOUCH_MODE OMARCHY_START_LOCKED QT_QPA_PLATFORM QT_QPA_PLATFORMTHEME QT_QUICK_FRAME_SYNCHRONOUS_HOVER_INTERVAL QSG_NO_DEPTH_BUFFER QSG_NO_STENCIL_BUFFER KDE_FULL_SESSION KDE_SESSION_VERSION XDG_MENU_PREFIX XDG_DATA_DIRS XDG_CONFIG_DIRS DCONF_PROFILE WGPU_BACKEND GDK_BACKEND _JAVA_AWT_WM_NONREPARENTING DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS __EGL_VENDOR_LIBRARY_FILENAMES VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER GBM_BACKEND GBM_BACKENDS_PATH HYBRIS_LIBGLESV1 HYBRIS_LIBGLESV2 LIBEGL LIBGLESV2 HYBRIS_LD_LIBRARY_PATH HYBRIS_NO_SYNC_WAIT QT_OPENGL QSG_RHI_BACKEND MOZ_ENABLE_WAYLAND 2>/dev/null || true
    command -v dbus-update-activation-environment >/dev/null && as_user dbus-update-activation-environment --systemd --all 2>/dev/null || true
    as_user systemctl --user start pipewire.service pipewire-pulse.service wireplumber.service > /tmp/pw-systemd.log 2>&1 &
    n=0; while [ $n -lt 30 ] && [ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ]; do sleep 0.1; n=$((n + 1)); done
    echo "x400: systemd --user active ($(as_user systemctl --user is-system-running 2>/dev/null || echo starting))" >> /tmp/gpu-choice.txt
  fi
fi

if [ "$SD_USER" = 0 ] && [ "$U" != root ]; then
  as_user dbus-daemon --session --address=unix:path="$XDG_RUNTIME_DIR/bus" --fork --nopidfile
  export DBUS_SESSION_BUS_ADDRESS=unix:path="$XDG_RUNTIME_DIR/bus"
fi

# Start PipeWire directly if systemd --user is inactive OR if masking dbus-broker prevented pipewire.service from starting
# (systemd socket units can leave stale pipewire-0/pulse/native sockets even when pipewire itself never started).
if ! pidof pipewire >/dev/null 2>&1; then
  [ "$SD_USER" = 1 ] && as_user systemctl --user stop pipewire.socket pipewire-pulse.socket pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null || true
  rm -f "$XDG_RUNTIME_DIR"/pipewire-0* "$XDG_RUNTIME_DIR"/pulse/native 2>/dev/null || true
  as_user pipewire > /tmp/pw.log 2>&1 &
  n=0; while [ $n -lt 25 ] && [ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ]; do sleep 0.2; n=$((n + 1)); done
  command -v pipewire-pulse > /dev/null && { as_user pipewire-pulse > /tmp/pw-pulse.log 2>&1 & }
  as_user wireplumber > /tmp/wp.log 2>&1 &
  sleep 0.5
fi

grp() { [ -f /tmp/x400/$1/guest.sh ] && { HOME=/root USER=root LOGNAME=root X400_HOME=$UH PATH=/usr/bin:/usr/sbin:/bin:/sbin sh /tmp/x400/$1/guest.sh > /tmp/x400-$1.log 2>&1 & }; }
grp audio
grp camera

# Omarchy A (labwc + wlroots 0.20 + Quickshell): direct DRM/KMS (/dev/dri/card0) OR wlhost zero-copy Wayland path
if [ "$DE" = omarchy ]; then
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
      chmod 666 /run/seatd.sock 2>/dev/null || true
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
  if [ "${X400_NO_DIRECT_SCANOUT:-0}" = 1 ]; then
    export WLR_SCENE_DISABLE_DIRECT_SCANOUT=1
  else
    unset WLR_SCENE_DISABLE_DIRECT_SCANOUT
  fi
  # On nested Wayland (WL-1) refresh=0 causes Qt6 vsync timer quantization; safe for DRM too
  export QSG_USE_SIMPLE_ANIMATION_DRIVER=1

  LABWC_LOG=/tmp/labwc.log
  LABWC_PRELOAD=""
  if [ "$GPU_USED" = hybris ] && [ "${X400_WLR_RGBA:-1}" != 0 ] && [ -f /tmp/x400_wlr_rgba.so ]; then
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
      # Apply device display outputs & scale once output management is up
      sleep 0.5
      if [ "${DISPLAY_BACKEND:-wlhost}" = drm ] && command -v wlr-randr >/dev/null; then
        for dis in ${DISPLAY_DRM_DISABLE:-}; do
          as_user env WAYLAND_DISPLAY="$LWD" wlr-randr --output "$dis" --off > /dev/null 2>&1 || true
        done
        if [ "${DISPLAY_AUTO_ROTATE:-1}" = 0 ]; then
          pkill -f arch-ipad-rotation 2>/dev/null || true
          as_user env WAYLAND_DISPLAY="$LWD" wlr-randr --output "${DISPLAY_DRM_OUTPUT:-DSI-1}" --on --transform normal --scale "${X400_SCALE:-${DISPLAY_SCALE_OMARCHY:-3}}" > /tmp/x400-omarchy-scale.log 2>&1 || true
        else
          as_user env WAYLAND_DISPLAY="$LWD" wlr-randr --output "${DISPLAY_DRM_OUTPUT:-DSI-1}" --on --scale "${X400_SCALE:-${DISPLAY_SCALE_OMARCHY:-3}}" > /tmp/x400-omarchy-scale.log 2>&1 || true
        fi
      else
        as_user env WAYLAND_DISPLAY="$LWD" /usr/local/bin/x400-omarchy-scale > /tmp/x400-omarchy-scale.log 2>&1 || true
      fi
      # Boost compositor + shell scheduler priority and keep zram VM tuning active
      renice -n -10 -p $(pidof labwc 2>/dev/null) >/dev/null 2>&1 || true
      if grep -q zram /proc/swaps 2>/dev/null; then
        echo 100 > /proc/sys/vm/swappiness 2>/dev/null || true
        echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true
      fi
      # Export Xwayland DISPLAY to systemd --user + D-Bus once X11 socket is created
      for xs in /tmp/.X11-unix/X[0-9]*; do
        [ -S "$xs" ] || continue
        XDISP=":${xs##*/X}"
        if [ "$SD_USER" = 1 ]; then
          as_user env DISPLAY="$XDISP" systemctl --user import-environment DISPLAY 2>/dev/null || true
          command -v dbus-update-activation-environment >/dev/null && as_user env DISPLAY="$XDISP" dbus-update-activation-environment --systemd DISPLAY 2>/dev/null || true
        fi
        break
      done
      # Once Quickshell is running, boost its priority as well
      sleep 2
      renice -n -10 -p $(pidof qs 2>/dev/null) >/dev/null 2>&1 || true
    fi
  ) &

  if [ "${RUNSECS:-60}" = 0 ]; then
    if [ -n "$WLHOST_PID" ]; then
      while kill -0 "$LABWC_PID" 2>/dev/null && kill -0 "$WLHOST_PID" 2>/dev/null; do sleep 5; done
      echo "== labwc/wlhost ended"; tail -n 30 /tmp/labwc.log /tmp/wlhost.log
    else
      while kill -0 "$LABWC_PID" 2>/dev/null; do sleep 5; done
      echo "== labwc (DRM) ended"; tail -n 30 /tmp/labwc.log /tmp/seatd.log
    fi
    exit 1
  fi
  sleep "${RUNSECS:-60}"
  exit 0
fi

# COSMIC (System76) direct zero-copy Wayland path: wlhost -> X400Display (no KWin, no PipeWire screencast)
if [ "$DE" = cosmic ]; then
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
  # Keep pointer cursor visible (avoid upstream cosmic-comp #2602 where typing into cosmic-greeter leaves cursor stuck hidden)
  if [ ! -f "$CC_CFG/cursor_hide" ]; then
    printf '(idle_timeout: None, fullscreen_idle_timeout: None, while_typing: false, after_touch: false)\n' > "$CC_CFG/cursor_hide"
  fi
  [ "$U" != root ] && chown -R "$UIDN:$UIDN" "$UH/.config/cosmic" 2>/dev/null || true

  # Pre-seed COSMIC output scale (default 150% = 1.5 -> 1408x880 logical) BEFORE cosmic-comp starts,
  # avoiding a mid-flight cosmic-randr rescale that triggers a cosmic-panel corner_radius protocol error loop.
  CC_STATE="$UH/.local/state/cosmic-comp"
  mkdir -p "$CC_STATE"
  SC="${X400_SCALE:-${DISPLAY_SCALE_COSMIC:-1.5}}"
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

  # Optional COSMIC lockscreen bypass (set X400_NO_LOCKSCREEN=1 to skip cosmic-greeter; enabled by default)
  COSMIC_PATH="$PATH"
  if [ "${X400_NO_LOCKSCREEN:-0}" != 0 ]; then
    mkdir -p /tmp/x400-cosmic-bin
    printf '#!/bin/sh\nexec sleep 2147483647\n' > /tmp/x400-cosmic-bin/cosmic-greeter
    chmod 755 /tmp/x400-cosmic-bin/cosmic-greeter
    COSMIC_PATH="/tmp/x400-cosmic-bin:$PATH"
  fi
  # Keep /tmp tmpfs bounded: only write full cosmic-session log when /tmp/x400-debug is set
  COSMIC_LOG=/dev/null
  [ -e /tmp/x400-debug ] && COSMIC_LOG=/tmp/cosmic-session.log
  as_user env PATH="$COSMIC_PATH" WAYLAND_DISPLAY=wayland-host /usr/bin/cosmic-session > "$COSMIC_LOG" 2>&1 &
  COSMIC_PID=$!
  # Wait for cosmic-comp's client Wayland socket (wayland-1 / wayland-0) and export it to systemd --user + D-Bus so portals start cleanly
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
    # When cosmic-greeter locks at boot while cosmic-panel initializes, cosmic-panel can hit a corner_radius protocol error
    # and disappear. Watch for unlock (cosmic-greeter exit) and cleanly respawn cosmic-panel once at 0% CPU.
    if [ "${X400_NO_LOCKSCREEN:-0}" = 0 ]; then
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
fi

# Build KWin command line + LD_PRELOAD list cleanly
KWIN=kwin_wayland
SHIM=""
# Only load syncfd-leak shim when needed (Debian/Ubuntu Mesa 25.0.7 stock; Arch source-patched mesa-x400 fixes it natively)
if [ "$GPU_USED" = zink ] && [ "${X400_NEED_SYNCFD_SHIM:-1}" != 0 ] && [ -z "$X400_NOSHIM" ] && [ -f "$M/libx400_syncfd.so" ]; then
  SHIM="$M/libx400_syncfd.so"
fi

PEND=0
if [ "$DEV_HAS_PEN" = 1 ] && [ -n "$PEN_DEV" ] && [ -x /tmp/pend ] && [ -f /tmp/x400_kwin_input.so ] && [ -e /tmp/x400-pen-tablet ]; then
  mkdir -p /run/udev/data; /tmp/pend --pen "$PEN_DEV" > /tmp/pend.log 2>&1 &
  sleep 1; PEND=1
  chmod 666 /dev/uinput 2>/dev/null
  export KWIN_WAYLAND_EMULATE_TABLET=1
  SHIM="${SHIM:+$SHIM:}/tmp/x400_kwin_input.so"
fi

if [ -f /tmp/x400_kwin_hz.so ] && [ "$DISP_HZ" != 60 ]; then
  SHIM="${SHIM:+$SHIM:}/tmp/x400_kwin_hz.so"
fi

if [ "$GPU_USED" = zink ] && [ -e /tmp/x400-kwin-gdb ] && command -v gdb >/dev/null; then
  KWIN="gdb -q -batch -ex 'handle SIGPIPE SIGUSR1 SIGUSR2 SIG34 SIG35 nostop noprint' ${SHIM:+-ex 'set environment LD_PRELOAD $SHIM'} -ex run -ex 'info registers pc' -ex 'thread apply all bt 25' --args kwin_wayland"
elif [ -n "$SHIM" ]; then
  KWIN="env LD_PRELOAD=$SHIM kwin_wayland"
fi

if [ -e /tmp/x400-debug ]; then
  export QT_LOGGING_RULES="kwin_screencast.debug=true;kwin_core.debug=true;kwin_scene_opengl.debug=true;kwin_wayland_backend.debug=true" PIPEWIRE_DEBUG=${PWDBG:-2}
else
  export QT_LOGGING_RULES="kwin_*.debug=false" PIPEWIRE_DEBUG=${PWDBG:-1}
fi
[ -f /tmp/x400-kwin-perf ] && { export KWIN_LOG_PERFORMANCE_DATA=1; cd /tmp; }

MOBILE=0
if { [ -e /tmp/x400-plasma-mobile ] || [ "${X400_PLASMA_MOBILE:-0}" = 1 ]; } && [ -d /usr/share/plasma/shells/org.kde.plasma.mobileshell ]; then
  MOBILE=1
  export QT_QUICK_CONTROLS_STYLE=org.kde.breeze QT_QUICK_CONTROLS_MOBILE=true QT_ENABLE_GLYPH_CACHE_WORKAROUND=1 PLASMA_INTEGRATION_USE_PORTAL=1 \
         PLASMA_PLATFORM=phone:handset QT_QPA_PLATFORMTHEME=KDE PLASMA_DEFAULT_SHELL=org.kde.plasma.mobileshell XDG_CONFIG_DIRS=$UH/.config/plasma-mobile:/etc/xdg
  mkdir -p "$UH/.config/plasma-mobile" && chown "$U:$U" "$UH/.config/plasma-mobile"
  as_user env QT_QPA_PLATFORM=offscreen plasma-mobile-envmanager --apply-settings > /tmp/envmanager.log 2>&1
  # OneOS: Per-screen independent Docked Mode (DSI-1 stays normal Plasma Mobile; external DP-1 gets full desktop mode)
  if [ -f /tmp/x400/sensors/convergentwindows-main.qml ] && [ -w /usr/share/kwin/scripts/convergentwindows/contents/ui ]; then
    cp -f /tmp/x400/sensors/convergentwindows-main.qml /usr/share/kwin/scripts/convergentwindows/contents/ui/main.qml 2>/dev/null || true
    chmod 644 /usr/share/kwin/scripts/convergentwindows/contents/ui/main.qml 2>/dev/null || true
  fi
  # Restrict mobiletaskswitcher SceneEffect delegate strictly to DSI-1 so DP-1 never spawns a competing
  # TaskSwitcher sharing MobileTaskSwitcherState (which broke multitasking on DSI-1 while DP-1 was plugged in).
  if [ -f /tmp/x400/sensors/mobiletaskswitcher-main.qml ] && [ -w /usr/share/kwin/effects/mobiletaskswitcher/contents/ui ]; then
    cp -f /tmp/x400/sensors/mobiletaskswitcher-main.qml /usr/share/kwin/effects/mobiletaskswitcher/contents/ui/main.qml 2>/dev/null || true
    chmod 644 /usr/share/kwin/effects/mobiletaskswitcher/contents/ui/main.qml 2>/dev/null || true
  fi
  # Disable kded6's kscreen auto-config daemon so it never mirrors or rescales DSI-1 on DP-1 hotplug
  as_user kwriteconfig6 --file kded6rc --group Module-kscreen --key autoload false >/dev/null 2>&1 || true
  # Unlock KWin move/resize/borders/placement from plasma-mobile [$i] immutables so DP-1 gets real floating
  # desktop windows with Minimize/Maximize/Close (IAX) while convergentwindows keeps DSI-1 borderless fullscreen.
  python3 - "$UH/.config/plasma-mobile/kwinrc" "$UH/.config/kwinrc" <<'KWINPY' 2>/dev/null || true
import configparser, os, sys
pm_kw, usr_kw = sys.argv[1], sys.argv[2]
if os.path.isfile(pm_kw):
    mp = configparser.RawConfigParser()
    mp.optionxform = str
    mp.read(pm_kw)
    if mp.has_section("Windows"):
        for k in ("BorderlessMaximizedWindows[$i]", "InteractiveWindowMoveEnabled[$i]", "Placement[$i]"):
            mp.remove_option("Windows", k)
        mp.set("Windows", "BorderlessMaximizedWindows", "false")
        mp.set("Windows", "InteractiveWindowMoveEnabled", "true")
        mp.set("Windows", "Placement", "Centered")
    if mp.has_section("org.kde.kdecoration2"):
        mp.remove_option("org.kde.kdecoration2", "ButtonsOnRight[$i]")
        mp.set("org.kde.kdecoration2", "ButtonsOnRight", "IAX")
    with open(pm_kw, "w") as f:
        mp.write(f, space_around_delimiters=False)
cp = configparser.RawConfigParser()
cp.optionxform = str
if os.path.isfile(usr_kw):
    cp.read(usr_kw)
if not cp.has_section("Windows"):
    cp.add_section("Windows")
cp.set("Windows", "ActiveMouseScreen", "true")
cp.set("Windows", "SeparateScreenFocus", "true")
cp.set("Windows", "BorderlessMaximizedWindows", "false")
cp.set("Windows", "InteractiveWindowMoveEnabled", "true")
cp.set("Windows", "Placement", "Centered")
if not cp.has_section("org.kde.kdecoration2"):
    cp.add_section("org.kde.kdecoration2")
cp.set("org.kde.kdecoration2", "ButtonsOnRight", "IAX")
with open(usr_kw, "w") as f:
    cp.write(f, space_around_delimiters=False)
KWINPY
  [ "$U" != root ] && chown "$UIDN:$UIDN" "$UH/.config/plasma-mobile/kwinrc" "$UH/.config/kwinrc" 2>/dev/null || true
  # Prevent KScreenOSDProvider from forcing global convergenceModeEnabled onto DSI-1 when DP-1 is connected
  # (and fix upstream Plasma Mobile 6.8.3 stray '-' before console.log).
  KS_OSD=/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/KScreenOSDProvider.qml
  if [ -w "$KS_OSD" ] && ! grep -q 'OneOS: per-screen docked mode' "$KS_OSD" 2>/dev/null; then
    cat > "$KS_OSD" <<'KSEOF'
// OneOS: per-screen docked mode is handled per-output by convergentwindows + oneos-dex-dock,
// so plugging in an external monitor keeps DSI-1 in normal mobile mode instead of toggling global convergence.
import QtQuick
import QtQml

QtObject {
    id: component
    property bool initialConvergenceMode: false
}
KSEOF
    chmod 644 "$KS_OSD" 2>/dev/null || true
  fi
  # Keep external monitors (DP-1) as a clean independent desktop wallpaper (hide cloned phone Folio grid)
  DESK_QML=/usr/share/plasma/shells/org.kde.plasma.mobileshell/contents/views/Desktop.qml
  if [ -w "$DESK_QML" ] && ! grep -q 'oneosScreenName' "$DESK_QML" 2>/dev/null; then
    python3 - "$DESK_QML" <<'DKPY' 2>/dev/null || true
import re, sys
p = sys.argv[1]
s = open(p).read()
if "import QtQuick.Window" not in s:
    s = s.replace("import QtQuick 2.15\n", "import QtQuick 2.15\nimport QtQuick.Window\n", 1)
new_block = """    readonly property string oneosScreenName: (Window.window && Window.window.screen && Window.window.screen.name) ? Window.window.screen.name : ((typeof Screen !== "undefined" && Screen.name) ? Screen.name : "")
    readonly property bool isExternalDesktop: oneosScreenName !== "" && oneosScreenName !== "DSI-1"

    function oneosExternalSync() {
        if (!containment) return;
        var hideFolio = root.isExternalDesktop;
        for (var i = 0; i < containment.children.length; i++) {
            var ch = containment.children[i];
            if (!ch || ch === containment.wallpaper) continue;
            ch.visible = !hideFolio;
            ch.enabled = !hideFolio;
        }
    }

    onIsExternalDesktopChanged: oneosExternalSync()
    Window.onWindowChanged: { oneosExternalSync(); oneosExternalTimer.restart(); }

    Connections {
        target: containment
        ignoreUnknownSignals: true
        function onChildrenChanged() { root.oneosExternalSync(); }
    }

    Timer {
        id: oneosExternalTimer
        interval: 350
        repeat: false
        onTriggered: root.oneosExternalSync()
    }

    onContainmentChanged: {
        if (containment == null) {
            return;
        }

        containment.parent = root;
        containment.visible = true;
        containment.anchors.fill = root;
        oneosExternalSync();
        oneosExternalTimer.restart();
    }"""
# Replace either stock onContainmentChanged or our earlier oneosExternalSync block cleanly
pat_prev = re.compile(r'    readonly property bool isExternalDesktop:.*?    onContainmentChanged: \{.*?    \}', re.S)
pat_orig = re.compile(r'    onContainmentChanged: \{\n        if \(containment == null\) \{\n            return;\n        \}\n\n        containment\.parent = root;\n        containment\.visible = true;\n        containment\.anchors\.fill = root;\n    \}')
if pat_prev.search(s):
    s = pat_prev.sub(new_block, s, count=1)
    open(p, "w").write(s)
elif pat_orig.search(s):
    s = pat_orig.sub(new_block, s, count=1)
    open(p, "w").write(s)
DKPY
  fi
  # Guard against upstream Plasma Mobile 6.8.3 + Qt 6.12 QML syntax error in mobiletaskswitcher
  MTS_UI=/usr/share/kwin/effects/mobiletaskswitcher/contents/ui
  if [ -w "$MTS_UI/TaskList.qml" ] 2>/dev/null; then
    sed -i -E \
      's/function (setTaskOffsetValue|openApp|animateGoToTaskIndex)\(([a-zA-Z0-9_]+): [a-zA-Z0-9_]+,(.*)\): void \{/function \1(\2,\3) {/' \
      "$MTS_UI/TaskList.qml" "$MTS_UI/TaskSwitcherHelpers.qml" 2>/dev/null || true
  fi
  # Guard against upstream Plasma Mobile 6.8.3 + Qt 6.12 QuickSettings minimized-row race
  # (PaginateModel instantiates 5 delegates with undefined modelData when root.width==0 at startup).
  MS_QML=/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell
  if [ -w "$MS_QML/qmldir" ] && [ -w "$MS_QML/actiondrawer/private/QuickSettings.qml" ] && \
     ! grep -q 'id: minimizedModel' "$MS_QML/actiondrawer/private/QuickSettings.qml" 2>/dev/null; then
    sed -i 's|^prefer :/org/kde/plasma/private/mobileshell/|# prefer :/org/kde/plasma/private/mobileshell/|' "$MS_QML/qmldir" 2>/dev/null || true
    python3 - "$MS_QML/actiondrawer/private/QuickSettings.qml" <<'QSPY' 2>/dev/null || true
import sys
p = sys.argv[1]
q = open(p).read()
old = """        Repeater {
            id: repeater
            model: QS.PaginateModel {
                sourceModel: root.quickSettingsModel
                pageSize: Math.min(root.pageSize, root.minimizedColumns) // HACK: just root.minimizedColumns appears to end up with an empty model?
            }
            delegate: MobileShell.BaseItem {
                required property var modelData

                implicitHeight: root.minimizedRowHeight
                implicitWidth: root.minimizedColumnWidth
                horizontalPadding: (width - Kirigami.Units.gridUnit * 3) / 2
                verticalPadding: (height - Kirigami.Units.gridUnit * 3) / 2

                contentItem: QuickSettingsMinimizedDelegate {
                    restrictedPermissions: actionDrawer.restrictedPermissions

                    text: modelData.text
                    status: modelData.status
                    icon: modelData.icon
                    enabled: modelData.enabled
                    settingsCommand: modelData.settingsCommand
                    toggleFunction: modelData.toggle"""
new = """        QS.PaginateModel {
            id: minimizedModel
            sourceModel: root.quickSettingsModel
            pageSize: (root.pageSize > 0 && root.quickSettingsCount > 0) ? Math.min(root.pageSize, root.minimizedColumns) : 0
        }

        Repeater {
            id: repeater
            model: (root.quickSettingsCount > 0 && root.pageSize > 0) ? minimizedModel : 0
            delegate: MobileShell.BaseItem {
                required property var modelData

                implicitHeight: root.minimizedRowHeight
                implicitWidth: root.minimizedColumnWidth
                horizontalPadding: (width - Kirigami.Units.gridUnit * 3) / 2
                verticalPadding: (height - Kirigami.Units.gridUnit * 3) / 2

                contentItem: QuickSettingsMinimizedDelegate {
                    restrictedPermissions: actionDrawer.restrictedPermissions

                    text: modelData ? modelData.text : ""
                    status: modelData ? modelData.status : ""
                    icon: modelData ? modelData.icon : ""
                    enabled: modelData ? modelData.enabled : false
                    settingsCommand: modelData ? modelData.settingsCommand : ""
                    toggleFunction: modelData ? modelData.toggle : null"""
if old in q:
    open(p, "w").write(q.replace(old, new, 1))
QSPY
  fi
  if [ "$GPU_USED" = turnip ] && [ -w /usr/lib/firefox/defaults/pref ]; then
    # Enable hardware V4L2-DRM video decoding via patched system libavcodec.so.63 + libv4l2_msm_vidc.so
    # (zero-copy DMABUF -> Turnip/WebRender). VA-API is disabled so Firefox uses its native V4L2-DRM path.
    printf '%s\n' \
      'pref("media.hardware-video-decoding.enabled", true);' \
      'pref("media.hardware-video-decoding.force-enabled", true);' \
      'pref("media.ffmpeg.vaapi.enabled", false);' \
      'pref("media.rdd-ffmpeg.enabled", true);' \
      'pref("widget.dmabuf.force-enabled", true);' \
      'pref("gfx.webrender.all", true);' > /usr/lib/firefox/defaults/pref/oneos-video.js
  fi
  # Expose Qualcomm hardware VPU (/dev/video32 decoder, /dev/video33 encoder) to unprivileged guest apps
  for vd in /dev/video32 /dev/video33; do [ -e "$vd" ] && chmod 0666 "$vd" 2>/dev/null || true; done
  # Android GKI kernels commonly disable CONFIG_USER_NS & CONFIG_PID_NS, and Samsung Knox KDP
  # panics the hypervisor if an unprivileged UID executes a SUID-root chrome-sandbox.
  # Strip SUID from any chrome-sandbox and configure Chromium/Electron/QtWebEngine cleanly.
  for sb in /usr/lib/*/chrome-sandbox /opt/*/chrome-sandbox; do
    [ -f "$sb" ] && chmod 0755 "$sb" 2>/dev/null || true
  done
  if [ -d /etc/pacman.d/hooks ] && [ -w /etc/pacman.d/hooks ] 2>/dev/null; then
    if [ ! -f /etc/pacman.d/hooks/99-oneos-chrome-sandbox.hook ]; then
      cat > /etc/pacman.d/hooks/99-oneos-chrome-sandbox.hook <<'CHHOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Path
Target = usr/lib/*/chrome-sandbox
Target = opt/*/chrome-sandbox

[Action]
Description = [oneos-linux] Stripping SUID from chrome-sandbox (Android kernel lacks PID_NS and Samsung KDP panics on SUID)
When = PostTransaction
Exec = /usr/bin/sh -c 'for f in /usr/lib/*/chrome-sandbox /opt/*/chrome-sandbox; do [ -f "$f" ] && chmod 0755 "$f" 2>/dev/null || true; done'
CHHOOK
    fi
    if [ ! -f /etc/pacman.d/hooks/99-oneos-ksycoca.hook ]; then
      cat > /etc/pacman.d/hooks/99-oneos-ksycoca.hook <<'SYHOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = usr/share/applications/*.desktop

[Action]
Description = [oneos-linux] Refreshing KDE Plasma application menu cache (ksycoca6)
When = PostTransaction
Exec = /usr/bin/sh -c 'command -v kbuildsycoca6 >/dev/null 2>&1 || exit 0; for rd in /run/user/*; do [ -S "$rd/bus" ] || continue; uid=${rd##*/}; usr=$(id -nu "$uid" 2>/dev/null) || continue; home=$(getent passwd "$usr" | cut -d: -f6); [ -d "$home" ] || continue; setpriv --reuid="$uid" --regid="$uid" --init-groups env HOME="$home" USER="$usr" XDG_RUNTIME_DIR="$rd" XDG_MENU_PREFIX=plasma- XDG_DATA_DIRS=/usr/local/share:/usr/share DBUS_SESSION_BUS_ADDRESS="unix:path=$rd/bus" kbuildsycoca6 --noincremental >/dev/null 2>&1 || true; done'
SYHOOK
    fi
  fi
  NO_NS_SANDBOX=0
  if [ -r /proc/config.gz ] && ! zcat /proc/config.gz 2>/dev/null | grep -q '^CONFIG_USER_NS=y$' && ! zcat /proc/config.gz 2>/dev/null | grep -q '^CONFIG_PID_NS=y$'; then
    NO_NS_SANDBOX=1
  fi
  if [ "$NO_NS_SANDBOX" = 1 ]; then
    export QTWEBENGINE_DISABLE_SANDBOX=1 ELECTRON_DISABLE_SANDBOX=1
    if [ -d /etc/profile.d ] && [ -w /etc/profile.d ] 2>/dev/null; then
      printf 'export TMPDIR=/tmp QTWEBENGINE_DISABLE_SANDBOX=1 ELECTRON_DISABLE_SANDBOX=1 XDG_DATA_DIRS=/usr/local/share:/usr/share\n' > /etc/profile.d/oneos-sandbox.sh
      chmod 644 /etc/profile.d/oneos-sandbox.sh 2>/dev/null || true
    fi
    mkdir -p "$UH/.config"
    for cf in chromium-flags.conf electron-flags.conf code-flags.conf; do
      if [ ! -f "$UH/.config/$cf" ]; then
        printf '%s\n' \
          '--no-sandbox' \
          '--ozone-platform-hint=auto' \
          '--enable-features=WaylandWindowDecorations' > "$UH/.config/$cf"
        [ "$U" != root ] && chown "$UIDN:$UIDN" "$UH/.config/$cf" 2>/dev/null || true
      fi
    done
  fi
  echo "oneos-linux: Plasma Mobile shell" >> /tmp/gpu-choice.txt
fi
[ "$MOBILE" = 1 ] && MOBILE_UNSET="unset QT_QUICK_BACKEND; "

# Scrub stale software-renderer override from kdeglobals whenever hardware GPU is active
if [ "$GPU_USED" != sw ] && [ -f "$UH/.config/kdeglobals" ]; then
  sed -i '/^SceneGraphBackend=software$/d' "$UH/.config/kdeglobals" 2>/dev/null || true
fi

# Start radio (NetworkManager + wpa_supplicant) in parallel with KWin so NM is on system D-Bus
# before plasmashell initializes PlasmaNM.ConnectionIcon (avoids stuck red-X Wi-Fi icon at boot).
grp radio

if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
  # Direct DRM/KMS mode for KWin 6 (NoopSession opens /dev/dri/card0 and touchscreen directly)
  mkdir -p /run/udev/data /run/udev/rules.d /run/oneos-empty-udev
  printf 'I:1\nE:ID_SEAT=seat0\n' > /run/udev/data/c226:0
  printf 'I:1\nE:ID_SEAT=seat0\n' > /run/udev/data/c226:128
  if [ -c "$TOUCH_DEV" ]; then
    chmod 0666 "$TOUCH_DEV" 2>/dev/null || true
    TMN=$(stat -c '%t:%T' "$TOUCH_DEV" 2>/dev/null || true)
    if [ -n "$TMN" ]; then
      TMAJ=$((0x${TMN%%:*}))
      TMIN=$((0x${TMN##*:}))
      printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_TOUCHSCREEN=1\nE:ID_SEAT=seat0\n' > "/run/udev/data/c${TMAJ}:${TMIN}"
    fi
  fi
  # Start rules-less systemd-udevd (guest mount ns only) so KWin 6 receives live DRM HOTPLUG=1
  # events (USB-C DisplayPort DP-1) and USB-C keyboard/mouse hotplug without ever touching Android /dev perms.
  if [ -x /usr/lib/systemd/systemd-udevd ] && ! pidof systemd-udevd >/dev/null 2>&1; then
    [ -d /usr/lib/udev/rules.d ] && mount --bind /run/oneos-empty-udev /usr/lib/udev/rules.d 2>/dev/null || true
    [ -d /etc/udev/rules.d ] && mount --bind /run/oneos-empty-udev /etc/udev/rules.d 2>/dev/null || true
    cat > /run/udev/rules.d/10-oneos-seat.rules <<'UDEVR'
SUBSYSTEM=="drm", ENV{ID_SEAT}="seat0"
SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_SEAT}="seat0", IMPORT{builtin}="input_id"
SUBSYSTEM=="input", ATTRS{name}=="sec_touchscreen", ENV{ID_SEAT}="seat0", ENV{ID_INPUT}="1", ENV{ID_INPUT_TOUCHSCREEN}="1"
UDEVR
    /usr/lib/systemd/systemd-udevd --daemon > /tmp/udevd.log 2>&1 || true
    udevadm trigger --action=add --subsystem-match=drm --subsystem-match=input 2>/dev/null || true
    udevadm settle --timeout=3 2>/dev/null || true
  fi
  export KWIN_DRM_DEVICES=${DISPLAY_DRM_DEV:-/dev/dri/card0}
  [ -e /tmp/x400-debug ] && export QT_LOGGING_RULES="kwin_wayland_drm.debug=true;kwin_core.warning=true"
  if [ -f /tmp/drm_filter_virtual.so ]; then
    SHIM="${SHIM:+$SHIM:}/tmp/drm_filter_virtual.so"
    KWIN="env LD_PRELOAD=$SHIM kwin_wayland"
  fi
  # Start oneos-hwd --system early (before KWin) so org.freedesktop.login1 + net.reactivated.Fprint
  # are already on system D-Bus when kwin_wayland and kscreenlocker initialize.
  if [ -x /tmp/x400/sensors/oneos-hwd ] && [ -S /run/dbus/system_bus_socket ]; then
    n=0; while [ $n -lt 20 ] && [ ! -S /run/x400-hw/hw.sock ]; do sleep 0.1; n=$((n + 1)); done
    if [ -S /run/x400-hw/hw.sock ]; then
      /tmp/x400/sensors/oneos-hwd --system --socket /run/x400-hw/hw.sock </dev/null > /tmp/oneos-hwd-sys.log 2>&1 &
      sleep 0.3
    fi
  fi
  KWIN_LOCK_FLAG="--no-lockscreen"
  if [ "${ONEOS_LOCKSCREEN:-0}" = 1 ] && [ -x /usr/lib/kscreenlocker_greet ]; then
    KWIN_LOCK_FLAG=""
    if [ ! -f "$UH/.config/kscreenlockerrc" ]; then
      printf '[Daemon]\nAutolock=true\nLockOnResume=true\nTimeout=5\n' > "$UH/.config/kscreenlockerrc"
      [ "$U" != root ] && chown "$UIDN:$UIDN" "$UH/.config/kscreenlockerrc" 2>/dev/null || true
    fi
    if [ ! -f "$UH/.config/powerdevilrc" ]; then
      printf '[AC][Display]\nDimDisplayIdleTimeoutSec=42\nDimDisplayWhenIdle=true\nTurnOffDisplayIdleTimeoutSec=57\nTurnOffDisplayWhenIdle=true\n\n[AC][SuspendAndShutdown]\nAutoSuspendAction=0\n\n[Battery][Display]\nDimDisplayIdleTimeoutSec=42\nDimDisplayWhenIdle=true\nTurnOffDisplayIdleTimeoutSec=57\nTurnOffDisplayWhenIdle=true\n\n[Battery][SuspendAndShutdown]\nAutoSuspendAction=1\nAutoSuspendIdleTimeoutSec=57\n' > "$UH/.config/powerdevilrc"
      [ "$U" != root ] && chown "$UIDN:$UIDN" "$UH/.config/powerdevilrc" 2>/dev/null || true
    fi
  fi
  as_user sh -c "${MOBILE_UNSET}exec $KWIN --drm $KWIN_LOCK_FLAG --xwayland --socket wayland-x400 > /tmp/kwin.log 2>&1" &
else
  as_user sh -c "${MOBILE_UNSET}exec $KWIN --virtual --no-lockscreen --width $DISP_W --height $DISP_H --socket wayland-x400 > /tmp/kwin.log 2>&1" &
fi
n=0; while [ $n -lt 50 ] && [ ! -S "$XDG_RUNTIME_DIR/wayland-x400" ]; do sleep 0.2; n=$((n + 1)); done
[ "${DISPLAY_BACKEND:-wlhost}" = drm ] && [ -S "$XDG_RUNTIME_DIR/wayland-x400" ] && : > /tmp/linux-drm-ready
export WAYLAND_DISPLAY=wayland-x400 QT_QPA_PLATFORM=wayland
export X400_ROTATE=${X400_ROTATE:-${DISPLAY_AUTO_ROTATE:-1}}
# Enable Qualcomm msm_vidc hardware VPU (/dev/video32 decoder, /dev/video33 encoder)
# transparently for all V4L2-M2M processes (FFmpeg, GStreamer, mpv, VLC, browsers).
VPU_SHIM=""
if [ -c /dev/video32 ]; then
  for vd in /dev/video32 /dev/video33; do [ -e "$vd" ] && chmod 0666 "$vd" 2>/dev/null || true; done
  if [ -f /tmp/libv4l2_msm_vidc.so ]; then
    if [ -w /usr/lib ] 2>/dev/null; then
      cp -f /tmp/libv4l2_msm_vidc.so /usr/lib/libv4l2_msm_vidc.so 2>/dev/null && chmod 755 /usr/lib/libv4l2_msm_vidc.so 2>/dev/null || true
    fi
    if [ -r /usr/lib/libv4l2_msm_vidc.so ]; then
      VPU_SHIM=/usr/lib/libv4l2_msm_vidc.so
    else
      VPU_SHIM=/tmp/libv4l2_msm_vidc.so
    fi
  elif [ -r /usr/lib/libv4l2_msm_vidc.so ]; then
    VPU_SHIM=/usr/lib/libv4l2_msm_vidc.so
  fi
  if [ -n "$VPU_SHIM" ]; then
    case ":${LD_PRELOAD:-}:" in
      *":$VPU_SHIM:"*) ;;
      *) export LD_PRELOAD="${LD_PRELOAD:+$LD_PRELOAD:}$VPU_SHIM" ;;
    esac
    if [ -d /etc/profile.d ] && [ -w /etc/profile.d ] 2>/dev/null; then
      printf 'if [ -c /dev/video32 ] && [ -r "%s" ]; then\n  case ":${LD_PRELOAD:-}:" in *":%s:"*) ;; *) export LD_PRELOAD="${LD_PRELOAD:+$LD_PRELOAD:}%s" ;; esac\nfi\n' \
        "$VPU_SHIM" "$VPU_SHIM" "$VPU_SHIM" > /etc/profile.d/oneos-vpu.sh
      chmod 644 /etc/profile.d/oneos-vpu.sh 2>/dev/null || true
    fi
    echo "oneos-linux: hardware VPU enabled ($VPU_SHIM -> /dev/video32)" >> /tmp/gpu-choice.txt
  fi
fi
# Use Qt6 GStreamer multimedia backend when installed so Qt6 apps (e.g. plasma-camera)
# discover PipeWire cameras (x400-camsrc) and hardware VPU GStreamer codecs natively.
if [ -f /usr/lib/qt6/plugins/multimedia/libgstreamermediaplugin.so ]; then
  export QT_MEDIA_BACKEND=gstreamer
  if [ -d /etc/profile.d ] && [ -w /etc/profile.d ] 2>/dev/null; then
    printf 'export QT_MEDIA_BACKEND=gstreamer\n' > /etc/profile.d/oneos-camera.sh
    chmod 644 /etc/profile.d/oneos-camera.sh 2>/dev/null || true
  fi
fi
if [ "$SD_USER" = 1 ]; then
  as_user systemctl --user import-environment WAYLAND_DISPLAY QT_QPA_PLATFORM GDK_BACKEND XDG_CURRENT_DESKTOP XDG_MENU_PREFIX KDE_FULL_SESSION KDE_SESSION_VERSION VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER QSG_RHI_BACKEND QT_QUICK_CONTROLS_STYLE QT_QUICK_CONTROLS_MOBILE QT_QPA_PLATFORMTHEME PLASMA_PLATFORM PLASMA_DEFAULT_SHELL XDG_DATA_DIRS XDG_CONFIG_DIRS QML_XHR_ALLOW_FILE_READ MOZ_ENABLE_WAYLAND MOZ_USE_XINPUT2 MOZ_DISABLE_RDD_SANDBOX QTWEBENGINE_DISABLE_SANDBOX ELECTRON_DISABLE_SANDBOX QT_MEDIA_BACKEND ${VPU_SHIM:+LD_PRELOAD} 2>/dev/null || true
  command -v dbus-update-activation-environment >/dev/null && as_user dbus-update-activation-environment --systemd WAYLAND_DISPLAY QT_QPA_PLATFORM GDK_BACKEND XDG_CURRENT_DESKTOP XDG_MENU_PREFIX KDE_FULL_SESSION KDE_SESSION_VERSION VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER QSG_RHI_BACKEND QT_QUICK_CONTROLS_STYLE QT_QUICK_CONTROLS_MOBILE QT_QPA_PLATFORMTHEME PLASMA_PLATFORM PLASMA_DEFAULT_SHELL XDG_DATA_DIRS XDG_CONFIG_DIRS QML_XHR_ALLOW_FILE_READ MOZ_ENABLE_WAYLAND MOZ_USE_XINPUT2 MOZ_DISABLE_RDD_SANDBOX QTWEBENGINE_DISABLE_SANDBOX ELECTRON_DISABLE_SANDBOX QT_MEDIA_BACKEND ${VPU_SHIM:+LD_PRELOAD} 2>/dev/null || true
elif command -v dbus-update-activation-environment >/dev/null; then
  # Ensure DBusActivatable apps (e.g. GNOME Maps, Chatty, Calls) inherit Wayland/Turnip env even without systemd --user
  as_user dbus-update-activation-environment WAYLAND_DISPLAY QT_QPA_PLATFORM GDK_BACKEND XDG_CURRENT_DESKTOP XDG_MENU_PREFIX KDE_FULL_SESSION KDE_SESSION_VERSION VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER QSG_RHI_BACKEND XDG_DATA_DIRS XDG_CONFIG_DIRS QML_XHR_ALLOW_FILE_READ QT_MEDIA_BACKEND 2>/dev/null || true
fi

if [ "${DISPLAY_BACKEND:-wlhost}" = drm ] && command -v kscreen-doctor >/dev/null; then
  sleep 1
  DRM_OUT=${DISPLAY_DRM_OUTPUT:-DSI-1}
  DRM_SCALE=${X400_SCALE:-${DISPLAY_SCALE_PLASMA:-${DISPLAY_SCALE_OMARCHY:-3}}}
  as_user kscreen-doctor -o > /tmp/kscreen.log 2>&1 || true
  for dis in ${DISPLAY_DRM_DISABLE:-}; do
    as_user kscreen-doctor "output.${dis}.disable" > /dev/null 2>&1 || true
  done
  # Samsung LTPO AMOLED panels can inherit One UI's 24 Hz idle VRR state across DRM takeover because
  # the kernel DRM mode already reports 120 Hz. Bounce 60 Hz -> target Hz to send the MIPI DSI VRR command.
  if [ "$DISP_HZ" -gt 60 ] 2>/dev/null; then
    as_user kscreen-doctor "output.${DRM_OUT}.enable" "output.${DRM_OUT}.rotation.normal" "output.${DRM_OUT}.scale.${DRM_SCALE}" "output.${DRM_OUT}.mode.${DISP_W}x${DISP_H}@60" > /tmp/hz.log 2>&1 || true
    sleep 0.3
    as_user kscreen-doctor "output.${DRM_OUT}.enable" "output.${DRM_OUT}.rotation.normal" "output.${DRM_OUT}.scale.${DRM_SCALE}" "output.${DRM_OUT}.mode.${DISP_W}x${DISP_H}@${DISP_HZ}" >> /tmp/hz.log 2>&1 || true
  else
    as_user kscreen-doctor "output.${DRM_OUT}.enable" "output.${DRM_OUT}.rotation.normal" "output.${DRM_OUT}.scale.${DRM_SCALE}" > /tmp/hz.log 2>&1 || true
  fi
else
  HZ=$DISP_HZ
  if [ "$HZ" != 60 ] && command -v kscreen-doctor >/dev/null; then
    HZ_LO=$((HZ - 1))
    n=0; while [ $n -lt 10 ]; do
      as_user kscreen-doctor -o 2>/dev/null | grep -a -q -E "${DISP_W}x${DISP_H}@($HZ|${HZ_LO}\.9)" || as_user kscreen-doctor output.1.addCustomMode.${DISP_W}.${DISP_H}.${HZ}000.full > /dev/null 2>&1
      as_user kscreen-doctor output.1.mode.${DISP_W}x${DISP_H}@$HZ > /tmp/hz.log 2>&1
      as_user kscreen-doctor -o 2>/dev/null | grep -a -E 'Modes' | grep -a -q -E "${DISP_W}x${DISP_H}@($HZ|${HZ_LO}\.9)[.0-9]*[^ ]*\*" && break
      n=$((n + 1)); sleep 0.5
    done
    echo "x400: output mode $(as_user kscreen-doctor -o 2>/dev/null | grep -a Modes | grep -a -o '[0-9x]*@[0-9.]*[^ ]*[*]' | head -1) after $n retries" >> /tmp/gpu-choice.txt
  fi
fi

grp sensors
grp shortcuts

IM=$(sed -n 's/^InputMethod=//p' /etc/xdg/kwinrc 2>/dev/null | head -n 1)
if [ -n "$IM" ] && [ ! -f "$IM" ]; then
  sed -i '/^InputMethod=/d' /etc/xdg/kwinrc 2>/dev/null; echo "x400: no on-screen keyboard ($IM is not installed)" >> /tmp/gpu-choice.txt
fi

[ -x "$L/kglobalacceld" ] && { as_user "$L/kglobalacceld" > /tmp/kga.log 2>&1 & }
as_user kded6 > /tmp/kded.log 2>&1 &
[ -x "$L/kactivitymanagerd" ] && ! pidof kactivitymanagerd >/dev/null 2>&1 && { as_user "$L/kactivitymanagerd" > /tmp/kam.log 2>&1 & }
[ -x "$L/org_kde_powerdevil" ] && { as_user "$L/org_kde_powerdevil" > /tmp/powerdevil.log 2>&1 & }
sleep 0.5
if ls "$UH/.cache"/ksycoca6_* >/dev/null 2>&1; then
  as_user kbuildsycoca6 > /tmp/syc.log 2>&1 || true
else
  as_user kbuildsycoca6 --noincremental > /tmp/syc.log 2>&1 || true
fi

QDBUS=$(command -v qdbus6 || command -v qdbus || true)
# Wait briefly for NetworkManager to register on system D-Bus before launching plasmashell
# so the status bar Wi-Fi indicator binds to live NM state instead of showing a stuck red X.
if [ -S /run/dbus/system_bus_socket ] && [ -f /tmp/x400/radio/guest.sh ] && command -v dbus-send >/dev/null 2>&1; then
  n=0
  while [ $n -lt 40 ]; do
    dbus-send --system --dest=org.freedesktop.DBus --type=method_call --print-reply \
      /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner string:org.freedesktop.NetworkManager 2>/dev/null | grep -q 'boolean true' && break
    sleep 0.1; n=$((n + 1))
  done
fi
( n=0; while [ $n -lt 60 ] && [ -n "$QDBUS" ] && ! as_user "$QDBUS" org.kde.plasmashell > /dev/null 2>&1; do sleep 1; n=$((n + 1)); done; as_user ksystemstats > /tmp/ksystemstats.log 2>&1 ) &

if [ "$MOBILE" = 1 ]; then
  if [ "$GPU_USED" = sw ]; then
    (
      while pidof kwin_wayland >/dev/null 2>&1; do
        as_user env -u QT_QUICK_BACKEND -u VK_LAYER_PATH -u VK_INSTANCE_LAYERS -u LD_LIBRARY_PATH -u LIBGL_DRIVERS_PATH -u __EGL_VENDOR_LIBRARY_FILENAMES -u GBM_BACKENDS_PATH -u __GLX_VENDOR_LIBRARY_NAME \
          LIBGL_ALWAYS_SOFTWARE=1 MESA_LOADER_DRIVER_OVERRIDE=llvmpipe GALLIUM_DRIVER=llvmpipe QSG_RHI_BACKEND=opengl LP_NUM_THREADS=3 plasmashell >> /tmp/plasma.log 2>&1
        pidof kwin_wayland >/dev/null 2>&1 || break
        sleep 1
      done
    ) &
  else
    (
      while pidof kwin_wayland >/dev/null 2>&1; do
        as_user env QSG_RHI_BACKEND=${ONEOS_PLASMA_RHI_BACKEND:-opengl} LP_NUM_THREADS=3 plasmashell -p org.kde.plasma.mobileshell >> /tmp/plasma.log 2>&1
        pidof kwin_wayland >/dev/null 2>&1 || break
        echo "$(date +%T) oneos: plasmashell exited, respawning in 1s" >> /tmp/plasma.log
        sleep 1
      done
    ) &
  fi
  if [ "$GPU_USED" != turnip ] && [ -n "$QDBUS" ]; then
    ( n=0; while [ $n -lt 10 ]; do sleep 6; n=$((n + 1)); as_user "$QDBUS" org.kde.KWin /Effects org.kde.kwin.Effects.unloadEffect mobiletaskswitcher > /dev/null 2>&1; done ) &
  fi
else
  as_user env QSG_RHI_BACKEND=${QSG_RHI_BACKEND:-opengl} plasmashell > /tmp/plasma.log 2>&1 &
fi

sleep 1
if [ "${DISPLAY_BACKEND:-wlhost}" != drm ]; then
  /tmp/inputd --touch "$TOUCH_DEV" --pen $([ "$PEND" = 1 ] || [ "$DEV_HAS_PEN" != 1 ] && echo none || echo "$PEN_DEV") --rot "$DISP_ROT" --size "${DISP_W}x${DISP_H}" --grab > /tmp/inputd.log 2>&1 &
  grp input
  sleep 1
  X400_MAXFR=${X400_MAXFR:-zero} PIPEWIRE_DEBUG=${PWDBG:-1} /tmp/capture /tmp/fb/fb.bin > /tmp/capture.log 2>&1 &
else
  grp input
fi

if [ "${RUNSECS:-60}" = 0 ]; then
  while kill -0 $(pidof kwin_wayland | cut -d' ' -f1) 2>/dev/null; do sleep 5; done
  echo "== kwin_wayland ended: the session ends"; tail -n 20 /tmp/kwin.log
  exit 1
fi
sleep "${RUNSECS:-60}"
