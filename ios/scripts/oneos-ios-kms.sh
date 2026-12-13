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
MAX_MEM_MIB="${MAX_MEM_MIB:-6144}"
VCPUS="${VCPUS:-4}"
CPU_AFFINITY="${CPU_AFFINITY:-0=2:1=3:2=6:3=7}"
PLANES="${KMS_PLANES:-single}"          # single (1080x2340) | split (QHD+)
ENABLE_AUDIO=0
PUSH=1
DETACH=1

usage() {
    cat <<'EOF'
Usage: ios/scripts/oneos-ios-kms.sh [options]

Options:
  --mode fast|freeze|full   One UI background handling (default: full)
  --fast | --freeze | --full
  --mem MiB                 Explicit guest RAM in MiB (default: auto up to 6144 MiB)
  --max-mem MiB             Auto-fit RAM ceiling (default: 6144 MiB)
  --planes single|split     SDE KMS plane mode (default: single for 1080x2340)
  --audio                   Enable virtio-mmio-snd (AAudio)
  --no-push                 Skip pushing crosvm/udmabuf/sentinel/boot disk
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
        --planes)     PLANES="$2"; shift 2 ;;
        --audio)      ENABLE_AUDIO=1; shift ;;
        --no-push)    PUSH=0; shift ;;
        --foreground) DETACH=0; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "ERROR: unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

CROSVM="${REPO_ROOT}/out/ios/crosvm/crosvm-android-arm64"
EDK2="${REPO_ROOT}/out/ios/edk2/edk2-gunyah-release-ecam.fd"
BOOT_DISK="${REPO_ROOT}/out/ios/efi/droidvm-disk.img"
MODS_DIR="${REPO_ROOT}/out/ios/host-mods/android15-6.6"
SENTINEL_BIN="${REPO_ROOT}/out/ios/display/oneos-ios-drm"

echo "==> Checking ADB and root..."
adb shell 'su -c id' | grep -q 'uid=0' || { echo "ERROR: root not active on S25." >&2; exit 1; }

if [ "${PUSH}" = "1" ]; then
    for f in "${CROSVM}" "${BOOT_DISK}" "${SENTINEL_BIN}" "${MODS_DIR}/udmabuf-gki-6.6.ko"; do
        [ -f "$f" ] || { echo "ERROR: missing build artifact: $f" >&2; exit 1; }
    done
    echo "==> Staging zero-copy KMS stack (crosvm, udmabuf msm_prime, sentinel, boot disk)..."
    adb shell "mkdir -p ${STAGE}/mods ${STAGE}/logs"
    adb push "${CROSVM}" "${STAGE}/crosvm" >/dev/null
    adb push "${SENTINEL_BIN}" "${STAGE}/oneos-ios-drm" >/dev/null
    adb push "${MODS_DIR}/udmabuf-gki-6.6.ko" "${STAGE}/mods/udmabuf-gki-6.6.ko" >/dev/null
    adb push "${BOOT_DISK}" "${STAGE}/droidvm-disk.img" >/dev/null
    [ -f "${EDK2}" ] && adb push "${EDK2}" "${STAGE}/edk2-gunyah.fd" >/dev/null
    adb shell "chmod 755 ${STAGE}/crosvm ${STAGE}/oneos-ios-drm"
fi

SESSION_SCRIPT="$(mktemp)"
trap 'rm -f "${SESSION_SCRIPT}"' EXIT
cat > "${SESSION_SCRIPT}" <<EOF
#!/system/bin/sh
set -e
STAGE="${STAGE}"
SWITCH_MODE="${MODE}"
MEM_MIB="${MEM_MIB}"
MAX_MEM_MIB="${MAX_MEM_MIB}"
VCPUS="${VCPUS}"
CPU_AFFINITY="${CPU_AFFINITY}"
PLANES="${PLANES}"
ENABLE_AUDIO="${ENABLE_AUDIO}"
LOCK_FILE="/data/local/tmp/crosvm-kms.lock"
READY_FILE="\${STAGE}/kms-lock.ready"
FROZEN_PIDS=""
SENTINEL_PID=""
ORIG_SWAPPINESS="\$(cat /proc/sys/vm/swappiness 2>/dev/null || echo 100)"

