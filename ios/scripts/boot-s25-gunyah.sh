#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Stage and boot Native-EL1 XNU (iOS 27.0.1 / 24A446) on Samsung Galaxy S25 over Qualcomm Gunyah.
# Strictly isolated to /data/local/tmp/oneos-ios/ (never touches /data/local/tmp/oneos or oneos-win).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
STAGE="/data/local/tmp/oneos-ios"
MEM_MIB="${MEM_MIB:-0}"        # 0 = auto-fit inside gh_hugepage_reserve pool (dedicated + CMA)
MAX_MEM_MIB="${MAX_MEM_MIB:-6144}" # Default auto-fit ceiling: 6 GiB for iOS 27 (override with --mem)
VCPUS="${VCPUS:-4}"
# 1:1 Snapdragon 8 Elite (SM8750) vCPU pinning: guest E-cluster (0,1) -> Oryon 3.53 GHz (cpu2,3),
# guest P-cluster (2,3) -> Oryon Prime 4.47 GHz (cpu6,7); keeps cpu0,1,4,5 free for host v_gpu/blk/One UI.
CPU_AFFINITY="${CPU_AFFINITY:-0=2:1=3:2=6:3=7}"
# Split Gunyah SHIM guest RAM into 1 GiB parcels (<= 512 SG entries/parcel) so MEM_ACCEPT
# succeeds cleanly at 4-7.5 GiB without hitting Qualcomm RM's per-parcel SG-table limit (err 0x9).
DROIDVM_SHIM_PARCEL_MB="${DROIDVM_SHIM_PARCEL_MB:-1024}"
# Balanced drm2kgsl GPU/CPU boost knobs (prevent uclamp.min=1024 + PWR_MAX thrashing on Lock Screen/idle)
DRM2KGSL_VCPU_UCLAMP_MIN="${DRM2KGSL_VCPU_UCLAMP_MIN:-384}"
DRM2KGSL_PWR_CONSTRAINT_MIN_RATE="${DRM2KGSL_PWR_CONSTRAINT_MIN_RATE:-80}"
NCTX_PWR_CONSTRAINT="${NCTX_PWR_CONSTRAINT:-perc:60}"
STAGE_ONLY=0
ATTACH_IMAGES=1
ENABLE_GPU=1
ENABLE_AUDIO=0
SQUEEZE_ZRAM=0

while [ $# -gt 0 ]; do
    case "$1" in
        --mem) MEM_MIB="$2"; shift 2 ;;
        --max-mem) MAX_MEM_MIB="$2"; shift 2 ;;
        --cpus) VCPUS="$2"; shift 2 ;;
        --cpu-affinity) CPU_AFFINITY="$2"; shift 2 ;;
        --no-pin) CPU_AFFINITY=""; shift ;;
        --squeeze-zram) SQUEEZE_ZRAM=1; shift ;;
        --stage-only) STAGE_ONLY=1; shift ;;
        --with-images) ATTACH_IMAGES=1; shift ;;
        --no-images) ATTACH_IMAGES=0; shift ;;
        --gpu) ENABLE_GPU=1; shift ;;
        --no-gpu) ENABLE_GPU=0; shift ;;
        --audio) ENABLE_AUDIO=1; shift ;;
        *) echo "Usage: $0 [--mem MiB] [--max-mem 6144] [--cpus 4] [--cpu-affinity MAP|--no-pin] [--squeeze-zram] [--stage-only] [--no-images] [--gpu|--no-gpu] [--audio]" >&2; exit 2 ;;
    esac
done

CROSVM="${REPO_ROOT}/out/ios/crosvm/crosvm-android-arm64"
EDK2="${REPO_ROOT}/out/ios/edk2/edk2-gunyah-release-ecam.fd"
BOOT_DISK="${REPO_ROOT}/out/ios/efi/droidvm-disk.img"
MODS_DIR="${REPO_ROOT}/out/ios/host-mods/android15-6.6"
DRM_BIN="${REPO_ROOT}/out/ios/display/oneos-ios-drm"

for f in "${CROSVM}" "${EDK2}" "${BOOT_DISK}" \
         "${MODS_DIR}/gunyah-host-share-gki-6.6.ko" \
         "${MODS_DIR}/gh-unmovable-gki-6.6.ko" \
         "${MODS_DIR}/udmabuf-gki-6.6.ko"; do
    [ -f "$f" ] || { echo "ERROR: missing build artifact: $f" >&2; exit 1; }
done

