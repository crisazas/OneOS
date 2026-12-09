#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Offline patches testsigning + nointegritychecks into the installed Windows 11 ARM64 ESP BCD
# inside a qcow2/raw disk image (run between WinPE Phase A and first boot Phase B).
# Upstream credit: Droid-VM/win11-arm64-image-builder (bcd-testsigning.py).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

DISK_PATH="${1:-}"
USE_DOCKER=1
if [ "${2:-}" = "--no-docker" ]; then
    USE_DOCKER=0
fi

[ -n "${DISK_PATH}" ] && [ -f "${DISK_PATH}" ] || {
    echo "Usage: windows/image/patch-esp-bcd.sh <win11-system.qcow2|raw>" >&2
    exit 2
}
DISK_PATH="$(realpath "${DISK_PATH}")"

if [ "${USE_DOCKER}" = "1" ]; then
    IMAGE="oneos-windows-imgbuilder:bookworm"
    docker build -t "${IMAGE}" -f "${SCRIPT_DIR}/Dockerfile" "${SCRIPT_DIR}"
    exec docker run --rm --privileged \
        -v "${REPO_ROOT}:/workspace" \
        -v "$(dirname "${DISK_PATH}"):/diskdir" \
        -w /workspace \
        "${IMAGE}" \
        bash windows/image/patch-esp-bcd.sh "/diskdir/$(basename "${DISK_PATH}")" --no-docker
fi

BCD_PY="${REPO_ROOT}/out/windows/src/win11-arm64-image-builder/macos/bcd-testsigning.py"
[ -f "${BCD_PY}" ] || { echo "ERROR: missing ${BCD_PY}; run build-installer.sh first" >&2; exit 1; }

WORK="$(mktemp -d /tmp/oneos-bcd.XXXXXX)"
LOOP_DEV=""
cleanup() {
    umount "${WORK}/esp" 2>/dev/null || true
    [ -n "${LOOP_DEV}" ] && kpartx -d "${LOOP_DEV}" >/dev/null 2>&1 || true
    rm -rf "${WORK}"
}
trap cleanup EXIT

IS_QCOW=0
if qemu-img info "${DISK_PATH}" | grep -q 'file format: qcow2'; then
    IS_QCOW=1
    echo "==> Converting qcow2 -> raw for ESP BCD patch..."
    qemu-img convert -f qcow2 -O raw "${DISK_PATH}" "${WORK}/disk.raw"
    RAW="${WORK}/disk.raw"
else
    RAW="${DISK_PATH}"
fi

LOOP_DEV="${RAW}"
kpartx -av "${RAW}" >/dev/null
sleep 1
LP="$(ls /dev/mapper/ | grep -E 'loop[0-9]+p1$' | tail -n 1)"
[ -n "${LP}" ] || { echo "ERROR: ESP partition (p1) not found in ${DISK_PATH}" >&2; exit 1; }

mkdir -p "${WORK}/esp"
mount -t vfat "/dev/mapper/${LP}" "${WORK}/esp"
BCD="${WORK}/esp/EFI/Microsoft/Boot/BCD"
[ -f "${BCD}" ] || { echo "ERROR: ${BCD} not found" >&2; exit 1; }

before="$(hivexregedit --export "${BCD}" '\Objects' 2>/dev/null | grep -ic 16000049 || true)"
python3 "${BCD_PY}" "${BCD}"
after="$(hivexregedit --export "${BCD}" '\Objects' 2>/dev/null | grep -ic 16000049 || true)"
echo "==> ESP BCD testsigning elements: ${before} -> ${after}"
[ "${after:-0}" -gt 0 ] || { echo "ERROR: BCD testsigning patch failed" >&2; exit 1; }

umount "${WORK}/esp"
kpartx -d "${RAW}" >/dev/null
LOOP_DEV=""

if [ "${IS_QCOW}" = "1" ]; then
    echo "==> Converting patched raw -> qcow2..."
    qemu-img convert -f raw -O qcow2 "${RAW}" "${DISK_PATH}"
fi
echo "==> Done: ESP BCD patched with testsigning + nointegritychecks."
