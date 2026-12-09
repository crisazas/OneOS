#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: shared guest session setup (sourced by linux/common/session-inner.sh).
# Handles device/distro env, input auto-detection, desktop user, DE selection, GPU backend
# probing (turnip/hybris/zink/sw), system D-Bus, systemd --user / dbus-daemon, PipeWire,
# and hardware group helpers.
# shellcheck disable=SC2034,SC2154

[ -f /tmp/linux-device.env ] && . /tmp/linux-device.env
[ -f /tmp/x400-distro.env ] && . /tmp/x400-distro.env
[ -f /tmp/oneos-user.env ] && . /tmp/oneos-user.env

# Canonical ONEOS_* settings with full backward-compatible fallback to legacy X400_* variables
ONEOS_DISTRO=${ONEOS_DISTRO:-${X400_DISTRO:-unknown}}
ONEOS_DE=${ONEOS_DE:-${X400_DE:-}}
ONEOS_PLASMA_MOBILE=${ONEOS_PLASMA_MOBILE:-${X400_PLASMA_MOBILE:-0}}
ONEOS_HZ=${ONEOS_HZ:-${X400_HZ:-}}
ONEOS_GPU=${ONEOS_GPU:-${X400_GPU:-auto}}
ONEOS_USER=${ONEOS_USER:-${X400_USER:-x400}}
ONEOS_LANG=${ONEOS_LANG:-${X400_LANG:-}}
ONEOS_KBD_LAYOUT=${ONEOS_KBD_LAYOUT:-${X400_KBD_LAYOUT:-es}}
ONEOS_VULKAN_ICD=${ONEOS_VULKAN_ICD:-${X400_VULKAN_ICD:-}}
ONEOS_MAXFR=${ONEOS_MAXFR:-${X400_MAXFR:-zero}}
ONEOS_NEED_SYNCFD_SHIM=${ONEOS_NEED_SYNCFD_SHIM:-${X400_NEED_SYNCFD_SHIM:-1}}
ONEOS_SCALE=${ONEOS_SCALE:-${X400_SCALE:-}}
ONEOS_SYSTEMD_USER=${ONEOS_SYSTEMD_USER:-${X400_SYSTEMD_USER:-1}}
ONEOS_NO_LOCKSCREEN=${ONEOS_NO_LOCKSCREEN:-${X400_NO_LOCKSCREEN:-0}}
ONEOS_QUICK=${ONEOS_QUICK:-${X400_QUICK:-gpu}}
ONEOS_CURSOR_THEME=${ONEOS_CURSOR_THEME:-${X400_CURSOR_THEME:-breeze_cursors}}
ONEOS_CURSOR_SIZE=${ONEOS_CURSOR_SIZE:-${X400_CURSOR_SIZE:-24}}
ONEOS_WGPU_BACKEND=${ONEOS_WGPU_BACKEND:-${X400_WGPU_BACKEND:-vulkan}}

DISP_W=${DISPLAY_WIDTH:-2112}
DISP_H=${DISPLAY_HEIGHT:-1320}
DISP_HZ=${ONEOS_HZ:-${DISPLAY_HZ:-90}}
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

U=${ONEOS_USER:-x400}
if [ "$U" != root ] && [ -f /tmp/x400/user/setup.sh ] && PATH=/usr/bin:/usr/sbin:/bin:/sbin sh /tmp/x400/user/setup.sh > /tmp/x400-user.log 2>&1; then
  UH=/home/$U; UIDN=$(id -u "$U")
else
  U=root; UH=/root; UIDN=0
fi
grant_guest_dev() {
  _gd=$1
  [ -e "$_gd" ] || return 0
  if [ "$U" != root ]; then
    chown "0:$UIDN" "$_gd" 2>/dev/null && chmod 0660 "$_gd" 2>/dev/null && return 0
  fi
  chmod 0666 "$_gd" 2>/dev/null || true
}
if [ "$U" != root ]; then
  for _vs in /tmp/.virgl_test*; do
    [ -e "$_vs" ] && grant_guest_dev "$_vs"
  done
fi
as_user() { if [ "$U" = root ]; then "$@"; else setpriv --reuid="$U" --regid="$U" --init-groups "$@"; fi; }

DE=${ONEOS_DE:-}
[ -z "$DE" ] && [ -f /tmp/x400-de ] && DE=$(tr -d ' \r\n' < /tmp/x400-de)
[ -z "$DE" ] && [ ! -x /usr/bin/kwin_wayland ] && [ -x /usr/bin/labwc ] && [ -d /usr/share/omarchy ] && DE=omarchy
[ -z "$DE" ] && [ ! -x /usr/bin/kwin_wayland ] && [ -x /usr/bin/cosmic-session ] && DE=cosmic
[ -z "$DE" ] && DE=kde