COMPOSER_SVC=""
for c in vendor.qti.hardware.display.composer vendor.qti.hardware.display.composer-service vendor.composer-hal-3-0 vendor.hwcomposer-3-0; do
    [ -n "\$(getprop init.svc.\$c)" ] && { COMPOSER_SVC="\$c"; break; }
done
[ -n "\${COMPOSER_SVC}" ] || COMPOSER_SVC="\$(getprop | sed -n 's/^\[init\.svc\.\([^]]*\)\]: \[running\]\$/\1/p' | grep -m1 -E 'hwcomposer|display\.composer|graphics\.composer' || true)"

restore_oneui() {
    echo "==> Restoring One UI (KMS mode=\${SWITCH_MODE})..."
    if [ -S "\${STAGE}/crosvm.sock" ]; then
        "\${STAGE}/crosvm" stop "\${STAGE}/crosvm.sock" >/dev/null 2>&1 || true
        sleep 2
    fi
    if [ -n "\${SENTINEL_PID}" ]; then
        kill -TERM "\${SENTINEL_PID}" 2>/dev/null || true
    fi
    rm -f "\${READY_FILE}"
    echo "crosvm_kms" > /sys/power/wake_unlock 2>/dev/null || true
    echo "\${ORIG_SWAPPINESS}" > /proc/sys/vm/swappiness 2>/dev/null || true
    if [ -n "\${FROZEN_PIDS}" ]; then
        kill -CONT \${FROZEN_PIDS} 2>/dev/null || true
    fi
    [ -n "\${COMPOSER_SVC}" ] && setprop ctl.start "\${COMPOSER_SVC}" 2>/dev/null || true
    sleep 0.3
    setprop ctl.start surfaceflinger 2>/dev/null || true
    echo "==> Returned to One UI cleanly."
}
trap restore_oneui EXIT INT TERM

echo "==> Stopping any previous iOS VM cleanly..."
if [ -S "\${STAGE}/crosvm.sock" ]; then
    "\${STAGE}/crosvm" stop "\${STAGE}/crosvm.sock" >/dev/null 2>&1 || true
    sleep 2
fi
if [ -f "\${STAGE}/crosvm.pid" ]; then
    OLD="\$(cat "\${STAGE}/crosvm.pid" 2>/dev/null || true)"
    [ -n "\${OLD}" ] && kill -TERM "\${OLD}" 2>/dev/null || true
    sleep 1
fi

echo "==> Loading Gunyah GKI 6.6 host modules (with kCFI-safe udmabuf msm_prime)..."
if [ ! -e /sys/module/gh_hugepage_reserve ]; then
    rm -f /data/adb/modules/gh-hugepage-reserve/disable /data/adb/modules/gh-hugepage-reserve/crash /data/adb/modules/gh-hugepage-reserve/stamp
    sh /data/adb/modules/gh-hugepage-reserve/post-fs-data.sh >/dev/null 2>&1 || true
    rm -f /data/adb/modules/gh-hugepage-reserve/stamp
fi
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

echo "==> Waking S25 display & acquiring wake_lock BEFORE freezing SystemUI..."
echo "crosvm_kms" > /sys/power/wake_lock 2>/dev/null || true
input keyevent KEYCODE_WAKEUP 2>/dev/null || true
sleep 1
BR="\$(cat /sys/class/backlight/panel0-backlight/brightness 2>/dev/null || cat /sys/class/backlight/panel/brightness 2>/dev/null || echo 0)"
echo "    panel brightness=\${BR}"

if [ "\${SWITCH_MODE}" = "full" ]; then
    echo "==> [full] Squeezing Android to zram (swappiness=180) + killing user apps + freezing One UI/SystemUI..."
    echo 180 > /proc/sys/vm/swappiness 2>/dev/null || true
    am kill-all 2>/dev/null || true
    KILL_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 ~ /(crosvm|dnsmasq|adbd|oneos-ios-drm|audioserver|mediaserver|mediacodec|surfaceflinger|system_server|zygote|ksud|magisk|kernelsu)/ { next }
        \$2 ~ /^u0_a[0-9]+$/ { printf "%s ", \$1 }
    ')"
    [ -n "\${KILL_PIDS}" ] && kill -9 \${KILL_PIDS} 2>/dev/null || true
    FROZEN_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 == "com.sec.android.app.launcher" || \$3 == "com.android.systemui" { printf "%s ", \$1 }
    ')"
    [ -n "\${FROZEN_PIDS}" ] && kill -STOP \${FROZEN_PIDS} 2>/dev/null || true
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
    echo 1 > /sys/module/gh_hugepage_reserve/parameters/manual_refill 2>/dev/null || true
    sleep 2