echo "==> Checking ADB and root..."
adb shell 'su -c id' | grep -q 'uid=0' || { echo "ERROR: Diabl0w RAM temp-root is not active on S25." >&2; exit 1; }

echo "==> Staging boot disk and display binary to ${STAGE}..."
adb shell "mkdir -p ${STAGE}/mods ${STAGE}/logs"
adb push "${BOOT_DISK}" "${STAGE}/droidvm-disk.img" >/dev/null
[ -x "${DRM_BIN}" ] && adb push "${DRM_BIN}" "${STAGE}/oneos-ios-drm" >/dev/null && adb shell "chmod 755 ${STAGE}/oneos-ios-drm"

if [ "${STAGE_ONLY}" = "1" ]; then
    adb push "${CROSVM}" "${STAGE}/crosvm" >/dev/null
    adb push "${EDK2}" "${STAGE}/edk2-gunyah.fd" >/dev/null
    adb push "${MODS_DIR}/gunyah-host-share-gki-6.6.ko" "${STAGE}/mods/" >/dev/null
    adb push "${MODS_DIR}/gh-unmovable-gki-6.6.ko" "${STAGE}/mods/" >/dev/null
    adb push "${MODS_DIR}/udmabuf-gki-6.6.ko" "${STAGE}/mods/" >/dev/null
    adb shell "chmod 755 ${STAGE}/crosvm"
    echo "==> Stage complete (--stage-only)."
    exit 0
fi

echo "==> Stopping any previous Gunyah VM cleanly..."
adb shell "su -c '
if [ -S ${STAGE}/crosvm.sock ]; then
    ${STAGE}/crosvm stop ${STAGE}/crosvm.sock >/dev/null 2>&1 || true
    sleep 2
