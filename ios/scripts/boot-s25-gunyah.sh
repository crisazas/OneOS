#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Stage and boot Native-EL1 XNU (iOS 27.0.1 / 24A446) on Samsung Galaxy S25 over Qualcomm Gunyah.
# Strictly isolated to /data/local/tmp/oneos-ios/ (never touches /data/local/tmp/oneos or oneos-win).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
STAGE="/data/local/tmp/oneos-ios"
MEM_MIB="${MEM_MIB:-4096}"
VCPUS="${VCPUS:-4}"
STAGE_ONLY=0
ATTACH_IMAGES=0

while [ $# -gt 0 ]; do
    case "$1" in
        --mem) MEM_MIB="$2"; shift 2 ;;
        --cpus) VCPUS="$2"; shift 2 ;;
        --stage-only) STAGE_ONLY=1; shift ;;
        --with-images) ATTACH_IMAGES=1; shift ;;
        *) echo "Usage: $0 [--mem 4096] [--cpus 4] [--stage-only] [--with-images]" >&2; exit 2 ;;
    esac
done

CROSVM="${REPO_ROOT}/out/ios/crosvm/crosvm-android-arm64"
EDK2="${REPO_ROOT}/out/ios/edk2/edk2-gunyah-release-ecam.fd"
BOOT_DISK="${REPO_ROOT}/out/ios/efi/droidvm-disk.img"
MODS_DIR="${REPO_ROOT}/out/ios/host-mods/android15-6.6"
IMG_DIR="${REPO_ROOT}/out/ios/src/OneiOS/out/image-gunyah/24A446"

for f in "${CROSVM}" "${EDK2}" "${BOOT_DISK}" \
         "${MODS_DIR}/gunyah-host-share-gki-6.6.ko" \
         "${MODS_DIR}/gh-unmovable-gki-6.6.ko" \
         "${MODS_DIR}/udmabuf-gki-6.6.ko"; do
    [ -f "$f" ] || { echo "ERROR: missing build artifact: $f" >&2; exit 1; }
done

echo "==> Checking ADB and root..."
adb shell 'su -c id' | grep -q 'uid=0' || { echo "ERROR: Diabl0w RAM temp-root is not active on S25." >&2; exit 1; }

echo "==> Staging isolated artifacts to ${STAGE}..."
adb shell "mkdir -p ${STAGE}/mods ${STAGE}/logs"
adb push "${CROSVM}" "${STAGE}/crosvm"
adb push "${EDK2}" "${STAGE}/edk2-gunyah.fd"
adb push "${BOOT_DISK}" "${STAGE}/droidvm-disk.img"
adb push "${MODS_DIR}/gunyah-host-share-gki-6.6.ko" "${STAGE}/mods/"
adb push "${MODS_DIR}/gh-unmovable-gki-6.6.ko" "${STAGE}/mods/"
adb push "${MODS_DIR}/udmabuf-gki-6.6.ko" "${STAGE}/mods/"
adb shell "chmod 755 ${STAGE}/crosvm"

if [ "${ATTACH_IMAGES}" = "1" ]; then
    echo "==> Pushing iOS 27.0.1 OS/SystemOS images (15.5 GB)..."
    adb push "${IMG_DIR}/os.img" "${STAGE}/os.img"
    adb push "${IMG_DIR}/systemos.img" "${STAGE}/systemos.img"
fi

if [ "${STAGE_ONLY}" = "1" ]; then
    echo "==> Stage complete (--stage-only)."
    exit 0
fi

echo "==> Loading Gunyah GKI 6.6 host modules & 2 MiB hugepage pool safely..."
adb shell "su -c '
set -e
if [ ! -e /sys/module/gh_hugepage_reserve ]; then
    sh /data/adb/modules/gh-hugepage-reserve/post-fs-data.sh
fi
lsmod | grep -q gunyah_host_share || insmod ${STAGE}/mods/gunyah-host-share-gki-6.6.ko
lsmod | grep -q gh_unmovable      || insmod ${STAGE}/mods/gh-unmovable-gki-6.6.ko
[ -e /dev/udmabuf ] || lsmod | grep -q udmabuf || insmod ${STAGE}/mods/udmabuf-gki-6.6.ko
ls -l /dev/gunyah /dev/gunyah_share /dev/gh_unmovable /dev/udmabuf 2>&1 || true
cat /sys/kernel/mm/hugepages/hugepages-2048kB/free_hugepages 2>/dev/null || true
'"

EXTRA_BLOCKS=""
if [ "${ATTACH_IMAGES}" = "1" ]; then
    EXTRA_BLOCKS="--virtio-mmio-block ${STAGE}/os.img,ro=true --virtio-mmio-block ${STAGE}/systemos.img,ro=true"
fi

echo "==> Launching Native-EL1 XNU on S25 Gunyah (mem=${MEM_MIB} MiB, cpus=${VCPUS})..."
adb shell "su -c '
rm -f ${STAGE}/logs/console.log ${STAGE}/logs/sbsa.log ${STAGE}/logs/crosvm.log ${STAGE}/crosvm.sock
${STAGE}/crosvm run \
    --hypervisor gunyah \
    --disable-sandbox \
    --protected-vm-pseudo-unprotected \
    --prepare-lend-mthp-mode chunked \
    --mem ${MEM_MIB} \
    --cpus ${VCPUS} \
    --bios ${STAGE}/edk2-gunyah.fd \
    --block path=${STAGE}/droidvm-disk.img,ro=true \
    ${EXTRA_BLOCKS} \
    --dump-device-tree-blob ${STAGE}/logs/guest-fdt.dtb \
    --serial type=file,path=${STAGE}/logs/console.log,hardware=serial,num=1,console=true \
    --serial type=file,path=${STAGE}/logs/sbsa.log,hardware=sbsa,num=1 \
    --socket ${STAGE}/crosvm.sock \
    > ${STAGE}/logs/crosvm.log 2>&1 &
echo \$! > ${STAGE}/crosvm.pid
sleep 2
ps -p \$(cat ${STAGE}/crosvm.pid) -o pid,args || cat ${STAGE}/logs/crosvm.log
'"
