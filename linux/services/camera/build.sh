#!/bin/sh
# Builds the camera group binaries reproducibly from source:
#   Android side (bionic arm64, NDK): out/camera/{x400-camd,fakesvc,sensormgr} (and stage/ for legacy callers)
#   Guest side (glibc arm64):         out/<distro>/bins/x400-camsrc (built by linux/common/build-guest-bins.sh)
# Usage: linux/services/camera/build.sh [android|guest|all]
set -eu
cd "$(dirname "$0")"
HERE=$(pwd)
ROOT=$(cd ../../.. && pwd)
OUT="$ROOT/out/camera"
STAGE="$HERE/stage"
mkdir -p "$OUT" "$STAGE"
what=${1:-all}

find_ndk() {
    if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
        echo "$ANDROID_NDK_HOME"; return 0
    fi
    if [ -n "${NDK:-}" ] && [ -d "$NDK" ]; then
        echo "$NDK"; return 0
    fi
    for base in "${ANDROID_HOME:-/opt/android-sdk}" "$HOME/Android/Sdk" /opt/android-sdk; do
        if [ -d "$base/ndk" ]; then
            cand=$(ls -d "$base"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)
            [ -n "$cand" ] && [ -d "$cand" ] && { echo "$cand"; return 0; }
        fi
    done
    return 1
}

if [ "$what" = all ] || [ "$what" = android ]; then
    NDK_DIR=$(find_ndk) || { echo "ERROR: Android NDK not found (set ANDROID_NDK_HOME)" >&2; exit 1; }
    BIN="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
    STRIP="$BIN/llvm-strip"

    "$BIN/aarch64-linux-android30-clang" -O2 -Wall -o "$OUT/x400-camd" camd.c -lcamera2ndk -lmediandk -llog -lm
    "$BIN/aarch64-linux-android31-clang" -O2 -Wall -o "$OUT/fakesvc" probe/fakesvc.c -lbinder_ndk
    "$BIN/aarch64-linux-android31-clang++" -O2 -Wall -static-libstdc++ -o "$OUT/sensormgr" probe/sensormgr.cpp -ldl
    "$STRIP" "$OUT/x400-camd" "$OUT/fakesvc" "$OUT/sensormgr"

    # Keep stage/ updated for any scripts that read directly from linux/services/camera/stage/
    cp -f "$OUT/x400-camd" "$OUT/fakesvc" "$OUT/sensormgr" "$STAGE/"
    echo "built Android camera binaries in $OUT: x400-camd fakesvc sensormgr"
fi

if [ "$what" = all ] || [ "$what" = guest ]; then
    R=${R:-$ROOT/out/plasma-mobile-rootfs}
    [ -d "$R/usr/include" ] || R="$ROOT/out/rootfs-plasma"
    if [ -d "$R/usr/lib/aarch64-linux-gnu" ]; then
        LIBDIR="$R/usr/lib/aarch64-linux-gnu"
        INC_ARCH="-I$R/usr/include/aarch64-linux-gnu"
    else
        LIBDIR="$R/usr/lib"
        INC_ARCH=""
    fi
    CFLAGS="-O2 -Wall --sysroot=$R -I$R/usr/include $INC_ARCH -I$R/usr/include/pipewire-0.3 -I$R/usr/include/spa-0.2"
    LDFLAGS="-L$LIBDIR -Wl,-rpath-link,$LIBDIR -Wl,--unresolved-symbols=ignore-in-shared-libs"
    aarch64-linux-gnu-gcc $CFLAGS camsrc.c -o "$OUT/x400-camsrc" $LDFLAGS -lpipewire-0.3 -lpthread
    aarch64-linux-gnu-gcc $CFLAGS camtest.c -o "$OUT/x400-camtest" $LDFLAGS -lpipewire-0.3 -lpthread
    cp -f "$OUT/x400-camsrc" "$OUT/x400-camtest" "$STAGE/"
    echo "built guest camera binaries in $OUT: x400-camsrc x400-camtest"
fi