LANG_DEF=C.UTF-8
locale -a 2>/dev/null | grep -qi '^en_US\.utf-\?8$' && LANG_DEF=en_US.UTF-8
export PATH=/usr/local/bin:/usr/bin:/bin TMPDIR=/tmp
export SHELL=/bin/bash HOME=$UH USER=$U LOGNAME=$U XDG_RUNTIME_DIR=/run/user/$UIDN LANG=${ONEOS_LANG:-$LANG_DEF} XDG_SESSION_TYPE=wayland
export XKB_DEFAULT_LAYOUT=${ONEOS_KBD_LAYOUT:-es}
export XDG_DATA_DIRS=/usr/local/share:/usr/share XDG_CONFIG_DIRS=/etc/xdg QML_XHR_ALLOW_FILE_READ=1
if [ "$DE" = omarchy ] && [ -x /usr/bin/labwc ] && { [ "${DISPLAY_BACKEND:-wlhost}" = drm ] || [ -x /tmp/wlhost ]; }; then
  export OMARCHY_PATH=/usr/share/omarchy OMARCHY_TOUCH_MODE=1
  export XDG_CURRENT_DESKTOP=labwc XDG_SESSION_DESKTOP=labwc
  export QT_QPA_PLATFORM=wayland QT_QPA_PLATFORMTHEME=gtk3
  export QT_QUICK_FRAME_SYNCHRONOUS_HOVER_INTERVAL=-1
  export MOZ_ENABLE_WAYLAND=1 GDK_BACKEND=wayland,x11 _JAVA_AWT_WM_NONREPARENTING=1
  [ "${ONEOS_NO_LOCKSCREEN:-0}" = 0 ] && export OMARCHY_START_LOCKED=1
  unset KDE_FULL_SESSION KDE_SESSION_VERSION XDG_MENU_PREFIX QSG_NO_DEPTH_BUFFER QSG_NO_STENCIL_BUFFER
elif [ "$DE" = cosmic ] && [ -x /usr/bin/cosmic-session ] && [ -x /tmp/wlhost ]; then
  export XDG_CURRENT_DESKTOP=COSMIC XDG_SESSION_DESKTOP=COSMIC
  export _JAVA_AWT_WM_NONREPARENTING=1 GDK_BACKEND=wayland,x11 MOZ_ENABLE_WAYLAND=1
  export QT_QPA_PLATFORM="wayland;xcb" QT_AUTO_SCREEN_SCALE_FACTOR=1 QT_ENABLE_HIGHDPI_SCALING=1
  export DCONF_PROFILE=/usr/share/dconf/profile/cosmic
  export XCURSOR_THEME=${ONEOS_CURSOR_THEME:-breeze_cursors} XCURSOR_SIZE=${ONEOS_CURSOR_SIZE:-24}
  export WGPU_BACKEND=${ONEOS_WGPU_BACKEND:-vulkan}
  unset KDE_FULL_SESSION KDE_SESSION_VERSION XDG_MENU_PREFIX
else
  DE=kde
  export XDG_CURRENT_DESKTOP=KDE KDE_FULL_SESSION=true XDG_MENU_PREFIX=plasma- KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
fi

# Auto-detect Virtio-GPU Venus Vulkan ICD (Arch uses virtio_icd.aarch64.json, Debian/Ubuntu use virtio_icd.json)
VICD=${ONEOS_VULKAN_ICD:-}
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
  # Disable Turnip UBWC globally so outer & nested Zink/KWin DMABUF imports never fail with
  # VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT (which made nested DeX surfaces invisible on DP-1).
  export TU_DEBUG=noubwc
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
case "${ONEOS_GPU:-auto}" in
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

echo "oneos-linux: desktop GPU = $GPU_USED (distro=${ONEOS_DISTRO:-unknown}, icd=$VK_DRIVER_FILES)" > /tmp/gpu-choice.txt
if [ "$GPU_USED" = zink ]; then
  as_user timeout 40 vulkaninfo > /tmp/vulkaninfo.log 2>&1
  { echo "== vulkan dma-buf extensions"; grep -o -E 'VK_(KHR_external_memory_fd|EXT_external_memory_dma_buf|EXT_queue_family_foreign|EXT_image_drm_format_modifier|KHR_external_semaphore_fd)' /tmp/vulkaninfo.log | sort -u; echo "== end"; } >> /tmp/gpu-choice.txt
