#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# OneOS iOS — Zero-Copy Direct KMS (Qualcomm SDE 120 Hz + Adreno 830 DMA-BUF + Native evdev Touch)
# for Samsung Galaxy S25 (SM-S931B, SM8750, GKI 6.6).
#
# Eliminates VNC, TCP, and all CPU frame copies:
#   - crosvm --kms-display card=/dev/dri/card0,screen=gpu-0,takeover=external,planes=single
#   - udmabuf-gki-6.6.ko msm_prime=1 (kCFI-verified Qualcomm mem_buf export for PRIME zero-copy scanout)
#   - crosvm --virtio-mmio-input --input evdev[path=/dev/input/eventX] (direct sec_touchscreen multitouch)
#   - oneos-ios-drm --kms-sentinel holds /data/local/tmp/crosvm-kms.lock and restores One UI in <1s
#     on Vol+ + Vol- (1.5 s) or VM exit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
STAGE="/data/local/tmp/oneos-ios"

MODE="${ONEOS_IOS_SWITCH_MODE:-full}"   # fast | freeze | full
MEM_MIB="${MEM_MIB:-0}"                 # 0 = auto-fit up to MAX_MEM_MIB
MAX_MEM_MIB="${MAX_MEM_MIB:-9216}"      # up to 9.0 GiB ceiling
PARCEL_MB="${PARCEL_MB:-512}"           # 512 MiB Gunyah SHIM parcels (2x SG-entry budget vs 1024)
COALESCE_MB="${COALESCE_MB:-1024}"      # max extra MiB above 2 MiB pool via 512 MiB coalesced parcels
HOST_RESERVE_MB="${HOST_RESERVE_MB:-1792}" # min non-CMA host RAM kept free after harvest (protects Adreno KGSL + msm_vidc DMA-heap + Samsung rbincache + Wi-Fi)
VCPUS="${VCPUS:-8}"                     # 8 (4E+4P full SM8750) | 6 (3E+3P) | 4 (2E+2P)
CPU_AFFINITY="${CPU_AFFINITY:-auto}"
THERMAL="${THERMAL:-auto}"              # auto (100% + virt-cpufreq CLPC) | cool | max
PLANES="${KMS_PLANES:-single}"          # single (1080x2340 panel) | split (QHD+)
GUEST_WIDTH="${GUEST_WIDTH:-1179}"      # 1179x2556 @3x (393x852 pt, subtype 2556) hardware-scaled zero-copy onto 1080x2340 SDE panel
GUEST_HEIGHT="${GUEST_HEIGHT:-2556}"
ENABLE_AUDIO="${ENABLE_AUDIO:-1}"       # direct HAL-free libagm.so speaker/mic bridge (zero audioserver/audio-hal-aidl)
ENABLE_MEDIA="${ENABLE_MEDIA:-1}"       # direct HAL-free /dev/video32+/dev/video33 msm_vidc hardware video decode+encode (zero mediacodec HALs)
MEDIA_POOL_MB="${MEDIA_POOL_MB:-96}"    # pre-shared media_host pool (MiB, carved from --mem; 96 MiB handles 4K or 3x 1080p)
ENABLE_CAMERA=0
ENABLE_WIFI="${ENABLE_WIFI:-1}"         # direct wlan0 Wi-Fi bridge (AF_PACKET + nl80211 + wpa_supplicant -> virtio-mmio-net -> iOS en0)
WIFI_IFACE="${WIFI_IFACE:-wlan0}"
WIFI_TAP="${WIFI_TAP:-oneos0}"
DIRECT_IO="${DIRECT_IO:-0}"             # O_DIRECT on APFS images (0=buffered + post-boot page-cache drop; Android f2fs O_DIRECT rejects unaligned XNU DMA iov_base)
RETURN_MODE="${RETURN_MODE:-reboot}" # reboot (clean full reboot to One UI) | soft-reboot (ksud soft-reboot) | fast (in-place HAL/zygote restart)
DISABLE_ZRAM=1                          # swapoff+reset zram0 during harvest, then 10 GiB RAM-only zram0 for crosvm Phase 2
TEMP_ZRAM_BYTES="${TEMP_ZRAM_BYTES:-10737418240}" # 10 GiB RAM-only zram0 (works with RAM Plus ON or OFF)
PUSH=1
DETACH=1
STAGE_ONLY=0
RESTART_IOS=0

usage() {
    cat <<'EOF'
Usage: ios/scripts/oneos-ios-kms.sh [options]

Options:
  --mode fast|freeze|full   One UI handling (default: full = stops zygote/system_server + softdog)
  --fast | --freeze | --full
  --mem MiB                 Explicit guest RAM in MiB (default: auto up to MAX_MEM_MIB)
  --max-mem MiB             Auto-fit RAM ceiling in MiB (default: 9216 = 9.0 GiB)
  --parcel-mb MiB           Gunyah SHIM parcel size in MiB (default: 512)
  --coalesce-mb MiB         Max extra MiB above 2 MiB pool via coalesced parcels (default: 1024; 0 = 100% 2 MiB)
  --host-reserve-mb MiB     Min non-CMA host RAM kept free for Adreno KGSL/msm_vidc & kernel (default: 1792)
  --cpus 4|6|8              vCPU count (default: 8 = 4E + 4P Oryon with Prime cores first)
  --thermal auto|cool|max   CPU/GPU profile (default: auto = 100% clocks + XNU CLPC virt-cpufreq)
  --planes single|split     SDE KMS plane mode (default: single for 1080x2340)
  --guest-res WxH           Guest canvas resolution (default: 1179x2556 @3x, SDE hardware-scaled to 1080x2340)
  --audio                   Enable HAL-free virtio-mmio-snd via direct libagm.so (default; zero Android audio HALs)
  --no-audio                Disable virtio-mmio-snd audio bridge
  --media                   Enable HAL-free virtio-mmio-media hardware video decode/encode via msm_vidc (default; zero Android media HALs)
  --no-media                Disable virtio-mmio-media hardware video decode/encode
  --media-pool-mb MiB       Pre-shared media_host pool in MiB (default: 96)
  --camera                  Keep vendor camera HAL running (default: stopped while iOS runs)
  --wifi                    Enable native iOS Wi-Fi (en0 via oneos-wifi-bridge + virtio-mmio-net; default)
  --no-wifi                 Disable native iOS Wi-Fi bridge
  --direct                  Enable O_DIRECT on 4 KiB APFS images (experimental; f2fs rejects unaligned DMA)
  --no-direct               Disable O_DIRECT on guest disk images (default)
  --return-mode reboot|soft-reboot|fast  How to return to One UI (default: reboot)
  --keep-zram               Do not touch zram0 during full-mode RAM harvest
  --no-push                 Skip pushing crosvm/udmabuf/sentinel/boot disk
  --stage-only              Push/generate on-device run-kms.sh without launching
  --restart-ios             Fast in-place iOS VM restart (skips One UI reboot & RAM re-harvest; preserves root)
  --foreground              Keep attached to adb instead of detaching on-device
  -h, --help                Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mode)       MODE="$2"; shift 2 ;;
        --fast)       MODE="fast"; shift ;;
        --freeze)     MODE="freeze"; shift ;;
        --full)       MODE="full"; shift ;;
        --mem)        MEM_MIB="$2"; shift 2 ;;
        --max-mem)    MAX_MEM_MIB="$2"; shift 2 ;;
        --parcel-mb)  PARCEL_MB="$2"; shift 2 ;;
        --coalesce-mb) COALESCE_MB="$2"; shift 2 ;;
        --host-reserve-mb) HOST_RESERVE_MB="$2"; shift 2 ;;
        --cpus)       VCPUS="$2"; shift 2 ;;
        --thermal)    THERMAL="$2"; shift 2 ;;
        --planes)     PLANES="$2"; shift 2 ;;
        --guest-res)  GUEST_WIDTH="${2%x*}"; GUEST_HEIGHT="${2#*x}"; shift 2 ;;
        --audio)      ENABLE_AUDIO=1; shift ;;
        --no-audio)   ENABLE_AUDIO=0; shift ;;
        --media)      ENABLE_MEDIA=1; shift ;;
        --no-media)   ENABLE_MEDIA=0; shift ;;
        --media-pool-mb) MEDIA_POOL_MB="$2"; shift 2 ;;
        --camera)     ENABLE_CAMERA=1; shift ;;
        --wifi)       ENABLE_WIFI=1; shift ;;
        --no-wifi)    ENABLE_WIFI=0; shift ;;
        --direct)     DIRECT_IO=1; shift ;;
        --no-direct)  DIRECT_IO=0; shift ;;
        --return-mode) RETURN_MODE="$2"; shift 2 ;;
        --keep-zram)  DISABLE_ZRAM=0; shift ;;
        --no-push)    PUSH=0; shift ;;
        --stage-only) STAGE_ONLY=1; shift ;;
        --restart-ios) RESTART_IOS=1; shift ;;
        --foreground) DETACH=0; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "ERROR: unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "${THERMAL}" in
    auto)
        # 0005+0006 clock hold (95 ms = 11+ frames @120Hz, expires before 2-9 Hz cursor blinks)
        # + 0014 burst-gated vCPU uclamp follow active animations and drop to 0 at idle.
        # Keep NCTX_PWR_CONSTRAINT=0 and DRM2KGSL_PWR_MIN_RATE=12 (BURST=2 covers gesture start,
        # sustained >=12 fps animations incl. heavy Safari/Shortcuts blurs stay boosted without toggling, sparse idle frames stay on governor).
        # Sustainable SM8750 sweet-spot clocks: 832 MHz Adreno 830 renders iOS UI in ~1.8 ms
        # while cutting peak SoC power ~45% vs 4.47 GHz / 1200 MHz (use --thermal max for peak).
        NCTX_PWR_CONSTRAINT=0
        NCTX_PWR_ENTER=200
        NCTX_PWR_HOLD_MS=95
        DRM2KGSL_PWR_MIN_RATE=12
        DRM2KGSL_UCLAMP_MIN=768
        CPU_L0_P0=2918400; CPU_L0_P6=3840000; GPU_L0_MHZ=832
        CPU_L1_P0=2745600; CPU_L1_P6=3513600; GPU_L1_MHZ=734
        CPU_L2_P0=2227200; CPU_L2_P6=2841600; GPU_L2_MHZ=607
        CPU_L3_P0=1785600; CPU_L3_P6=2246400; GPU_L3_MHZ=443
        BATT_L1_MC=41500; BATT_L2_MC=44500; BATT_L3_MC=46500; BATT_SHUTDOWN_MC=48500
        ;;
    cool)
        NCTX_PWR_CONSTRAINT=0
        NCTX_PWR_ENTER=350
        NCTX_PWR_HOLD_MS=95
        DRM2KGSL_PWR_MIN_RATE=150
        DRM2KGSL_UCLAMP_MIN=256
        CPU_L0_P0=2745600; CPU_L0_P6=3283200; GPU_L0_MHZ=832
        CPU_L1_P0=2400000; CPU_L1_P6=2841600; GPU_L1_MHZ=607
        CPU_L2_P0=1996800; CPU_L2_P6=2438400; GPU_L2_MHZ=443
        CPU_L3_P0=1555200; CPU_L3_P6=1958400; GPU_L3_MHZ=389
        BATT_L1_MC=41000; BATT_L2_MC=44000; BATT_L3_MC=46000; BATT_SHUTDOWN_MC=48000
        ;;
    max)
        NCTX_PWR_CONSTRAINT=0
        NCTX_PWR_ENTER=130
        NCTX_PWR_HOLD_MS=150
        DRM2KGSL_PWR_MIN_RATE=0
        DRM2KGSL_UCLAMP_MIN=1024
        CPU_L0_P0=3532800; CPU_L0_P6=4473600; GPU_L0_MHZ=1200
        CPU_L1_P0=3321600; CPU_L1_P6=4089600; GPU_L1_MHZ=1050
        CPU_L2_P0=2918400; CPU_L2_P6=3513600; GPU_L2_MHZ=832
        CPU_L3_P0=1996800; CPU_L3_P6=2438400; GPU_L3_MHZ=525
        BATT_L1_MC=46000; BATT_L2_MC=48000; BATT_L3_MC=49500; BATT_SHUTDOWN_MC=51000
        ;;
    *) echo "ERROR: invalid --thermal '${THERMAL}' (expected auto|cool|max)" >&2; exit 2 ;;
esac

