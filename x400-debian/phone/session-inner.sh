# linux-x400 (Debian 13 port of x400/phone/session-inner.sh): runs inside the chroot (as root). Starts PipeWire, KWin (virtual), Plasma and the capture to /tmp/fb/fb.bin.
# The desktop and its apps (PipeWire, KWin, Plasma, Dolphin...) run as the user X400_USER (default x400, uid 12000, made by x400/user/stage/setup.sh); what needs root stays root:
# the hardware groups (/dev/input, the radio, the sockets of the host side), inputd and capture. X400_USER=root, or a setup that fails, runs everything as root as before.
U=${X400_USER:-x400}
if [ "$U" != root ] && [ -f /tmp/x400/user/setup.sh ] && PATH=/usr/bin:/usr/sbin:/bin:/sbin sh /tmp/x400/user/setup.sh > /tmp/x400-user.log 2>&1; then
  UH=/home/$U; UIDN=$(id -u $U)
else
  U=root; UH=/root; UIDN=0
fi
# the Venus server's sockets are the root's; connecting to a socket needs write permission (the GPU probe below runs as the user)
[ "$U" != root ] && chmod 666 /tmp/.virgl_test* 2>/dev/null
as_user() { if [ "$U" = root ]; then "$@"; else setpriv --reuid=$U --regid=$U --init-groups "$@"; fi; }
export SHELL=/bin/bash HOME=$UH USER=$U LOGNAME=$U XDG_RUNTIME_DIR=/run/user/$UIDN LANG=C.UTF-8 XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=KDE KDE_FULL_SESSION=true
# Plasma's menu file in the image is plasma-applications.menu (no plain applications.menu): startplasma sets the prefix, this script starts the pieces by hand and
# must too, or kbuildsycoca6 finds no menu, indexes no application, and the launcher lists none
export XDG_MENU_PREFIX=plasma-
# the keyboard cover's layout (KWin falls back to the environment when kxkbrc names none); X400_KBD_LAYOUT=us for an English one
export XKB_DEFAULT_LAYOUT=${X400_KBD_LAYOUT:-es}
export XDG_DATA_DIRS=/usr/share XDG_CONFIG_DIRS=/etc/xdg KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
# GPU for the desktop's OpenGL: Zink (OpenGL over Vulkan) on Venus. Debian: Zink runs on the image's own Mesa 25.0.7 (no /tmp/mesa25, no LD_LIBRARY_PATH, EGL vendor or GBM paths), which is
# the version that works here (Zink from Mesa 25.2 demands robustness2 nullDescriptor, which Samsung's Mali driver does not offer). A probe decides: if Zink does not come up the desktop runs
# on llvmpipe as before, never without a picture. X400_GPU=sw forces llvmpipe, X400_GPU=zink forces Zink (no probe).
# the layer and the syncfd shim are bound at /tmp/x400/lib (guest_start.sh): the image is read-only and /usr/local/lib/x400 cannot be made in it
M=/tmp/x400/lib
export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.json VN_DEBUG=vtest VN_PERF=no_fence_feedback,no_semaphore_feedback,no_query_feedback
zink_env() {
  export MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink __GLX_VENDOR_LIBRARY_NAME=mesa
  # Zink 25.0 matches the Vulkan device by the DRM render node ids; this layer (x400/venus/layer, bound by guest_start.sh at /usr/local/lib/x400) supplies 226:128
  export VK_LAYER_PATH=$M VK_INSTANCE_LAYERS=VK_LAYER_x400_drmid
  # hides VK_EXT_extended_dynamic_state/2/3 from Zink: with them Qt Quick scenes (System Monitor, Folio) drew triangles and garbage on Venus/Mali, without them they draw correctly (measured 2026-11-24)
  if [ -e /tmp/x400-eds ]; then export X400_NO_EDS=0; else export X400_NO_EDS=${X400_NO_EDS:-1}; fi
  unset LIBGL_ALWAYS_SOFTWARE EGL_PLATFORM
}
sw_env() {
  unset VK_LAYER_PATH VK_INSTANCE_LAYERS LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_FILENAMES GBM_BACKENDS_PATH __GLX_VENDOR_LIBRARY_NAME
  export LIBGL_ALWAYS_SOFTWARE=1 MESA_LOADER_DRIVER_OVERRIDE=llvmpipe GALLIUM_DRIVER=llvmpipe
}
GPU_USED=sw
case "${X400_GPU:-auto}" in
  sw) sw_env ;;
  zink) zink_env; GPU_USED=zink ;;
  *)
    zink_env
    # the Venus server must be answering (guest_start.sh starts it before this script); a probe that hangs is cut at 25 s
    # KWin's virtual backend makes its EGL display from a GBM device on the DRM render node, so the probe is eglinfo's GBM section
    as_user timeout 40 eglinfo -B > /tmp/eglprobe.log 2>&1
    if awk '/^GBM platform:/ {g=1; next} /platform:/ {g=0} g' /tmp/eglprobe.log | grep -q -i 'renderer.*zink'; then
      GPU_USED=zink
    else
      sw_env
    fi ;;
