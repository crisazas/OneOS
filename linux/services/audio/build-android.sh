#!/bin/sh
# Bionic builds for the Android host (NDK). Output goes to ./out-android/ (not versioned).
set -eu
cd "$(dirname "$0")"
NDK="${ANDROID_NDK_HOME:-${NDK:-}}"
if [ -z "$NDK" ]; then
    for base in "${ANDROID_HOME:-/opt/android-sdk}" "$HOME/Android/Sdk" /opt/android-sdk; do
        if [ -d "$base/ndk" ]; then
            NDK=$(ls -d "$base"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)
            [ -n "$NDK" ] && [ -d "$NDK" ] && break
        fi
    done
fi
[ -n "$NDK" ] && [ -d "$NDK" ] || { echo "ERROR: Android NDK not found (set ANDROID_NDK_HOME)" >&2; exit 1; }
CC=$(echo "$NDK"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android34-clang)
mkdir -p out-android
for t in x400-aaudio x400-accel x400-audiod x400-setvol; do
    "$CC" -O2 -Wall "$t.c" -o "out-android/$t" -laaudio -lm -ldl
done
