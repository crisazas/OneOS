#!/bin/sh
# Build oneos_bthci (Android NDK arm64) and bthci-pty (Linux glibc arm64).
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="$ROOT/out/bluetooth"
mkdir -p "$OUT"

NDK="${ANDROID_NDK_HOME:-}"
if [ -z "$NDK" ]; then
  for base in "${ANDROID_HOME:-/opt/android-sdk}" "$HOME/Android/Sdk" /opt/android-sdk; do
    if [ -d "$base/ndk" ]; then
      NDK="$(ls -d "$base"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)"
      [ -n "$NDK" ] && break
    fi
  done
fi
[ -n "$NDK" ] && [ -d "$NDK" ] || { echo "ERROR: Android NDK not found (set ANDROID_NDK_HOME)" >&2; exit 1; }

CXX="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/clang++"
STRIP="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"

"$CXX" --target=aarch64-linux-android31 -O2 -Wall -Wextra -std=c++17 -static-libstdc++ \
  -o "$OUT/oneos_bthci" "$DIR/oneos_bthci.cpp" -lbinder_ndk -llog -ldl
"$STRIP" "$OUT/oneos_bthci"

aarch64-linux-gnu-gcc -O2 -Wall -Wextra \
  -o "$OUT/bthci-pty" "$DIR/bthci-pty.c"
aarch64-linux-gnu-strip "$OUT/bthci-pty"

ls -la "$OUT/oneos_bthci" "$OUT/bthci-pty"