case "${VCPUS}" in
    8)
        # SM8750 has 8 full Oryon cores (6x 3.53 GHz + 2x 4.47 GHz Prime, zero weak little cores).
        # DroidVMCpufreq places DEFAULT/USER_INITIATED (app launches, dyld, XPC, shader compile) on
        # E-cluster and UI/backboardd on P-cluster: 4E (cpu0..3) + 4P (Prime cpu6,7 FIRST + cpu4,5)
        # doubles app-launch parallelism while keeping both 4.47 GHz Prime cores leading P-cluster.
        CPU_CAP="0=512,1=512,2=512,3=512,4=1024,5=1024,6=1024,7=1024"
        CPU_CLUSTERS="--cpu-cluster 0,1,2,3 --cpu-cluster 4,5,6,7"
        [ "${CPU_AFFINITY}" = "auto" ] && CPU_AFFINITY="0=0:1=1:2=2:3=3:4=6:5=7:6=4:7=5"
        ;;
    6)
        CPU_CAP="0=512,1=512,2=512,3=1024,4=1024,5=1024"
        CPU_CLUSTERS="--cpu-cluster 0,1,2 --cpu-cluster 3,4,5"
        [ "${CPU_AFFINITY}" = "auto" ] && CPU_AFFINITY="0=0:1=1:2=2:3=6:4=7:5=4"
        ;;
    4)
        CPU_CAP="0=512,1=512,2=1024,3=1024"
        CPU_CLUSTERS="--cpu-cluster 0,1 --cpu-cluster 2,3"
        [ "${CPU_AFFINITY}" = "auto" ] && CPU_AFFINITY="0=2:1=3:2=6:3=7"
        ;;
    *) echo "ERROR: --cpus must be 4, 6, or 8 (got '${VCPUS}')" >&2; exit 2 ;;
esac

CROSVM="${REPO_ROOT}/out/ios/crosvm/crosvm-android-arm64"
EDK2="${REPO_ROOT}/out/ios/edk2/edk2-gunyah-release-ecam.fd"
BOOT_DISK="${REPO_ROOT}/out/ios/efi/droidvm-disk.img"
MODS_DIR="${REPO_ROOT}/out/ios/host-mods/android15-6.6"
SENTINEL_BIN="${REPO_ROOT}/out/ios/display/oneos-ios-drm"
WIFI_BRIDGE_BIN="${REPO_ROOT}/out/ios/net/oneos-wifi-bridge"
HW_BRIDGE_BIN="${REPO_ROOT}/out/ios/hw/oneos-hw-bridge"
HW_BUTTONS_CFG="${REPO_ROOT}/ios/hw/buttons-input.json"
HW_MOTION_CFG="${REPO_ROOT}/ios/hw/motion-input.json"

echo "==> Checking ADB and root..."
adb shell 'su -c id' | grep -q 'uid=0' || { echo "ERROR: root not active on S25." >&2; exit 1; }

if [ "${PUSH}" = "1" ]; then
    for f in "${CROSVM}" "${BOOT_DISK}" "${SENTINEL_BIN}" "${MODS_DIR}/udmabuf-gki-6.6.ko"; do
        [ -f "$f" ] || { echo "ERROR: missing build artifact: $f" >&2; exit 1; }
    done
    echo "==> Staging zero-copy KMS stack (crosvm, udmabuf msm_prime, sentinel, wifi/hw bridges, boot disk)..."
    adb shell "mkdir -p ${STAGE}/mods ${STAGE}/logs"
    adb push "${CROSVM}" "${STAGE}/crosvm.new" >/dev/null
    adb push "${SENTINEL_BIN}" "${STAGE}/oneos-ios-drm.new" >/dev/null
    if [ -f "${WIFI_BRIDGE_BIN}" ]; then
        adb push "${WIFI_BRIDGE_BIN}" "${STAGE}/oneos-wifi-bridge.new" >/dev/null
        adb shell "su -c 'chmod 755 ${STAGE}/oneos-wifi-bridge.new && mv -f ${STAGE}/oneos-wifi-bridge.new ${STAGE}/oneos-wifi-bridge'"
    fi
    if [ -f "${HW_BRIDGE_BIN}" ]; then
        adb push "${HW_BRIDGE_BIN}" "${STAGE}/oneos-hw-bridge.new" >/dev/null
        adb shell "su -c 'chmod 755 ${STAGE}/oneos-hw-bridge.new && mv -f ${STAGE}/oneos-hw-bridge.new ${STAGE}/oneos-hw-bridge'"
    fi
    if [ -f "${HW_BUTTONS_CFG}" ]; then
        adb push "${HW_BUTTONS_CFG}" "${STAGE}/buttons-input.json" >/dev/null
    fi
    if [ -f "${HW_MOTION_CFG}" ]; then
        adb push "${HW_MOTION_CFG}" "${STAGE}/motion-input.json" >/dev/null
    fi
    adb push "${MODS_DIR}/udmabuf-gki-6.6.ko" "${STAGE}/mods/udmabuf-gki-6.6.ko" >/dev/null
    adb push "${BOOT_DISK}" "${STAGE}/droidvm-disk.img.new" >/dev/null
    [ -f "${EDK2}" ] && adb push "${EDK2}" "${STAGE}/edk2-gunyah.fd.new" >/dev/null
    adb shell "su -c 'chmod 755 ${STAGE}/crosvm.new ${STAGE}/oneos-ios-drm.new && mv -f ${STAGE}/crosvm.new ${STAGE}/crosvm && mv -f ${STAGE}/oneos-ios-drm.new ${STAGE}/oneos-ios-drm && mv -f ${STAGE}/droidvm-disk.img.new ${STAGE}/droidvm-disk.img && { [ ! -f ${STAGE}/edk2-gunyah.fd.new ] || mv -f ${STAGE}/edk2-gunyah.fd.new ${STAGE}/edk2-gunyah.fd; }'"
fi

SESSION_SCRIPT="$(mktemp)"
trap 'rm -f "${SESSION_SCRIPT}"' EXIT
cat > "${SESSION_SCRIPT}" <<EOF
#!/system/bin/sh
set -e
export PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/sbin:\${PATH}"
STAGE="${STAGE}"
SWITCH_MODE="${MODE}"
MEM_MIB="${MEM_MIB}"
MAX_MEM_MIB="${MAX_MEM_MIB}"
PARCEL_MB="${PARCEL_MB}"
COALESCE_MB="${COALESCE_MB}"
HOST_RESERVE_MB="${HOST_RESERVE_MB}"
VCPUS="${VCPUS}"
CPU_CAP="${CPU_CAP}"
CPU_CLUSTERS="${CPU_CLUSTERS}"
CPU_AFFINITY="${CPU_AFFINITY}"
THERMAL="${THERMAL}"
NCTX_PWR_CONSTRAINT="${NCTX_PWR_CONSTRAINT}"
NCTX_PWR_ENTER="${NCTX_PWR_ENTER}"
NCTX_PWR_HOLD_MS="${NCTX_PWR_HOLD_MS}"
DRM2KGSL_PWR_MIN_RATE="${DRM2KGSL_PWR_MIN_RATE}"
DRM2KGSL_UCLAMP_MIN="${DRM2KGSL_UCLAMP_MIN}"
CPU_L0_P0="${CPU_L0_P0}"
CPU_L0_P6="${CPU_L0_P6}"
GPU_L0_MHZ="${GPU_L0_MHZ}"
CPU_L1_P0="${CPU_L1_P0}"
CPU_L1_P6="${CPU_L1_P6}"
GPU_L1_MHZ="${GPU_L1_MHZ}"
CPU_L2_P0="${CPU_L2_P0}"
CPU_L2_P6="${CPU_L2_P6}"
GPU_L2_MHZ="${GPU_L2_MHZ}"
CPU_L3_P0="${CPU_L3_P0}"
CPU_L3_P6="${CPU_L3_P6}"
GPU_L3_MHZ="${GPU_L3_MHZ}"
BATT_L1_MC="${BATT_L1_MC}"
BATT_L2_MC="${BATT_L2_MC}"
BATT_L3_MC="${BATT_L3_MC}"
BATT_SHUTDOWN_MC="${BATT_SHUTDOWN_MC}"
ORIG_P0_MAX="\$(cat /sys/devices/system/cpu/cpufreq/policy0/cpuinfo_max_freq 2>/dev/null || echo 3532800)"
ORIG_P6_MAX="\$(cat /sys/devices/system/cpu/cpufreq/policy6/cpuinfo_max_freq 2>/dev/null || echo 4473600)"
ORIG_P0_GOV="\$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null || echo walt)"
GPU_HW_MAX_MHZ="\$(awk '{for(i=1;i<=NF;i++) if(\$i>m) m=\$i} END{print int(m/1000000)}' /sys/class/kgsl/kgsl-3d0/gpu_available_frequencies 2>/dev/null || echo 1200)"
PLANES="${PLANES}"
GUEST_WIDTH="${GUEST_WIDTH}"
GUEST_HEIGHT="${GUEST_HEIGHT}"
ENABLE_AUDIO="${ENABLE_AUDIO}"
ENABLE_MEDIA="${ENABLE_MEDIA}"
MEDIA_POOL_MB="${MEDIA_POOL_MB}"
ENABLE_CAMERA="${ENABLE_CAMERA}"
ENABLE_WIFI="${ENABLE_WIFI}"
WIFI_IFACE="${WIFI_IFACE}"
WIFI_TAP="${WIFI_TAP}"
DIRECT_IO="${DIRECT_IO}"
RETURN_MODE="${RETURN_MODE}"
DISABLE_ZRAM="${DISABLE_ZRAM}"
TEMP_ZRAM_BYTES="${TEMP_ZRAM_BYTES}"
KSU_BOOT_DIR="/data/adb/modules/oneos-ios-boot"
LOCK_FILE="/data/local/tmp/crosvm-kms.lock"
READY_FILE="\${STAGE}/kms-lock.ready"
RESTART_ONCE="\${STAGE}/.restart-ios.once"
if [ "\${1:-}" = "--restart-ios" ]; then
    touch "\${RESTART_ONCE}"
fi
echo "\$\$" > "\${STAGE}/run-kms.pid"
FROZEN_PIDS=""
SENTINEL_PID=""
GUARD_PID=""
WIFI_BRIDGE_PID=""
HW_BRIDGE_PID=""
CROSVM_PID=""
STOPPED_HAL_SVCS=""
STOPPED_SVCS=""
ZRAM_DEV="/dev/block/zram0"
ZRAM_TEMP_ACTIVE=0
ORIG_ACQ_FLOOR=""
ORIG_CMA_FLOOR=""
ORIG_BYPASS_FLOOR=""
ZYGOTE_STOPPED=0
RESTORED=0
ORIG_SWAPPINESS="\$(cat /proc/sys/vm/swappiness 2>/dev/null || echo 100)"
ORIG_VFS_PRESSURE="\$(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null || echo 100)"
ORIG_EXTFRAG="\$(cat /proc/sys/vm/extfrag_threshold 2>/dev/null || echo 500)"
ORIG_RESCUE="\$(getprop persist.sys.disable_rescue 2>/dev/null || true)"
ORIG_SOFTDOG="\$(getprop persist.vendor.softdog 2>/dev/null || true)"
ORIG_ZYGOTE_SEC="\$(getprop init.svc.zygote_secondary 2>/dev/null || true)"
ORIG_ZYGOTE_NEXT="\$(getprop init.svc.zygote_next 2>/dev/null || true)"

# Optional override from KernelSU module settings.conf when invoked autonomously on-device
if [ "\${ONEOS_LOAD_KSU_CONF:-0}" = "1" ] && [ -f "\${KSU_BOOT_DIR}/settings.conf" ]; then
    . "\${KSU_BOOT_DIR}/settings.conf"
fi

COMPOSER_SVC=""
for c in vendor.qti.hardware.display.composer vendor.qti.hardware.display.composer-service vendor.composer-hal-3-0 vendor.hwcomposer-3-0; do
    [ -n "\$(getprop init.svc.\$c)" ] && { COMPOSER_SVC="\$c"; break; }
done
[ -n "\${COMPOSER_SVC}" ] || COMPOSER_SVC="\$(getprop | sed -n 's/^\[init\.svc\.\([^]]*\)\]: \[running\]\$/\1/p' | grep -m1 -E 'hwcomposer|display\.composer|graphics\.composer' || true)"

