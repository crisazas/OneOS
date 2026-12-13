#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build of Droid-VM/edk2-gunyah UEFI firmware for OneOS iOS (S25 Gunyah).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
source "${REPO_ROOT}/ios/VERSIONS.env"

SRC_DIR="${REPO_ROOT}/out/ios/src/edk2-gunyah"
OUT_DIR="${REPO_ROOT}/out/ios/edk2"
mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

if [ ! -d "${SRC_DIR}/.git" ]; then
    git clone --depth 1 --branch "${EDK2_GUNYAH_BRANCH}" "${EDK2_GUNYAH_URL}" "${SRC_DIR}"
fi
if [ "$(git -C "${SRC_DIR}" rev-parse HEAD)" != "${EDK2_GUNYAH_COMMIT}" ]; then
    git -C "${SRC_DIR}" fetch --depth 1 origin "${EDK2_GUNYAH_COMMIT}"
    git -C "${SRC_DIR}" checkout --detach "${EDK2_GUNYAH_COMMIT}"
fi
if [ ! -f "${SRC_DIR}/edk2/edksetup.sh" ]; then
    git -C "${SRC_DIR}" submodule update --init --recursive --depth 1
fi

(
    cd "${SRC_DIR}"
    export EDK2_TARGET="RELEASE"
    export EDK_TOOLS_PATH="${SRC_DIR}/edk2/BaseTools"
    export PACKAGES_PATH="${SRC_DIR}/edk2:${SRC_DIR}"
    export WORKSPACE="${SRC_DIR}/build"
    export GCC_AARCH64_PREFIX=aarch64-linux-gnu-
    bash scripts/patch.sh || true
    for p in "${REPO_ROOT}/ios/patches/edk2/"*.patch; do
        [ -f "$p" ] && patch -p1 -N --ignore-whitespace -d "${SRC_DIR}/edk2" < "$p" || true
    done
    set +u
    set --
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