elif [ "\${SWITCH_MODE}" = "freeze" ]; then
    am kill-all 2>/dev/null || true
    FROZEN_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 ~ /(crosvm|dnsmasq|adbd|oneos-ios-drm|audioserver|mediaserver|mediacodec|surfaceflinger|system_server)/ { next }
        \$2 ~ /^u0_a[0-9]+$/ || \$3 == "com.sec.android.app.launcher" || \$3 == "com.android.systemui" { printf "%s ", \$1 }
    ')"
    [ -n "\${FROZEN_PIDS}" ] && kill -STOP \${FROZEN_PIDS} 2>/dev/null || true
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
fi

A1="\$(cat /sys/module/gh_hugepage_reserve/parameters/pool_avail 2>/dev/null || echo 0)"
A2="\$(cat /sys/module/gh_hugepage_reserve/parameters/pool_avail_cma_able 2>/dev/null || echo 0)"
AVAIL="\$A1"
[ "\$A2" -gt "\$A1" ] 2>/dev/null && AVAIL="\$A2"
POOL_MIB=\$(( AVAIL * 2 ))
if [ "\${MEM_MIB}" = "0" ]; then
    MEM_MIB=\$(( ((POOL_MIB - 96) / 64) * 64 ))
    [ "\${MEM_MIB}" -gt "\${MAX_MEM_MIB}" ] && MEM_MIB="\${MAX_MEM_MIB}"
    if [ "\${MEM_MIB}" -lt 2048 ]; then
        [ "\${POOL_MIB}" -ge 1024 ] && MEM_MIB=1664 || MEM_MIB=2048
    fi
fi
echo "==> Hugepages: avail=\${AVAIL} (\${POOL_MIB} MiB) -> VM --mem \${MEM_MIB} MiB"

# Detect Samsung sec_touchscreen evdev node dynamically
TOUCH_DEV=""
for d in /sys/class/input/event*; do
    name="\$(cat "\$d/device/name" 2>/dev/null || true)"
    if [ "\$name" = "sec_touchscreen" ]; then
        TOUCH_DEV="/dev/input/\$(basename "\$d")"
        break
    fi
done
echo "==> Touch evdev: \${TOUCH_DEV:-none}"

echo "==> Stopping SurfaceFlinger + \${COMPOSER_SVC:-none} for zero-copy SDE KMS..."
setprop ctl.stop surfaceflinger
n=0
while [ "\$n" -lt 30 ] && [ "\$(getprop init.svc.surfaceflinger)" != "stopped" ]; do
    kill -9 \$(pidof surfaceflinger 2>/dev/null || true) 2>/dev/null || true
    n=\$((n + 1)); sleep 0.1
done
if [ -n "\${COMPOSER_SVC}" ]; then
    setprop ctl.stop "\${COMPOSER_SVC}"
    n=0
    while [ "\$n" -lt 30 ] && [ "\$(getprop init.svc.\${COMPOSER_SVC})" != "stopped" ]; do
        n=\$((n + 1)); sleep 0.1
    done
fi
[ -w /sys/class/sec/tsp/enabled ] && echo 2,1 > /sys/class/sec/tsp/enabled 2>/dev/null || true

rm -f "\${READY_FILE}" "\${STAGE}/crosvm.pid" "\${STAGE}/crosvm.sock" \
      "\${STAGE}/logs/console.log" "\${STAGE}/logs/sbsa.log" "\${STAGE}/logs/crosvm.log"

echo "==> Starting KMS sentinel (lock=\${LOCK_FILE}; Vol+ + Vol- 1.5s returns to One UI)..."
"\${STAGE}/oneos-ios-drm" --kms-sentinel \
    --lock "\${LOCK_FILE}" \
    --ready-file "\${READY_FILE}" \
    --pid-file "\${STAGE}/crosvm.pid" \
    --stop-cmd "\${STAGE}/crosvm stop \${STAGE}/crosvm.sock" &
