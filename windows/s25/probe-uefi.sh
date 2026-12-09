#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Safe isolated UEFI Shell + PCIe ECAM / MCFG / VirtIO-blk R/W verification on Galaxy S25 (SM-S931B).
# Stages ONLY under /data/local/tmp/oneos-win (never touches /data/local/tmp/oneos).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

CROSVM_MODE="${ONEOS_WIN_CROSVM_MODE:-custom}" # custom (ECAM) or stock (CAM)
PROTECT_FLAG="${ONEOS_WIN_PROTECT_FLAG:---protected-vm-without-firmware}"
STAGE="/data/local/tmp/oneos-win"
MEM_MB="${ONEOS_WIN_MEM:-4096}"
CPUS="${ONEOS_WIN_CPUS:-8}"
SWIOTLB_MB="${ONEOS_WIN_SWIOTLB:-64}"
TIMEOUT_S="${ONEOS_WIN_TIMEOUT:-25}"

while [ $# -gt 0 ]; do
    case "$1" in
        --stock)
            CROSVM_MODE="stock"
            shift
            ;;
        --custom)
            CROSVM_MODE="custom"
            shift
            ;;
        --pseudo-unprotected)
            PROTECT_FLAG="--protected-vm-pseudo-unprotected"
            shift
            ;;
        -h|--help)
            echo "Usage: windows/s25/probe-uefi.sh [--custom|--stock] [--pseudo-unprotected]"
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

if [ "${CROSVM_MODE}" = "custom" ]; then
    CROSVM_LOCAL="${REPO_ROOT}/out/windows/crosvm/crosvm-android-arm64"
    FD_LOCAL="${REPO_ROOT}/out/windows/edk2/edk2-gunyah-release-ecam.fd"
    SHELL_LOCAL="${REPO_ROOT}/out/windows/edk2/Shell-release-ecam.efi"
    CROSVM_DEV="${STAGE}/crosvm"
    [ -x "${CROSVM_LOCAL}" ] || { echo "ERROR: build crosvm first: bash windows/crosvm/build.sh --docker" >&2; exit 1; }
else
    CROSVM_LOCAL=""
    FD_LOCAL="${REPO_ROOT}/out/windows/edk2/edk2-gunyah-release-cam.fd"
    SHELL_LOCAL="${REPO_ROOT}/out/windows/edk2/Shell-release-cam.efi"
    CROSVM_DEV="/apex/com.android.virt/bin/crosvm"
fi

[ -f "${FD_LOCAL}" ] || { echo "ERROR: firmware not found: ${FD_LOCAL}" >&2; exit 1; }

DISK_LOCAL="${REPO_ROOT}/out/windows/edk2/probe-efi.img"
if [ -f "${SHELL_LOCAL}" ] && command -v sgdisk >/dev/null && command -v mkfs.vfat >/dev/null && command -v mmd >/dev/null && command -v mcopy >/dev/null; then
    echo "==> Creating 68 MiB GPT + FAT32 ESP UEFI probe disk with source-built Shell.efi..."
    rm -f "${DISK_LOCAL}"
    truncate -s 68M "${DISK_LOCAL}"
    sgdisk -Z "${DISK_LOCAL}" >/dev/null 2>&1 || true
    sgdisk -n 1:2048:133119 -t 1:EF00 -c 1:ESP "${DISK_LOCAL}" >/dev/null
    ESP_TMP="$(mktemp)"
    truncate -s 64M "${ESP_TMP}"
    mkfs.vfat -F 32 -n ONEOSWIN "${ESP_TMP}" >/dev/null
    mmd -i "${ESP_TMP}" ::/EFI ::/EFI/BOOT
    mcopy -i "${ESP_TMP}" "${SHELL_LOCAL}" ::/EFI/BOOT/BOOTAA64.EFI
    STARTUP_TMP="$(mktemp)"
    cat > "${STARTUP_TMP}" <<'NSH'
echo -off
echo "=== ONEOS WINDOWS UEFI PROBE ==="
ver
echo "=== MAP ==="
map -r
echo "=== PCI ==="
pci
echo "=== ACPI TABLES ==="
acpiview -l
echo "=== VIRTIO-BLK WRITE/READ TEST ==="
echo "ONEOS_GUNYAH_VIRTIO_RW_OK" > fs0:\probe.txt
type fs0:\probe.txt
echo "=== CLEAN ACPI/PSCI SHUTDOWN ==="
reset -s
NSH
    mcopy -i "${ESP_TMP}" "${STARTUP_TMP}" ::/startup.nsh
    dd if="${ESP_TMP}" of="${DISK_LOCAL}" bs=512 seek=2048 conv=notrunc status=none
    rm -f "${STARTUP_TMP}" "${ESP_TMP}"
else
    echo "==> Shell.efi or mtools not found; falling back to empty 64 MiB disk"
    truncate -s 64M "${DISK_LOCAL}"
fi

echo "==> Pushing firmware, probe disk$([ -n "${CROSVM_LOCAL}" ] && echo ', and custom crosvm') to ${STAGE}/"
adb shell su -c sh <<EOF
mkdir -p "${STAGE}"
chmod 0777 "${STAGE}"
EOF
if [ -n "${CROSVM_LOCAL}" ]; then
    adb push "${CROSVM_LOCAL}" "${STAGE}/crosvm"
fi
adb push "${FD_LOCAL}" "${STAGE}/edk2-gunyah.fd"
adb push "${DISK_LOCAL}" "${STAGE}/probe-efi.img"

echo "==> Booting edk2-gunyah (${CROSVM_MODE}, ${PROTECT_FLAG}) on S25 Gunyah (${CPUS} vCPUs, ${MEM_MB} MiB RAM)..."
adb shell su -c sh <<EOF
set -e
chmod +x "${STAGE}/crosvm" 2>/dev/null || true
ulimit -l unlimited
timeout "${TIMEOUT_S}" "${CROSVM_DEV}" run \
    --disable-sandbox \
    --hypervisor gunyah \
    ${PROTECT_FLAG} \
    --no-balloon \
    --mem "${MEM_MB}" \
    --swiotlb "${SWIOTLB_MB}" \
    --cpus "${CPUS}" \
    --serial type=stdout,hardware=serial,earlycon \
    --block "${STAGE}/probe-efi.img,lock=false" \
    "${STAGE}/edk2-gunyah.fd"
EOF
