#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# linux-x400 (unified multi-distro): guest_start.sh for Ubuntu, Debian, and Arch Linux ARM on OneOS.
STAGE=/data/local/tmp/oneos
LSTAGE="$STAGE/linux"
[ -d "$LSTAGE" ] || LSTAGE="$STAGE/x400"
R=$STAGE/rootfs
D=$STAGE/data/x400
BB=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    [ -x "$c" ] && { BB=$c; break; }
done
[ -n "$BB" ] || { echo "[oneos-linux] FATAL: no busybox. Not starting the guest."; exit 1; }
say() { echo "[${DEVICE_ID:-linux}] $(date +%T) $*"; }
_CALLER_SHARE=${ONEOS_SHARE:-${X400_SHARE:-}}
_CALLER_DE=${ONEOS_DE:-${X400_DE:-}}
_CALLER_PM=${ONEOS_PLASMA_MOBILE:-${X400_PLASMA_MOBILE:-}}
_CALLER_HZ=${ONEOS_HZ:-${X400_HZ:-}}
_CALLER_GPU=${ONEOS_GPU:-${X400_GPU:-}}
_CALLER_TCAP=${ONEOS_THERMAL_CAP:-${X400_THERMAL_CAP:-}}
_CALLER_LOCK=${ONEOS_LOCKSCREEN:-}
[ -f "$LSTAGE/device.env" ] && . "$LSTAGE/device.env"
[ -f "$LSTAGE/distro.env" ] && . "$LSTAGE/distro.env"
[ -f "$LSTAGE/user.env" ]   && . "$LSTAGE/user.env"
# Canonical ONEOS_* variables with backward-compatible fallback to legacy X400_* keys
ONEOS_DISTRO=${ONEOS_DISTRO:-${X400_DISTRO:-unknown}}
ONEOS_SHARE=${ONEOS_SHARE:-${X400_SHARE:-}}
ONEOS_DE=${ONEOS_DE:-${X400_DE:-}}
ONEOS_PLASMA_MOBILE=${ONEOS_PLASMA_MOBILE:-${X400_PLASMA_MOBILE:-}}
ONEOS_HZ=${ONEOS_HZ:-${X400_HZ:-}}
ONEOS_GPU=${ONEOS_GPU:-${X400_GPU:-}}
ONEOS_THERMAL_CAP=${ONEOS_THERMAL_CAP:-${X400_THERMAL_CAP:-}}
ONEOS_LIBDIR=${ONEOS_LIBDIR:-${X400_LIBDIR:-}}
[ -n "$_CALLER_SHARE" ] && ONEOS_SHARE=$_CALLER_SHARE
[ -n "$_CALLER_DE" ]    && ONEOS_DE=$_CALLER_DE
[ -n "$_CALLER_PM" ]    && ONEOS_PLASMA_MOBILE=$_CALLER_PM
[ -n "$_CALLER_HZ" ]    && ONEOS_HZ=$_CALLER_HZ
[ -n "$_CALLER_GPU" ]   && ONEOS_GPU=$_CALLER_GPU
[ -n "$_CALLER_TCAP" ]  && ONEOS_THERMAL_CAP=$_CALLER_TCAP
[ -n "$_CALLER_LOCK" ]  && ONEOS_LOCKSCREEN=$_CALLER_LOCK
say "Linux guest ($ONEOS_DISTRO on ${DEVICE_ID:-x400}) starting in mount namespace $(readlink /proc/$$/ns/mnt)"

# Track background helper PIDs and host state so abnormal exits clean up mounts, sysctl & /dev perms cleanly
THERMAL_PID=""
OLD_SWAP=""
OLD_VFS=""
DEV_PERMS_FILE="$D/orig_dev_perms"
CLEANED_UP=0

grant_dev_node() {
    _p=$1
    [ -e "$_p" ] || return 0
    _om=$($BB stat -c '%a' "$_p" 2>/dev/null || echo "")
    _oo=$($BB stat -c '%u:%g' "$_p" 2>/dev/null || echo "")
    if [ -n "$_om" ] && [ -n "$_oo" ]; then
        printf '%s %s %s\n' "$_om" "$_oo" "$_p" >> "$DEV_PERMS_FILE" 2>/dev/null || true
    fi
    # Prefer scoping strictly to root + guest desktop UID (12000) via 0660; fall back to 0666 only if chown is rejected
    if chown 0:12000 "$_p" 2>/dev/null && chmod 0660 "$_p" 2>/dev/null; then
        return 0
    fi
    chmod 0666 "$_p" 2>/dev/null || true
}

restore_dev_nodes() {
    [ -f "$DEV_PERMS_FILE" ] || return 0
    while IFS=' ' read -r _om _oo _p; do
        [ -n "$_p" ] && [ -e "$_p" ] || continue
        [ -n "$_oo" ] && chown "$_oo" "$_p" 2>/dev/null || true
        [ -n "$_om" ] && chmod "$_om" "$_p" 2>/dev/null || true
    done < "$DEV_PERMS_FILE"
    rm -f "$DEV_PERMS_FILE" 2>/dev/null || true
}

