#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: KDE Plasma Desktop & KDE Plasma Mobile (KWin 6 Wayland DRM/virtual) launcher.
# Sourced by linux/common/session-inner.sh after linux/session/common.sh.
# shellcheck disable=SC2154

# Build KWin command line + LD_PRELOAD list cleanly
KWIN=kwin_wayland
SHIM=""
if [ "$GPU_USED" = zink ] && [ "${ONEOS_NEED_SYNCFD_SHIM:-1}" != 0 ] && [ -z "${ONEOS_NOSHIM:-${X400_NOSHIM:-}}" ] && [ -f "$M/libx400_syncfd.so" ]; then
  SHIM="$M/libx400_syncfd.so"
fi

PEND=0
if [ "$DEV_HAS_PEN" = 1 ] && [ -n "$PEN_DEV" ] && [ -x /tmp/pend ] && [ -f /tmp/x400_kwin_input.so ] && [ -e /tmp/x400-pen-tablet ]; then
  mkdir -p /run/udev/data; /tmp/pend --pen "$PEN_DEV" > /tmp/pend.log 2>&1 &
  sleep 1; PEND=1
  grant_guest_dev /dev/uinput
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
[ -f /tmp/x400-kwin-perf ] && { export KWIN_LOG_PERFORMANCE_DATA=1; cd /tmp || true; }

MOBILE=0
if { [ -e /tmp/x400-plasma-mobile ] || [ "${ONEOS_PLASMA_MOBILE:-0}" = 1 ]; } && [ -d /usr/share/plasma/shells/org.kde.plasma.mobileshell ]; then
  MOBILE=1
  export QT_QUICK_CONTROLS_STYLE=org.kde.breeze QT_QUICK_CONTROLS_MOBILE=true QT_ENABLE_GLYPH_CACHE_WORKAROUND=1 PLASMA_INTEGRATION_USE_PORTAL=1 \
         PLASMA_PLATFORM=phone:handset QT_QPA_PLATFORMTHEME=KDE PLASMA_DEFAULT_SHELL=org.kde.plasma.mobileshell XDG_CONFIG_DIRS=$UH/.config/plasma-mobile:/etc/xdg
  mkdir -p "$UH/.config/plasma-mobile" && chown "$U:$U" "$UH/.config/plasma-mobile"
  as_user env QT_QPA_PLATFORM=offscreen plasma-mobile-envmanager --apply-settings > /tmp/envmanager.log 2>&1

  # Apply versioned Plasma Mobile QML overrides & patches (reports any upstream context mismatch loudly)
  if [ -f "$SESSION_DIR/apply-qml-patches.sh" ]; then
    sh "$SESSION_DIR/apply-qml-patches.sh" --root / --sensors-dir /tmp/x400/sensors > /tmp/qml-patches.log 2>&1 || true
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
if not cp.has_section("Plugins"):
    cp.add_section("Plugins")
cp.set("Plugins", "convergentwindowsEnabled", "true")
with open(usr_kw, "w") as f:
    cp.write(f, space_around_delimiters=False)

# Bind phone touchscreen strictly to DSI-1 (never DP-1) and enable native libinput touchpad gestures
kci = os.path.join(os.path.dirname(usr_kw), "kcminputrc")
ip = configparser.RawConfigParser()
ip.optionxform = str
if os.path.isfile(kci):
    ip.read(kci)
ts = "Libinput][0][0][sec_touchscreen"
if not ip.has_section(ts):
    ip.add_section(ts)
ip.set(ts, "OutputName", "DSI-1")
tp = "Libinput][6353][20304][OneOS DeX Touchpad"
if not ip.has_section(tp):
    ip.add_section(tp)
ip.set(tp, "Enabled", "true")
ip.set(tp, "TapToClick", "true")
ip.set(tp, "TapAndDrag", "true")
ip.set(tp, "TapDragLock", "false")
ip.set(tp, "LmrTapButtonMap", "false")
ip.set(tp, "NaturalScroll", "true")
ip.set(tp, "ScrollMethod", "TwoFinger")
ip.set(tp, "PointerAcceleration", "0.45")
with open(kci, "w") as f:
    ip.write(f, space_around_delimiters=False)