esac
echo "x400: desktop GPU = $GPU_USED" > /tmp/gpu-choice.txt
if [ "$GPU_USED" = zink ]; then
  # what the guest's Vulkan offers for dma-buf: GBM only allocates real buffers if Zink reports dmabuf import/export
  as_user timeout 40 vulkaninfo > /tmp/vulkaninfo.log 2>&1
  { echo "== vulkan dma-buf extensions"; grep -o -E 'VK_(KHR_external_memory_fd|EXT_external_memory_dma_buf|EXT_queue_family_foreign|EXT_image_drm_format_modifier|KHR_external_semaphore_fd)' /tmp/vulkaninfo.log | sort -u; echo "== end"; } >> /tmp/gpu-choice.txt
fi
cat /tmp/eglprobe.log >> /tmp/gpu-choice.txt 2>/dev/null
export KWIN_COMPOSE=${KWIN_COMPOSE:-O2}
# Qt Quick draws with the session's GPU (Zink on Venus, X400_NO_EDS=1 keeps it from drawing garbage): plasmashell and every app were on the CPU with QT_QUICK_BACKEND=software and the desktop felt slow.
# X400_QUICK=software brings the old CPU path back; it is also used when the GPU probe failed and the desktop fell back to llvmpipe (no GPU to draw on).
if [ "${X400_QUICK:-gpu}" = software ] || [ "$GPU_USED" = sw ]; then export QT_QUICK_BACKEND=software; else unset QT_QUICK_BACKEND; fi
export KDE_SESSION_VERSION=6 KDE_APPLICATIONS_AS_SCOPE=0
# Debian puts the KDE helpers in the multiarch libexec (checked in the image: kglobalacceld, kactivitymanagerd); /usr/libexec is the fallback
L=/usr/lib/aarch64-linux-gnu/libexec; [ -x $L/kglobalacceld ] || L=/usr/libexec
mkdir -p $XDG_RUNTIME_DIR && chown $U:$U $XDG_RUNTIME_DIR && chmod 700 $XDG_RUNTIME_DIR
rm -f $XDG_RUNTIME_DIR/wayland-x400* /tmp/fb/fb.bin
if [ "$U" != root ]; then
  # dbus-run-session (guest_start.sh) made root's session bus: the user gets its own
  as_user dbus-daemon --session --address=unix:path=$XDG_RUNTIME_DIR/bus --fork --nopidfile
  export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