cleanup() {
    [ "$CLEANED_UP" = 1 ] && return 0
    CLEANED_UP=1
    [ -n "${THERMAL_PID:-}" ] && kill "$THERMAL_PID" 2>/dev/null || true
    [ -n "${OLD_SWAP:-}" ] && [ -w /proc/sys/vm/swappiness ] && echo "$OLD_SWAP" > /proc/sys/vm/swappiness 2>/dev/null || true
    [ -n "${OLD_VFS:-}" ] && [ -w /proc/sys/vm/vfs_cache_pressure ] && echo "$OLD_VFS" > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true
    restore_dev_nodes
    # Unmount guest submounts in reverse depth order inside our private mount namespace
    if [ -n "${R:-}" ] && [ -r /proc/mounts ]; then
        MPS=$($BB awk -v r="$R/" 'index($2, r) == 1 { print length($2), $2 }' /proc/mounts 2>/dev/null | $BB sort -rn | $BB awk '{print $2}')
        for mp in $MPS; do
            $BB umount -l "$mp" 2>/dev/null || true
        done
    fi
    [ -n "${D:-}" ] && $BB umount -l "$D/fb" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Clean up any orphaned process from an earlier session whose root is our chroot ($R or legacy x400root).
# Single ls pass instead of ~1200 readlink subshells (~0.05s vs ~58s).
OLD=0
for sig in TERM KILL; do
    PIDS=$($BB ls -l /proc/[0-9]*/root 2>/dev/null | $BB awk -v r="$R" '
        {
            tgt = $NF
            if (tgt == r || index(tgt, r "/") == 1 || tgt == "/data/local/tmp/x400root" || index(tgt, "/data/local/tmp/x400root/") == 1) {
                for (i = 1; i <= NF; i++) {
                    if (index($i, "/proc/") == 1) {
                        split($i, a, "/")
                        print a[3]
                        break
                    }
                }
            }
        }')
    [ -n "$PIDS" ] || break
    for pid in $PIDS; do
        kill -$sig "$pid" 2>/dev/null && OLD=$((OLD + 1))
    done
    [ "$sig" = TERM ] && sleep 1
done
[ "$OLD" -gt 0 ] && say "ended $OLD process(es) of an earlier x400 session"
$BB mount --make-rprivate / || { say "FATAL: could not make the mounts private"; exit 1; }
[ -x "$R/usr/bin/kwin_wayland" ] || [ -x "$R/usr/bin/cosmic-comp" ] || [ -x "$R/usr/bin/labwc" ] || { say "FATAL: $R is not the Linux image (guest_prepare.sh mounts it)"; exit 1; }

# Guest virtual filesystems (bounded /tmp and /dev/shm to avoid unbounded tmpfs growth in long sessions)
mkdir -p "$D/fb" "$D/logs"
$BB mount -t tmpfs -o mode=1777,size=1g tmpfs "$R/tmp"
$BB mount -t tmpfs -o mode=755 tmpfs "$R/run"
$BB mount --bind /dev "$R/dev"
$BB mount -t devpts -o newinstance,ptmxmode=0666,mode=620 devpts "$R/dev/pts" 2>/dev/null || $BB mount --bind /dev/pts "$R/dev/pts"
mkdir -p "$R/dev/shm" && $BB mount -t tmpfs -o mode=1777,size=512m tmpfs "$R/dev/shm"
$BB mount -t proc proc "$R/proc"
$BB mount -t sysfs sysfs "$R/sys"
# Delegated cgroup v2 subtree for guest systemd --user (isolated from Android's /sys/fs/cgroup)
X400_CG=/sys/fs/cgroup/x400-user
if [ "${ONEOS_SYSTEMD_USER:-${X400_SYSTEMD_USER:-1}}" != 0 ] && [ -f /sys/fs/cgroup/cgroup.procs ]; then
    mkdir -p "$X400_CG" "$R/sys/fs/cgroup" 2>/dev/null
    $BB mount --bind "$X400_CG" "$R/sys/fs/cgroup" && say "delegated cgroup v2 bound at /sys/fs/cgroup"
fi
$BB mount -t tmpfs -o mode=1777,size=32m tmpfs "$D/fb" || say "tmpfs for the frame file failed: it stays on $D/fb (f2fs)"
mkdir -p "$R/tmp/fb"; $BB mount --bind "$D/fb" "$R/tmp/fb"

# Pass host-side flags into the clean chroot environment via /tmp markers
[ -e "$LSTAGE/kwin-perf" ] && : > "$R/tmp/x400-kwin-perf"
{ [ -e "$LSTAGE/kwin-gdb" ] || [ "${ONEOS_KWIN_GDB:-${X400_KWIN_GDB:-0}}" = 1 ]; } && : > "$R/tmp/x400-kwin-gdb"
{ [ -e "$LSTAGE/debug" ] || [ "${ONEOS_DEBUG:-${X400_DEBUG:-0}}" = 1 ]; } && : > "$R/tmp/x400-debug"
{ [ -e "$LSTAGE/eds" ] || [ "${ONEOS_NO_EDS:-${X400_NO_EDS:-1}}" = 0 ]; } && : > "$R/tmp/x400-eds"
[ "${ONEOS_PEN_TABLET:-${X400_PEN_TABLET:-${HAS_PEN:-1}}}" != 0 ] && [ ! -e "$LSTAGE/no-pen-tablet" ] && : > "$R/tmp/x400-pen-tablet"
{ [ -e "$LSTAGE/plasma-mobile" ] || [ "${ONEOS_PLASMA_MOBILE:-0}" = 1 ]; } && : > "$R/tmp/x400-plasma-mobile"
DE_WANT=${ONEOS_DE:-}
[ -z "$DE_WANT" ] && [ -f "$LSTAGE/de" ] && DE_WANT=$(tr -d ' \r\n' < "$LSTAGE/de")
[ -n "$DE_WANT" ] && printf '%s\n' "$DE_WANT" > "$R/tmp/x400-de"
[ -f "$LSTAGE/device.env" ] && cp "$LSTAGE/device.env" "$R/tmp/linux-device.env"
[ -f "$LSTAGE/distro.env" ] && cp "$LSTAGE/distro.env" "$R/tmp/x400-distro.env"
[ -f "$LSTAGE/user.env" ]   && cp "$LSTAGE/user.env"   "$R/tmp/oneos-user.env"
# Forward explicit caller overrides into the chroot so CLI env wins over user.env inside session-inner.sh
{
    [ -n "$_CALLER_DE" ]   && printf 'ONEOS_DE=%s\n' "$ONEOS_DE"
    [ -n "$_CALLER_PM" ]   && printf 'ONEOS_PLASMA_MOBILE=%s\n' "$ONEOS_PLASMA_MOBILE"
    [ -n "$_CALLER_HZ" ]   && printf 'ONEOS_HZ=%s\n' "$ONEOS_HZ"
    [ -n "$_CALLER_GPU" ]  && printf 'ONEOS_GPU=%s\n' "$ONEOS_GPU"
    [ -n "$_CALLER_LOCK" ] && printf 'ONEOS_LOCKSCREEN=%s\n' "$ONEOS_LOCKSCREEN"
} >> "$R/tmp/oneos-user.env" 2>/dev/null || true

# Bind optional Mesa 25 sidecar (Ubuntu) or x400 Vulkan layer + optional syncfd shim (Debian/Arch)
if [ -d "$LSTAGE/mesa25" ]; then
    mkdir -p "$R/tmp/mesa25" && $BB mount --bind "$LSTAGE/mesa25" "$R/tmp/mesa25" && say "Mesa 25.0.7 sidecar bound at /tmp/mesa25"
fi
if [ -d "$LSTAGE/lib" ]; then
    mkdir -p "$R/tmp/x400/lib" && $BB mount --bind "$LSTAGE/lib" "$R/tmp/x400/lib" && say "Vulkan layer bound at /tmp/x400/lib" || say "!!! Vulkan layer could not be bound"
fi

# Tune VM for zram swap (keeps file/executable cache in RAM and avoids swap readahead stalls)
if grep -q zram /proc/swaps 2>/dev/null; then
    echo 100 > /proc/sys/vm/swappiness 2>/dev/null || true
    echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true
fi

# Native Mesa Turnip KGSL stack (Qualcomm Adreno, pure Linux /dev/kgsl-3d0, zero Bionic/hybris)
USE_TURNIP=0
if [ "${ONEOS_GPU:-auto}" != zink ] && [ "${ONEOS_GPU:-auto}" != sw ] && [ "${GPU_BACKEND:-}" = turnip ] && [ -f "$LSTAGE/turnip/lib/libvulkan_freedreno.so" ]; then
    mkdir -p "$R/opt/turnip"
    $BB mount --bind "$LSTAGE/turnip" "$R/opt/turnip"
    : > "$R/tmp/linux-turnip"
    USE_TURNIP=1
    say "Mesa Turnip KGSL bound at /opt/turnip (direct ${GPU_KGSL_DEV:-/dev/kgsl-3d0})"
fi

# Native libhybris GPU stack (runs in our already-private mount namespace after --make-rprivate /)
USE_HYBRIS=0
if [ "$USE_TURNIP" = 0 ] && [ "${ONEOS_GPU:-auto}" != zink ] && [ "${ONEOS_GPU:-auto}" != sw ] && [ -f "$LSTAGE/hybris/lib/libEGL_libhybris.so.0" ]; then
    for d in system vendor apex odm; do
        [ -d "/$d" ] || continue
        mkdir -p "$R/$d"
        $BB mount --rbind "/$d" "$R/$d"
    done
    [ -d /dev/binderfs ] && [ ! -e "$R/dev/binderfs/hwbinder" ] && $BB mount --bind /dev/binderfs "$R/dev/binderfs"
    mkdir -p "$R/opt/hybris"
    $BB mount --bind "$LSTAGE/hybris" "$R/opt/hybris"
    : > "$R/tmp/x400-hybris"
    USE_HYBRIS=1
    say "libhybris native stack (${GPU_BACKEND:-hybris}) bound at /opt/hybris (+ /system /vendor /apex /odm)"
    # Xwayland defaults to desktop GL (-glamor gl), which aborts in libepoxy on GLES-only Mali-G68.
    # Bind-mount a thin wrapper over /usr/bin/Xwayland that injects -glamor es (Mali GLES 3.2 Glamor
    # + DRI3 + Present + GLX) for any compositor (labwc, kwin, cosmic-comp) without modifying /usr/bin on disk.
    if [ -x "$R/usr/bin/Xwayland" ]; then
        : > "$R/tmp/Xwayland.real"
        if $BB mount --bind "$R/usr/bin/Xwayland" "$R/tmp/Xwayland.real"; then
            cat > "$R/tmp/x400-xwayland" <<'XW'
#!/bin/sh
if [ "${GBM_BACKEND:-}" = hybris ] && [ "${X400_XWAYLAND_GLAMOR:-es}" != default ]; then
    case " $* " in
        *" -glamor "*|*" -shm "*) ;;
        *) set -- -glamor "${X400_XWAYLAND_GLAMOR:-es}" "$@" ;;
    esac