KWINPY
  [ "$U" != root ] && chown "$UIDN:$UIDN" "$UH/.config/plasma-mobile/kwinrc" "$UH/.config/kwinrc" "$UH/.config/kcminputrc" 2>/dev/null || true

  if [ "$GPU_USED" = turnip ] && [ -w /usr/lib/firefox/defaults/pref ]; then
    # Enable hardware V4L2-DRM video decoding via patched system libavcodec.so.63 + libv4l2_msm_vidc.so
    printf '%s\n' \
      'pref("media.hardware-video-decoding.enabled", true);' \
      'pref("media.hardware-video-decoding.force-enabled", true);' \
      'pref("media.ffmpeg.vaapi.enabled", false);' \
      'pref("media.rdd-ffmpeg.enabled", true);' \
      'pref("widget.dmabuf.force-enabled", true);' \
      'pref("gfx.webrender.all", true);' > /usr/lib/firefox/defaults/pref/oneos-video.js
  fi

  # Expose Qualcomm hardware VPU (/dev/video32 decoder, /dev/video33 encoder) to desktop user
  for vd in /dev/video32 /dev/video33; do [ -e "$vd" ] && grant_guest_dev "$vd"; done

  # Android GKI kernels commonly disable CONFIG_USER_NS & CONFIG_PID_NS, and Samsung Knox KDP
  # panics the hypervisor (WPON) if an unprivileged UID executes ANY SUID/SGID binary
  # (e.g. chrome-sandbox, /usr/lib/utempter/utempter spawned by konsole, unix_chkpwd, pkexec, fusermount3).
  for sb in /usr/lib/*/chrome-sandbox /opt/*/chrome-sandbox \
            /usr/lib/utempter/utempter /usr/bin/unix_chkpwd \
            /usr/lib/polkit-1/polkit-agent-helper-1 /usr/bin/pkexec \
            /usr/bin/fusermount3 /usr/bin/fusermount; do
    [ -f "$sb" ] && chmod a-s "$sb" 2>/dev/null || true
  done
  NO_NS_SANDBOX=0
  if [ -r /proc/config.gz ] && ! zcat /proc/config.gz 2>/dev/null | grep -q '^CONFIG_USER_NS=y$' && ! zcat /proc/config.gz 2>/dev/null | grep -q '^CONFIG_PID_NS=y$'; then
    NO_NS_SANDBOX=1
  fi
  if [ "$NO_NS_SANDBOX" = 1 ]; then
    find /usr/bin /usr/lib /opt -xdev -type f \( -perm -4000 -o -perm -2000 \) -exec chmod a-s {} + 2>/dev/null || true
  fi
  if [ -d /etc/pacman.d/hooks ] && [ -w /etc/pacman.d/hooks ] 2>/dev/null; then
    rm -f /etc/pacman.d/hooks/99-oneos-chrome-sandbox.hook 2>/dev/null || true
    if [ ! -f /etc/pacman.d/hooks/99-oneos-kdp-nosuid.hook ]; then
      cat > /etc/pacman.d/hooks/99-oneos-kdp-nosuid.hook <<'CHHOOK'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Path