restore_oneui() {
    [ "\${RESTORED}" = "1" ] && return 0
    RESTORED=1
    set +e
    echo "==> Restoring One UI (KMS mode=\${SWITCH_MODE})..."
    if [ -s "\${STAGE}/logs/last-exit-reason.txt" ]; then
        echo "    Exit reason: \$(cat "\${STAGE}/logs/last-exit-reason.txt" 2>/dev/null)"
    fi
    if [ -S "\${STAGE}/crosvm.sock" ]; then
        timeout 3 "\${STAGE}/crosvm" stop "\${STAGE}/crosvm.sock" >/dev/null 2>&1 || true
    fi
    if [ -n "\${CROSVM_PID}" ]; then
        n=0
        while [ "\$n" -lt 40 ] && kill -0 "\${CROSVM_PID}" 2>/dev/null; do
            n=\$((n + 1)); sleep 0.25
        done
    fi
    if [ -n "\${SENTINEL_PID}" ]; then
        kill -TERM "\${SENTINEL_PID}" 2>/dev/null || true
    fi
    if [ -n "\${WIFI_BRIDGE_PID}" ]; then
        kill -TERM "\${WIFI_BRIDGE_PID}" 2>/dev/null || true
        n=0
        while [ "\$n" -lt 20 ] && kill -0 "\${WIFI_BRIDGE_PID}" 2>/dev/null; do
            n=\$((n + 1)); sleep 0.1
        done
        kill -9 "\${WIFI_BRIDGE_PID}" 2>/dev/null || true
    fi
    if [ -n "\${HW_BRIDGE_PID}" ]; then
        kill -TERM "\${HW_BRIDGE_PID}" 2>/dev/null || true
        n=0
        while [ "\$n" -lt 20 ] && kill -0 "\${HW_BRIDGE_PID}" 2>/dev/null; do
            n=\$((n + 1)); sleep 0.1
        done
        kill -9 "\${HW_BRIDGE_PID}" 2>/dev/null || true
    fi
    if [ -n "\${GUARD_PID}" ]; then
        kill -TERM "\${GUARD_PID}" 2>/dev/null || true
        sleep 0.2
        kill -9 "\${GUARD_PID}" 2>/dev/null || true
    fi
    rm -f "\${READY_FILE}" "\${STAGE}/crosvm.pid" "\${STAGE}/kms-guard.pid" "\${STAGE}/wifi-bridge.pid" "\${STAGE}/wifi.ready" "\${STAGE}/wifi.mac" "\${STAGE}/hw-bridge.pid" "\${STAGE}/hw-bridge.sock" "\${STAGE}/hw-bridge.ready" "\${STAGE}/buttons.sock" "\${STAGE}/motion.sock" "\${STAGE}/audio.sock" "\${STAGE}/run-kms.pid"

    # Fast in-place iOS restart (--restart-ios): crosvm and bridges are cleanly stopped; wait
    # until Gunyah releases VM ownership (active_vms=0 & refill worker idle), then exit WITHOUT
    # rebooting or reviving One UI so the already-harvested hugepage pool & temp-root stay intact.
    if [ -f "\${RESTART_ONCE}" ]; then
        rm -f "\${RESTART_ONCE}" "\${LOCK_FILE}"
        if [ -d /sys/module/gh_hugepage_reserve/parameters ]; then
            w=0
            while [ "\$w" -lt 40 ]; do
                if grep -q '^active_vms=0\$' /sys/module/gh_hugepage_reserve/parameters/refill_stat 2>/dev/null && \
                   grep -q '^state=idle\$' /sys/module/gh_hugepage_reserve/parameters/refill_stat 2>/dev/null; then
                    break
                fi
                w=\$((w + 1)); sleep 0.25
            done
        fi
        sync
        echo "==> Fast iOS restart (.restart-ios.once): VM stopped cleanly; keeping One UI stopped & hugepage pool intact."
        return 0
    fi

    [ -w /sys/class/lcd/panel/vrr_lfd ] && echo "client=disp scope=normal fix=0" > /sys/class/lcd/panel/vrr_lfd 2>/dev/null || true
    echo "crosvm_kms" > /sys/power/wake_unlock 2>/dev/null || true

    if [ "\${ZYGOTE_STOPPED}" = "1" ] && [ "\${RETURN_MODE:-reboot}" = "reboot" ] && [ ! -f /tmp/oneos-no-reboot.once ]; then
        rm -f "\${KSU_BOOT_DIR}/boot.stamp" "\${STAGE}/stopped_hals.state" "\${STAGE}/stopped_svcs.state" "\${STAGE}/zram.state" "\${LOCK_FILE}" 2>/dev/null || true
        if [ -n "\${ORIG_SOFTDOG}" ]; then
            setprop persist.vendor.softdog "\${ORIG_SOFTDOG}" 2>/dev/null || true
        else
            setprop persist.vendor.softdog "" 2>/dev/null || true
        fi
        if [ -n "\${ORIG_RESCUE}" ]; then
            setprop persist.sys.disable_rescue "\${ORIG_RESCUE}" 2>/dev/null || true
        else
            setprop persist.sys.disable_rescue false 2>/dev/null || true
        fi
        [ -w /sys/class/backlight/panel0-backlight/brightness ] && echo 200 > /sys/class/backlight/panel0-backlight/brightness 2>/dev/null || true
        sync
        sleep 0.3
        echo "==> Returning to One UI cleanly via full reboot (RETURN_MODE=reboot)..."
        /system/bin/reboot 2>/dev/null || reboot 2>/dev/null || svc power reboot 2>/dev/null || true
        return 0
    fi
    echo "\${ORIG_SWAPPINESS}" > /proc/sys/vm/swappiness 2>/dev/null || true
    echo "\${ORIG_VFS_PRESSURE}" > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true
    echo "\${ORIG_EXTFRAG}" > /proc/sys/vm/extfrag_threshold 2>/dev/null || true
    # During full One UI framework restart, cap CPU/GPU gently for ~15s so the BOOT_COMPLETED burst
    # does not spike battery temp to 50C; full 100% clocks are restored right after system_server is up.
    echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit 2>/dev/null || true
    echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null || true
    if [ "\${ZYGOTE_STOPPED}" = "1" ]; then
        echo 2400000 > /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null || true
        echo 2841600 > /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null || true
        echo 607 > /sys/kernel/gpu/gpu_max_clock 2>/dev/null || true
    else
        [ "\${GPU_HW_MAX_MHZ}" -gt 0 ] 2>/dev/null && echo "\${GPU_HW_MAX_MHZ}" > /sys/kernel/gpu/gpu_max_clock 2>/dev/null || true
        echo "\${ORIG_P0_MAX}" > /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null || true
        echo "\${ORIG_P6_MAX}" > /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null || true
    fi

    # Flip hugepages directly into the CMA reservoir BEFORE reviving One UI:
    # 1) Keep pool_want_with_cma=pool_size_max + moveable_to_cma_gfp_cma_hook=1 armed FIRST
    # 2) Then drop pool_want -> 512 (1 GiB) + reconcile=1 so all extra 2 MiB blocks become
    #    MIGRATE_CMA (usable by One UI apps/cache, immune to UNMOVABLE slab fragmentation!)
    if [ "\${ZYGOTE_STOPPED}" = "1" ] && [ -d /sys/module/gh_hugepage_reserve/parameters ]; then
        HP_P=/sys/module/gh_hugepage_reserve/parameters
        PMAX="\$(cat "\${HP_P}/pool_size_max" 2>/dev/null || echo 4588)"
        echo 0 > "\${HP_P}/acquire" 2>/dev/null || true
        # Wait until crosvm's VM memory is fully returned and refill/acquire worker is idle
        w=0
        while [ "\$w" -lt 30 ]; do
            if grep -q '^active_vms=0$' "\${HP_P}/refill_stat" 2>/dev/null && \
               grep -q '^served=0$' "\${HP_P}/refill_stat" 2>/dev/null && \
               grep -q '^acquire_active=0$' "\${HP_P}/refill_stat" 2>/dev/null; then
                break
            fi
            w=\$((w + 1)); sleep 0.25
        done
        echo 1 > "\${HP_P}/moveable_to_cma_gfp_cma_hook" 2>/dev/null || true
        # Restore generous One UI non-CMA headroom so GFP_KERNEL (Unmovable) NEVER hits OOM!
        # Two-step kernel state machine requirement in gh_hugepage_reserve:
        #   1) Lower pool_want -> 512 FIRST and wait until acquire_active=0 (otherwise pool_want_with_cma returns EINVAL/EBUSY)
        #   2) Then cap pool_want_with_cma -> 2048 (512 pool_avail + 1536 pool_cma = 4 GiB) + reconcile + wait acquire_active=0
        # This preserves 4 GiB for fast re-entry while leaving ~6.5 GiB non-CMA RAM for One UI.
        RESTORE_ACQ="\${ORIG_ACQ_FLOOR:-512}"
        [ "\${RESTORE_ACQ}" -lt 512 ] 2>/dev/null && RESTORE_ACQ=512
        RESTORE_CMA="\${ORIG_CMA_FLOOR:-1536}"
        [ "\${RESTORE_CMA}" -lt 1536 ] 2>/dev/null && RESTORE_CMA=1536
        RESTORE_BYP="\${ORIG_BYPASS_FLOOR:-1024}"
        [ "\${RESTORE_BYP}" -lt 1024 ] 2>/dev/null && RESTORE_BYP=1024
        ONEUI_CMA_CAP=2048
        [ "\${PMAX}" -lt "\${ONEUI_CMA_CAP}" ] 2>/dev/null && ONEUI_CMA_CAP="\${PMAX}"
        echo "\${RESTORE_ACQ}" > "\${HP_P}/acquire_mem_floor_mb" 2>/dev/null || true
        echo "\${RESTORE_CMA}" > "\${HP_P}/cma_reservoir_floor_mb" 2>/dev/null || true
        echo "\${RESTORE_BYP}" > "\${HP_P}/cma_bypass_floor_mb" 2>/dev/null || true
        echo 512 > "\${HP_P}/pool_want" 2>/dev/null || true
        rw=0
        while [ "\$rw" -lt 24 ]; do
            grep -q '^acquire_active=0$' "\${HP_P}/refill_stat" 2>/dev/null && break
            rw=\$((rw + 1)); sleep 0.25
        done
        echo "\${ONEUI_CMA_CAP}" > "\${HP_P}/pool_want_with_cma" 2>/dev/null || true
        echo 1 > "\${HP_P}/reconcile" 2>/dev/null || true
        rw=0
        while [ "\$rw" -lt 24 ]; do
            grep -q '^acquire_active=0$' "\${HP_P}/refill_stat" 2>/dev/null && break
            rw=\$((rw + 1)); sleep 0.25
        done
        echo "    Preserved hugepages in CMA reservoir for One UI: avail=\$(cat "\${HP_P}/pool_avail" 2>/dev/null) pool_cma=\$(cat "\${HP_P}/pool_cma" 2>/dev/null) with_cma=\$(cat "\${HP_P}/pool_want_with_cma" 2>/dev/null) want=\$(cat "\${HP_P}/pool_want" 2>/dev/null)"
    fi

    # Restore original zram0 / RAM Plus configuration cleanly (works whether RAM Plus is ON or OFF)
    if [ -f "\${STAGE}/zram.state" ]; then
        . "\${STAGE}/zram.state" 2>/dev/null || true
        if [ -b "\${ZRAM_DEV}" ]; then
            swapoff "\${ZRAM_DEV}" 2>/dev/null || true
            echo 1 > /sys/block/zram0/reset 2>/dev/null || true
            if [ "\${ORIG_ZRAM_ACTIVE:-0}" = "1" ] && [ -n "\${ORIG_ZRAM_SIZE:-}" ] && [ "\${ORIG_ZRAM_SIZE}" != "0" ]; then
                [ -n "\${ORIG_ZRAM_ALGO:-}" ] && echo "\${ORIG_ZRAM_ALGO}" > /sys/block/zram0/comp_algorithm 2>/dev/null || true
                if [ -n "\${ORIG_ZRAM_BACKING:-}" ] && [ "\${ORIG_ZRAM_BACKING}" != "none" ] && [ -b "\${ORIG_ZRAM_BACKING}" ]; then
                    echo "\${ORIG_ZRAM_BACKING}" > /sys/block/zram0/backing_dev 2>/dev/null || true
                fi
                echo "\${ORIG_ZRAM_SIZE}" > /sys/block/zram0/disksize 2>/dev/null || true
                mkswap "\${ZRAM_DEV}" >/dev/null 2>&1 || true
                swapon "\${ZRAM_DEV}" 2>/dev/null && echo "    Restored original zram0 (size=\${ORIG_ZRAM_SIZE}, backing=\${ORIG_ZRAM_BACKING:-none})" || true
            else
                echo "    Left zram0 disabled (matching original RAM Plus OFF state)"
            fi
        fi
        rm -f "\${STAGE}/zram.state"
    fi
    rm -f "\${KSU_BOOT_DIR}/boot.stamp" 2>/dev/null || true

    if [ -n "\${FROZEN_PIDS}" ]; then
        kill -CONT \${FROZEN_PIDS} 2>/dev/null || true
    fi

    _SKIP_REBOOT=0
    if [ -f /tmp/oneos-no-reboot.once ]; then
        _SKIP_REBOOT=1
        rm -f /tmp/oneos-no-reboot.once 2>/dev/null || true
    fi
    if [ "\${ZYGOTE_STOPPED}" = "1" ] && { [ "\${RETURN_MODE:-fast}" = "soft-reboot" ] || [ "\${_SKIP_REBOOT}" = "1" ]; }; then
        KSUD_BIN="\$(command -v ksud 2>/dev/null || true)"
        [ -x "\${KSUD_BIN}" ] || [ ! -x /data/adb/ksud ] || KSUD_BIN=/data/adb/ksud
        [ -x "\${KSUD_BIN}" ] || [ ! -x /data/adb/ksu/bin/ksud ] || KSUD_BIN=/data/adb/ksu/bin/ksud
        if [ -x "\${KSUD_BIN}" ]; then
            # Start stopped class-hal vendor HALs (composer/camera/audio/biometrics/media) first,
            # because ksud soft-reboot restarts class main/zygote and may leave explicitly stopped HALs down.
            [ -n "\${COMPOSER_SVC}" ] && setprop ctl.start "\${COMPOSER_SVC}" 2>/dev/null || true
            if [ -f "\${STAGE}/stopped_hals.state" ]; then
                STOPPED_HAL_SVCS="\${STOPPED_HAL_SVCS} \$(cat "\${STAGE}/stopped_hals.state" 2>/dev/null || true)"
            fi
            if [ -f "\${STAGE}/stopped_svcs.state" ]; then
                STOPPED_SVCS="\${STOPPED_SVCS} \$(cat "\${STAGE}/stopped_svcs.state" 2>/dev/null || true)"
            fi
            for s in \${STOPPED_HAL_SVCS}; do
                setprop ctl.start "\$s" 2>/dev/null || true
            done
            rm -f "\${STAGE}/stopped_hals.state" "\${STAGE}/stopped_svcs.state"
            # Restart health HAL (vendor.health-samsung) cleanly BEFORE ksud soft-reboot:
            # ksud soft-reboot only restarts class main, leaving vendor.health-samsung holding a
            # stale binder state that deadlocks BatteryService.onStart->getExtension() for 66s.
            HEALTH_SVCS="\$(getprop | sed -n 's/^\[init\.svc\.\([^]]*health[^]]*\)\]: \[.*\]\$/\1/p' || true)"
            for hs in \${HEALTH_SVCS}; do
                setprop ctl.stop "\$hs" 2>/dev/null || true
            done
            sleep 0.5
            for hs in \${HEALTH_SVCS}; do
                setprop ctl.start "\$hs" 2>/dev/null || true
            done
            hw=0
            while [ "\$hw" -lt 20 ]; do
                case "\$(service check android.hardware.health.IHealth/default 2>/dev/null || true)" in
                    *": found"*) break ;;
                esac
                hw=\$((hw + 1)); sleep 0.25
            done
            if [ -n "\${ORIG_SOFTDOG}" ]; then
                setprop persist.vendor.softdog "\${ORIG_SOFTDOG}" 2>/dev/null || true
            else
                setprop persist.vendor.softdog "" 2>/dev/null || true
            fi
            if [ -n "\${ORIG_RESCUE}" ]; then
                setprop persist.sys.disable_rescue "\${ORIG_RESCUE}" 2>/dev/null || true
            else
                setprop persist.sys.disable_rescue false 2>/dev/null || true
            fi
            echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_min_limit 2>/dev/null || true
            echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit 2>/dev/null || true
            echo 556800 > /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq 2>/dev/null || true
            echo 1017600 > /sys/devices/system/cpu/cpufreq/policy6/scaling_min_freq 2>/dev/null || true
            echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null || true
            [ "\${GPU_HW_MAX_MHZ}" -gt 0 ] 2>/dev/null && echo "\${GPU_HW_MAX_MHZ}" > /sys/kernel/gpu/gpu_max_clock 2>/dev/null || true
            echo "\${ORIG_P0_GOV}" > /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null || true
            echo "\${ORIG_P0_MAX}" > /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null || true
            echo "\${ORIG_P6_MAX}" > /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null || true
            # Reset dev.bootcomplete=0 before soft-reboot so when One UI finishes starting and sets
            # dev.bootcomplete=1, init fires bootchecker.rc's dev.platform_bootcomplete=1 cleanly.
            setprop dev.bootcomplete 0 2>/dev/null || true
            # Arm tmpfs guard (/tmp survives ksud soft-reboot, auto-cleared on cold reboot)
            # so both service.sh and boot-completed.sh stay in One UI regardless of boot duration.
            touch /tmp/oneos-skip-autoboot.once "\${STAGE}/return-to-oneui.once"
            sync
            sleep 0.4
            echo "==> Returning to One UI cleanly via \${KSUD_BIN} soft-reboot..."
            "\${KSUD_BIN}" soft-reboot >/dev/null 2>&1 || true
            return 0
        else
            echo "    [warn] RETURN_MODE=soft-reboot requested but ksud not found; falling back to fast restore."
        fi
    fi

    [ -n "\${COMPOSER_SVC}" ] && setprop ctl.start "\${COMPOSER_SVC}" 2>/dev/null || true
    sleep 0.3
    setprop ctl.start surfaceflinger 2>/dev/null || true

    if [ "\${ZYGOTE_STOPPED}" = "1" ]; then
        # Restart vendor HALs first (camera/audio/media/biometrics) before framework daemons
        if [ -f "\${STAGE}/stopped_hals.state" ]; then
            STOPPED_HAL_SVCS="\${STOPPED_HAL_SVCS} \$(cat "\${STAGE}/stopped_hals.state" 2>/dev/null || true)"
        fi
        if [ -f "\${STAGE}/stopped_svcs.state" ]; then
            STOPPED_SVCS="\${STOPPED_SVCS} \$(cat "\${STAGE}/stopped_svcs.state" 2>/dev/null || true)"
        fi
        for s in \${STOPPED_HAL_SVCS}; do
            setprop ctl.start "\$s" 2>/dev/null || true
        done
        [ -n "\${STOPPED_HAL_SVCS}" ] && sleep 0.4
        for s in \${STOPPED_SVCS}; do
            setprop ctl.start "\$s" 2>/dev/null || true
        done
        rm -f "\${STAGE}/stopped_hals.state" "\${STAGE}/stopped_svcs.state"
        if [ -n "\${ORIG_SOFTDOG}" ]; then
            setprop persist.vendor.softdog "\${ORIG_SOFTDOG}" 2>/dev/null || true
        else
            setprop persist.vendor.softdog "" 2>/dev/null || true
        fi
        # Stop then start health HAL (vendor.health-samsung) cleanly and WAIT until the NEW
        # IHealth/default instance is registered before starting zygote (no race with old instance).
        HEALTH_SVCS="\$(getprop | sed -n 's/^\[init\.svc\.\([^]]*health[^]]*\)\]: \[.*\]\$/\1/p' || true)"
        for hs in \${HEALTH_SVCS}; do
            setprop ctl.stop "\$hs" 2>/dev/null || true
        done
        sleep 0.6
        for hs in \${HEALTH_SVCS}; do
            setprop ctl.start "\$hs" 2>/dev/null || true
        done
        hw=0
        while [ "\$hw" -lt 20 ]; do
            case "\$(service check android.hardware.health.IHealth/default 2>/dev/null || true)" in
                *": found"*) break ;;
            esac
            hw=\$((hw + 1)); sleep 0.25
        done
        sleep 0.5
        setprop dev.bootcomplete 0 2>/dev/null || true
        timeout 10 vdc volume abort_fuse >/dev/null 2>&1 || true
        [ "\${ORIG_ZYGOTE_NEXT}" = "running" ] && setprop ctl.restart zygote_next 2>/dev/null || true
        setprop ctl.restart netd 2>/dev/null || true
        n=0
        while [ "\$n" -lt 20 ] && [ "\$(getprop init.svc.zygote)" != "running" ]; do
            sleep 0.5; n=\$((n + 1))
        done
        [ "\$(getprop init.svc.zygote)" = "running" ] || setprop ctl.start zygote 2>/dev/null || true
        [ "\${ORIG_ZYGOTE_SEC}" = "running" ] && setprop ctl.start zygote_secondary 2>/dev/null || true
        # Wait for system_server before re-enabling RescueParty
        t=0
        while [ "\$t" -lt 45 ]; do
            ss="\$(pidof system_server 2>/dev/null || true)"
            [ -n "\$ss" ] && break
            sleep 1; t=\$((t + 1))
        done
        echo "    One UI system_server back (pid=\${ss:-pending}, waited \${t}s)"
        # Wait 10s for BOOT_COMPLETED spike to settle under gentle clocks, then restore 100% CPU/GPU clocks
        sleep 10
        echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit 2>/dev/null || true
        echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null || true
        [ "\${GPU_HW_MAX_MHZ}" -gt 0 ] 2>/dev/null && echo "\${GPU_HW_MAX_MHZ}" > /sys/kernel/gpu/gpu_max_clock 2>/dev/null || true
        echo "\${ORIG_P0_MAX}" > /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null || true
        echo "\${ORIG_P6_MAX}" > /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null || true
        if [ -n "\${ORIG_RESCUE}" ]; then
            setprop persist.sys.disable_rescue "\${ORIG_RESCUE}" 2>/dev/null || true
        else
            setprop persist.sys.disable_rescue false 2>/dev/null || true
        fi
    fi
    echo "==> Returned to One UI cleanly."
}
trap restore_oneui EXIT INT TERM