fi
exec /tmp/Xwayland.real "$@"
XW
            chmod 755 "$R/tmp/x400-xwayland"
            $BB mount --bind "$R/tmp/x400-xwayland" "$R/usr/bin/Xwayland" && say "Xwayland wrapped with -glamor es (Mali GLES 3.2 Glamor + DRI3 + GLX)"
        fi
    fi
fi

# Auto-detect library directory (/usr/lib on Arch, /usr/lib/aarch64-linux-gnu on Debian/Ubuntu)
LIBDIR=${ONEOS_LIBDIR:-}
if [ -z "$LIBDIR" ]; then
    if [ -d "$R/usr/lib/aarch64-linux-gnu" ]; then LIBDIR=/usr/lib/aarch64-linux-gnu; else LIBDIR=/usr/lib; fi
fi

# Optional bind overrides for patched libvulkan_virtio, libgallium (Debian 6.3), screencast.so (Debian 6.3)
if [ -f "$LSTAGE/libvulkan_virtio.so" ]; then
    VL="$R$LIBDIR/libvulkan_virtio.so"
    [ -f "$VL" ] && $BB mount --bind "$LSTAGE/libvulkan_virtio.so" "$VL" && say "libvulkan_virtio bound over $VL"
fi
if [ -f "$LSTAGE/libgallium.so" ]; then
    GL=$(ls "$R$LIBDIR"/libgallium-25.0.7-*.so 2>/dev/null | head -1)
    [ -n "$GL" ] && $BB mount --bind "$LSTAGE/libgallium.so" "$GL" && say "libgallium bound over $GL"