fi
as_user pipewire > /tmp/pw.log 2>&1 &
sleep 2
# the PulseAudio socket for apps that only speak that (vlc): pipewire-pulse, when the image has it
command -v pipewire-pulse > /dev/null && { as_user pipewire-pulse > /tmp/pw-pulse.log 2>&1 & }
as_user wireplumber > /tmp/wp.log 2>&1 &
sleep 2
# Hardware groups (x400/HARDWARE.md): each ships /tmp/x400/<group>/guest.sh (bound by guest_start.sh); a failing one never stops the desktop.
# (as root, HOME=/root; they find the user's PipeWire in XDG_RUNTIME_DIR, and X400_HOME is where the user's files are)
grp() { [ -f /tmp/x400/$1/guest.sh ] && { HOME=/root USER=root LOGNAME=root X400_HOME=$UH PATH=/usr/bin:/usr/sbin:/bin:/sbin sh /tmp/x400/$1/guest.sh > /tmp/x400-$1.log 2>&1 & }; }
grp audio
grp camera
# Opt-in gdb backtrace wrapper (X400_KWIN_GDB=1 or $STAGE/x400/kwin-gdb); off by default so ptrace never slows down KWin signals.
KWIN=kwin_wayland
# Zink 25.0.7 leaks one dma-buf fd per barrier on a client's buffer (the kernel has no DMA_BUF_IOCTL_EXPORT_SYNC_FILE): this shim closes it (x400/venus/zink-syncfd-leak.c)
SHIM=$M/libx400_syncfd.so; [ -f $SHIM ] && [ -z "$X400_NOSHIM" ] || SHIM=
if [ "$GPU_USED" = zink ] && [ -e /tmp/x400-kwin-gdb ] && command -v gdb >/dev/null; then
  KWIN="gdb -q -batch -ex 'handle SIGPIPE SIGUSR1 SIGUSR2 SIG34 SIG35 nostop noprint' ${SHIM:+-ex 'set environment LD_PRELOAD $SHIM'} -ex run -ex 'info registers pc' -ex 'thread apply all bt 25' --args kwin_wayland"
elif [ "$GPU_USED" = zink ] && [ -n "$SHIM" ]; then
  KWIN="env LD_PRELOAD=$SHIM kwin_wayland"
fi
# The S Pen as a tablet (x400/input/pend.c): pend makes a uinput tablet with the pen's pressure and tilt and the udev database entry libinput wants, and
# x400_kwin_input.so gives KWin's --virtual backend a libinput backend (it has none); both before KWin starts. On unless X400_PEN_TABLET=0 (guest_start.sh makes /tmp/x400-pen-tablet); without it, or without either file, the pen stays a mouse (inputd).
PEND=0
if [ -x /tmp/pend ] && [ -f /tmp/x400_kwin_input.so ] && [ -e /tmp/x400-pen-tablet ]; then
  mkdir -p /run/udev/data; /tmp/pend --pen /dev/input/event10 > /tmp/pend.log 2>&1 &
  sleep 1; PEND=1
  chmod 666 /dev/uinput 2>/dev/null
  export KWIN_WAYLAND_EMULATE_TABLET=1
  if [ -n "$SHIM" ]; then SHIM="$SHIM:/tmp/x400_kwin_input.so"; else SHIM=/tmp/x400_kwin_input.so; fi
  KWIN=$(echo "$KWIN" | sed "s|LD_PRELOAD [^']*|LD_PRELOAD $SHIM|; s|env LD_PRELOAD=[^ ]*|env LD_PRELOAD=$SHIM|")
  case "$KWIN" in *LD_PRELOAD*) ;; *) KWIN="env LD_PRELOAD=$SHIM $KWIN";; esac
fi
# KWin 6.3.6 has no way to give the virtual output a 90 Hz mode (no kscreen-doctor addCustomMode): x400_kwin_hz.so makes its only 60000 mHz mode X400_HZ (default 90) one
if [ -f /tmp/x400_kwin_hz.so ] && [ "${X400_HZ:-90}" != 60 ]; then
  if [ -n "$SHIM" ]; then SHIM="$SHIM:/tmp/x400_kwin_hz.so"; else SHIM=/tmp/x400_kwin_hz.so; fi
  KWIN=$(echo "$KWIN" | sed "s|LD_PRELOAD [^']*|LD_PRELOAD $SHIM|; s|env LD_PRELOAD=[^ ]*|env LD_PRELOAD=$SHIM|")
  case "$KWIN" in *LD_PRELOAD*) ;; *) KWIN="env LD_PRELOAD=$SHIM $KWIN";; esac