fi
if [ -f ${STAGE}/crosvm.pid ]; then
    OLD=\$(cat ${STAGE}/crosvm.pid 2>/dev/null || true)
    [ -n \"\$OLD\" ] && kill -TERM \"\$OLD\" 2>/dev/null || true
    sleep 1
fi
'"

echo "==> Loading Gunyah GKI 6.6 host modules & hugepage pool safely..."
POOL_AVAIL="$(adb shell "su -c '
set -e
if [ ! -e /sys/module/gh_hugepage_reserve ]; then
    rm -f /data/adb/modules/gh-hugepage-reserve/disable /data/adb/modules/gh-hugepage-reserve/crash /data/adb/modules/gh-hugepage-reserve/stamp
    sh /data/adb/modules/gh-hugepage-reserve/post-fs-data.sh >/dev/null 2>&1 || true
    rm -f /data/adb/modules/gh-hugepage-reserve/stamp
fi
lsmod | grep -q gunyah_host_share || insmod ${STAGE}/mods/gunyah-host-share-gki-6.6.ko
lsmod | grep -q gh_unmovable      || insmod ${STAGE}/mods/gh-unmovable-gki-6.6.ko
lsmod | grep -q udmabuf           || insmod ${STAGE}/mods/udmabuf-gki-6.6.ko
if [ \"${SQUEEZE_ZRAM}\" = \"1\" ]; then
    echo 180 > /proc/sys/vm/swappiness 2>/dev/null || true
    am kill-all 2>/dev/null || true
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
    echo 1 > /sys/module/gh_hugepage_reserve/parameters/manual_refill 2>/dev/null || true
    sleep 2
fi
# Use max(pool_avail, pool_avail_cma_able) so dedicated pool is used even when CMA reservoir is inactive
A1=\$(cat /sys/module/gh_hugepage_reserve/parameters/pool_avail 2>/dev/null || echo 0)
A2=\$(cat /sys/module/gh_hugepage_reserve/parameters/pool_avail_cma_able 2>/dev/null || echo 0)
AVAIL=\$A1
[ \"\$A2\" -gt \"\$A1\" ] 2>/dev/null && AVAIL=\$A2
echo \"\$AVAIL\"
'" | tr -d '\r\n ')"

POOL_MIB=$(( POOL_AVAIL * 2 ))
if [ "${MEM_MIB}" = "0" ]; then
    # Reserve 96 MiB headroom for pre-alloc drm-host-mb + alignment so MEM_ACCEPT stays 100% in 2 MiB hugepages
    MEM_MIB=$(( ((POOL_MIB - 96) / 64) * 64 ))
    [ "${MEM_MIB}" -gt "${MAX_MEM_MIB}" ] && MEM_MIB="${MAX_MEM_MIB}"
    if [ "${MEM_MIB}" -lt 2048 ]; then
        if [ "${POOL_MIB}" -ge 1024 ]; then
            echo "    WARNING: hugepage pool is low (${POOL_MIB} MiB); clamping to 1664 MiB to avoid Gunyah MEM_ACCEPT err=0x9 (reboot/Soft Restart refreshes full pool)." >&2
            MEM_MIB=1664
        else
            MEM_MIB=2048
        fi
    fi
fi
echo "    pool_avail_cma_able=${POOL_AVAIL} (${POOL_MIB} MiB) -> VM --mem ${MEM_MIB} MiB"

EXTRA_ARGS=""
if [ "${ATTACH_IMAGES}" = "1" ]; then
    EXTRA_ARGS="${EXTRA_ARGS} \
        --virtio-mmio-block ${STAGE}/os.img,ro=true \
        --virtio-mmio-block ${STAGE}/systemos.img,ro=true \
        --virtio-mmio-block ${STAGE}/app.img,ro=true \
        --virtio-mmio-block ${STAGE}/data.img,ro=false \
        --virtio-mmio-block ${STAGE}/data.seed,ro=true"
fi
if [ "${ENABLE_GPU}" = "1" ]; then
    EXTRA_ARGS="${EXTRA_ARGS} \
        --virtio-mmio-edge-irq \
        --simplefb width=1080,height=2340 \
        --virtio-mmio-gpu \
        --gpu backend=virglrenderer,context-types=drm,udmabuf=true,displays=[[mode=windowed[1080,2340]]] \
        --pre-alloc drm-host-mb=8 \
        --virtio-mmio-input \
        --vnc-server port=5900,screen=gpu-0"
else
    EXTRA_ARGS="${EXTRA_ARGS} \
        --virtio-mmio-edge-irq \
        --simplefb width=1080,height=2340 \
        --virtio-mmio-input \
        --vnc-server port=5900,screen=simplefb"
fi
if [ "${ENABLE_AUDIO}" = "1" ]; then
    EXTRA_ARGS="${EXTRA_ARGS} --virtio-mmio-snd --virtio-snd backend=aaudio"
fi
if [ -n "${CPU_AFFINITY}" ] && [ "${VCPUS}" = "4" ]; then
    EXTRA_ARGS="${EXTRA_ARGS} --cpu-affinity ${CPU_AFFINITY}"
fi

echo "==> Launching Native-EL1 XNU on S25 Gunyah (mem=${MEM_MIB} MiB, cpus=${VCPUS} EEPP, affinity=${CPU_AFFINITY:-auto}, gpu=${ENABLE_GPU})..."
adb shell "su -c '
[ -f ${STAGE}/data.img ] || truncate -s 16G ${STAGE}/data.img
rm -f ${STAGE}/logs/console.log ${STAGE}/logs/sbsa.log ${STAGE}/logs/crosvm.log ${STAGE}/crosvm.sock
echo ${MEM_MIB} > ${STAGE}/last_mem
DROIDVM_SHIM_PARCEL_MB=${DROIDVM_SHIM_PARCEL_MB} \
DRM2KGSL_VCPU_UCLAMP_MIN=${DRM2KGSL_VCPU_UCLAMP_MIN} \
DRM2KGSL_PWR_CONSTRAINT_MIN_RATE=${DRM2KGSL_PWR_CONSTRAINT_MIN_RATE} \
NCTX_PWR_CONSTRAINT=${NCTX_PWR_CONSTRAINT} \
${STAGE}/crosvm run \
    --hypervisor gunyah \
    --disable-sandbox \
    --protected-vm-pseudo-unprotected \
    --prepare-lend-mthp-mode chunked \
    --mem ${MEM_MIB} \
    --cpus ${VCPUS} \
    --cpu-capacity 0=512,1=512,2=1024,3=1024 \
    --cpu-cluster 0,1 \
    --cpu-cluster 2,3 \
    --bios ${STAGE}/edk2-gunyah.fd \
    --block path=${STAGE}/droidvm-disk.img,ro=true \
    ${EXTRA_ARGS} \
    --dump-device-tree-blob ${STAGE}/logs/guest-fdt.dtb \
    --serial type=file,path=${STAGE}/logs/console.log,hardware=serial,num=1,console=true \
    --serial type=file,path=${STAGE}/logs/sbsa.log,hardware=sbsa,num=1 \
    --socket ${STAGE}/crosvm.sock \
    > ${STAGE}/logs/crosvm.log 2>&1 &
echo \$! > ${STAGE}/crosvm.pid
sleep 2
ps -p \$(cat ${STAGE}/crosvm.pid) -o pid,args || cat ${STAGE}/logs/crosvm.log
'"