fi
if [ -f "$LSTAGE/screencast.so" ]; then
    SC="$R$LIBDIR/qt6/plugins/kwin/plugins/screencast.so"
    [ -f "$SC" ] && $BB mount --bind "$LSTAGE/screencast.so" "$SC" && say "screencast.so bound over $SC"
fi
# Bind patched VPU FFmpeg (V4L2-M2M DRM_PRIME + PTS + av1_v4l2m2m) over matching SONAME targets in $R$LIBDIR
if [ -d "$LSTAGE/vpu-ffmpeg/lib" ] && [ -c /dev/video32 ]; then
    VFF_BOUND=0
    for sl in "$LSTAGE/vpu-ffmpeg/lib"/lib*.so.[0-9]*; do
        [ -f "$sl" ] && [ ! -L "$sl" ] || continue
        bn=$(basename "$sl")
        # Extract SONAME prefix (e.g. libavcodec.so.63 from libavcodec.so.63.24.100)
        soname=$(printf '%s\n' "$bn" | $BB sed 's/^\(.*\.so\.[0-9][0-9]*\)\..*$/\1/')
        [ -e "$R$LIBDIR/$soname" ] || continue
        tgt=$($BB readlink "$R$LIBDIR/$soname" 2>/dev/null || echo "$soname")
        case "$tgt" in /*) dst="$R$tgt" ;; *) dst="$R$LIBDIR/$tgt" ;; esac
        if [ -f "$dst" ] && $BB mount --bind "$sl" "$dst"; then
            VFF_BOUND=$((VFF_BOUND + 1))
        fi
    done
    for fb in ffmpeg ffprobe; do
        [ -x "$LSTAGE/vpu-ffmpeg/bin/$fb" ] && [ -x "$R/usr/bin/$fb" ] && $BB mount --bind "$LSTAGE/vpu-ffmpeg/bin/$fb" "$R/usr/bin/$fb" || true
    done
    # Also bind our ABI-matching patched libavcodec.so.63 / libavutil.so.61 over Firefox's bundled
    # ffvpx (libmozavcodec.so / libmozavutil.so) ONLY if Firefox's bundled copy has the exact same
    # Lavc63/Lavu61 ABI. This unlocks zero-copy V4L2-DRM for VP9 & AV1 in Firefox while preserving
    # 100% of audio codecs (Opus, Vorbis, MP3, AAC, FLAC, WAV) with zero disk changes.
    FF_AVCODEC=$(ls "$LSTAGE/vpu-ffmpeg/lib"/libavcodec.so.63.* 2>/dev/null | head -1)
    FF_AVUTIL=$(ls "$LSTAGE/vpu-ffmpeg/lib"/libavutil.so.61.* 2>/dev/null | head -1)
    if [ -f "$FF_AVCODEC" ] && [ -f "$FF_AVUTIL" ] && \
       [ -f "$R/usr/lib/firefox/libmozavcodec.so" ] && [ -f "$R/usr/lib/firefox/libmozavutil.so" ] && \
       $BB grep -q 'Lavc63\.' "$R/usr/lib/firefox/libmozavcodec.so" 2>/dev/null; then
        $BB mount --bind "$FF_AVCODEC" "$R/usr/lib/firefox/libmozavcodec.so" && \
        $BB mount --bind "$FF_AVUTIL" "$R/usr/lib/firefox/libmozavutil.so" && \
        say "patched VPU FFmpeg bound over Firefox ffvpx (zero-copy H264/HEVC/VP9/AV1)"
    fi
    [ "$VFF_BOUND" -gt 0 ] && say "patched VPU FFmpeg bound ($VFF_BOUND libs over $LIBDIR)"
fi
# Bind OneOS native libcamera (oneos pipeline handler) over matching SONAME targets in $R$LIBDIR
if [ -d "$LSTAGE/libcamera/lib" ]; then
    LC_BOUND=0
    for sl in "$LSTAGE/libcamera/lib"/libcamera*.so.[0-9]*; do
        [ -f "$sl" ] && [ ! -L "$sl" ] || continue
        bn=$(basename "$sl")
        soname=$(printf '%s\n' "$bn" | $BB sed 's/^\(.*\.so\.[0-9][0-9]*\.[0-9][0-9]*\)\..*$/\1/')
        [ -e "$R$LIBDIR/$soname" ] || continue
        tgt=$($BB readlink "$R$LIBDIR/$soname" 2>/dev/null || echo "$soname")
        case "$tgt" in /*) dst="$R$tgt" ;; *) dst="$R$LIBDIR/$tgt" ;; esac
        if [ -f "$dst" ] && $BB mount --bind "$sl" "$dst"; then
            LC_BOUND=$((LC_BOUND + 1))
        fi
    done
    [ "$LC_BOUND" -gt 0 ] && say "OneOS libcamera bound ($LC_BOUND libs over $LIBDIR)"
fi

for f in capture wlhost inputd keys pend oneos-privd oneos-privc x400_kwin_input.so x400_kwin_hz.so x400_wlr_rgba.so drm_filter_virtual.so libv4l2_msm_vidc.so session-inner.sh cpu-sample.sh; do
    [ -f "$LSTAGE/$f" ] || continue
    : > "$R/tmp/$f"; $BB mount --bind "$LSTAGE/$f" "$R/tmp/$f"
done
if [ -d "$LSTAGE/session" ]; then
    mkdir -p "$R/tmp/oneos-session"
    $BB mount --bind "$LSTAGE/session" "$R/tmp/oneos-session" && say "session modules bound at /tmp/oneos-session"
fi

# Hardware groups
mkdir -p "$R/tmp/x400"
for g in "$LSTAGE"/groups/*/; do
    [ -d "$g" ] || continue; g=${g%/}; gn=$(basename "$g")
    mkdir -p "$R/tmp/x400/$gn"; $BB mount --bind "$g" "$R/tmp/x400/$gn" && say "group $gn bound at /tmp/x400/$gn"
    [ -f "$g/host.sh" ] && { sh "$g/host.sh" > "$D/logs/group-$gn.log" 2>&1 & say "group $gn host.sh started ($!)"; }