fi
if [ -e /tmp/x400-debug ]; then
  export QT_LOGGING_RULES="kwin_screencast.debug=true;kwin_core.debug=true;kwin_scene_opengl.debug=true;kwin_wayland_backend.debug=true" PIPEWIRE_DEBUG=${PWDBG:-2}
else
  export QT_LOGGING_RULES="kwin_*.debug=false" PIPEWIRE_DEBUG=${PWDBG:-1}
fi
# the file /tmp/x400-kwin-perf (put there by the stage, since the session starts with an empty environment) makes KWin write "kwin perf statistics <output>.csv" in /tmp:
# per frame, the target and the real pageflip time and the render start and end
[ -f /tmp/x400-kwin-perf ] && { export KWIN_LOG_PERFORMANCE_DATA=1; cd /tmp; }
# Plasma Mobile (plasma-mobile, plasma-nano, plasma-settings in x400/apps/PACKAGES) instead of the desktop shell, when /tmp/x400-plasma-mobile exists (guest_start.sh makes it if X400_PLASMA_MOBILE=1
# or $STAGE/x400/plasma-mobile exists). Before KWin starts, so KWin reads its defaults too: the variables are what /usr/bin/startplasmamobile exports before
# startplasma-wayland, which this script does not use (plasmashell reads PLASMA_DEFAULT_SHELL itself); plasma-mobile-envmanager writes the mobile defaults (KWin effects, input method)
# under ~/.config/plasma-mobile, which XDG_CONFIG_DIRS puts first. KWin keeps the OpenGL backend of Qt Quick for its effects (the task switcher is one): no QT_QUICK_BACKEND=software for it.
MOBILE=0
if [ -e /tmp/x400-plasma-mobile ] && [ -d /usr/share/plasma/shells/org.kde.plasma.mobileshell ]; then
  MOBILE=1
  export QT_QUICK_CONTROLS_STYLE=org.kde.breeze QT_QUICK_CONTROLS_MOBILE=true QT_ENABLE_GLYPH_CACHE_WORKAROUND=1 PLASMA_INTEGRATION_USE_PORTAL=1 \
         PLASMA_PLATFORM=phone:handset QT_QPA_PLATFORMTHEME=KDE PLASMA_DEFAULT_SHELL=org.kde.plasma.mobileshell XDG_CONFIG_DIRS=$UH/.config/plasma-mobile:/etc/xdg
  mkdir -p $UH/.config/plasma-mobile && chown $U:$U $UH/.config/plasma-mobile
  as_user env QT_QPA_PLATFORM=offscreen plasma-mobile-envmanager --apply-settings > /tmp/envmanager.log 2>&1
  echo "x400: Plasma Mobile shell" >> /tmp/gpu-choice.txt
fi
[ "$MOBILE" = 1 ] && MOBILE_UNSET="unset QT_QUICK_BACKEND; "
as_user sh -c "${MOBILE_UNSET}exec $KWIN --virtual --no-lockscreen --width 2112 --height 1320 --socket wayland-x400 > /tmp/kwin.log 2>&1" &
sleep 6
export WAYLAND_DISPLAY=wayland-x400 QT_QPA_PLATFORM=wayland
# KWin's virtual output has one mode, 60 Hz. Add a 90 Hz mode (the panel's) and make it the current one before Plasma and the capture start (X400_HZ=120 or 60 for another).
# 90 since capture.c asks for maxFramerate 0/1: with the stream limited to 90/1 KWin deferred each record by 1000*denom/num ms (integer, 11 ms against an 11.1 ms cycle) and the helper
# showed 68-69 fps at 90 Hz; without that limit it shows 89.7-90.0 (wl-client, 3 runs, same session). 120 was chosen when that limit was there: 53 fps at 90 Hz, 57 at 100, 67 at 120.
HZ=${X400_HZ:-90}
if [ "$HZ" != 60 ] && command -v kscreen-doctor >/dev/null; then
  n=0; while [ $n -lt 10 ]; do
    as_user kscreen-doctor -o 2>/dev/null | grep -a -q "2112x1320@$HZ" || as_user kscreen-doctor output.1.addCustomMode.2112.1320.${HZ}000.full > /dev/null 2>&1
    as_user kscreen-doctor output.1.mode.2112x1320@$HZ > /tmp/hz.log 2>&1
    as_user kscreen-doctor -o 2>/dev/null | grep -a -E 'Modes' | grep -a -q "2112x1320@$HZ[.0-9]*\S*\*" && break
    n=$((n + 1)); sleep 1
  done
  echo "x400: output mode $(as_user kscreen-doctor -o 2>/dev/null | grep -a Modes | grep -a -o '[0-9x]*@[0-9.]*[^ ]*[*]' | head -1) after $n retries" >> /tmp/gpu-choice.txt
