#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build of UniXNU.efi and DarwinBoot.efi (AARCH64 RELEASE)
# from pinned Mu_Basecore, Droid-VM/UniXNU, and Droid-VM/DarwinBoot commits.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

USE_DOCKER=0
TOOLCHAIN="${UEFI_TOOLCHAIN:-CLANGPDB}"
JOBS="${JOBS:-$(nproc)}"

usage() {
    cat <<'EOF'
Usage: ios/scripts/build-uefi-loaders.sh [options]

Options:
  --docker              Build inside pinned ios/docker/Dockerfile container
  --toolchain NAME      EDK2 toolchain: CLANGPDB (default) or GCC
  -h, --help            Show this help

Outputs:
  out/ios/efi/build/Build/Out/AARCH64-RELEASE/UniXNU.efi
  out/ios/efi/build/Build/Out/AARCH64-RELEASE/DarwinBoot.efi
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --docker)    USE_DOCKER=1; shift ;;
        --toolchain) TOOLCHAIN="${2:-CLANGPDB}"; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/ios/docker/Dockerfile" "${REPO_ROOT}/ios/docker"
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -e JOBS="${JOBS}" \
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash ios/scripts/build-uefi-loaders.sh --toolchain "${TOOLCHAIN}"
fi

EFI_DIR="${REPO_ROOT}/out/ios/efi"
MU_DIR="${EFI_DIR}/Mu_Basecore"
BUILD_DIR="${EFI_DIR}/build"
UNIXNU_DIR="${REPO_ROOT}/out/ios/src/OneiOS/external/Droid-VM-UniXNU"
DARWINBOOT_DIR="${REPO_ROOT}/out/ios/src/DarwinBoot"
OUT_DIR="${BUILD_DIR}/Build/Out/AARCH64-RELEASE"
mkdir -p "${EFI_DIR}" "${BUILD_DIR}" "${REPO_ROOT}/out/ios/src"

# 1. Fetch pinned Mu_Basecore + required MdePkg/BaseTools submodules
if [ ! -d "${MU_DIR}/.git" ]; then
    echo "==> Cloning pinned Mu_Basecore (${MU_BASECORE_BRANCH})..."
    git clone --depth 1 --branch "${MU_BASECORE_BRANCH}" "${MU_BASECORE_URL}" "${MU_DIR}"
fi
if [ -n "${MU_BASECORE_COMMIT:-}" ] && [ "$(git -C "${MU_DIR}" rev-parse HEAD)" != "${MU_BASECORE_COMMIT}" ]; then
    git -C "${MU_DIR}" fetch --depth 1 origin "${MU_BASECORE_COMMIT}"
    git -C "${MU_DIR}" checkout -f --detach "${MU_BASECORE_COMMIT}"
fi
if [ ! -f "${MU_DIR}/MdePkg/Library/BaseFdtLib/libfdt/libfdt/fdt.c" ] || \
   [ ! -d "${MU_DIR}/MdePkg/Library/MipiSysTLib/mipisyst/library/include" ]; then
    echo "==> Initializing Mu_Basecore submodules..."
    git -C "${MU_DIR}" submodule update --init --depth 1 \
        MdePkg/Library/BaseFdtLib/libfdt \
        MdePkg/Library/MipiSysTLib/mipisyst \
        BaseTools/Source/C/BrotliCompress/brotli
fi

# 2. Ensure Droid-VM/UniXNU (reuses OneiOS/external/Droid-VM-UniXNU if already fetched)
if [ ! -d "${UNIXNU_DIR}/package" ]; then
    UNIXNU_DIR="${REPO_ROOT}/out/ios/src/Droid-VM-UniXNU"
    if [ ! -d "${UNIXNU_DIR}/.git" ]; then
        echo "==> Cloning pinned Droid-VM/UniXNU (${UNIXNU_COMMIT:0:12})..."
        git clone --depth 1 "${UNIXNU_URL}" "${UNIXNU_DIR}"
    fi
    if [ -n "${UNIXNU_COMMIT:-}" ] && [ "$(git -C "${UNIXNU_DIR}" rev-parse HEAD)" != "${UNIXNU_COMMIT}" ]; then
        git -C "${UNIXNU_DIR}" fetch --depth 1 origin "${UNIXNU_COMMIT}"
        git -C "${UNIXNU_DIR}" checkout -f --detach "${UNIXNU_COMMIT}"
    fi
fi