echo "==> Stopping any previous iOS VM cleanly..."
if [ -S "\${STAGE}/crosvm.sock" ]; then
    timeout 3 "\${STAGE}/crosvm" stop "\${STAGE}/crosvm.sock" >/dev/null 2>&1 || true
    sleep 2
fi
if [ -f "\${STAGE}/crosvm.pid" ]; then
    OLD="\$(cat "\${STAGE}/crosvm.pid" 2>/dev/null || true)"
    [ -n "\${OLD}" ] && kill -TERM "\${OLD}" 2>/dev/null || true
    sleep 1
fi
if [ -f "\${STAGE}/kms-guard.pid" ]; then
    OLDG="\$(cat "\${STAGE}/kms-guard.pid" 2>/dev/null || true)"
    [ -n "\${OLDG}" ] && kill -9 "\${OLDG}" 2>/dev/null || true
fi
if [ -f "\${STAGE}/wifi-bridge.pid" ]; then
    OLDW="\$(cat "\${STAGE}/wifi-bridge.pid" 2>/dev/null || true)"
    if [ -n "\${OLDW}" ] && kill -0 "\${OLDW}" 2>/dev/null; then
        kill -TERM "\${OLDW}" 2>/dev/null || true
        sleep 0.5
        kill -9 "\${OLDW}" 2>/dev/null || true
    fi
    rm -f "\${STAGE}/wifi-bridge.pid" "\${STAGE}/wifi.ready" "\${STAGE}/wifi.mac"
fi
if [ -f "\${STAGE}/hw-bridge.pid" ]; then
    OLDH="\$(cat "\${STAGE}/hw-bridge.pid" 2>/dev/null || true)"
    if [ -n "\${OLDH}" ] && kill -0 "\${OLDH}" 2>/dev/null; then
        kill -TERM "\${OLDH}" 2>/dev/null || true
        sleep 0.5
        kill -9 "\${OLDH}" 2>/dev/null || true
    fi
    rm -f "\${STAGE}/hw-bridge.pid" "\${STAGE}/hw-bridge.sock" "\${STAGE}/hw-bridge.ready" "\${STAGE}/buttons.sock" "\${STAGE}/motion.sock"
fi

echo "==> Loading Gunyah GKI 6.6 host modules (share, unmovable, kCFI-safe udmabuf msm_prime)..."
lsmod | grep -q gunyah_host_share || insmod "\${STAGE}/mods/gunyah-host-share-gki-6.6.ko"
lsmod | grep -q gh_unmovable      || insmod "\${STAGE}/mods/gh-unmovable-gki-6.6.ko"
if lsmod | grep -q udmabuf; then
    if ! ls /sys/module/udmabuf*/parameters/msm_prime >/dev/null 2>&1; then
        echo "    Reloading udmabuf module to enable msm_prime..."
        MOD_NAME="\$(lsmod | awk '/udmabuf/{print \$1; exit}')"
        [ -n "\${MOD_NAME}" ] && rmmod "\${MOD_NAME}" 2>/dev/null && insmod "\${STAGE}/mods/udmabuf-gki-6.6.ko" || echo "    (udmabuf reload deferred until reboot)"
    fi
else
    insmod "\${STAGE}/mods/udmabuf-gki-6.6.ko"
fi

echo "==> Waking S25 display & acquiring wake_lock BEFORE stopping One UI..."
echo "crosvm_kms" > /sys/power/wake_lock 2>/dev/null || true
if [ "\${ONEOS_FAST_RESTART:-0}" != "1" ] && [ "\$(getprop init.svc.zygote 2>/dev/null)" = "running" ]; then
    input keyevent KEYCODE_WAKEUP 2>/dev/null || true
    sleep 1
else
    BR_CUR="\$(cat /sys/class/backlight/panel0-backlight/brightness 2>/dev/null || echo 0)"
    [ "\${BR_CUR:-0}" -le 1 ] 2>/dev/null && [ -w /sys/class/backlight/panel0-backlight/brightness ] && echo 400 > /sys/class/backlight/panel0-backlight/brightness 2>/dev/null || true
fi
BR="\$(cat /sys/class/backlight/panel0-backlight/brightness 2>/dev/null || cat /sys/class/backlight/panel/brightness 2>/dev/null || echo 0)"
echo "    panel brightness=\${BR}"

# Detect Samsung sec_touchscreen evdev node dynamically before stopping anything
TOUCH_DEV=""
for d in /sys/class/input/event*; do
    name="\$(cat "\$d/device/name" 2>/dev/null || true)"
    if [ "\$name" = "sec_touchscreen" ]; then
        TOUCH_DEV="/dev/input/\$(basename "\$d")"
        break
    fi
done
echo "==> Touch evdev: \${TOUCH_DEV:-none}"