SENTINEL_PID=\$!

n=0
while [ "\$n" -lt 30 ] && [ ! -f "\${READY_FILE}" ]; do
    n=\$((n + 1)); sleep 0.1
done

EXTRA_INPUT=""
[ -n "\${TOUCH_DEV}" ] && EXTRA_INPUT="--input evdev[path=\${TOUCH_DEV}]"
EXTRA_AUDIO=""
[ "\${ENABLE_AUDIO}" = "1" ] && EXTRA_AUDIO="--virtio-mmio-snd --virtio-snd backend=aaudio"
EXTRA_AFF=""
[ -n "\${CPU_AFFINITY}" ] && [ "\${VCPUS}" = "4" ] && EXTRA_AFF="--cpu-affinity \${CPU_AFFINITY}"

[ -f "\${STAGE}/data.img" ] || truncate -s 16G "\${STAGE}/data.img"
echo "\${MEM_MIB}" > "\${STAGE}/last_mem"

echo "==> Launching zero-copy KMS crosvm (mem=\${MEM_MIB} MiB, planes=\${PLANES}, touch=\${TOUCH_DEV:-none})..."
DROIDVM_SHIM_PARCEL_MB=1024 \
DRM2KGSL_VCPU_UCLAMP_MIN=384 \
DRM2KGSL_PWR_CONSTRAINT_MIN_RATE=80 \
"\${STAGE}/crosvm" run \
    --hypervisor gunyah \
    --disable-sandbox \
    --protected-vm-pseudo-unprotected \
    --prepare-lend-mthp-mode chunked \
    --mem "\${MEM_MIB}" \
    --cpus "\${VCPUS}" \
    --cpu-capacity 0=512,1=512,2=1024,3=1024 \
    --cpu-cluster 0,1 \
    --cpu-cluster 2,3 \
    \${EXTRA_AFF} \
    --bios "\${STAGE}/edk2-gunyah.fd" \
    --block path="\${STAGE}/droidvm-disk.img",ro=true \
    --virtio-mmio-block "\${STAGE}/os.img",ro=true \
    --virtio-mmio-block "\${STAGE}/systemos.img",ro=true \
    --virtio-mmio-block "\${STAGE}/app.img",ro=true \
    --virtio-mmio-block "\${STAGE}/data.img",ro=false \
    --virtio-mmio-block "\${STAGE}/data.seed",ro=true \
    --virtio-mmio-edge-irq \
    --simplefb width=1080,height=2340 \
    --virtio-mmio-gpu \
    --gpu backend=virglrenderer,context-types=drm,udmabuf=true,displays=[[mode=windowed[1080,2340]]] \
    --pre-alloc drm-host-mb=8 \
    --kms-display card=/dev/dri/card0,screen=gpu-0,takeover=external,planes="\${PLANES}" \
    --virtio-mmio-input \${EXTRA_INPUT} \
    \${EXTRA_AUDIO} \
    --dump-device-tree-blob "\${STAGE}/logs/guest-fdt.dtb" \
    --serial type=file,path="\${STAGE}/logs/console.log",hardware=serial,num=1,console=true \
    --serial type=file,path="\${STAGE}/logs/sbsa.log",hardware=sbsa,num=1 \
    --socket "\${STAGE}/crosvm.sock" \
    > "\${STAGE}/logs/crosvm.log" 2>&1 &
CROSVM_PID=\$!
echo "\${CROSVM_PID}" > "\${STAGE}/crosvm.pid"

# Wait until sentinel exits (Vol+ + Vol- chord OR crosvm exited) -> trap restores One UI cleanly
wait "\${SENTINEL_PID}" || true
EOF

adb push "${SESSION_SCRIPT}" "${STAGE}/run-kms.sh" >/dev/null
if [ "${DETACH}" = "1" ]; then
    adb shell "su -c 'chmod 755 ${STAGE}/run-kms.sh && setsid sh ${STAGE}/run-kms.sh >${STAGE}/logs/kms-session.log 2>&1 </dev/null &'" </dev/null >/dev/null 2>&1
    sleep 4
    adb shell "su -c 'cat ${STAGE}/logs/kms-session.log'"
else
    adb shell "su -c 'chmod 755 ${STAGE}/run-kms.sh && sh ${STAGE}/run-kms.sh'"
fi
