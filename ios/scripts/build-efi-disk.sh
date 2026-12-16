#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Pack 320 MiB FAT32 UEFI boot disk (out/ios/efi/droidvm-disk.img) for Native-EL1 XNU on Gunyah.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

if [ "${1:-}" = "--docker" ]; then
    IMAGE="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
    docker build -t "${IMAGE}" -f "${REPO_ROOT}/ios/docker/Dockerfile" "${REPO_ROOT}/ios/docker"
    exec docker run --rm \
        -u "$(id -u):$(id -g)" \
        -v "${REPO_ROOT}:/workspace" \
        -w /workspace \
        "${IMAGE}" \
        bash ios/scripts/build-efi-disk.sh
fi

EFI_DIR="${REPO_ROOT}/out/ios/efi"
KC="${REPO_ROOT}/out/ios/src/OneiOS/out/kernel-native-vm/24A446/kernel.kc"
VROOT="${REPO_ROOT}/out/ios/verified-root/root-policies.bin"
UNIXNU_EFI="${EFI_DIR}/build/Build/Out/AARCH64-RELEASE/UniXNU.efi"
DARWIN_EFI="${EFI_DIR}/build/Build/Out/AARCH64-RELEASE/DarwinBoot.efi"
ADT="${EFI_DIR}/kernel.kc.adt"
TC="${EFI_DIR}/kernel.kc.trustcache"
TOML="${REPO_ROOT}/ios/efi/unixnu.toml"
[ -f "${TOML}" ] || TOML="${EFI_DIR}/unixnu.toml"
DISK="${EFI_DIR}/droidvm-disk.img"

for f in "${KC}" "${VROOT}" "${UNIXNU_EFI}" "${DARWIN_EFI}" "${ADT}" "${TC}" "${TOML}"; do
    [ -f "$f" ] || { echo "ERROR: missing $f" >&2; exit 1; }
done

DISK_TMP="${DISK}.tmp"
trap 'rm -f "${DISK_TMP}"' EXIT
rm -f "${DISK_TMP}"
truncate -s 320M "${DISK_TMP}"
mkfs.vfat -F 32 -n UNIXNU "${DISK_TMP}" >/dev/null
mmd -i "${DISK_TMP}" ::/EFI ::/EFI/BOOT ::/EFI/UniXNU ::/EFI/UniXNU/Payloads
mcopy -i "${DISK_TMP}" "${UNIXNU_EFI}" ::/EFI/BOOT/BOOTAA64.EFI
mcopy -i "${DISK_TMP}" "${TOML}" ::/EFI/UniXNU/unixnu.toml
mcopy -i "${DISK_TMP}" "${DARWIN_EFI}" ::/EFI/UniXNU/Payloads/DarwinBoot.efi
mcopy -i "${DISK_TMP}" "${KC}" ::/EFI/UniXNU/Payloads/kernel.kc
mcopy -i "${DISK_TMP}" "${ADT}" ::/EFI/UniXNU/Payloads/kernel.kc.adt
mcopy -i "${DISK_TMP}" "${TC}" ::/EFI/UniXNU/Payloads/kernel.kc.trustcache
mcopy -i "${DISK_TMP}" "${VROOT}" ::/EFI/UniXNU/Payloads/kernel.kc.vroot
GPUADDON="${EFI_DIR}/kernel.kc.gpuaddon"
if [ -f "${GPUADDON}" ]; then
    mcopy -i "${DISK_TMP}" "${GPUADDON}" ::/EFI/UniXNU/Payloads/kernel.kc.gpuaddon
fi
mv -f "${DISK_TMP}" "${DISK}"
mdir -i "${DISK}" ::/EFI/UniXNU/Payloads
ls -lh "${DISK}"
