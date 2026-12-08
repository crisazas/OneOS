#!/bin/sh
# linux-x400: reproducibly cross-compiles ALL guest-side aarch64 binaries against a target distro's rootfs
# into isolated out/<distro>/bins/ so distros never share or overwrite each other's binaries.
# Usage: sh linux/common/build-guest-bins.sh <ubuntu|debian|arch|omarchy> [rootfs_dir]
set -eu
DISTRO=${1:-}
[ -n "$DISTRO" ] || { echo "usage: $0 <ubuntu|debian|arch|omarchy> [rootfs_dir]" >&2; exit 2; }
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
case "$DISTRO" in
    ubuntu)  R=${2:-$ROOT/out/rootfs-plasma} ;;
    debian)  R=${2:-$ROOT/out/debian-rootfs} ;;
    arch)          R=${2:-$ROOT/out/arch-rootfs} ;;
    omarchy)       R=${2:-$ROOT/out/omarchy-rootfs} ;;
    plasma-mobile) R=${2:-$ROOT/out/plasma-mobile-rootfs} ;;
    *)             echo "unknown distro: $DISTRO (expected ubuntu, debian, arch, omarchy, or plasma-mobile)" >&2; exit 2 ;;
esac
[ -d "$R/usr/include" ] || { echo "ERROR: rootfs $R not found (build it first)" >&2; exit 1; }

OUT="$ROOT/out/$DISTRO/bins"
GEN="$ROOT/out/$DISTRO/gen"
mkdir -p "$OUT" "$GEN"

# Detect multiarch vs flat /usr/lib (Arch)
if [ -d "$R/usr/lib/aarch64-linux-gnu" ]; then
    LIBDIR="$R/usr/lib/aarch64-linux-gnu"
    INC_ARCH="-I$R/usr/include/aarch64-linux-gnu"
else
    LIBDIR="$R/usr/lib"
    INC_ARCH=""
fi

CC=${CC_AARCH64:-aarch64-linux-gnu-gcc}
command -v "$CC" >/dev/null || { echo "ERROR: $CC not found" >&2; exit 1; }

# Find wayland-scanner (host or inside rootfs via qemu-aarch64-static)
if command -v wayland-scanner >/dev/null; then
    WS="wayland-scanner"
else
    WS="qemu-aarch64-static -L $R $R/usr/bin/wayland-scanner"
fi

# Generate Wayland protocol glue from the target rootfs's plasma-wayland-protocols (KDE only) + wayland-protocols
PWP="$R/usr/share/plasma-wayland-protocols"
WP="$R/usr/share/wayland-protocols"
HAS_PWP=0
if [ -f "$PWP/zkde-screencast-unstable-v1.xml" ] && [ -f "$PWP/fake-input.xml" ]; then
    HAS_PWP=1
    $WS client-header "$PWP/zkde-screencast-unstable-v1.xml" "$GEN/zkde-screencast-unstable-v1-client-protocol.h"
    $WS private-code  "$PWP/zkde-screencast-unstable-v1.xml" "$GEN/zkde-screencast-unstable-v1-protocol.c"
    $WS client-header "$PWP/fake-input.xml" "$GEN/fake-input-client-protocol.h"
    $WS private-code  "$PWP/fake-input.xml" "$GEN/fake-input-protocol.c"
fi
XDG_OUT_XML=""
for c in "$WP/unstable/xdg-output/xdg-output-unstable-v1.xml" \
         "/usr/share/wayland-protocols/unstable/xdg-output/xdg-output-unstable-v1.xml" \
         "$ROOT/out/mesabuild/usr/share/wayland-protocols/unstable/xdg-output/xdg-output-unstable-v1.xml" \
         "$ROOT/out/debian-mesabuild/usr/share/wayland-protocols/unstable/xdg-output/xdg-output-unstable-v1.xml"; do
    [ -f "$c" ] && { XDG_OUT_XML=$c; break; }
done
if [ -n "$XDG_OUT_XML" ]; then
    $WS client-header "$XDG_OUT_XML" "$GEN/xdg-output-unstable-v1-client-protocol.h"
    $WS private-code  "$XDG_OUT_XML" "$GEN/xdg-output-unstable-v1-protocol.c"
fi

COMMON_CF="-O2 -Wall --sysroot=$R -I$GEN -I$R/usr/include $INC_ARCH"
COMMON_LD="-L$LIBDIR -Wl,-rpath-link,$LIBDIR -Wl,--unresolved-symbols=ignore-in-shared-libs"