done

# Shared One UI storage at /mnt/oneui (read-only by default; pass ONEOS_SHARE=rw for read-write or 0 to disable)
SHARE_MODE=${ONEOS_SHARE:-ro}
case "$SHARE_MODE" in
    0) say "One UI's storage: not shared (ONEOS_SHARE=0)" ;;
    *)
        SHR=/mnt/pass_through/0/emulated/0
        if [ -d "$SHR/" ] && mkdir -p "$R/mnt/oneui" && $BB mount --bind "$SHR" "$R/mnt/oneui" && $BB mount --make-private "$R/mnt/oneui"; then
            if [ "$SHARE_MODE" = rw ]; then
                say "One UI's storage at /mnt/oneui, READ AND WRITE (explicit ONEOS_SHARE=rw)"
            else
                if $BB mount -o remount,bind,ro "$R/mnt/oneui" "$R/mnt/oneui"; then
                    say "One UI's storage at /mnt/oneui, read only (pass ONEOS_SHARE=rw for read-write)"
                else
                    say "WARNING: could not make /mnt/oneui read only; unmounting to protect One UI storage"
                    $BB umount -l "$R/mnt/oneui" 2>/dev/null || true
                fi
            fi
        else
            say "One UI's storage: not reachable at $SHR; /mnt/oneui not mounted"
        fi ;;
esac

# Way-back trigger directory from desktop
RETD="$STAGE/data/user/0/com.fahadali.oneos.guest/files"
if mkdir -p "$RETD" "$R/run/x400-return" && $BB mount --bind "$RETD" "$R/run/x400-return"; then
    chmod 700 "$RETD"; say "way back from the desktop: /run/x400-return/oneos_return"
else
    say "WARNING: the folder for the desktop's way-back button could not be made"
fi
say "guest filesystems ready: $(grep -c " $R" /proc/mounts) mounts under $R"

# Display handoff: direct DRM/KMS (/dev/dri/card0) vs private SurfaceFlinger + wlhost
COMPOSER_SVC=""
for c in vendor.hwcomposer-3 vendor.qti.hardware.display.composer; do
    [ -n "$(getprop init.svc.$c)" ] && { COMPOSER_SVC=$c; break; }
done
[ -n "$COMPOSER_SVC" ] || COMPOSER_SVC=$(getprop | $BB sed -n 's/^\[init\.svc\.\([^]]*\)\]: \[running\]$/\1/p' | $BB grep -m1 -E 'hwcomposer|display\.composer|graphics\.composer')

if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
    # Direct DRM/KMS mode: stop SurfaceFlinger and HWC composer so Linux compositor acquires DRM_MASTER on /dev/dri/card0
    setprop ctl.stop surfaceflinger
    n=0
    while [ $n -lt 20 ] && pidof surfaceflinger >/dev/null; do
        sf_pids=$(pidof surfaceflinger 2>/dev/null || true)
        for sp in $sf_pids; do kill -9 "$sp" 2>/dev/null || true; done
        n=$((n + 1)); sleep 0.1
    done
    if [ -n "$COMPOSER_SVC" ]; then
        setprop ctl.stop "$COMPOSER_SVC"
        n=0; while [ $n -lt 30 ] && [ "$(getprop init.svc.$COMPOSER_SVC)" != stopped ]; do n=$((n + 1)); sleep 0.1; done
        say "direct DRM/KMS mode: stopped surfaceflinger + $COMPOSER_SVC (${DISPLAY_DRM_DEV:-/dev/dri/card0} free)"
    else
        say "direct DRM/KMS mode: stopped surfaceflinger (${DISPLAY_DRM_DEV:-/dev/dri/card0} free)"
    fi
    # Samsung sec_tsp drops to AOT/low-power mode when HWC stops; wake full multitouch digitizer
    [ -w /sys/class/sec/tsp/enabled ] && echo 2,1 > /sys/class/sec/tsp/enabled 2>/dev/null && say "sec_tsp multitouch enabled (2,1)" || true
