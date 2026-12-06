#!/bin/sh
# linux-x400: single reproducible entrypoint to build the entire Arch Linux ARM stack on the PC.
# Builds:
#   1. Host Android Venus server (x400vt) from pinned Droid-VM/virglrenderer 7e17c8e + MIT patches
#   2. Host Android display helper (X400Display + libx400display.so + x400-loopdio)
#   3. Arch Linux ARM rootfs + native mesa-x400 (Mesa 25.0.7) + deterministic EROFS image
#   4. Arch aarch64 guest binaries (capture, inputd, keys, pend, dynamic x400_kwin_input.so, Vulkan layer, audio/camera/sensor bridges)
# Usage: sh linux/distros/arch/build-all.sh [--skip-rootfs]
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SKIP_ROOTFS=0
[ "${1:-}" = "--skip-rootfs" ] && SKIP_ROOTFS=1

echo "== [1/4] Building host Android Venus server (virgl_test_server)"
sh "$ROOT/linux/venus/build.sh" "$ROOT/out/venus-build-import"

echo "== [2/4] Building host Android display helper + Direct-IO loop helper"
sh "$ROOT/linux/display/build.sh" "$ROOT/out/display"
NDKROOT=${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}
"$NDKROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang" \
    -O2 -Wall -o "$ROOT/out/display/x400-loopdio" "$ROOT/linux/common/x400-loopdio.c"

if [ "$SKIP_ROOTFS" = 0 ]; then
    echo "== [3/4] Building reproducible Arch Linux ARM rootfs + native mesa-x400 + EROFS image"
    sh "$ROOT/linux/distros/arch/build-rootfs.sh"
fi

echo "== [4/4] Building Arch guest binaries against out/arch-rootfs"
sh "$ROOT/linux/common/build-guest-bins.sh" arch

echo "== Build complete. Artifact SHA256 manifest:"
sha256sum \
    "$ROOT/out/venus-build-import/virgl_test_server" \
    "$ROOT/out/display/x400-display.dex" \
    "$ROOT/out/display/libx400display.so" \
    "$ROOT/out/display/x400-loopdio" \
    "$ROOT/out/arch/bins/capture" \
    "$ROOT/out/arch/bins/inputd" \
    "$ROOT/out/arch/bins/x400_kwin_input.so" \
    "$ROOT/out/arch/bins/libVkLayer_x400_drmid.so" \
    $([ -f "$ROOT/out/arch-rootfs.erofs" ] && echo "$ROOT/out/arch-rootfs.erofs") \
    | tee "$ROOT/out/arch-build.sha256"

echo ""
echo "Next steps (with tablet connected via adb + root, One UI settled):"
echo "  sh linux/common/deploy.sh --device x400 --distro arch"
echo "  adb shell su -c 'ONEOS_RETURN_MODE=inplace sh /data/local/tmp/oneos/oneos_switch.sh'"