fi
# sensors first: it owns the guest's system bus; radio (NetworkManager, BlueZ) waits for it, and both must be on the bus before plasmashell loads its applets
grp sensors
grp radio
# the desktop's shortcuts (x400/shortcuts): before plasmashell, which reads ~/Desktop and Dolphin's places when it starts
grp shortcuts
# Debian has no plasma-keyboard (Maliit instead, x400-debian/MISSING.md): a kwinrc that names an input method that is not installed is dropped, so KWin does not try to start it
IM=$(sed -n 's/^InputMethod=//p' /etc/xdg/kwinrc 2>/dev/null | head -n 1)
if [ -n "$IM" ] && [ ! -f "$IM" ]; then
  sed -i '/^InputMethod=/d' /etc/xdg/kwinrc 2>/dev/null; echo "x400: no on-screen keyboard ($IM is not installed)" >> /tmp/gpu-choice.txt
fi
as_user $L/kglobalacceld > /tmp/kga.log 2>&1 &
as_user kded6 > /tmp/kded.log 2>&1 &
sleep 3
as_user $L/kactivitymanagerd > /tmp/kam.log 2>&1 &
sleep 2
as_user kbuildsycoca6 --noincremental > /tmp/syc.log 2>&1
# System Monitor, Info Center and the monitor applets read their sensors from ksystemstats; its D-Bus service file names a systemd unit (SystemdService=), there is no systemd here, so nothing activates it
# ksystemstats asks the bus for org.kde.plasmashell's version once, when it starts: started before plasmashell it got an error and System Monitor's header said "KDE Plasma Version: Unknown" for the whole session
# (measured). So it waits (up to 60 s) for plasmashell to own its name, in the background, before it starts.
( n=0; while [ $n -lt 60 ] && ! as_user qdbus6 org.kde.plasmashell > /dev/null 2>&1; do sleep 1; n=$((n + 1)); done; as_user ksystemstats > /tmp/ksystemstats.log 2>&1 ) &
if [ "$MOBILE" = 1 ]; then
  # Plasma Mobile's launcher (Folio) draws its icons with effects that Qt's software backend does not render: the drawer opened with the search box and the blurred wallpaper and no app at all
  # (screenshot, 2026-11-24). It used to be launched with llvmpipe forced here, whatever the probe had chosen, so the whole desktop drew on the CPU (measured 2026-11-24: KWin on Zink, plasmashell on llvmpipe).
  # Now it inherits the session's driver (Zink and X400_NO_EDS=1 draw it correctly) and only falls back to llvmpipe when the probe did. Apps started from the shell inherit this.
  if [ "$GPU_USED" = sw ]; then
    as_user env -u QT_QUICK_BACKEND -u VK_LAYER_PATH -u VK_INSTANCE_LAYERS -u LD_LIBRARY_PATH -u LIBGL_DRIVERS_PATH -u __EGL_VENDOR_LIBRARY_FILENAMES -u GBM_BACKENDS_PATH -u __GLX_VENDOR_LIBRARY_NAME \
      LIBGL_ALWAYS_SOFTWARE=1 MESA_LOADER_DRIVER_OVERRIDE=llvmpipe GALLIUM_DRIVER=llvmpipe QSG_RHI_BACKEND=opengl LP_NUM_THREADS=3 plasmashell > /tmp/plasma.log 2>&1 &
  else
    as_user env QSG_RHI_BACKEND=opengl LP_NUM_THREADS=3 plasmashell > /tmp/plasma.log 2>&1 &
  fi
