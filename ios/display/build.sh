#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Cross-compiles ios/display/oneos-ios-drm.c for aarch64-linux-android30 using Android NDK.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

NDK_DIR="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-/home/console/Android/Sdk/ndk/28.2.13676358}}"
CC="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android${ANDROID_API}-clang"
STRIP="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
OUT_DIR="${REPO_ROOT}/out/ios/display"

[ -x "${CC}" ] || { echo "ERROR: NDK clang not found at ${CC}" >&2; exit 1; }
mkdir -p "${OUT_DIR}"

echo "==> Building oneos-ios-drm (aarch64-linux-android${ANDROID_API})..."
"${CC}" -O3 -Wall -Wextra -Wno-unused-parameter -fPIE -pie \
    "${SCRIPT_DIR}/oneos-ios-drm.c" \
    -o "${OUT_DIR}/oneos-ios-drm"
"${STRIP}" "${OUT_DIR}/oneos-ios-drm"
ls -lh "${OUT_DIR}/oneos-ios-drm"
