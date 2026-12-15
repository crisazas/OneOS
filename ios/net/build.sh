#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Cross-compiles ios/net (oneos-wifi-bridge) for aarch64-linux-android30.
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
            echo "Usage: ios/net/build.sh [--docker]"
            exit 0
            ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/ios/docker/Dockerfile" "${REPO_ROOT}/ios/docker"
    mkdir -p "${REPO_ROOT}/out/ios/cargo-home" "${REPO_ROOT}/out/ios/net"
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -e ANDROID_NDK_HOME=/opt/android-ndk \
        -e RUSTUP_HOME=/opt/rustup \
        -e CARGO_HOME=/workspace/out/ios/cargo-home \
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash ios/net/build.sh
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
[ -n "${NDK_DIR}" ] || { echo "ERROR: Android NDK not found. Pass --docker or set ANDROID_NDK_HOME." >&2; exit 1; }
[ -d "${REPO_ROOT}/out/ios/src/OneiOS/runtime/bridges" ] || {
    echo "ERROR: missing OneiOS checkout (run ios/scripts/build-oneios.sh --stage fetch first)." >&2
    exit 1
}

TOOLCHAIN_BIN="${NDK_DIR}/toolchains/llvm/prebuilt/linux-x86_64/bin"
CC_TARGET="${TOOLCHAIN_BIN}/aarch64-linux-android${ANDROID_API}-clang"
STRIP_TARGET="${TOOLCHAIN_BIN}/llvm-strip"
TARGET_DIR="${REPO_ROOT}/out/ios/net-target"
OUT_DIR="${REPO_ROOT}/out/ios/net"
mkdir -p "${OUT_DIR}"

export CARGO_TARGET_DIR="${TARGET_DIR}"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${CC_TARGET}"
export CC_aarch64_linux_android="${CC_TARGET}"

echo "==> Building oneos-wifi-bridge (aarch64-linux-android${ANDROID_API})..."
(
    cd "${SCRIPT_DIR}"
    cargo build --release --target aarch64-linux-android
)

cp -f "${TARGET_DIR}/aarch64-linux-android/release/oneos-wifi-bridge" "${OUT_DIR}/oneos-wifi-bridge"
"${STRIP_TARGET}" --strip-unneeded "${OUT_DIR}/oneos-wifi-bridge" || true
chmod +x "${OUT_DIR}/oneos-wifi-bridge"
ls -lh "${OUT_DIR}/oneos-wifi-bridge"
sha256sum "${OUT_DIR}/oneos-wifi-bridge"
