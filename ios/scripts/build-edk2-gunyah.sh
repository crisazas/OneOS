#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build of Droid-VM/edk2-gunyah UEFI firmware for OneOS iOS (S25 Gunyah).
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
            echo "Usage: ios/scripts/build-edk2-gunyah.sh [--docker]"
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
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash ios/scripts/build-edk2-gunyah.sh
fi

SRC_DIR="${REPO_ROOT}/out/ios/src/edk2-gunyah"
OUT_DIR="${REPO_ROOT}/out/ios/edk2"
mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

if [ ! -d "${SRC_DIR}/.git" ]; then
    git clone --depth 1 --branch "${EDK2_GUNYAH_BRANCH}" "${EDK2_GUNYAH_URL}" "${SRC_DIR}"
fi
if [ "$(git -C "${SRC_DIR}" rev-parse HEAD)" != "${EDK2_GUNYAH_COMMIT}" ]; then
    git -C "${SRC_DIR}" fetch --depth 1 origin "${EDK2_GUNYAH_COMMIT}"
    git -C "${SRC_DIR}" checkout -f --detach "${EDK2_GUNYAH_COMMIT}"
fi
if [ ! -f "${SRC_DIR}/edk2/edksetup.sh" ]; then
    git -C "${SRC_DIR}" submodule update --init --recursive --depth 1
fi
if [ -n "${EDK2_SUBMODULE_COMMIT:-}" ]; then
    ACTUAL_EDK2="$(git -C "${SRC_DIR}/edk2" rev-parse HEAD)"
    if [ "${ACTUAL_EDK2}" != "${EDK2_SUBMODULE_COMMIT}" ]; then
        echo "ERROR: edk2 submodule mismatch: got ${ACTUAL_EDK2}, expected ${EDK2_SUBMODULE_COMMIT}" >&2
        exit 1
    fi
fi

(
    cd "${SRC_DIR}"
    export EDK2_TARGET="RELEASE"
    export EDK_TOOLS_PATH="${SRC_DIR}/edk2/BaseTools"
    export PACKAGES_PATH="${SRC_DIR}/edk2:${SRC_DIR}"
    export WORKSPACE="${SRC_DIR}/build"
    export GCC_AARCH64_PREFIX=aarch64-linux-gnu-
    # If previous build used a different WORKSPACE path (e.g. host vs Docker /workspace), clean stale build artifacts
    if [ -f "${SRC_DIR}/edk2/Conf/BuildEnv.sh" ] && ! grep -q "WORKSPACE=${WORKSPACE}\$" "${SRC_DIR}/edk2/Conf/BuildEnv.sh" 2>/dev/null; then
        rm -rf "${WORKSPACE}" "${SRC_DIR}/edk2/Conf/BuildEnv.sh"
    fi
    # Reset edk2 tree cleanly before re-applying upstream + OneOS patches (100% idempotent)
    git -C "${SRC_DIR}/edk2" checkout -- .
    rm -f "${SRC_DIR}/edk2/OvmfPkg/Library/VirtioMmioDeviceLib/VirtioMmioDeviceFunctions.c.rej" \
          "${SRC_DIR}/edk2/OvmfPkg/Library/VirtioMmioDeviceLib/VirtioMmioDeviceFunctions.c.orig"
    bash scripts/patch.sh
    for p in "${REPO_ROOT}/ios/patches/edk2/"*.patch; do
        [ -f "$p" ] || continue
        if ! patch -d "${SRC_DIR}/edk2" -sfRp1 --dry-run --ignore-whitespace < "$p" >/dev/null 2>&1; then
            echo "==> Applying $(basename "$p")"
            patch -d "${SRC_DIR}/edk2" -tNp1 --ignore-whitespace < "$p"
        fi
    done
    set +u
    set --
    # shellcheck disable=SC1091
    source "${SRC_DIR}/edk2/edksetup.sh"
    set -u
    mkdir -p "${WORKSPACE}"
    make -C "${EDK_TOOLS_PATH}" -j1 >/dev/null
    build -n "$(nproc)" -t GCC -a AARCH64 -b RELEASE \
        -D DISABLE_NEW_DEPRECATED_INTERFACES=TRUE \
        -D PCI_CAM_MODE=FALSE \
        -p GunyahPkg/GunyahKernel.dsc
)

BUILD_FV="${SRC_DIR}/build/Build/GunyahKernel-AARCH64/RELEASE_GCC/FV"
cp -f "${BUILD_FV}/GUNYAH_EFI.fd" "${OUT_DIR}/edk2-gunyah-release-ecam.fd"
cp -f "${BUILD_FV}/GUNYAH_VARS.fd" "${OUT_DIR}/edk2-gunyah-release-ecam.vars.fd"
ls -lh "${OUT_DIR}/edk2-gunyah-release-ecam.fd"