stop_display_services() {
    echo "==> Stopping SurfaceFlinger + \${COMPOSER_SVC:-none} for zero-copy SDE KMS..."
    setprop ctl.stop surfaceflinger 2>/dev/null || true
    n=0
    while [ "\$n" -lt 30 ] && [ "\$(getprop init.svc.surfaceflinger)" != "stopped" ]; do
        # Wait 1.5s for clean ctl.stop before SIGKILL fallback so init never sees a crash
        # and never fires surfaceflinger.rc's "onrestart restart zygote".
        if [ "\$n" -ge 15 ]; then
            kill -9 \$(pidof surfaceflinger 2>/dev/null || true) 2>/dev/null || true
        fi
        n=\$((n + 1)); sleep 0.1
    done
    if [ -n "\${COMPOSER_SVC}" ]; then
        setprop ctl.stop "\${COMPOSER_SVC}" 2>/dev/null || true
        n=0
        while [ "\$n" -lt 30 ] && [ "\$(getprop init.svc.\${COMPOSER_SVC})" != "stopped" ]; do
            n=\$((n + 1)); sleep 0.1
        done
    fi
}

if [ "\${SWITCH_MODE}" = "full" ]; then
    echo "==> [full] Shutting down One UI framework completely (zygote + system_server + apps + optional services)..."
    echo "    MemAvailable BEFORE One UI stop: \$(grep '^MemAvailable:' /proc/meminfo | tr -s ' ')"
    setprop persist.sys.disable_rescue true 2>/dev/null || true
    setprop sys.rescue_boot_count 0 2>/dev/null || true
    setprop crashrecovery.rescue_boot_count 0 2>/dev/null || true

    # Record any watchdog nodes held by system_server before stopping it
    HOST_SOFTDOG_NODES=""
    for p in \$(pidof system_server 2>/dev/null || true); do
        for fd in /proc/\$p/fd/*; do
            t="\$(readlink "\$fd" 2>/dev/null || true)"
            case "\$t" in /dev/watchdog*|/dev/softdog*) HOST_SOFTDOG_NODES="\${HOST_SOFTDOG_NODES} \$t" ;; esac
        done
    done

    # Snapshot all zygote/webview_zygote children BEFORE stopping zygote (captures persistent
    # system/radio/bluetooth/nfc/vendor_*/oem_* ART processes that survive a plain u0_* filter)
    ZYGOTE_PIDS="\$(pidof zygote64 zygote zygote_secondary webview_zygote 2>/dev/null || true)"
    ZYGOTE_CHILD_PIDS=""
    if [ -n "\${ZYGOTE_PIDS}" ]; then
        ZYGOTE_CHILD_PIDS="\$(ps -A -o PID,PPID,NAME | awk -v zp=" \${ZYGOTE_PIDS} " '
            NR==1 { next }
            \$3 ~ /(crosvm|dnsmasq|adbd|oneos-ios-drm|ksud|magisk|kernelsu)/ { next }
            index(zp, " " \$2 " ") > 0 { printf "%s ", \$1 }
        ')"
    fi

    # Stop zygote cleanly FIRST (before SurfaceFlinger) so init transitions zygote -> stopped
    # instead of restarting. Otherwise surfaceflinger.rc ("onrestart restart zygote") triggers
    # bootchecker.rc ("on property:init.svc.zygote=restarting -> restart bootchecker"), which
    # triggers a sysrq kernel panic after ~9.5 min when boot_completed never arrives.
    ZYGOTE_STOPPED=1
    setprop ctl.stop zygote 2>/dev/null || true
    [ -n "\${ORIG_ZYGOTE_SEC}" ] && setprop ctl.stop zygote_secondary 2>/dev/null || true
    n=0
    while [ "\$n" -lt 30 ] && [ "\$(getprop init.svc.zygote)" != "stopped" ]; do
        n=\$((n + 1)); sleep 0.1
    done
    stop_display_services

    for proc in bootanimation app_process64 zygote64 zygote_secondary webview_zygote system_server; do
        kill -9 \$(pidof "\$proc" 2>/dev/null || true) 2>/dev/null || true
    done
    [ -n "\${ZYGOTE_CHILD_PIDS}" ] && kill -9 \${ZYGOTE_CHILD_PIDS} 2>/dev/null || true
    # Kill any remaining Android app UIDs (u0_a*, u10_a*, u10_*, etc.)
    KILL_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 ~ /(crosvm|dnsmasq|adbd|oneos-ios-drm|ksud|magisk|kernelsu)/ { next }
        \$2 ~ /^u[0-9]+_/ { printf "%s ", \$1 }
    ')"
    [ -n "\${KILL_PIDS}" ] && kill -9 \${KILL_PIDS} 2>/dev/null || true

    # Belt-and-suspenders: stop Samsung bootchecker/bugreportm (e.g. if lingering after a prior
    # soft-reboot) and release any stale zygote_kwl wakelock so bootchecker can never trigger
    # /proc/sysrq-trigger during a long iOS session.
    for bc in bootchecker bootchecker-bootc bugreportm; do
        setprop ctl.stop "\$bc" 2>/dev/null || true
    done
    kill -9 \$(pidof bootchecker 2>/dev/null || true) 2>/dev/null || true
    setprop dev.platform_bootcomplete 1 2>/dev/null || true
    echo "zygote_kwl" > /sys/power/wake_unlock 2>/dev/null || true

    # Disarm Samsung software watchdog immediately (same mechanism as OneOS switcher)
    SOFTDOG_V=0
    if printf V > /dev/watchdog 2>/dev/null; then
        echo "    Softdog: /dev/watchdog closed with V"
        SOFTDOG_V=1
    fi
    for wd in \${HOST_SOFTDOG_NODES} /dev/softdog; do
        [ "\$wd" = "/dev/watchdog" ] && continue
        [ -c "\$wd" ] && printf V > "\$wd" 2>/dev/null && echo "    Softdog: \$wd closed with V" || true
    done
    if grep -q '^on property:persist\.vendor\.softdog=off' /system/etc/init/init.sysfw.rc 2>/dev/null; then
        setprop persist.vendor.softdog off 2>/dev/null || true
        echo "    Softdog: persist.vendor.softdog=off set for session"
    fi

    # Stop optional framework daemons not needed by iOS KMS (restarted cleanly on return).
    # Audio is served HAL-free via in-process /vendor/lib64/libagm.so (zero audioserver/audio-hal-aidl).
    OPT_SVCS="audioserver media mediaextractor mediametrics media.swcodec update_engine statsd traced perfmond perfservice perfsdkserver"
    [ "\${ENABLE_CAMERA}" = "0" ] && OPT_SVCS="cameraserver \$OPT_SVCS"
    for s in \$OPT_SVCS; do
        if [ "\$(getprop init.svc.\$s 2>/dev/null)" = "running" ]; then
            setprop ctl.stop "\$s" 2>/dev/null || true
            STOPPED_SVCS="\${STOPPED_SVCS} \$s"
        fi
    done

    # Modular vendor HAL stop (only unused HALs; never touches vold/servicemanager/adbd/lmkd/keystore2/netd/thermal/sscrpcd/audioadsprpcd)
    HAL_PAT='media[.-]c2|media[.-]codec|biometrics[.-]face|biometrics[.-]fingerprint|fingerprint-default|sensors[.-]hal[.-]multihal|sensors[.-]multihal|qti\.hardware\.perf|perf2-hal|perf-hal|vendor\.perfservice|audio-hal|audiohalservice|secaudiohal'
    [ "\${ENABLE_CAMERA}" = "0" ] && HAL_PAT="\${HAL_PAT}|camera[.-]provider"
    for s in \$(getprop | sed -n 's/^\[init\.svc\.\([^]]*\)\]: \[running\]\$/\1/p' | grep -E "\${HAL_PAT}" || true); do
        setprop ctl.stop "\$s" 2>/dev/null || true
        STOPPED_HAL_SVCS="\${STOPPED_HAL_SVCS} \$s"
    done
    echo "    Stopped optional framework services:\${STOPPED_SVCS:- none}"
    echo "    Stopped unused vendor HALs:\${STOPPED_HAL_SVCS:- none}"
    [ -n "\${STOPPED_SVCS}" ] && printf '%s\n' "\${STOPPED_SVCS}" >> "\${STAGE}/stopped_svcs.state"
    [ -n "\${STOPPED_HAL_SVCS}" ] && printf '%s\n' "\${STOPPED_HAL_SVCS}" >> "\${STAGE}/stopped_hals.state"

    # Switch policy0 (cpu0..5) from Qualcomm WALT to schedutil (rate_limit_us=500):
    # On SM8750 GKI 6.6, WALT's normalized-load (nl=520..812 from memlat/bwmon kworkers on cpu3..5)
    # pins all 6 policy0 cores at 100% scaling_max_freq (2.23-2.92 GHz, under_half=0%) even at 2% busy
    # with iOS display off. schedutil honors virt-cpufreq & virglrenderer uclamp.min in 0.5 ms while
    # dropping straight to 556 MHz at idle (policy6 stays on walt, already 95% under_half at idle).
    if grep -qw schedutil /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors 2>/dev/null; then
        echo schedutil > /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null || true
        echo 500 > /sys/devices/system/cpu/cpufreq/policy0/schedutil/rate_limit_us 2>/dev/null || true
    fi
    # Release ALL stuck Samsung SSRM/SIOP & One UI touch-boost votes (cpufreq_min_limit / cpufreq_max_limit / scaling_min_freq)
    echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_min_limit 2>/dev/null || true
    echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit 2>/dev/null || true
    echo 556800 > /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq 2>/dev/null || true
    echo 1017600 > /sys/devices/system/cpu/cpufreq/policy6/scaling_min_freq 2>/dev/null || true
    echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null || true
    echo "\${GPU_L0_MHZ}" > /sys/kernel/gpu/gpu_max_clock 2>/dev/null || true
    echo "\${CPU_L0_P0}" > /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null || true
    echo "\${CPU_L0_P6}" > /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null || true
    echo "    Clocks (\${THERMAL}): policy0=\$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq 2>/dev/null)..\$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null) policy6=\$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_min_freq 2>/dev/null)..\$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null) gpu_max=\$(cat /sys/class/kgsl/kgsl-3d0/max_gpuclk 2>/dev/null) thermal_pwrlevel=\$(cat /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null)"

    # Lightweight anti-resurrection + softdog feeder + reversible 4-level SIOP thermal guard (every 2s; ~0.2% CPU)
    # Level 0 (<43C): 100% CPU (3.53/4.47 GHz) + 100% GPU (1.20 GHz)
    # Level 1 (43-45.9C): 2.92/3.51 GHz + 832 MHz GPU (smooth 120 Hz; returns to L0 at <=41C)
    # Level 2 (46-47.9C): 2.40/2.84 GHz + 607 MHz GPU (returns to L1 at <=44C)
    # Level 3 (48-49.9C): 1.79/2.25 GHz + 443 MHz GPU (holds temp ~47-48C; returns to L2 at <=46.5C)
    # Emergency (>=50C): clean VM stop + return to One UI to protect battery
    mkdir -p "\${STAGE}/logs"
    rm -f "\${STAGE}/logs/last-exit-reason.txt"
    : > "\${STAGE}/logs/thermal.log"
    (
        n=0
        tlevel=0
        THERMAL_LOG="\${STAGE}/logs/thermal.log"
        EXIT_REASON_FILE="\${STAGE}/logs/last-exit-reason.txt"
        BATT_ZONE=""
        for z in /sys/class/thermal/thermal_zone*; do
            [ "\$(cat "\$z/type" 2>/dev/null)" = "battery" ] && { BATT_ZONE="\$z/temp"; break; }
        done
        apply_tlevel() {
            lvl="\$1"
            bt_now="\${2:-0}"
            echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_min_limit 2>/dev/null || true
            echo -1 > /sys/devices/system/cpu/cpufreq_limit/cpufreq_max_limit 2>/dev/null || true
            echo 556800 > /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq 2>/dev/null || true
            echo 1017600 > /sys/devices/system/cpu/cpufreq/policy6/scaling_min_freq 2>/dev/null || true
            echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null || true
            case "\$lvl" in
                0)
                    p0="\${CPU_L0_P0}"; p6="\${CPU_L0_P6}"; gm="\${GPU_L0_MHZ}"
                    ;;
                1)
                    p0="\${CPU_L1_P0}"; p6="\${CPU_L1_P6}"; gm="\${GPU_L1_MHZ}"
                    ;;
                2)
                    p0="\${CPU_L2_P0}"; p6="\${CPU_L2_P6}"; gm="\${GPU_L2_MHZ}"
                    ;;
                3)
                    p0="\${CPU_L3_P0}"; p6="\${CPU_L3_P6}"; gm="\${GPU_L3_MHZ}"
                    ;;
            esac
            echo "\$p0" > /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null || true
            echo "\$p6" > /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null || true
            echo "\$gm" > /sys/kernel/gpu/gpu_max_clock 2>/dev/null || true
            echo "\$(date '+%F %T') [thermal] L\${tlevel} -> L\${lvl} (battery=\${bt_now} mC, p0=\${p0} p6=\${p6} gpu=\${gm} MHz)" >> "\${THERMAL_LOG}" 2>/dev/null || true
            tlevel="\$lvl"
        }
        while true; do
            [ "\$(getprop init.svc.zygote)" = "running" ] && setprop ctl.stop zygote 2>/dev/null
            [ -n "\${ORIG_ZYGOTE_SEC}" ] && [ "\$(getprop init.svc.zygote_secondary)" = "running" ] && setprop ctl.stop zygote_secondary 2>/dev/null
            [ "\$(getprop init.svc.surfaceflinger)" = "running" ] && setprop ctl.stop surfaceflinger 2>/dev/null
            printf V > /dev/watchdog 2>/dev/null || true
            [ -c /dev/softdog ] && printf V > /dev/softdog 2>/dev/null || true
            n=\$((n + 1))
            if [ \$((n % 2)) -eq 0 ]; then
                for s in bootanim bootchecker bootchecker-bootc dumpstate dumpstatez bugreport bugreportd bugreportm; do
                    [ "\$(getprop init.svc.\$s)" = "running" ] && setprop ctl.stop "\$s" 2>/dev/null
                done
            fi
            if [ \$((n % 3)) -eq 0 ] && [ -n "\${BATT_ZONE}" ]; then
                bt="\$(cat "\${BATT_ZONE}" 2>/dev/null || echo 0)"
                if [ "\$bt" -ge "\${BATT_SHUTDOWN_MC}" ] 2>/dev/null; then
                    msg="[THERMAL EMERGENCY] battery=\${bt} mC >= \${BATT_SHUTDOWN_MC} mC -> stopping VM cleanly"
                    echo "\$(date '+%F %T') \${msg}" >> "\${THERMAL_LOG}" 2>/dev/null || true
                    printf '%s\n' "\${msg}" > "\${EXIT_REASON_FILE}" 2>/dev/null || true
                    log -p w -t oneos-ios "\${msg}" 2>/dev/null || true
                    timeout 3 "\${STAGE}/crosvm" stop "\${STAGE}/crosvm.sock" >/dev/null 2>&1 || true
                    break
                elif [ "\$bt" -ge "\${BATT_L3_MC}" ] 2>/dev/null; then
                    [ "\$tlevel" -ne 3 ] && apply_tlevel 3 "\$bt"
                elif [ "\$bt" -ge "\${BATT_L2_MC}" ] 2>/dev/null; then
                    if [ "\$tlevel" -lt 2 ] || { [ "\$tlevel" -eq 3 ] && [ "\$bt" -le \$((BATT_L3_MC - 1500)) ]; }; then
                        apply_tlevel 2 "\$bt"
                    fi
                elif [ "\$bt" -ge "\${BATT_L1_MC}" ] 2>/dev/null; then
                    if [ "\$tlevel" -lt 1 ] || { [ "\$tlevel" -ge 2 ] && [ "\$bt" -le \$((BATT_L2_MC - 2000)) ]; }; then
                        apply_tlevel 1 "\$bt"
                    elif [ "\$tlevel" -eq 3 ] && [ "\$bt" -le \$((BATT_L3_MC - 1500)) ]; then
                        apply_tlevel 2 "\$bt"
                    fi
                elif [ "\$bt" -le \$((BATT_L1_MC - 2000)) ] 2>/dev/null; then
                    [ "\$tlevel" -ne 0 ] && apply_tlevel 0 "\$bt"
                else
                    [ "\$tlevel" -ge 2 ] && apply_tlevel 1 "\$bt"
                fi
            fi
            sleep 2
        done
    ) </dev/null >/dev/null 2>&1 &
    GUARD_PID=\$!
    echo "\${GUARD_PID}" > "\${STAGE}/kms-guard.pid"

    # Snapshot original zram0 / RAM Plus state once, then swapoff + reset zram0 before hugepage harvest
    # (frees UNMOVABLE zsmalloc slabs AND detaches any UFS backing_dev; works with RAM Plus ON or OFF).
    # In fast-restart mode, if clean RAM-only temp zram0 is already active, keep it as-is.
    if [ "\${DISABLE_ZRAM}" = "1" ] && [ -b "\${ZRAM_DEV}" ]; then
        CUR_ZRAM_SIZE="\$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)"
        if [ "\${ONEOS_FAST_RESTART:-0}" = "1" ] && [ "\${CUR_ZRAM_SIZE}" = "\${TEMP_ZRAM_BYTES}" ] && grep -q "^/dev/block/zram0" /proc/swaps 2>/dev/null; then
            ZRAM_TEMP_ACTIVE=1
            echo "    Fast restart: reusing active clean RAM-only temp zram0"
        else
            if [ ! -f "\${STAGE}/zram.state" ] && [ "\${CUR_ZRAM_SIZE}" != "\${TEMP_ZRAM_BYTES}" ]; then
                ORIG_ZRAM_ACTIVE=0
                grep -q "^/dev/block/zram0" /proc/swaps 2>/dev/null && ORIG_ZRAM_ACTIVE=1
                ORIG_ZRAM_SIZE="\${CUR_ZRAM_SIZE}"
                ORIG_ZRAM_BACKING="\$(cat /sys/block/zram0/backing_dev 2>/dev/null || echo none)"
                ORIG_ZRAM_ALGO="\$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null || true)"
                cat > "\${STAGE}/zram.state" <<ZSTATE