else
    if [ -n "$COMPOSER_SVC" ]; then
        setprop ctl.stop "$COMPOSER_SVC"
        n=0; while [ $n -lt 30 ] && [ "$(getprop init.svc.$COMPOSER_SVC)" != stopped ]; do n=$((n + 1)); sleep 0.1; done
        setprop ctl.start "$COMPOSER_SVC"
        n=0; while [ $n -lt 30 ] && ! service check android.hardware.graphics.composer3.IComposer/default 2>/dev/null | grep -q ': found'; do n=$((n + 1)); sleep 0.1; done
        say "composer $COMPOSER_SVC restarted ($(getprop init.svc.$COMPOSER_SVC))"
    fi
    setprop ctl.stop surfaceflinger
    n=0
    while [ $n -lt 20 ] && pidof surfaceflinger >/dev/null; do
        sf_pids=$(pidof surfaceflinger 2>/dev/null || true)
        for sp in $sf_pids; do kill -9 "$sp" 2>/dev/null || true; done
        n=$((n + 1)); sleep 0.1
    done
    /system/bin/surfaceflinger > "$D/logs/surfaceflinger.log" 2>&1 &
    SF_PID=$!
    echo "[Pivoted Root] SurfaceFlinger PID: $SF_PID"
    n=0; while [ $n -lt 50 ] && ! service check SurfaceFlinger 2>/dev/null | grep -q ': found'; do n=$((n + 1)); sleep 0.1; done
    say "surfaceflinger $SF_PID up after $((n * 100)) ms"
fi

# Venus server (host side) — only needed when NOT using native Turnip or libhybris
if [ "$USE_TURNIP" = 0 ] && [ "$USE_HYBRIS" = 0 ]; then
    VKR_DMA_HEAP_NODE=${ONEOS_DMA_HEAP:-${X400_DMA_HEAP:-/dev/dma_heap/system-uncached}} VKR_TRACE=${ONEOS_VKR_TRACE:-${X400_VKR_TRACE:-}} ANDROID_EMU_VK_LOADER_PATH=/system/lib64/libvulkan.so VIRGL_LOG_LEVEL=info \
        "$LSTAGE/x400vt" --venus --no-fork --multi-clients --socket-path="$R/tmp/.virgl_test" > "$D/logs/venus.log" 2>&1 &
    say "Venus server $!"
    sleep 1
else
    say "Venus server skipped (native GPU backend active: turnip=$USE_TURNIP hybris=$USE_HYBRIS)"
fi

# Tune VM for 6 GB Linux desktop (reduce aggressive Android zram swap=130 and keep hot dentries/inodes in RAM)
if [ "${ONEOS_VM_TUNE:-${X400_VM_TUNE:-1}}" != 0 ]; then
    OLD_SWAP=$(cat /proc/sys/vm/swappiness 2>/dev/null || echo "")
    OLD_VFS=$(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null || echo "")
    [ -w /proc/sys/vm/swappiness ] && echo 60 > /proc/sys/vm/swappiness 2>/dev/null
    [ -w /proc/sys/vm/vfs_cache_pressure ] && echo 50 > /proc/sys/vm/vfs_cache_pressure 2>/dev/null
    say "VM tuned: swappiness ${OLD_SWAP}->$(cat /proc/sys/vm/swappiness 2>/dev/null), vfs_cache_pressure ${OLD_VFS}->$(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null)"
fi

# Scope device & sysfs nodes needed by desktop user (UID 12000) to 0:12000 0660 and save originals for exact restore on exit
: > "$DEV_PERMS_FILE" 2>/dev/null || true
[ -c /dev/fuse ] && grant_dev_node /dev/fuse
[ -c /dev/uinput ] && grant_dev_node /dev/uinput
for vd in /dev/video32 /dev/video33; do
    [ -c "$vd" ] && grant_dev_node "$vd"