Target = usr/bin/*
Target = usr/lib/*
Target = opt/*

[Action]
Description = [oneos-linux] Stripping SUID/SGID bits (Android kernel lacks USER_NS and Samsung KDP panics with WPON on SUID/SGID)
When = PostTransaction
Exec = /usr/bin/sh -c 'find /usr/bin /usr/lib /opt -xdev -type f \( -perm -4000 -o -perm -2000 \) -exec chmod a-s {} + 2>/dev/null || true'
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
MOBILE_UNSET=""
[ "$MOBILE" = 1 ] && MOBILE_UNSET="unset QT_QUICK_BACKEND; "

# Scrub stale software-renderer override from kdeglobals whenever hardware GPU is active
if [ "$GPU_USED" != sw ] && [ -f "$UH/.config/kdeglobals" ]; then
  sed -i '/^SceneGraphBackend=software$/d' "$UH/.config/kdeglobals" 2>/dev/null || true
fi

# Start radio (NetworkManager + wpa_supplicant) in parallel with KWin so NM is on system D-Bus early
grp radio

if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
  # Direct DRM/KMS mode for KWin 6 (NoopSession opens /dev/dri/card0 and touchscreen directly)
  mkdir -p /run/udev/data /run/udev/rules.d /run/oneos-empty-udev
  printf 'I:1\nE:ID_SEAT=seat0\n' > /run/udev/data/c226:0
  printf 'I:1\nE:ID_SEAT=seat0\n' > /run/udev/data/c226:128
  if [ -c "$TOUCH_DEV" ]; then
    grant_guest_dev "$TOUCH_DEV"
    TMN=$(stat -c '%t:%T' "$TOUCH_DEV" 2>/dev/null || true)
    if [ -n "$TMN" ]; then
      TMAJ=$((0x${TMN%%:*}))
      TMIN=$((0x${TMN##*:}))
      printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_TOUCHSCREEN=1\nE:ID_SEAT=seat0\n' > "/run/udev/data/c${TMAJ}:${TMIN}"
    fi
  fi
  # Start rules-less systemd-udevd (guest mount ns only) so KWin 6 receives live DRM HOTPLUG=1
  # events (USB-C DisplayPort DP-1) and USB-C keyboard/mouse hotplug without touching Android /dev perms.
  if [ -x /usr/lib/systemd/systemd-udevd ] && ! pidof systemd-udevd >/dev/null 2>&1; then
    [ -d /usr/lib/udev/rules.d ] && mount --bind /run/oneos-empty-udev /usr/lib/udev/rules.d 2>/dev/null || true
    [ -d /etc/udev/rules.d ] && mount --bind /run/oneos-empty-udev /etc/udev/rules.d 2>/dev/null || true
    cat > /run/udev/rules.d/10-oneos-seat.rules <<'UDEVR'
SUBSYSTEM=="drm", ENV{ID_SEAT}="seat0"
SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_SEAT}="seat0", IMPORT{builtin}="input_id"
SUBSYSTEM=="input", ATTRS{name}=="sec_touchscreen", ENV{ID_SEAT}="seat0", ENV{ID_INPUT}="1", ENV{ID_INPUT_TOUCHSCREEN}="1", ENV{WL_OUTPUT}="DSI-1"
SUBSYSTEM=="input", ATTRS{name}=="OneOS DeX Touchpad", ENV{ID_SEAT}="seat0", ENV{ID_INPUT}="1", ENV{ID_INPUT_TOUCHPAD}="1"
SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHSCREEN}=="1", ATTRS{name}!="sec_touchscreen", ENV{WL_OUTPUT}="DP-1"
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
  # Start oneos-hwd --system early (before KWin) so org.freedesktop.login1 + net.reactivated.Fprint are ready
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
export ONEOS_ROTATE=${ONEOS_ROTATE:-${X400_ROTATE:-${DISPLAY_AUTO_ROTATE:-1}}}
export X400_ROTATE=$ONEOS_ROTATE

# Enable Qualcomm msm_vidc hardware VPU (/dev/video32 decoder, /dev/video33 encoder)
VPU_SHIM=""
if [ -c /dev/video32 ]; then
  for vd in /dev/video32 /dev/video33; do [ -e "$vd" ] && grant_guest_dev "$vd"; done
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

# Use Qt6 GStreamer multimedia backend when installed
if [ -f /usr/lib/qt6/plugins/multimedia/libgstreamermediaplugin.so ]; then
  export QT_MEDIA_BACKEND=gstreamer
  if [ -d /etc/profile.d ] && [ -w /etc/profile.d ] 2>/dev/null; then
    printf 'export QT_MEDIA_BACKEND=gstreamer\n' > /etc/profile.d/oneos-camera.sh
    chmod 644 /etc/profile.d/oneos-camera.sh 2>/dev/null || true
  fi
fi

KDE_EXPORT_VARS="WAYLAND_DISPLAY QT_QPA_PLATFORM GDK_BACKEND XDG_CURRENT_DESKTOP XDG_MENU_PREFIX KDE_FULL_SESSION KDE_SESSION_VERSION VK_DRIVER_FILES MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER QSG_RHI_BACKEND QT_QUICK_CONTROLS_STYLE QT_QUICK_CONTROLS_MOBILE QT_QPA_PLATFORMTHEME PLASMA_PLATFORM PLASMA_DEFAULT_SHELL XDG_DATA_DIRS XDG_CONFIG_DIRS QML_XHR_ALLOW_FILE_READ MOZ_ENABLE_WAYLAND MOZ_USE_XINPUT2 MOZ_DISABLE_RDD_SANDBOX QTWEBENGINE_DISABLE_SANDBOX ELECTRON_DISABLE_SANDBOX QT_MEDIA_BACKEND ${VPU_SHIM:+LD_PRELOAD}"
if [ "$SD_USER" = 1 ]; then
  # shellcheck disable=SC2086
  as_user systemctl --user import-environment $KDE_EXPORT_VARS 2>/dev/null || true
  # shellcheck disable=SC2086
  command -v dbus-update-activation-environment >/dev/null && as_user dbus-update-activation-environment --systemd $KDE_EXPORT_VARS 2>/dev/null || true
elif command -v dbus-update-activation-environment >/dev/null; then
  # shellcheck disable=SC2086
  as_user dbus-update-activation-environment $KDE_EXPORT_VARS 2>/dev/null || true
fi

if [ "${DISPLAY_BACKEND:-wlhost}" = drm ] && command -v kscreen-doctor >/dev/null; then
  sleep 1
  DRM_OUT=${DISPLAY_DRM_OUTPUT:-DSI-1}
  DRM_SCALE=${ONEOS_SCALE:-${DISPLAY_SCALE_PLASMA:-${DISPLAY_SCALE_OMARCHY:-3}}}
  as_user kscreen-doctor -o > /tmp/kscreen.log 2>&1 || true
  for dis in ${DISPLAY_DRM_DISABLE:-}; do
    as_user kscreen-doctor "output.${dis}.disable" > /dev/null 2>&1 || true
  done
  # Samsung LTPO AMOLED panels can inherit One UI's 24 Hz idle VRR state across DRM takeover;
  # bounce 60 Hz -> target Hz to send the MIPI DSI VRR command.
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
(
  : > /tmp/kded.log
  while pidof kwin_wayland >/dev/null 2>&1; do
    as_user kded6 >> /tmp/kded.log 2>&1
    pidof kwin_wayland >/dev/null 2>&1 || break
    sleep 1
  done
) &
[ -x "$L/kactivitymanagerd" ] && ! pidof kactivitymanagerd >/dev/null 2>&1 && { as_user "$L/kactivitymanagerd" > /tmp/kam.log 2>&1 & }
if [ -x "$L/org_kde_powerdevil" ]; then
  (
    : > /tmp/powerdevil.log
    while pidof kwin_wayland >/dev/null 2>&1; do
      as_user "$L/org_kde_powerdevil" >> /tmp/powerdevil.log 2>&1
      pidof kwin_wayland >/dev/null 2>&1 || break
      sleep 1
    done
  ) &
fi
sleep 0.5
if ls "$UH/.cache"/ksycoca6_* >/dev/null 2>&1; then
  as_user kbuildsycoca6 > /tmp/syc.log 2>&1 || true
else
  as_user kbuildsycoca6 --noincremental > /tmp/syc.log 2>&1 || true
fi

QDBUS=$(command -v qdbus6 || command -v qdbus || true)
# Wait briefly for NetworkManager to register on system D-Bus before launching plasmashell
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
  if [ "$PEND" = 1 ] || [ "$DEV_HAS_PEN" != 1 ]; then
    INPUTD_PEN=none
  else
    INPUTD_PEN=$PEN_DEV
  fi
  /tmp/inputd --touch "$TOUCH_DEV" --pen "$INPUTD_PEN" --rot "$DISP_ROT" --size "${DISP_W}x${DISP_H}" --grab > /tmp/inputd.log 2>&1 &
  grp input
  sleep 1
  CAP_MAXFR=${ONEOS_MAXFR:-zero}
  ONEOS_MAXFR="$CAP_MAXFR" X400_MAXFR="$CAP_MAXFR" PIPEWIRE_DEBUG=${PWDBG:-1} /tmp/capture /tmp/fb/fb.bin > /tmp/capture.log 2>&1 &
else
  grp input
fi

if [ "${RUNSECS:-60}" = 0 ]; then
  KWIN_WAIT_PID=$(pidof kwin_wayland 2>/dev/null | cut -d' ' -f1 || true)
  while [ -n "$KWIN_WAIT_PID" ] && kill -0 "$KWIN_WAIT_PID" 2>/dev/null; do sleep 5; done
  echo "== kwin_wayland ended: the session ends"; tail -n 20 /tmp/kwin.log
  exit 1
fi
sleep "${RUNSECS:-60}"