ORIG_ZRAM_ACTIVE=\${ORIG_ZRAM_ACTIVE}
ORIG_ZRAM_SIZE=\${ORIG_ZRAM_SIZE}
ORIG_ZRAM_BACKING=\${ORIG_ZRAM_BACKING}
ORIG_ZRAM_ALGO=\${ORIG_ZRAM_ALGO}
ZSTATE
            fi
            swapoff "\${ZRAM_DEV}" 2>/dev/null || true
            echo 1 > /sys/block/zram0/reset 2>/dev/null || true
            echo "    Disabled & reset \${ZRAM_DEV} temporarily (freed UNMOVABLE zsmalloc slabs before hugepage harvest)"
        fi
    fi

    # Flush page/slab caches & compact RAM aggressively now that Android and zram slabs are gone
    echo 1000 > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true
    echo 1 > /proc/sys/vm/compact_unevictable_allowed 2>/dev/null || true
    echo 100 > /proc/sys/vm/extfrag_threshold 2>/dev/null || true
    sync
    for _c in 1 2; do
        echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
        sleep 0.5
    done
    echo "    MemAvailable AFTER One UI stop:  \$(grep '^MemAvailable:' /proc/meminfo | tr -s ' ') (\$(grep '^AnonPages:' /proc/meminfo | tr -s ' '))"
elif [ "\${SWITCH_MODE}" = "freeze" ]; then
    stop_display_services
    am kill-all 2>/dev/null || true
    FROZEN_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 ~ /(crosvm|dnsmasq|adbd|oneos-ios-drm|audioserver|mediaserver|mediacodec|surfaceflinger|system_server)/ { next }
        \$2 ~ /^u[0-9]+_a[0-9]+$/ || \$3 == "com.sec.android.app.launcher" || \$3 == "com.android.systemui" { printf "%s ", \$1 }
    ')"
    [ -n "\${FROZEN_PIDS}" ] && kill -STOP \${FROZEN_PIDS} 2>/dev/null || true
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
else
    stop_display_services
fi

# Load or harvest gh_hugepage_reserve AFTER One UI is down (maximum unfragmented physical RAM!)
HP_DIR=/data/adb/modules/gh-hugepage-reserve
HP_PARAM=/sys/module/gh_hugepage_reserve/parameters
TARGET_PAGES=\$(( (MAX_MEM_MIB + 128) / 2 ))
if [ ! -d "\${HP_PARAM}" ]; then
    echo "==> Configuring & loading gh_hugepage_reserve with One UI stopped (system_reserve_mb=768, One UI CMA cap=2048)..."
    if [ -d "\${HP_DIR}" ]; then
        [ -f "\${HP_DIR}/settings.prop.bak" ] || cp "\${HP_DIR}/settings.prop" "\${HP_DIR}/settings.prop.bak" 2>/dev/null || true
        cat > "\${HP_DIR}/settings.prop" <<'HPROP'
pool_want=512
pool_want_with_cma=2048
cma_reservoir_floor_mb=1536
cma_movable_lever=hook
system_reserve_mb=768
boot_acquire=3
boot_acquire_runs=3
boot_acquire_wait=25
HPROP
        chmod 644 "\${HP_DIR}/settings.prop" 2>/dev/null || true
    fi
    rm -f "\${HP_DIR}/disable" "\${HP_DIR}/crash" "\${HP_DIR}/stamp"
    GH_BOOT=0 sh "\${HP_DIR}/load.sh" || true
fi
if [ -d "\${HP_PARAM}" ] && [ "\${SWITCH_MODE}" = "full" ]; then
    CUR_AVAIL="\$(cat "\${HP_PARAM}/pool_avail" 2>/dev/null || echo 0)"
    if [ "\${ONEOS_FAST_RESTART:-0}" = "1" ] && [ "\${CUR_AVAIL}" -ge 2560 ] 2>/dev/null; then
        echo "==> Fast restart: reusing existing hugepage pool (avail=\${CUR_AVAIL} x 2 MiB = \$((CUR_AVAIL * 2)) MiB; skipping 45s harvest)"
        echo 1 > /proc/sys/vm/drop_caches 2>/dev/null || true
    else
    # Wait/cancel any background boot_acquire first so pool_want update always takes effect
    echo 0 > "\${HP_PARAM}/acquire" 2>/dev/null || true
    w=0
    while [ "\$w" -lt 10 ]; do
        case "\$(cat "\${HP_PARAM}/refill_stat" 2>/dev/null || true)" in *acquire_active=0*) break ;; esac
        w=\$((w + 1)); sleep 0.5
    done
    ORIG_ACQ_FLOOR="\$(cat "\${HP_PARAM}/acquire_mem_floor_mb" 2>/dev/null || true)"
    ORIG_CMA_FLOOR="\$(cat "\${HP_PARAM}/cma_reservoir_floor_mb" 2>/dev/null || true)"
    ORIG_BYPASS_FLOOR="\$(cat "\${HP_PARAM}/cma_bypass_floor_mb" 2>/dev/null || true)"
    echo 64 > "\${HP_PARAM}/acquire_mem_floor_mb" 2>/dev/null || true
    echo 64 > "\${HP_PARAM}/cma_reservoir_floor_mb" 2>/dev/null || true
    echo 64 > "\${HP_PARAM}/cma_bypass_floor_mb" 2>/dev/null || true
    echo 1 > "\${HP_PARAM}/acquire_drop_slab" 2>/dev/null || true
    POOL_MAX="\$(cat "\${HP_PARAM}/pool_size_max" 2>/dev/null || echo 4972)"
    [ "\${TARGET_PAGES}" -gt "\${POOL_MAX}" ] 2>/dev/null && TARGET_PAGES="\${POOL_MAX}"
    echo "==> Harvesting maximum 2 MiB hugepages (pool_size_max=\${POOL_MAX}, target=\${TARGET_PAGES} pages = \$((TARGET_PAGES * 2)) MiB, floors=64/64/64 MiB)..."
    echo 1 > "\${HP_PARAM}/moveable_to_cma_gfp_cma_hook" 2>/dev/null || true
    echo "\${POOL_MAX}" > "\${HP_PARAM}/pool_want_with_cma" 2>/dev/null || true
    echo "\${TARGET_PAGES}" > "\${HP_PARAM}/pool_want" 2>/dev/null || true
    echo 1 > "\${HP_PARAM}/reconcile" 2>/dev/null || true
    sleep 1
    PREV_CUR=-1
    for pass in 1 2 3; do
        A1="\$(cat "\${HP_PARAM}/pool_avail" 2>/dev/null || echo 0)"
        A2="\$(cat "\${HP_PARAM}/pool_avail_cma_able" 2>/dev/null || echo 0)"
        CUR="\$A1"; [ "\$A2" -gt "\$A1" ] 2>/dev/null && CUR="\$A2"
        [ "\$CUR" -ge "\$TARGET_PAGES" ] 2>/dev/null && break
        [ "\$pass" -gt 1 ] && [ "\$CUR" -le "\$PREV_CUR" ] 2>/dev/null && break
        PREV_CUR="\$CUR"
        echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
        echo "    acquire=3 pass \${pass}/3 (pool_want=\$(cat "\${HP_PARAM}/pool_want"), avail=\${A1}, cma_able=\${A2}, pool_cma=\$(cat "\${HP_PARAM}/pool_cma"))..."
        echo 3 > "\${HP_PARAM}/acquire" 2>/dev/null || echo 2 > "\${HP_PARAM}/acquire" 2>/dev/null || true
        w=0
        while [ "\$w" -lt 25 ]; do
            ST="\$(cat "\${HP_PARAM}/refill_stat" 2>/dev/null || true)"
            case "\$ST" in *acquire_active=0*) break ;; esac
            w=\$((w + 1)); sleep 1
        done
    done
    # Stage 2 harvest: provision clean 10 GiB RAM-only zram0 (0 UFS I/O) + swappiness=200 BEFORE
    # final reclaim passes so ~220 MiB of idle native-daemon AnonPages compress to ~55 MiB in zram0,
    # freeing additional contiguous 2 MiB blocks for the hugepage pool AND preparing crosvm Phase 2.
    if [ "\${DISABLE_ZRAM}" = "1" ] && [ -b "\${ZRAM_DEV}" ]; then
        swapoff "\${ZRAM_DEV}" 2>/dev/null || true
        echo 1 > /sys/block/zram0/reset 2>/dev/null || true
        echo lzo-rle > /sys/block/zram0/comp_algorithm 2>/dev/null || echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
        echo "\${TEMP_ZRAM_BYTES}" > /sys/block/zram0/disksize 2>/dev/null || true
        if mkswap "\${ZRAM_DEV}" >/dev/null 2>&1 && swapon "\${ZRAM_DEV}" 2>/dev/null; then
            ZRAM_TEMP_ACTIVE=1
            ZRAM_GB="\$(awk -v b="\${TEMP_ZRAM_BYTES}" 'BEGIN{printf "%.0f", b/1073741824}')"
            echo "    Provisioned clean RAM-only temp zram0 (\${ZRAM_GB} GiB, no UFS writeback)"
        fi
    fi
    echo 200 > /proc/sys/vm/swappiness 2>/dev/null || echo 100 > /proc/sys/vm/swappiness 2>/dev/null || true
    # Proactively compress idle native-daemon AnonPages (~220 MiB -> ~55 MiB in RAM-only zram0) via GKI 6.6 cgroup v2 memory.reclaim
    if [ -w /sys/fs/cgroup/memory.reclaim ]; then
        timeout 4 sh -c 'echo 536870912 > /sys/fs/cgroup/memory.reclaim' 2>/dev/null || true
        echo "    cgroup memory.reclaim done (AnonPages now: \$(awk '/^AnonPages:/{print \$2}' /proc/meminfo 2>/dev/null) kB)"
    fi
    # Follow-up acquire=3, 2, 1 sweeps with clean zram0 + swappiness=200 to compress idle daemon AnonPages
    for mode in 3 2 1; do
        A1="\$(cat "\${HP_PARAM}/pool_avail" 2>/dev/null || echo 0)"
        [ "\${A1}" -ge "\${TARGET_PAGES}" ] 2>/dev/null && break
        echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
        echo "    stage2 acquire=\${mode} sweep (avail=\${A1}, anon=\$(awk '/^AnonPages:/{print \$2}' /proc/meminfo 2>/dev/null) kB)..."
        echo "\${mode}" > "\${HP_PARAM}/acquire" 2>/dev/null || true
        w=0
        while [ "\$w" -lt 20 ]; do
            ST="\$(cat "\${HP_PARAM}/refill_stat" 2>/dev/null || true)"
            case "\$ST" in *acquire_active=0*) break ;; esac
            w=\$((w + 1)); sleep 1
        done
    done
    echo "    refill_stat: \$(cat "\${HP_PARAM}/refill_stat" 2>/dev/null | tr '\n' ' ')"
    fi