fi
cat /tmp/eglprobe.log >> /tmp/gpu-choice.txt 2>/dev/null || true

export KWIN_COMPOSE=${KWIN_COMPOSE:-O2}
if [ "${ONEOS_QUICK:-gpu}" = software ] || [ "$GPU_USED" = sw ]; then export QT_QUICK_BACKEND=software; else unset QT_QUICK_BACKEND; fi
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

# Start system D-Bus early (before systemd --user, pipewire, and compositor) so system bus services are available immediately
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

# Prevent libpipewire-module-rt from calling setrlimit(RLIMIT_RTTIME, 0, 0) when
# xdg-desktop-portal Realtime reports RTTimeUSecMax=0 without rtkit-daemon (which causes
# Android GKI kernels to SIGKILL PipeWire clients like plasma-camera via posix_cpu_timers_work).
for _pw_dir in client.conf.d client-rt.conf.d pipewire.conf.d pipewire-pulse.conf.d minimal.conf.d filter-chain.conf.d; do
  if [ -w /etc/pipewire ] 2>/dev/null || [ -w "/etc/pipewire/$_pw_dir" ] 2>/dev/null; then
    mkdir -p "/etc/pipewire/$_pw_dir" 2>/dev/null || true
    if [ ! -f "/etc/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf" ] && [ -w "/etc/pipewire/$_pw_dir" ] 2>/dev/null; then
      printf '%s\n' \
        '# OneOS Linux: disable module.rt so xdg-desktop-portal RTTimeUSecMax=0 never sets RLIMIT_RTTIME=0' \
        'context.properties = {' \
        '    module.rt = false' \
        '}' > "/etc/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf"
      chmod 644 "/etc/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf" 2>/dev/null || true
    fi
  fi
done
if [ -n "${UH:-}" ] && [ -d "$UH" ]; then
  for _pw_dir in client.conf.d client-rt.conf.d pipewire.conf.d pipewire-pulse.conf.d; do
    mkdir -p "$UH/.config/pipewire/$_pw_dir" 2>/dev/null || true
    if [ ! -f "$UH/.config/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf" ]; then
      printf '%s\n' \
        '# OneOS Linux: disable module.rt so xdg-desktop-portal RTTimeUSecMax=0 never sets RLIMIT_RTTIME=0' \
        'context.properties = {' \
        '    module.rt = false' \
        '}' > "$UH/.config/pipewire/$_pw_dir/99-oneos-no-rt-rlimit.conf" 2>/dev/null || true
    fi
  done
  [ "$U" != root ] && chown -R "$UIDN:$UIDN" "$UH/.config/pipewire" 2>/dev/null || true
fi

# Real systemd --user inside delegated cgroup v2 namespace (enables COSMIC, portals, PipeWire/WirePlumber units)
SD_USER=0
if [ "${ONEOS_SYSTEMD_USER:-1}" != 0 ] && [ "$U" != root ] && [ -x /usr/lib/systemd/systemd ] && [ -f /sys/fs/cgroup/cgroup.procs ]; then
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
if ! pidof pipewire >/dev/null 2>&1; then
  [ "$SD_USER" = 1 ] && as_user systemctl --user stop pipewire.socket pipewire-pulse.socket pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null || true
  rm -f "$XDG_RUNTIME_DIR"/pipewire-0* "$XDG_RUNTIME_DIR"/pulse/native 2>/dev/null || true
  as_user pipewire > /tmp/pw.log 2>&1 &
  n=0; while [ $n -lt 25 ] && [ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ]; do sleep 0.2; n=$((n + 1)); done
  command -v pipewire-pulse > /dev/null && { as_user pipewire-pulse > /tmp/pw-pulse.log 2>&1 & }
  as_user wireplumber > /tmp/wp.log 2>&1 &
  sleep 0.5
fi

grp() { [ -f "/tmp/x400/$1/guest.sh" ] && { HOME=/root USER=root LOGNAME=root X400_HOME=$UH PATH=/usr/bin:/usr/sbin:/bin:/sbin sh "/tmp/x400/$1/guest.sh" > "/tmp/x400-$1.log" 2>&1 & }; }
# Knox-KDP-safe O(1) SUID/SGID strip + UID-0 privilege & FUSE3 broker (restores sudo, pkexec, passwd, fusermount3 across all DEs)
if [ -n "${SESSION_DIR:-}" ] && [ -f "$SESSION_DIR/kdp-priv.sh" ]; then
  # shellcheck source=kdp-priv.sh
  . "$SESSION_DIR/kdp-priv.sh"
fi
grp audio
grp camera
