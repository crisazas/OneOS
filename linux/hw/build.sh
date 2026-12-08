#!/bin/sh
# Build Android host hardware bridge (oneos_hw: Vibrator AIDL V2, Torch LED, GNSS AIDL V4).
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SRC="$ROOT/linux/hw"
OUT="$ROOT/out/hw"
mkdir -p "$OUT"

find_ndk() {
    if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
        echo "$ANDROID_NDK_HOME"; return 0
    fi
    for base in "${ANDROID_HOME:-/opt/android-sdk}" "$HOME/Android/Sdk" /opt/android-sdk; do
        if [ -d "$base/ndk" ]; then
            cand=$(ls -d "$base"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)
            [ -n "$cand" ] && [ -d "$cand" ] && { echo "$cand"; return 0; }
        fi
    done
    return 1
}

NDK=$(find_ndk) || { echo "ERROR: Android NDK not found (set ANDROID_NDK_HOME)" >&2; exit 1; }
CXX="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android31-clang++"
[ -x "$CXX" ] || { echo "ERROR: $CXX not found" >&2; exit 1; }

"$CXX" -O2 -std=c++17 -Wall -Wextra -fPIE -pie -static-libstdc++ -Wl,-s \
    "$SRC/oneos_hw.cpp" \
    -o "$OUT/oneos_hw" -lbinder_ndk -landroid -llog -ldl
ls -la "$OUT/oneos_hw"