if [ "$HAS_PWP" = 1 ]; then
    echo "== [$DISTRO] building capture"
    $CC $COMMON_CF -I"$ROOT/linux/display" -I"$R/usr/include/pipewire-0.3" -I"$R/usr/include/spa-0.2" \
        "$ROOT/linux/display/capture.c" "$GEN/zkde-screencast-unstable-v1-protocol.c" \
        -o "$OUT/capture" $COMMON_LD -lpipewire-0.3 -lwayland-client
fi

if [ -f "$WP/stable/xdg-shell/xdg-shell.xml" ] && [ -f "$WP/unstable/linux-dmabuf/linux-dmabuf-unstable-v1.xml" ] && [ -f "$WP/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" ] && [ -f "$R/usr/include/wayland-server-core.h" ]; then
    echo "== [$DISTRO] building wlhost (direct zero-copy Wayland host for labwc / COSMIC / nested compositors)"
    $WS server-header "$WP/stable/xdg-shell/xdg-shell.xml" "$GEN/xdg-shell-server-protocol.h"
    $WS private-code  "$WP/stable/xdg-shell/xdg-shell.xml" "$GEN/xdg-shell-protocol.c"
    $WS server-header "$WP/unstable/linux-dmabuf/linux-dmabuf-unstable-v1.xml" "$GEN/linux-dmabuf-unstable-v1-server-protocol.h"
    $WS private-code  "$WP/unstable/linux-dmabuf/linux-dmabuf-unstable-v1.xml" "$GEN/linux-dmabuf-unstable-v1-protocol.c"
    $WS server-header "$WP/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" "$GEN/xdg-decoration-unstable-v1-server-protocol.h"
    $WS private-code  "$WP/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" "$GEN/xdg-decoration-unstable-v1-protocol.c"
    $CC $COMMON_CF -I"$ROOT/linux/display" \
        "$ROOT/linux/display/wlhost.c" \
        "$GEN/xdg-shell-protocol.c" "$GEN/linux-dmabuf-unstable-v1-protocol.c" "$GEN/xdg-decoration-unstable-v1-protocol.c" \
        -o "$OUT/wlhost" $COMMON_LD -lwayland-server -lxkbcommon -lm
fi

echo "== [$DISTRO] building keys, pend$([ "$HAS_PWP" = 1 ] && echo ', inputd')"
if [ "$HAS_PWP" = 1 ] && [ -n "$XDG_OUT_XML" ]; then
    $CC $COMMON_CF -I"$ROOT/linux/display" "$ROOT/linux/display/inputd.c" \
        "$GEN/fake-input-protocol.c" "$GEN/xdg-output-unstable-v1-protocol.c" \
        -o "$OUT/inputd" $COMMON_LD -lwayland-client -lm
fi
$CC $COMMON_CF "$ROOT/linux/services/input/keys.c" -o "$OUT/keys" $COMMON_LD
$CC $COMMON_CF "$ROOT/linux/services/input/pend.c" -o "$OUT/pend" $COMMON_LD -lm
if [ -f "$ROOT/linux/common/oneos-privd.c" ] && [ -f "$ROOT/linux/common/oneos-privc.c" ]; then
    echo "== [$DISTRO] building oneos-privd, oneos-privc (Knox-KDP-safe sudo/pkexec/passwd/fusermount3 broker)"
    $CC $COMMON_CF "$ROOT/linux/common/oneos-privd.c" -o "$OUT/oneos-privd" $COMMON_LD
    $CC $COMMON_CF "$ROOT/linux/common/oneos-privc.c" -o "$OUT/oneos-privc" $COMMON_LD
fi
if [ -f "$ROOT/linux/bluetooth/bthci-pty.c" ]; then
    $CC $COMMON_CF "$ROOT/linux/bluetooth/bthci-pty.c" -o "$OUT/bthci-pty" $COMMON_LD
fi
if [ -f "$ROOT/linux/cellular/oneos-mm.c" ] && [ -f "$R/usr/include/systemd/sd-bus.h" ]; then
    echo "== [$DISTRO] building oneos-mm (ModemManager1 D-Bus bridge)"
    $CC $COMMON_CF "$ROOT/linux/cellular/oneos-mm.c" -o "$OUT/oneos-mm" $COMMON_LD -lsystemd
fi
if [ -f "$ROOT/linux/hw/oneos-hwd.c" ] && [ -f "$R/usr/include/systemd/sd-bus.h" ]; then
    echo "== [$DISTRO] building oneos-hwd (Hardware + GeoClue2 + login1 + fprintd bridge)"
    $CC $COMMON_CF "$ROOT/linux/hw/oneos-hwd.c" -o "$OUT/oneos-hwd" $COMMON_LD -lsystemd -lm -lpthread -lcrypt