done
for bl in /sys/class/backlight/*/brightness; do
    [ -e "$bl" ] && grant_dev_node "$bl"
done
if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
    _tdev=""
    if [ -n "${INPUT_TOUCH_NAME:-}" ]; then
        for _nf in /sys/class/input/event*/device/name; do
            [ -r "$_nf" ] || continue
            if [ "$(cat "$_nf" 2>/dev/null)" = "$INPUT_TOUCH_NAME" ]; then
                _ev=${_nf#/sys/class/input/}; _ev=${_ev%%/*}
                [ -c "/dev/input/$_ev" ] && { _tdev="/dev/input/$_ev"; break; }
            fi
        done
    fi
    [ -n "$_tdev" ] || _tdev="${INPUT_TOUCH:-}"
    [ -n "$_tdev" ] && [ -c "$_tdev" ] && grant_dev_node "$_tdev"
fi

# Lift One UI's leftover CPU and GPU frequency caps (SSRM often leaves cpufreq_max_limit and kgsl thermal_pwrlevel throttled)
BIG_POLICY="${CPU_BIG_POLICY:-policy4}"
GPU_DIR="${GPU_SYSFS_DIR:-/sys/class/kgsl/kgsl-3d0}"
if [ "${ONEOS_CPU_FULL:-${X400_CPU_FULL:-1}}" != 0 ]; then
    CFL=/sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit
    old=$(cat $CFL 2>/dev/null)
    [ -n "$old" ] && [ "$old" != -1 ] && echo "$old" > "$STAGE/cpufreq_max_limit.released"
    [ -w $CFL ] && echo -1 > $CFL 2>/dev/null
    for p in /sys/devices/system/cpu/cpufreq/policy*; do cat "$p/cpuinfo_max_freq" > "$p/scaling_max_freq" 2>/dev/null; done
    old_gpu=""
    if [ -w "$GPU_DIR/thermal_pwrlevel" ]; then
        old_gpu=$(cat "$GPU_DIR/thermal_pwrlevel" 2>/dev/null)
        [ -n "$old_gpu" ] && [ "$old_gpu" != 0 ] && echo "$old_gpu" > "$STAGE/gpu_thermal_pwrlevel.released"
        echo 0 > "$GPU_DIR/thermal_pwrlevel" 2>/dev/null || true
    fi
    say "CPU/GPU ceiling lifted: cpufreq_max_limit $old -> $(cat $CFL 2>/dev/null), big cluster ($BIG_POLICY) $(cat /sys/devices/system/cpu/cpufreq/$BIG_POLICY/scaling_max_freq 2>/dev/null) kHz, gpu thermal_pwrlevel ${old_gpu:-n/a} -> $(cat "$GPU_DIR/thermal_pwrlevel" 2>/dev/null || echo n/a) ($(cat "$GPU_DIR/max_clock_mhz" 2>/dev/null || echo ?) MHz)"
fi

# Lightweight safety thermal guard (optional, default from device.env or 78 C on BIG cluster; ONEOS_THERMAL_CAP=0 disables)
TCAP=${ONEOS_THERMAL_CAP:-${THERMAL_CAP_C:-78}}
if [ "$TCAP" != 0 ] && [ -w "/sys/devices/system/cpu/cpufreq/$BIG_POLICY/scaling_max_freq" ]; then
    (
        BIG_Z=""
        for z in /sys/class/thermal/thermal_zone*; do
            case "$(cat "$z/type" 2>/dev/null)" in *BIG*|*big*|*cluster1*|*cpu-1-0*) BIG_Z=$z; break;; esac
        done
        [ -n "$BIG_Z" ] || exit 0
        MAXF=$(cat "/sys/devices/system/cpu/cpufreq/$BIG_POLICY/cpuinfo_max_freq" 2>/dev/null)
        STEPF=${THERMAL_STEP_FREQ:-1920000}
        HI=$((TCAP * 1000))
        LO=$(((TCAP - 8) * 1000))
        CAPPED=0
        CFL=/sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit
        while [ ! -e "$STAGE/data/oneos_rec_stop" ]; do
            t=$(cat "$BIG_Z/temp" 2>/dev/null || echo 0)
            case "$t" in ''|*[!0-9]*) t=0 ;; esac
            if [ "$t" -ge "$HI" ] && [ "$CAPPED" = 0 ]; then
                echo "$STEPF" > "/sys/devices/system/cpu/cpufreq/$BIG_POLICY/scaling_max_freq" 2>/dev/null && CAPPED=1
                [ -w "$GPU_DIR/thermal_pwrlevel" ] && echo 3 > "$GPU_DIR/thermal_pwrlevel" 2>/dev/null || true
            elif [ "$t" -le "$LO" ] && [ "$CAPPED" = 1 ]; then
                echo "$MAXF" > "/sys/devices/system/cpu/cpufreq/$BIG_POLICY/scaling_max_freq" 2>/dev/null && CAPPED=0
                [ -w "$GPU_DIR/thermal_pwrlevel" ] && echo 0 > "$GPU_DIR/thermal_pwrlevel" 2>/dev/null || true
            elif [ "$CAPPED" = 0 ] && [ "$t" -le "$LO" ] && [ "${ONEOS_CPU_FULL:-${X400_CPU_FULL:-1}}" != 0 ]; then
                # Release any late-arriving One UI SSRM / thermal-service ceiling left over after switch
                if [ -w "$CFL" ] && [ "$(cat "$CFL" 2>/dev/null)" != -1 ]; then
                    echo -1 > "$CFL" 2>/dev/null || true
                    for p in /sys/devices/system/cpu/cpufreq/policy*; do cat "$p/cpuinfo_max_freq" > "$p/scaling_max_freq" 2>/dev/null; done
                fi
                if [ -w "$GPU_DIR/thermal_pwrlevel" ] && [ "$(cat "$GPU_DIR/thermal_pwrlevel" 2>/dev/null)" != 0 ]; then
                    echo 0 > "$GPU_DIR/thermal_pwrlevel" 2>/dev/null || true
                fi
            fi
            sleep 10
        done
    ) &
    THERMAL_PID=$!
fi

rm -f "$D/fb/fb.bin" "$R/tmp/linux-drm-ready"
if [ "${ONEOS_SYSTEMD_USER:-${X400_SYSTEMD_USER:-1}}" != 0 ] && [ -f "$X400_CG/cgroup.procs" ] && [ -x "$R/usr/bin/unshare" ]; then
    (
        # Write 0 (current process) — in POSIX sh $$ inside (...) is the parent PID!
        echo 0 > "$X400_CG/cgroup.procs" 2>/dev/null || true
        exec $BB chroot "$R" /usr/bin/env -i PATH=/usr/bin:/bin RUNSECS=0 /usr/bin/unshare --cgroup /bin/sh /tmp/session-inner.sh
    ) > "$D/logs/session-inner.log" 2>&1 &
