#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build of edk2-gunyah UEFI firmware for Samsung Galaxy S25 (SM-S931B).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

PCI_MODE="cam"        # cam = stock Android /apex/com.android.virt/bin/crosvm; ecam = custom Droid-VM crosvm
EDK2_TARGET="RELEASE" # RELEASE or DEBUG
USE_DOCKER=0
CLEAN=0

usage() {
    cat <<'EOF'
Usage: windows/edk2/build.sh [options]

Options:
  --pci-mode cam|ecam     PCI host bridge mode (default: cam for stock crosvm)
  --target RELEASE|DEBUG  EDK2 build target (default: RELEASE)
  --docker                Run build inside pinned windows/docker/Dockerfile container
  --clean                 Remove previous edk2 build output before building
  -h, --help              Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --pci-mode)
            PCI_MODE="${2:-}"
            shift 2
            ;;
        --target)
            EDK2_TARGET="${2:-}"
            shift 2
            ;;
        --docker)
            USE_DOCKER=1
            shift
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "${PCI_MODE}" in
    cam)  PCI_CAM_FLAG="TRUE" ;;
    ecam) PCI_CAM_FLAG="FALSE" ;;
    *)
        echo "ERROR: --pci-mode must be 'cam' or 'ecam' (got '${PCI_MODE}')" >&2
        exit 2
        ;;
esac

case "${EDK2_TARGET}" in
    RELEASE|DEBUG) ;;
    *)
        echo "ERROR: --target must be 'RELEASE' or 'DEBUG' (got '${EDK2_TARGET}')" >&2
        exit 2
        ;;
esac

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="oneos-windows-build:24.04"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/windows/docker/Dockerfile" "${REPO_ROOT}/windows/docker"
    EXTRA_ARGS=(--pci-mode "${PCI_MODE}" --target "${EDK2_TARGET}")
    [ "${CLEAN}" = "1" ] && EXTRA_ARGS+=(--clean)
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash windows/edk2/build.sh "${EXTRA_ARGS[@]}"
fi

# Verify host build prerequisites cleanly before doing anything
missing=()
for bin in git patch make gcc g++ iasl python3; do
    command -v "${bin}" >/dev/null 2>&1 || missing+=("${bin}")
done
if ! gcc -dumpmachine 2>/dev/null | grep -q '^aarch64-'; then
    command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || missing+=("aarch64-linux-gnu-gcc")
fi
if [ ! -f /usr/include/uuid/uuid.h ]; then
    missing+=("uuid-dev(/usr/include/uuid/uuid.h)")
fi
if [ "${#missing[@]}" -gt 0 ]; then
    echo "ERROR: missing build dependencies: ${missing[*]}" >&2
    echo "Install on Ubuntu/Debian: sudo apt-get install -y g++ acpica-tools uuid-dev gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu" >&2
    echo "Or pass --docker to build in the pinned Ubuntu 24.04 container." >&2
    exit 1
fi

SRC_DIR="${REPO_ROOT}/out/windows/src/edk2-gunyah"
OUT_DIR="${REPO_ROOT}/out/windows/edk2"
mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

# Fetch or verify pinned edk2-gunyah commit
if [ ! -d "${SRC_DIR}/.git" ]; then
    git clone --depth 1 --branch "${EDK2_GUNYAH_BRANCH}" "${EDK2_GUNYAH_URL}" "${SRC_DIR}"
fi

ACTUAL_COMMIT="$(git -C "${SRC_DIR}" rev-parse HEAD)"
if [ "${ACTUAL_COMMIT}" != "${EDK2_GUNYAH_COMMIT}" ]; then
    echo "Fetching pinned edk2-gunyah commit ${EDK2_GUNYAH_COMMIT} (current: ${ACTUAL_COMMIT})..."
    git -C "${SRC_DIR}" fetch --depth 1 origin "${EDK2_GUNYAH_COMMIT}"
    git -C "${SRC_DIR}" checkout --detach "${EDK2_GUNYAH_COMMIT}"
    ACTUAL_COMMIT="$(git -C "${SRC_DIR}" rev-parse HEAD)"
fi
if [ "${ACTUAL_COMMIT}" != "${EDK2_GUNYAH_COMMIT}" ]; then
    echo "ERROR: edk2-gunyah commit mismatch: got ${ACTUAL_COMMIT}, expected ${EDK2_GUNYAH_COMMIT}" >&2
    exit 1
fi

# Verify edk2 submodule commit
if [ ! -f "${SRC_DIR}/edk2/edksetup.sh" ]; then
    git -C "${SRC_DIR}" submodule update --init --recursive --depth 1