else
  as_user env QSG_RHI_BACKEND=opengl plasmashell > /tmp/plasma.log 2>&1 &
fi
# Plasma Mobile's task switcher is a Qt Quick scene inside KWin: on Zink's GL 3.1 (no compatibility profile) Qt does not make the VAO it needs, KWin logs thousands of
# "glVertexAttribPointer(no array object bound)" and the screen stays black after the navigation bar's square button (measured; unloading the effect cured it). Editing kwinrc does not
# hold: its keys are immutable ([$i]) and kded's plasma_mobile_start runs the envmanager again ~8 s after KWin starts, so the effect is unloaded over D-Bus, a few times, after that.
if [ "$MOBILE" = 1 ]; then
  ( n=0; while [ $n -lt 10 ]; do sleep 6; n=$((n + 1)); as_user qdbus6 org.kde.KWin /Effects org.kde.kwin.Effects.unloadEffect mobiletaskswitcher > /dev/null 2>&1; done ) &
fi
sleep 4
/tmp/inputd --touch /dev/input/event8 --pen $([ "$PEND" = 1 ] && echo none || echo /dev/input/event10) --grab > /tmp/inputd.log 2>&1 &
grp input
sleep 8
PIPEWIRE_DEBUG=${PWDBG:-2} /tmp/capture /tmp/fb/fb.bin > /tmp/capture.log 2>&1 &
# RUNSECS=0 (OneOS session): stay until the way back ends this mount namespace; the desktop's processes are watched, and
# the script ends (and with it guest_start.sh, then OneOS's watcher returns to One UI) only if KWin dies.
if [ "${RUNSECS:-60}" = 0 ]; then
  while kill -0 $(pidof kwin_wayland | cut -d' ' -f1) 2>/dev/null; do sleep 5; done
  echo "== kwin_wayland ended: the session ends"; tail -n 20 /tmp/kwin.log
  exit 1
fi
sleep "${RUNSECS:-60}"
echo "== pw-link"; pw-link -l 2>&1 | head -12; echo "== nodos"; pw-dump 2>/dev/null | grep -E '"node.name"|"media.class"|"node.description"|"state"' | head -20
echo "== procesos"; ps -eo pid,etime,rss,comm | grep -E 'kwin|plasma|kded|kactivity|kglobal|pipewire|capture' | grep -v grep
echo "== kwin.log"; grep -v -E 'intel_device|locale|UTF-8|^$' /tmp/kwin.log | tail -n 8
echo "== plasma.log"; grep -v -E 'intel_device|locale|UTF-8|^$|libEGL|MESA' /tmp/plasma.log | head -8
if [ -n "$GPUTEST" ]; then
  echo "== GPU test: $GPUTEST"
  VN_PERF=no_fence_feedback timeout 40 sh -c "$GPUTEST" > /tmp/gpu.log 2>&1; echo "rc=$?"; tail -n 14 /tmp/gpu.log | cut -c1-170
fi
if [ -f /tmp/fb/load.sh ]; then
  echo "== load: $(head -n 3 /tmp/fb/load.sh | tr '\n' ';')"
  WAYLAND_DISPLAY=wayland-x400 QT_QPA_PLATFORM=wayland sh /tmp/fb/load.sh > /tmp/load.log 2>&1 &
  sleep 8
fi
echo "== cpu over 10 s"; sh /tmp/cpu-sample.sh 10
echo "== capture (seq of the shared frame: $(od -A n -t u8 -j 32 -N 8 /tmp/fb/fb.bin | tr -d " "))"; grep -E "frames" /tmp/capture.log | tail -n 3
echo "== inputd.log"; cat /tmp/inputd.log
echo "== capture.log"; tail -n 8 /tmp/capture.log; echo "== kwin screencast"; grep -i -E "screencast|stream|format|dmabuf" /tmp/kwin.log | head -20