else
    $BB chroot "$R" /usr/bin/env -i PATH=/usr/bin:/bin RUNSECS=0 /usr/bin/dbus-run-session -- sh /tmp/session-inner.sh > "$D/logs/session-inner.log" 2>&1 &
fi
DESK=$!
say "desktop session $DESK"

if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
    n=0
    while [ $n -lt 60 ]; do
        [ -e "$R/tmp/linux-drm-ready" ] && break
        kill -0 $DESK 2>/dev/null || { say "the desktop session ended before DRM compositor came up"; break; }
        sleep 1; n=$((n + 1))
    done
    say "direct DRM/KMS compositor ready after ${n}s"
else
    n=0
    while [ $n -lt 120 ]; do
        if [ -f "$D/fb/fb.bin" ]; then
            fb_gen=$($BB od -A n -t u8 -j 32 -N 8 "$D/fb/fb.bin" 2>/dev/null | tr -d ' \r\n')
            case "$fb_gen" in ''|*[!0-9]*) fb_gen=0 ;; esac
            [ "$fb_gen" -gt 0 ] && break
        fi
        kill -0 "$DESK" 2>/dev/null || { say "the desktop session ended before its first frame"; break; }
        sleep 1; n=$((n + 1))
    done
    say "first frame after ${n}s"
    "$LSTAGE/display.sh" "$LSTAGE" "$D/fb/fb.bin" "${DISPLAY_WIDTH:-2112}" "${DISPLAY_HEIGHT:-1320}" --power > "$D/logs/display.log" 2>&1 &
    say "display helper $!"
    sleep 2
fi
# Stop OneOSBootStatus cleanly via its official stop marker (~0.65 cores + ~158 MB RAM saved)
touch "$STAGE/data/oneos_bootui/stop" 2>/dev/null && say "signaled OneOSBootStatus stop"
cp "$R/tmp/gpu-choice.txt" "$D/logs/gpu-choice.txt" 2>/dev/null
say "$(head -n 1 "$D/logs/gpu-choice.txt" 2>/dev/null || echo 'desktop GPU: not reported')"
echo "[UI Activator] Home activated! (oneos-linux ${DEVICE_ID:-x400} desktop)" >> /data/local/tmp/ui_activator.log

rm -f "$STAGE/data/oneos_rec_stop" 2>/dev/null
( while [ ! -e "$STAGE/data/oneos_rec_stop" ] && kill -0 $DESK 2>/dev/null; do sleep 0.5; done
  if [ -e "$STAGE/data/oneos_rec_stop" ]; then
      say "the way back has started: stopping radio and camera groups"
      $BB chroot "$R" /usr/bin/env PATH=/usr/bin:/bin XDG_RUNTIME_DIR=/run/user/12000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/12000/bus setpriv --reuid=12000 --regid=12000 --init-groups systemctl --user exit 2>/dev/null || true
      $BB chroot "$R" /usr/bin/env PATH=/usr/bin:/usr/sbin:/bin:/sbin sh /tmp/x400/radio/guest.sh stop > "$D/logs/group-radio-stop.log" 2>&1
      [ -f "$LSTAGE/groups/radio/stop.sh" ] && sh "$LSTAGE/groups/radio/stop.sh" >> "$D/logs/group-radio-stop.log" 2>&1
      [ -f "$LSTAGE/groups/camera/stop.sh" ] && sh "$LSTAGE/groups/camera/stop.sh" >> "$D/logs/group-radio-stop.log" 2>&1
      [ -f "$LSTAGE/groups/sensors/stop.sh" ] && sh "$LSTAGE/groups/sensors/stop.sh" >> "$D/logs/group-radio-stop.log" 2>&1
      if [ "${DISPLAY_BACKEND:-wlhost}" = drm ]; then
          # Release DRM_MASTER before return_to_oneui.sh restarts SurfaceFlinger
          killall -TERM kwin_wayland labwc seatd 2>/dev/null || true
          sleep 0.5
          killall -KILL kwin_wayland labwc seatd 2>/dev/null || true
          [ -n "$COMPOSER_SVC" ] && setprop ctl.start "$COMPOSER_SVC"
      fi
      [ -n "${OLD_SWAP:-}" ] && [ -w /proc/sys/vm/swappiness ] && echo "$OLD_SWAP" > /proc/sys/vm/swappiness 2>/dev/null
      [ -n "${OLD_VFS:-}" ] && [ -w /proc/sys/vm/vfs_cache_pressure ] && echo "$OLD_VFS" > /proc/sys/vm/vfs_cache_pressure 2>/dev/null
      restore_dev_nodes
      say "radio and camera groups stopped"
  fi ) &

while kill -0 $DESK 2>/dev/null; do sleep 5; done
for f in kwin.log wlhost.log cosmic-session.log labwc.log oneos-dex-session.log oneos-privd.log; do [ -f "$R/tmp/$f" ] && cp "$R/tmp/$f" "$D/logs/$f" 2>/dev/null; done
say "desktop session ended"
if [ ! -e "$STAGE/data/oneos_rec_stop" ] && [ -x "$STAGE/return_to_oneui.sh" ]; then
    say "desktop session exited unexpectedly — triggering automatic in-place return to One UI"
    mkdir -p "$STAGE/logs" 2>/dev/null || true
    "$BB" nsenter -t 1 -m -- "$BB" setsid /system/bin/sh -c \
        "cd '$STAGE' && ONEOS_RETURN_MODE=inplace exec /system/bin/sh '$STAGE/return_to_oneui.sh' > '$STAGE/logs/auto_crash_return.log' 2>&1" \
        </dev/null >/dev/null 2>&1 &
fi