fi
ACTUAL_EDK2_COMMIT="$(git -C "${SRC_DIR}/edk2" rev-parse HEAD)"
if [ "${ACTUAL_EDK2_COMMIT}" != "${EDK2_SUBMODULE_COMMIT}" ]; then
    echo "ERROR: edk2 submodule commit mismatch: got ${ACTUAL_EDK2_COMMIT}, expected ${EDK2_SUBMODULE_COMMIT}" >&2
    exit 1
fi

if [ "${CLEAN}" = "1" ]; then
    rm -rf "${SRC_DIR}/build"
fi

echo "==> Building edk2-gunyah (${EDK2_TARGET}, PCI_CAM_MODE=${PCI_CAM_FLAG})"
echo "    edk2-gunyah: ${ACTUAL_COMMIT}"
echo "    edk2:        ${ACTUAL_EDK2_COMMIT}"

(
    cd "${SRC_DIR}"
    export EDK2_TARGET="${EDK2_TARGET}"
    export EDK_TOOLS_PATH="${SRC_DIR}/edk2/BaseTools"
    export PACKAGES_PATH="${SRC_DIR}/edk2:${SRC_DIR}"
    export WORKSPACE="${SRC_DIR}/build"
    if ! gcc -dumpmachine 2>/dev/null | grep -q '^aarch64-'; then
        export GCC_AARCH64_PREFIX=aarch64-linux-gnu-
    fi

    VERSION="$(bash scripts/version.sh)"
    bash scripts/patch.sh

    set +u
    # edksetup.sh reads $1 and unbound vars
    set --
    # shellcheck disable=SC1091
    source "${SRC_DIR}/edk2/edksetup.sh"
    set -u

    mkdir -p "${WORKSPACE}"
    # Build BaseTools serially (see upstream edk2-gunyah build.sh note on VfrCompile antlr race)
    make -C "${EDK_TOOLS_PATH}" -j1

    build \
        -n "$(nproc)" \
        -t GCC \
        -a AARCH64 \
        -b "${EDK2_TARGET}" \
        -D DISABLE_NEW_DEPRECATED_INTERFACES=TRUE \
        -D FIRMWARE_VER="${VERSION}" \
        -D PCI_CAM_MODE="${PCI_CAM_FLAG}" \
        -p GunyahPkg/GunyahKernel.dsc
)

BUILD_FV="${SRC_DIR}/build/Build/GunyahKernel-AARCH64/${EDK2_TARGET}_GCC/FV"
SHELL_SRC="${SRC_DIR}/build/Build/GunyahKernel-AARCH64/${EDK2_TARGET}_GCC/AARCH64/ShellPkg/Application/Shell/Shell/OUTPUT/Shell.efi"
TAG="${EDK2_TARGET,,}-${PCI_MODE}"
FD_OUT="${OUT_DIR}/edk2-gunyah-${TAG}.fd"
VARS_OUT="${OUT_DIR}/edk2-gunyah-${TAG}.vars.fd"
SHELL_OUT="${OUT_DIR}/Shell-${TAG}.efi"
STAMP_OUT="${OUT_DIR}/BUILD-${TAG}.stamp"

cp -f "${BUILD_FV}/GUNYAH_EFI.fd" "${FD_OUT}"
cp -f "${BUILD_FV}/GUNYAH_VARS.fd" "${VARS_OUT}"
[ -f "${SHELL_SRC}" ] && cp -f "${SHELL_SRC}" "${SHELL_OUT}"

FD_SHA="$(sha256sum "${FD_OUT}" | awk '{print $1}')"
VARS_SHA="$(sha256sum "${VARS_OUT}" | awk '{print $1}')"
{
    echo "built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "edk2_gunyah_url=${EDK2_GUNYAH_URL}"
    echo "edk2_gunyah_commit=${ACTUAL_COMMIT}"
    echo "edk2_submodule_commit=${ACTUAL_EDK2_COMMIT}"
    echo "target=${EDK2_TARGET}"
    echo "pci_mode=${PCI_MODE}"
    echo "pci_cam_flag=${PCI_CAM_FLAG}"
    echo "fd_file=$(basename "${FD_OUT}")"
    echo "fd_sha256=${FD_SHA}"
    echo "vars_file=$(basename "${VARS_OUT}")"
    echo "vars_sha256=${VARS_SHA}"
} > "${STAMP_OUT}"

echo "==> Build complete:"
ls -lh "${FD_OUT}" "${VARS_OUT}"
cat "${STAMP_OUT}"
