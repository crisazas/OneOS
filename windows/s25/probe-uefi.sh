#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Safe isolated UEFI Shell + PCI/ACPI/VirtIO-blk R/W verification on Galaxy S25 (SM-S931B).
# Stages ONLY under /data/local/tmp/oneos-win (never touches /data/local/tmp/oneos).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

FD_LOCAL="${1:-${REPO_ROOT}/out/windows/edk2/edk2-gunyah-release-cam.fd}"
SHELL_LOCAL="${2:-${REPO_ROOT}/out/windows/edk2/Shell-release-cam.efi}"
STAGE="/data/local/tmp/oneos-win"
MEM_MB="${ONEOS_WIN_MEM:-4096}"
CPUS="${ONEOS_WIN_CPUS:-8}"
SWIOTLB_MB="${ONEOS_WIN_SWIOTLB:-64}"
TIMEOUT_S="${ONEOS_WIN_TIMEOUT:-25}"

if [ ! -f "${FD_LOCAL}" ]; then
    echo "ERROR: firmware not found: ${FD_LOCAL}" >&2
    echo "Build it first with: bash windows/edk2/build.sh --pci-mode cam --docker" >&2
    exit 1
fi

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

echo "==> Pushing firmware and probe disk to ${STAGE}/"
adb shell su -c sh <<EOF
mkdir -p "${STAGE}"
chmod 0777 "${STAGE}"
EOF
adb push "${FD_LOCAL}" "${STAGE}/edk2-gunyah.fd"
adb push "${DISK_LOCAL}" "${STAGE}/probe-efi.img"

echo "==> Booting edk2-gunyah on S25 Gunyah (${CPUS} vCPUs, ${MEM_MB} MiB RAM, timeout ${TIMEOUT_S}s)..."
adb shell su -c sh <<EOF
set -e
ulimit -l unlimited
timeout "${TIMEOUT_S}" /apex/com.android.virt/bin/crosvm run \
    --disable-sandbox \
    --hypervisor gunyah \
    --protected-vm-without-firmware \
    --no-balloon \
    --mem "${MEM_MB}" \
    --swiotlb "${SWIOTLB_MB}" \
    --cpus "${CPUS}" \
    --serial type=stdout,hardware=serial,earlycon \
    --block "${STAGE}/probe-efi.img,lock=false" \
    "${STAGE}/edk2-gunyah.fd"
EOF