# 3. Fetch pinned Droid-VM/DarwinBoot
if [ ! -d "${DARWINBOOT_DIR}/.git" ]; then
    echo "==> Cloning pinned Droid-VM/DarwinBoot (${DARWINBOOT_COMMIT:0:12})..."
    git clone --depth 1 "${DARWINBOOT_URL}" "${DARWINBOOT_DIR}"
fi
if [ "$(git -C "${DARWINBOOT_DIR}" rev-parse HEAD)" != "${DARWINBOOT_COMMIT}" ]; then
    git -C "${DARWINBOOT_DIR}" fetch --depth 1 origin "${DARWINBOOT_COMMIT}"
    git -C "${DARWINBOOT_DIR}" checkout -f --detach "${DARWINBOOT_COMMIT}"
fi
git -C "${DARWINBOOT_DIR}" checkout -- .
for p in "${REPO_ROOT}/ios/patches/darwinboot"/*.patch; do
    [ -f "$p" ] || continue
    echo "==> Applying DarwinBoot patch $(basename "$p")..."
    patch -d "${DARWINBOOT_DIR}" -p1 < "$p"
done

# 4. Build UniXNU.efi (AARCH64 RELEASE)
echo "==> Building UniXNU.efi (AARCH64 RELEASE, toolchain=${TOOLCHAIN})..."
# Clean stale Build/ if built from a different WORKSPACE path (host vs Docker /workspace)
if [ -d "${BUILD_DIR}/Build/UniXNU" ] && grep -rq "/home/" "${BUILD_DIR}/Build/UniXNU" 2>/dev/null && [ "${BUILD_DIR#/workspace}" != "${BUILD_DIR}" ]; then
    rm -rf "${BUILD_DIR}/Build/UniXNU" "${BUILD_DIR}/Build/DarwinBoot"
fi
UNIXNU_EDK2="${MU_DIR}" \
UNIXNU_BUILD_DIR="${BUILD_DIR}" \
JOBS="${JOBS}" \
    bash "${UNIXNU_DIR}/package/build.sh" -b RELEASE -t "${TOOLCHAIN}"

# 5. Build DarwinBoot.efi (AARCH64 RELEASE) using the same Mu_Basecore + Conf
echo "==> Building DarwinBoot.efi (AARCH64 RELEASE, toolchain=${TOOLCHAIN})..."
(
    export WORKSPACE="${BUILD_DIR}"
    export PACKAGES_PATH="${DARWINBOOT_DIR}:${UNIXNU_DIR}/package:${MU_DIR}"
    export EDK_TOOLS_PATH="${MU_DIR}/BaseTools"
    export CONF_PATH="${BUILD_DIR}/Build/Conf"
    export PYTHON_COMMAND=python3
    export PATH="${EDK_TOOLS_PATH}/BinWrappers/PosixLike:${EDK_TOOLS_PATH}/Source/C/bin:${PATH}"
    if [ "${TOOLCHAIN}" = "CLANGPDB" ]; then
        CLANG_PATH="$(command -v clang)"
        export CLANG_BIN="$(dirname "${CLANG_PATH}")/"
    else
        export GCC_AARCH64_PREFIX="${GCC_AARCH64_PREFIX:-aarch64-linux-gnu-}"
        export GCC5_AARCH64_PREFIX="${GCC_AARCH64_PREFIX}"
    fi
    cd "${BUILD_DIR}"
    build -p DarwinBootPkg/DarwinBoot.dsc -a AARCH64 -b RELEASE -t "${TOOLCHAIN}" -n "${JOBS}"
)

DARWIN_EFI_SRC="$(find "${BUILD_DIR}" -path "*/DarwinBoot/RELEASE_${TOOLCHAIN}/AARCH64/DarwinBoot.efi" | head -n 1)"
[ -f "${DARWIN_EFI_SRC}" ] || { echo "ERROR: DarwinBoot.efi not found under ${BUILD_DIR}" >&2; exit 1; }
mkdir -p "${OUT_DIR}"
cp -f "${DARWIN_EFI_SRC}" "${OUT_DIR}/DarwinBoot.efi"

echo "==> UEFI loaders built successfully:"
ls -lh "${OUT_DIR}/UniXNU.efi" "${OUT_DIR}/DarwinBoot.efi"
sha256sum "${OUT_DIR}/UniXNU.efi" "${OUT_DIR}/DarwinBoot.efi"
