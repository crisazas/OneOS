#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Cross-compiles ios/display/oneos-ios-drm.c for aarch64-linux-android30 using Android NDK.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

USE_DOCKER=0
while [ $# -gt 0 ]; do
    case "$1" in
        --docker) USE_DOCKER=1; shift ;;
        -h|--help)
            echo "Usage: ios/display/build.sh [--docker]"
            exit 0
            ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/ios/docker/Dockerfile" "${REPO_ROOT}/ios/docker"
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -e ANDROID_NDK_HOME=/opt/android-ndk \
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash ios/display/build.sh
fi

find_ndk() {
    for cand in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}" \
        /opt/android-ndk \
        "${HOME}/Android/Sdk/ndk/28.2.13676358" \
        "${HOME}/Android/Sdk/ndk/"* \
        /opt/android-sdk/ndk/*; do
        [ -n "${cand}" ] && [ -d "${cand}/toolchains/llvm/prebuilt/linux-x86_64/bin" ] && { echo "${cand}"; return 0; }
    done
    return 1
}

NDK_DIR="$(find_ndk || true)"
if [ -z "${NDK_DIR}" ]; then
    echo "ERROR: Android NDK not found. Pass --docker or set ANDROID_NDK_HOME." >&2
    exit 1
fi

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
