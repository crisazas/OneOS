#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Launches Windows 11 ARM64 (or unattended WinPE installer) on Samsung Galaxy S25 (SM-S931B)
# via Qualcomm Gunyah (/dev/gunyah) with simplefb 60Hz + VNC (forwarded to localhost:5900).
# Stages ONLY under /data/local/tmp/oneos-win (never touches /data/local/tmp/oneos).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

STAGE="/data/local/tmp/oneos-win"
MODE="boot" # boot | install
PUSH=0
MEM_MB="${ONEOS_WIN_MEM:-4096}"
CPUS="${ONEOS_WIN_CPUS:-8}"
SWIOTLB_MB="${ONEOS_WIN_SWIOTLB:-256}"
WIDTH="${ONEOS_WIN_WIDTH:-1280}"
HEIGHT="${ONEOS_WIN_HEIGHT:-720}"
VNC_PORT="${ONEOS_WIN_VNC_PORT:-5900}"

usage() {
    cat <<'EOF'
Usage: windows/s25/run-win11.sh [options]

Options:
  --install             Attach win11-arm64-installer.img (read-only) alongside win11-arm64-system.qcow2
  --push                Push crosvm, edk2-gunyah-release-ecam.fd, and disk image(s) from out/windows/ to S25
  --mem MB              Guest RAM in MiB (default: 4096)
  --cpus N              Guest vCPU count (default: 8)
  --swiotlb MB          Gunyah restricted DMA swiotlb size in MiB (default: 256)
  --vnc-port PORT       Local & device VNC port (default: 5900; auto-forwarded via adb forward)
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --install)  MODE="install"; shift ;;
        --push)     PUSH=1; shift ;;
        --mem)      MEM_MB="${2:-4096}"; shift 2 ;;
        --cpus)     CPUS="${2:-8}"; shift 2 ;;
        --swiotlb)  SWIOTLB_MB="${2:-256}"; shift 2 ;;
        --vnc-port) VNC_PORT="${2:-5900}"; shift 2 ;;
        -h|--help)  usage; exit 0 ;;
        *)          echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

adb shell su -c sh <<EOF
mkdir -p "${STAGE}"
chmod 0777 "${STAGE}"
EOF

if [ "${PUSH}" = "1" ]; then
    CROSVM_BIN="${REPO_ROOT}/out/windows/crosvm/crosvm-android-arm64"
    FD_BIN="${REPO_ROOT}/out/windows/edk2/edk2-gunyah-release-ecam.fd"
    SYS_QCOW="${REPO_ROOT}/out/windows/image/win11-arm64-system.qcow2"
    INST_IMG="${REPO_ROOT}/out/windows/image/win11-arm64-installer.img"
    [ -x "${CROSVM_BIN}" ] || { echo "ERROR: missing ${CROSVM_BIN} (run windows/crosvm/build.sh --docker)" >&2; exit 1; }
    [ -f "${FD_BIN}" ]     || { echo "ERROR: missing ${FD_BIN} (run windows/edk2/build.sh --pci-mode ecam --docker)" >&2; exit 1; }
    [ -f "${SYS_QCOW}" ]   || { echo "ERROR: missing ${SYS_QCOW} (run windows/image/build-installer.sh)" >&2; exit 1; }
    adb push "${CROSVM_BIN}" "${STAGE}/crosvm"
    adb push "${FD_BIN}"     "${STAGE}/edk2-gunyah.fd"
    adb push "${SYS_QCOW}"   "${STAGE}/win11-arm64-system.qcow2"
    if [ "${MODE}" = "install" ]; then
        [ -f "${INST_IMG}" ] || { echo "ERROR: missing ${INST_IMG}" >&2; exit 1; }
        adb push "${INST_IMG}" "${STAGE}/win11-arm64-installer.img"
    fi
fi

adb forward "tcp:${VNC_PORT}" "tcp:${VNC_PORT}" >/dev/null
echo "==> VNC forwarded: connect a VNC viewer to 127.0.0.1:${VNC_PORT}"
echo "==> Starting Windows 11 ARM64 (${MODE}) on S25 Gunyah (${CPUS} vCPUs, ${MEM_MB} MiB RAM, swiotlb ${SWIOTLB_MB} MiB)..."

adb shell su -c sh <<EOF
set -e
chmod +x "${STAGE}/crosvm"
ulimit -l unlimited

EXTRA_DISKS=""
if [ "${MODE}" = "install" ]; then
    EXTRA_DISKS="--block ${STAGE}/win11-arm64-installer.img,ro=true,lock=false"
fi

exec "${STAGE}/crosvm" run \
    --disable-sandbox \
    --hypervisor gunyah \
    --protected-vm-without-firmware \
    --no-balloon \
    --mem "${MEM_MB}" \
    --swiotlb "${SWIOTLB_MB}" \
    --cpus "${CPUS}" \
    --simplefb "width=${WIDTH},height=${HEIGHT},poll-hz=60" \
    --vnc-server "host=127.0.0.1,port=${VNC_PORT},screen=simplefb" \
    --serial type=stdout,hardware=sbsa,num=1,console,earlycon \
    --block "${STAGE}/win11-arm64-system.qcow2,lock=false" \
    \${EXTRA_DISKS} \
    "${STAGE}/edk2-gunyah.fd"
EOF
