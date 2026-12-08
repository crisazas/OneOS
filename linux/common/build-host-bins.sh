#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: explicitly builds Android host-side daemons (audio, camera, bluetooth,
# cellular RIL, hw) and writes a verified BUILD.stamp under out/host-bins/.
#
# Usage:
#   sh linux/common/build-host-bins.sh [all|audio|camera|bluetooth|cellular|hw|loopdio ...]
#
# Run this before linux/common/deploy.sh so deploy stays pure (no hidden compilation).
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HOST_OUT="$ROOT/out/host-bins"
mkdir -p "$HOST_OUT"

TARGETS="$*"
[ -n "$TARGETS" ] || TARGETS="all"

want() {
    case " $TARGETS " in
        *" all "*|*" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

find_ndk() {
    if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ]; then
        echo "$ANDROID_NDK_HOME"; return 0
    fi
    for base in "${ANDROID_HOME:-/opt/android-sdk}" "$HOME/Android/Sdk" /opt/android-sdk; do
        if [ -d "$base/ndk" ]; then
            cand=$(find "$base/ndk" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -V | tail -n 1 || true)
            [ -n "$cand" ] && [ -d "$cand" ] && { echo "$cand"; return 0; }
        fi
    done
    return 1
}

if want audio && [ -f "$ROOT/linux/services/audio/build-android.sh" ]; then
    echo "== building host audio daemon (x400-audiod) =="
    sh "$ROOT/linux/services/audio/build-android.sh"
    [ -f "$ROOT/linux/services/audio/out-android/x400-audiod" ] && \
        cp -f "$ROOT/linux/services/audio/out-android/x400-audiod" "$HOST_OUT/"
fi

if want camera && [ -f "$ROOT/linux/services/camera/build.sh" ]; then
    echo "== building host camera daemons (x400-camd, fakesvc, sensormgr) =="
    sh "$ROOT/linux/services/camera/build.sh" android
    for cb in x400-camd fakesvc sensormgr; do
        [ -f "$ROOT/out/camera/$cb" ] && cp -f "$ROOT/out/camera/$cb" "$HOST_OUT/"
    done
fi

if want bluetooth && [ -f "$ROOT/linux/bluetooth/build.sh" ]; then
    echo "== building host Bluetooth HCI bridge (oneos_bthci) =="
    sh "$ROOT/linux/bluetooth/build.sh"
    [ -f "$ROOT/out/bluetooth/oneos_bthci" ] && cp -f "$ROOT/out/bluetooth/oneos_bthci" "$HOST_OUT/"
fi

if want cellular && [ -f "$ROOT/linux/cellular/build.sh" ]; then
    echo "== building host cellular RIL bridge (oneos_ril) =="
    sh "$ROOT/linux/cellular/build.sh"
    [ -f "$ROOT/out/cellular/oneos_ril" ] && cp -f "$ROOT/out/cellular/oneos_ril" "$HOST_OUT/"
fi

if want hw && [ -f "$ROOT/linux/hw/build.sh" ]; then
    echo "== building host hardware bridge (oneos_hw) =="
    sh "$ROOT/linux/hw/build.sh"
    [ -f "$ROOT/out/hw/oneos_hw" ] && cp -f "$ROOT/out/hw/oneos_hw" "$HOST_OUT/"
fi

NDK_DIR=$(find_ndk || true)
if want loopdio && [ -f "$ROOT/linux/common/x400-loopdio.c" ]; then
    [ -n "$NDK_DIR" ] || { echo "ERROR: Android NDK not found for x400-loopdio (set ANDROID_NDK_HOME)" >&2; exit 1; }
    echo "== building host Direct-IO loop helper (x400-loopdio) =="
    mkdir -p "$ROOT/out/display"
    "$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang" \
        -O2 -Wall -o "$ROOT/out/display/x400-loopdio" "$ROOT/linux/common/x400-loopdio.c"
    cp -f "$ROOT/out/display/x400-loopdio" "$HOST_OUT/"
fi

# Detect NDK clang for stamp metadata if available
NDK_CLANG="android-ndk-clang"
if [ -n "$NDK_DIR" ] && [ -x "$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ]; then
    NDK_CLANG="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
fi

if [ -n "$(find "$HOST_OUT" -maxdepth 1 -type f ! -name 'BUILD.stamp' -print -quit 2>/dev/null)" ]; then
    sh "$ROOT/linux/common/stamp-bins.sh" write host-bins "$HOST_OUT" "$NDK_CLANG"
else
    echo "WARNING: no host binaries produced in $HOST_OUT" >&2
fi
