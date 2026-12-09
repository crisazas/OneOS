#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Cross-compiles windows/display/oneos-win-drm.c for aarch64-linux-android30 using Android NDK.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

NDK_DIR="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-/home/console/Android/Sdk/ndk/28.2.13676358}}"
CC="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android${ANDROID_API}-clang"
STRIP="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
OUT_DIR="${REPO_ROOT}/out/windows/display"

[ -x "${CC}" ] || { echo "ERROR: NDK clang not found at ${CC}" >&2; exit 1; }
mkdir -p "${OUT_DIR}"

echo "==> Building oneos-win-drm (aarch64-linux-android${ANDROID_API})..."
"${CC}" -O3 -Wall -Wextra -Wno-unused-parameter -fPIE -pie \
    "${SCRIPT_DIR}/oneos-win-drm.c" \
    -o "${OUT_DIR}/oneos-win-drm"
"${STRIP}" "${OUT_DIR}/oneos-win-drm"

SHA="$(sha256sum "${OUT_DIR}/oneos-win-drm" | awk '{print $1}')"
{
    echo "built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "android_api=${ANDROID_API}"
    echo "sha256=${SHA}"
} > "${OUT_DIR}/BUILD.stamp"

ls -lh "${OUT_DIR}/oneos-win-drm" "${OUT_DIR}/BUILD.stamp"