fi
if [ -f "$ROOT/linux/hw/pam_oneos.c" ] && [ -f "$R/usr/include/security/pam_modules.h" ] && [ -f "$R/usr/include/systemd/sd-bus.h" ]; then
    echo "== [$DISTRO] building pam_oneos.so (Knox-KDP-safe PAM auth module)"
    $CC -O2 -Wall -shared -fPIC --sysroot="$R" -I"$R/usr/include" $INC_ARCH \
        "$ROOT/linux/hw/pam_oneos.c" -o "$OUT/pam_oneos.so" $COMMON_LD -lpam -lsystemd
fi

echo "== [$DISTRO] building distro-agnostic x400_kwin_input.so, x400_wlr_rgba.so, drm_filter_virtual.so, and libv4l2_msm_vidc.so"
$CC -O2 -Wall -shared -fPIC --sysroot="$R" "$ROOT/linux/common/kwin-input-shim.c" -o "$OUT/x400_kwin_input.so" -ldl
$CC -O2 -Wall -shared -fPIC --sysroot="$R" "$ROOT/linux/common/wlr-rgba-shim.c" -o "$OUT/x400_wlr_rgba.so" -ldl
if [ -f "$R/usr/include/xf86drmMode.h" ]; then
    $CC -O2 -Wall -shared -fPIC --sysroot="$R" -I"$R/usr/include/libdrm" "$ROOT/linux/common/drm-filter-virtual.c" -o "$OUT/drm_filter_virtual.so" -ldl
fi
if [ -f "$ROOT/linux/vpu/v4l2_msm_vidc.c" ]; then
    $CC -O2 -Wall -Wextra -shared -fPIC --sysroot="$R" "$ROOT/linux/vpu/v4l2_msm_vidc.c" -o "$OUT/libv4l2_msm_vidc.so" -ldl -lpthread
fi

echo "== [$DISTRO] building Vulkan layer libVkLayer_x400_drmid.so"
VK_INC=""
if [ -f "$R/usr/include/vulkan/vulkan.h" ]; then
    VK_INC="-I$R/usr/include"
elif [ -f "/usr/include/vulkan/vulkan.h" ]; then
    VK_INC="-I/usr/include"
fi
$CC -O2 -Wall -shared -fPIC --sysroot="$R" $VK_INC $INC_ARCH \
    "$ROOT/linux/venus/layer/x400_drmid.c" -o "$OUT/libVkLayer_x400_drmid.so" -lpthread -ldl
cat > "$OUT/VkLayer_x400_drmid.json" <<'JSON'
{
  "file_format_version": "1.0.0",
  "layer": {
    "name": "VK_LAYER_x400_drmid",
    "type": "GLOBAL",
    "library_path": "./libVkLayer_x400_drmid.so",
    "api_version": "1.3.268",
    "implementation_version": "1",
    "description": "linux-x400 DRM render node ID + Mali depth-compare + EDS workaround layer"
  }
}
JSON

echo "== [$DISTRO] building libx400_syncfd.so"
$CC -O2 -Wall -fno-stack-protector -shared -fPIC --sysroot="$R" \
    "$ROOT/linux/venus/zink-syncfd-leak.c" -o "$OUT/libx400_syncfd.so" -ldl

echo "== [$DISTRO] building x400-pwbridge, x400-camsrc, x400-sensord"
$CC $COMMON_CF -I"$R/usr/include/pipewire-0.3" -I"$R/usr/include/spa-0.2" \
    "$ROOT/linux/services/audio/x400-pwbridge.c" -o "$OUT/x400-pwbridge" $COMMON_LD -lpipewire-0.3 -lpthread
$CC $COMMON_CF -I"$ROOT/linux/services/camera" -I"$R/usr/include/pipewire-0.3" -I"$R/usr/include/spa-0.2" \
    "$ROOT/linux/services/camera/camsrc.c" -o "$OUT/x400-camsrc" $COMMON_LD -lpipewire-0.3 -lpthread
DBUS_ARCH_INC=""
[ -d "$LIBDIR/dbus-1.0/include" ] && DBUS_ARCH_INC="-I$LIBDIR/dbus-1.0/include"
if [ -f "$R/usr/include/dbus-1.0/dbus/dbus.h" ]; then
    $CC $COMMON_CF -I"$R/usr/include/dbus-1.0" $DBUS_ARCH_INC \
        "$ROOT/linux/services/sensors/x400-sensord.c" -o "$OUT/x400-sensord" $COMMON_LD -ldbus-1 -lm
else
    echo "WARNING: dbus headers missing in $R; skipping x400-sensord" >&2
fi

sh "$ROOT/linux/common/stamp-bins.sh" write "$DISTRO" "$OUT" "$CC"
ls -la "$OUT"
