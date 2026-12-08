#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: explicitly builds Android host-side daemons (audio, camera, bluetooth,
# cellular RIL, hw) and writes a verified BUILD.stamp under out/host-bins/.
#
# Usage:
#   sh linux/common/build-host-bins.sh [all|audio|camera|bluetooth|cellular|hw ...]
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

# Detect NDK clang for stamp metadata if available
NDK_CLANG="android-ndk-clang"
if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -x "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ]; then
    NDK_CLANG="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
fi

if [ -n "$(find "$HOST_OUT" -maxdepth 1 -type f ! -name 'BUILD.stamp' -print -quit 2>/dev/null)" ]; then
    sh "$ROOT/linux/common/stamp-bins.sh" write host-bins "$HOST_OUT" "$NDK_CLANG"
else
    echo "WARNING: no host binaries produced in $HOST_OUT" >&2
fi