fi

# Fallback: ensure clean 10 GiB RAM-only zram0 is active before crosvm Phase 2 if Stage 2 didn't run
if [ "\${DISABLE_ZRAM}" = "1" ] && [ "\${ZRAM_TEMP_ACTIVE}" != "1" ] && [ -b "\${ZRAM_DEV}" ]; then
    swapoff "\${ZRAM_DEV}" 2>/dev/null || true
    echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    echo lzo-rle > /sys/block/zram0/comp_algorithm 2>/dev/null || echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
    echo "\${TEMP_ZRAM_BYTES}" > /sys/block/zram0/disksize 2>/dev/null || true
    if mkswap "\${ZRAM_DEV}" >/dev/null 2>&1 && swapon "\${ZRAM_DEV}" 2>/dev/null; then
        ZRAM_TEMP_ACTIVE=1
        ZRAM_GB="\$(awk -v b="\${TEMP_ZRAM_BYTES}" 'BEGIN{printf "%.0f", b/1073741824}')"
        echo "    Provisioned clean RAM-only temp zram0 (\${ZRAM_GB} GiB, no UFS writeback) for crosvm Phase 2"
    fi
fi

A1="\$(cat "\${HP_PARAM}/pool_avail" 2>/dev/null || echo 0)"
A2="\$(cat "\${HP_PARAM}/pool_avail_cma_able" 2>/dev/null || echo 0)"
AVAIL="\$A1"
[ "\$A2" -gt "\$A1" ] 2>/dev/null && AVAIL="\$A2"
POOL_MIB=\$(( AVAIL * 2 ))
# Gunyah SM8750 Stage-2 accepts up to ~1536 MiB of coalesced non-CMA 4 KiB tail cleanly (178 ms, ~10k entries)
# when capped against non-CMA host headroom (HOST_RESERVE_MB) so buddy order-4..8 blocks stay healthy and
# Adreno 830 KGSL always retains >=768 MiB non-CMA (~1.0 GiB total MemAvailable).
# Reserve 32 MiB of 2 MiB folios for crosvm boot regions (6 MiB) + GH-FB (10 MiB) + Drm2KgslPool (8 MiB) + 8 MiB margin.
HOST_AVAIL_MIB="\$(awk '/^MemAvailable:/{print int(\$2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
HOST_CMA_FREE_MIB="\$(awk '/^CmaFree:/{print int(\$2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
HOST_NONCMA_MIB=\$(( HOST_AVAIL_MIB - HOST_CMA_FREE_MIB ))
[ "\${HOST_NONCMA_MIB}" -lt 0 ] && HOST_NONCMA_MIB=0
SAFE_TAIL_MIB=\$(( HOST_NONCMA_MIB - HOST_RESERVE_MB ))
[ "\${SAFE_TAIL_MIB}" -lt 0 ] && SAFE_TAIL_MIB=0
EFF_COALESCE="\${COALESCE_MB}"
[ "\${EFF_COALESCE}" -gt "\${SAFE_TAIL_MIB}" ] && EFF_COALESCE="\${SAFE_TAIL_MIB}"
if [ "\${MEM_MIB}" = "0" ]; then
    MEM_MIB=\$(( ((POOL_MIB + EFF_COALESCE - 32) / 32) * 32 ))
    [ "\${MEM_MIB}" -gt "\${MAX_MEM_MIB}" ] && MEM_MIB="\${MAX_MEM_MIB}"
    if [ "\${MEM_MIB}" -lt 2048 ]; then
        [ "\${POOL_MIB}" -ge 1024 ] && MEM_MIB=1664 || MEM_MIB=2048
    fi
fi
echo "==> Hugepages: avail=\${A1}, cma_able=\${A2} (\${POOL_MIB} MiB 2 MiB folios) + coalesce=\${EFF_COALESCE}/\${COALESCE_MB} MiB (host_noncma=\${HOST_NONCMA_MIB} MiB, reserve=\${HOST_RESERVE_MB} MiB) -> VM --mem \${MEM_MIB} MiB"

[ -w /sys/class/sec/tsp/enabled ] && echo 2,1 > /sys/class/sec/tsp/enabled 2>/dev/null || true
[ -w /sys/class/sec/tsp/input/enabled ] && echo 1 > /sys/class/sec/tsp/input/enabled 2>/dev/null || true

rm -f "\${READY_FILE}" "\${STAGE}/crosvm.pid" "\${STAGE}/crosvm.sock" \
      "\${STAGE}/logs/console.log" "\${STAGE}/logs/sbsa.log" "\${STAGE}/logs/crosvm.log"

echo "==> Starting KMS sentinel (lock=\${LOCK_FILE}; Vol+ + Vol- 1.5s returns to One UI)..."
"\${STAGE}/oneos-ios-drm" --kms-sentinel \
    --lock "\${LOCK_FILE}" \
    --ready-file "\${READY_FILE}" \
    --pid-file "\${STAGE}/crosvm.pid" \
    --stop-cmd "timeout 5 \${STAGE}/crosvm stop \${STAGE}/crosvm.sock" &
SENTINEL_PID=\$!

n=0
while [ "\$n" -lt 30 ] && [ ! -f "\${READY_FILE}" ]; do
    n=\$((n + 1)); sleep 0.1
done

EXTRA_INPUT=""
[ -n "\${TOUCH_DEV}" ] && EXTRA_INPUT="--input evdev[path=\${TOUCH_DEV}]"
EXTRA_NET=""
if [ "\${ENABLE_WIFI:-1}" = "1" ] && [ -x "\${STAGE}/oneos-wifi-bridge" ]; then
    rm -f "\${STAGE}/wifi.ready" "\${STAGE}/wifi.mac" "\${STAGE}/logs/wifi-bridge.log"
    echo "==> Starting direct host Wi-Fi bridge (\${WIFI_TAP} <-> \${WIFI_IFACE}, AF_PACKET + nl80211)..."
    "\${STAGE}/oneos-wifi-bridge" \
        --tap "\${WIFI_TAP}" \
        --wlan "\${WIFI_IFACE}" \
        --state-dir "\${STAGE}" \
        --mac-file "\${STAGE}/wifi.mac" \
        --ready-file "\${STAGE}/wifi.ready" \
        > "\${STAGE}/logs/wifi-bridge.log" 2>&1 &
    WIFI_BRIDGE_PID=\$!
    echo "\${WIFI_BRIDGE_PID}" > "\${STAGE}/wifi-bridge.pid"
    n=0
    while [ "\$n" -lt 50 ] && [ ! -f "\${STAGE}/wifi.ready" ] && kill -0 "\${WIFI_BRIDGE_PID}" 2>/dev/null; do
        n=\$((n + 1)); sleep 0.1
    done
    if [ -f "\${STAGE}/wifi.ready" ] && [ -s "\${STAGE}/wifi.mac" ]; then
        WIFI_MAC="\$(tr -d '\r\n ' < "\${STAGE}/wifi.mac")"
        EXTRA_NET="--virtio-mmio-net --net tap-name=\${WIFI_TAP},mac=\${WIFI_MAC}"
        echo "    Wi-Fi bridge ready: tap=\${WIFI_TAP} mac=\${WIFI_MAC}"
    else
        echo "    WARNING: Wi-Fi bridge did not become ready (see \${STAGE}/logs/wifi-bridge.log); continuing without Wi-Fi"
    fi
fi
EXTRA_AUDIO=""
EXTRA_BRIDGE=""
if [ -x "\${STAGE}/oneos-hw-bridge" ]; then
    rm -f "\${STAGE}/hw-bridge.sock" "\${STAGE}/hw-bridge.ready" "\${STAGE}/buttons.sock" "\${STAGE}/motion.sock" "\${STAGE}/audio.sock" "\${STAGE}/logs/hw-bridge.log"
    echo "==> Starting HAL-free hardware bridge (brightness/ALS/battery/thermal/haptics + buttons + QRTR SSC sensors + direct libagm audio)..."
    HW_EXTRA_ARGS=""
    [ -f "\${STAGE}/buttons-input.json" ] && HW_EXTRA_ARGS="\${HW_EXTRA_ARGS} --buttons-socket \${STAGE}/buttons.sock"
    [ -f "\${STAGE}/motion-input.json" ] && HW_EXTRA_ARGS="\${HW_EXTRA_ARGS} --motion-socket \${STAGE}/motion.sock"
    [ "\${ENABLE_AUDIO}" = "1" ] && HW_EXTRA_ARGS="\${HW_EXTRA_ARGS} --audio-socket \${STAGE}/audio.sock"
    LD_LIBRARY_PATH="/system/lib64:/vendor/lib64" \
    ONEOS_KMS_DIM_SOCK="\${STAGE}/kms-dim.sock" \
    "\${STAGE}/oneos-hw-bridge" \
        --socket "\${STAGE}/hw-bridge.sock" \
        \${HW_EXTRA_ARGS} \
        --ready-file "\${STAGE}/hw-bridge.ready" \
        > "\${STAGE}/logs/hw-bridge.log" 2>&1 &
    HW_BRIDGE_PID=\$!
    echo "\${HW_BRIDGE_PID}" > "\${STAGE}/hw-bridge.pid"
    n=0
    while [ "\$n" -lt 80 ] && [ ! -f "\${STAGE}/hw-bridge.ready" ] && kill -0 "\${HW_BRIDGE_PID}" 2>/dev/null; do
        n=\$((n + 1)); sleep 0.1
    done
    if [ -f "\${STAGE}/hw-bridge.ready" ] && [ -S "\${STAGE}/hw-bridge.sock" ]; then
        EXTRA_BRIDGE="--virtio-mmio-bridge \${STAGE}/hw-bridge.sock"
        if [ -S "\${STAGE}/buttons.sock" ] && [ -f "\${STAGE}/buttons-input.json" ]; then
            EXTRA_INPUT="\${EXTRA_INPUT} --input custom[path=\${STAGE}/buttons.sock,config-path=\${STAGE}/buttons-input.json]"
        fi
        if [ -S "\${STAGE}/motion.sock" ] && [ -f "\${STAGE}/motion-input.json" ]; then
            EXTRA_INPUT="\${EXTRA_INPUT} --input custom[path=\${STAGE}/motion.sock,config-path=\${STAGE}/motion-input.json]"
        fi
        if [ "\${ENABLE_AUDIO}" = "1" ] && [ -S "\${STAGE}/audio.sock" ]; then
            EXTRA_AUDIO="--virtio-mmio-snd --virtio-snd backend=socket,playback_path=\${STAGE}/audio.sock,capture=true,num_output_streams=2"
        fi
        echo "    Hardware bridge ready: \$(tr -d '\r\n' < "\${STAGE}/hw-bridge.ready") (buttons=\$([ -S "\${STAGE}/buttons.sock" ] && echo on || echo off), motion=\$([ -S "\${STAGE}/motion.sock" ] && echo on || echo off), audio=\$([ -S "\${STAGE}/audio.sock" ] && echo on || echo off))"
    else
        echo "    WARNING: Hardware bridge did not become ready (see \${STAGE}/logs/hw-bridge.log); continuing without it"
    fi
fi
EXTRA_MEDIA=""
PRE_ALLOC_ARG="drm-host-mb=8"
if [ "\${ENABLE_MEDIA:-1}" = "1" ]; then
    MEDIA_DEVS=""
    [ -c /dev/video32 ] && MEDIA_DEVS="\${MEDIA_DEVS} --virtio-media kind=decoder,backend=msm-vidc"
    [ -c /dev/video33 ] && MEDIA_DEVS="\${MEDIA_DEVS} --virtio-media kind=encoder,backend=msm-vidc"
    if [ -n "\${MEDIA_DEVS}" ]; then
        PRE_ALLOC_ARG="\${PRE_ALLOC_ARG},media-host-mb=\${MEDIA_POOL_MB}"
        EXTRA_MEDIA="--virtio-mmio-media\${MEDIA_DEVS}"
        echo "==> Direct HAL-free hardware video codec enabled (msm_vidc /dev/video32+/dev/video33, media-host-mb=\${MEDIA_POOL_MB} MiB)"
    fi
fi
EXTRA_AFF=""
[ -n "\${CPU_AFFINITY}" ] && [ "\${CPU_AFFINITY}" != "none" ] && EXTRA_AFF="--cpu-affinity \${CPU_AFFINITY}"

BLK_OPTS=""
[ "\${DIRECT_IO:-0}" = "1" ] && BLK_OPTS=",direct=true,block-size=4096"
if [ -r /proc/sys/kernel/io_uring_disabled ] && [ "\$(cat /proc/sys/kernel/io_uring_disabled 2>/dev/null || echo 1)" = "0" ]; then
    BLK_OPTS="\${BLK_OPTS},async-executor=uring"
fi

[ -f "\${STAGE}/data.img" ] || truncate -s 16G "\${STAGE}/data.img"
echo "\${MEM_MIB}" > "\${STAGE}/last_mem"
: > "\${STAGE}/logs/crosvm.log"
: > "\${STAGE}/logs/console.log"

echo "==> Launching zero-copy KMS crosvm (mem=\${MEM_MIB} MiB, parcel=\${PARCEL_MB} MiB, coalesce=\${COALESCE_MB} MiB, blk=\${BLK_OPTS:-default}, cpus=\${VCPUS}, thermal=\${THERMAL}, planes=\${PLANES}, touch=\${TOUCH_DEV:-none})..."
DROIDVM_SHIM_PARCEL_MB="\${PARCEL_MB}" \
NCTX_PWR_CONSTRAINT="\${NCTX_PWR_CONSTRAINT}" \
NCTX_PWR_ENTER="\${NCTX_PWR_ENTER}" \
NCTX_PWR_HOLD_MS="\${NCTX_PWR_HOLD_MS}" \
DRM2KGSL_PWR_HOLD_MS="\${NCTX_PWR_HOLD_MS}" \
DRM2KGSL_VCPU_UCLAMP_MIN="\${DRM2KGSL_UCLAMP_MIN}" \
DRM2KGSL_PWR_CONSTRAINT_MIN_RATE="\${DRM2KGSL_PWR_MIN_RATE}" \
ONEOS_KMS_DIM_SOCK="\${STAGE}/kms-dim.sock" \
"\${STAGE}/crosvm" run \
    --hypervisor gunyah \
    --disable-sandbox \
    --protected-vm-pseudo-unprotected \
    --prepare-lend-mthp-mode chunked \
    --mem "\${MEM_MIB}" \
    --cpus "\${VCPUS}" \
    --cpu-capacity "\${CPU_CAP}" \
    \${CPU_CLUSTERS} \
    \${EXTRA_AFF} \
    --virt-cpufreq-upstream \
    --bios "\${STAGE}/edk2-gunyah.fd" \
    --block path="\${STAGE}/droidvm-disk.img",ro=true \
    --virtio-mmio-block "\${STAGE}/os.img",ro=true\${BLK_OPTS} \
    --virtio-mmio-block "\${STAGE}/systemos.img",ro=true\${BLK_OPTS} \
    --virtio-mmio-block "\${STAGE}/app.img",ro=true\${BLK_OPTS} \
    --virtio-mmio-block "\${STAGE}/data.img",ro=false\${BLK_OPTS} \
    --virtio-mmio-block "\${STAGE}/data.seed",ro=true \
    --virtio-mmio-edge-irq \
    --simplefb width="\${GUEST_WIDTH}",height="\${GUEST_HEIGHT}" \
    --virtio-mmio-gpu \
    --gpu backend=virglrenderer,context-types=drm,udmabuf=true,displays=[[mode=windowed[\${GUEST_WIDTH},\${GUEST_HEIGHT}],refresh-rate=120]] \
    --pre-alloc "\${PRE_ALLOC_ARG}" \
    --kms-display card=/dev/dri/card0,screen=gpu-0,takeover=external,planes="\${PLANES}" \
    --virtio-mmio-input \${EXTRA_INPUT} \
    \${EXTRA_NET} \
    \${EXTRA_AUDIO} \
    \${EXTRA_MEDIA} \
    \${EXTRA_BRIDGE} \
    --dump-device-tree-blob "\${STAGE}/logs/guest-fdt.dtb" \
    --serial type=file,path="\${STAGE}/logs/console.log",hardware=serial,num=1,console=true \
    --serial type=file,path="\${STAGE}/logs/sbsa.log",hardware=sbsa,num=1 \
    --socket "\${STAGE}/crosvm.sock" \
    > "\${STAGE}/logs/crosvm.log" 2>&1 &
CROSVM_PID=\$!
echo "\${CROSVM_PID}" > "\${STAGE}/crosvm.pid"

# Post-boot watcher: once iOS reaches zero-copy GPU scanout, clear KernelSU crash-guard
# stamp and only trim host page cache if MemAvailable drops below 1200 MiB (keeping hot APFS
# reads cached in free host RAM for faster app launches).
(
    _w=0
    while [ "\$_w" -lt 60 ] && kill -0 "\${CROSVM_PID}" 2>/dev/null; do
        if grep -q "kms: first direct dmabuf scanout" "\${STAGE}/logs/crosvm.log" 2>/dev/null; then
            rm -f "\${KSU_BOOT_DIR}/boot.stamp" 2>/dev/null || true
            sleep 5
            _ma=\$(awk '/^MemAvailable:/{print \$2; exit}' /proc/meminfo 2>/dev/null || echo 2000000)
            [ "\${_ma:-0}" -lt 1228800 ] && echo 1 > /proc/sys/vm/drop_caches 2>/dev/null || true
            sleep 40
            if kill -0 "\${CROSVM_PID}" 2>/dev/null; then
                _ma=\$(awk '/^MemAvailable:/{print \$2; exit}' /proc/meminfo 2>/dev/null || echo 2000000)
                [ "\${_ma:-0}" -lt 1228800 ] && echo 1 > /proc/sys/vm/drop_caches 2>/dev/null || true
            fi
            break
        fi
        _w=\$((_w + 1)); sleep 2
    done
) </dev/null >/dev/null 2>&1 &

# Wait until sentinel exits (Vol+ + Vol- chord OR crosvm exited) -> trap restores One UI cleanly
wait "\${SENTINEL_PID}" || true
EOF

adb push "${SESSION_SCRIPT}" "${STAGE}/run-kms.sh.new" >/dev/null
adb shell "su -c 'chmod 755 ${STAGE}/run-kms.sh.new && mv -f ${STAGE}/run-kms.sh.new ${STAGE}/run-kms.sh'"
if [ "${STAGE_ONLY}" = "1" ]; then
    echo "==> Staged ${STAGE}/run-kms.sh (--stage-only; not launching)."
    exit 0
fi
FAST_RESTART_ENV=""
if [ "${RESTART_IOS}" = "1" ]; then
    if adb shell "su -c '[ -S ${STAGE}/crosvm.sock ]'" >/dev/null 2>&1; then
        if ! adb shell "su -c '[ -f ${STAGE}/run-kms.pid ]'" >/dev/null 2>&1; then
            echo "WARNING: active iOS session was started before fast-restart support; stopping VM will reboot once to One UI." >&2
            adb shell "su -c 'timeout 5 ${STAGE}/crosvm stop ${STAGE}/crosvm.sock >/dev/null 2>&1 || true'"
            exit 0
        fi
        echo "==> Fast in-place iOS restart: stopping running crosvm cleanly (keeping One UI stopped & hugepage pool intact)..."
        adb shell "su -c '
            touch ${STAGE}/.restart-ios.once
            timeout 5 ${STAGE}/crosvm stop ${STAGE}/crosvm.sock >/dev/null 2>&1 || true
            w=0; term_sent=0
            while [ \"\$w\" -lt 80 ]; do
                c_alive=0; r_alive=0; vms=0
                cp=\"\"
                if [ -f ${STAGE}/crosvm.pid ]; then
                    cp=\$(cat ${STAGE}/crosvm.pid 2>/dev/null || true)
                    [ -n \"\$cp\" ] && kill -0 \"\$cp\" 2>/dev/null && c_alive=1
                fi
                if [ -f ${STAGE}/run-kms.pid ]; then
                    rp=\$(cat ${STAGE}/run-kms.pid 2>/dev/null || true)
                    [ -n \"\$rp\" ] && kill -0 \"\$rp\" 2>/dev/null && r_alive=1
                fi
                if [ -r /sys/module/gh_hugepage_reserve/parameters/refill_stat ]; then
                    grep -q \"^active_vms=0\$\" /sys/module/gh_hugepage_reserve/parameters/refill_stat 2>/dev/null || vms=1
                fi
                if [ \"\$c_alive\" = \"0\" ] && [ \"\$r_alive\" = \"0\" ] && [ \"\$vms\" = \"0\" ]; then
                    break
                fi
                # If crosvm already tore down all vCPUs + KMS + virglrenderer (drm_renderer_fini)
                # and is only stuck in post-GPU device drop futex, SIGTERM releases /dev/gunyah cleanly.
                if [ \"\$w\" -ge 20 ] && [ \"\$term_sent\" = \"0\" ] && [ \"\$c_alive\" = \"1\" ] && [ -n \"\$cp\" ]; then
                    if grep -q \"drm_renderer_fini\" ${STAGE}/logs/crosvm.log 2>/dev/null; then
                        kill -TERM \"\$cp\" 2>/dev/null || true
                        term_sent=1
                    fi
                fi
                w=\$((w + 1)); sleep 0.25
            done
            rm -f ${STAGE}/.restart-ios.once
            if [ \"\$c_alive\" = \"1\" ] || [ \"\$vms\" = \"1\" ]; then
                echo \"ERROR: previous Gunyah VM did not exit cleanly (crosvm=\$c_alive active_vms=\$vms); aborting fast restart\" >&2
                exit 1
            fi
        '"
        FAST_RESTART_ENV="ONEOS_FAST_RESTART=1 "
        echo "    Previous iOS VM exited cleanly (active_vms=0); relaunching in-place..."
    else
        if adb shell "su -c '[ \"\$(getprop init.svc.zygote 2>/dev/null)\" = \"stopped\" ] && [ \"\$(cat /sys/module/gh_hugepage_reserve/parameters/pool_avail 2>/dev/null || echo 0)\" -ge 2560 ]'" >/dev/null 2>&1; then
            FAST_RESTART_ENV="ONEOS_FAST_RESTART=1 "
            echo "==> --restart-ios: One UI already stopped with warm hugepage pool; launching fast in-place."
        else
            echo "==> --restart-ios: no active crosvm socket found; performing normal launch."
        fi
    fi
fi
if [ "${DETACH}" = "1" ]; then
    adb shell "su -c ': >${STAGE}/logs/kms-session.log && nohup setsid env ${FAST_RESTART_ENV}sh ${STAGE}/run-kms.sh >${STAGE}/logs/kms-session.log 2>&1 </dev/null &' </dev/null >/dev/null 2>&1" </dev/null >/dev/null 2>&1
    echo "==> Detached KMS session started on S25; waiting for RAM harvest & crosvm launch..."
    for _ in $(seq 1 40); do
        if adb shell "su -c 'grep -q \"Launching zero-copy KMS crosvm\" ${STAGE}/logs/kms-session.log 2>/dev/null'"; then
            break
        fi
        sleep 2
    done
    adb shell "su -c 'cat ${STAGE}/logs/kms-session.log'"
else
    adb shell "su -c 'chmod 755 ${STAGE}/run-kms.sh && ${FAST_RESTART_ENV}sh ${STAGE}/run-kms.sh'"
fi
