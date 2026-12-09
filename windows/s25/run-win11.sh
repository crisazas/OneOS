#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Launches Windows 11 ARM64 on Samsung Galaxy S25 (SM-S931B) via Qualcomm Gunyah (/dev/gunyah)
# with simplefb/virtio-gpu, VNC (127.0.0.1:5900), AAudio sound (virtio-snd), and TAP/NAT internet (virtio-net).
# Stages ONLY under /data/local/tmp/oneos-win (never touches /data/local/tmp/oneos).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

STAGE="/data/local/tmp/oneos-win"
MODE="boot" # boot | install
PUSH=0
MEM_MB="${ONEOS_WIN_MEM:-auto}"
CPUS="${ONEOS_WIN_CPUS:-8}"
SWIOTLB_MB="${ONEOS_WIN_SWIOTLB:-256}"
WIDTH="${ONEOS_WIN_WIDTH:-1280}"
HEIGHT="${ONEOS_WIN_HEIGHT:-720}"
VNC_PORT="${ONEOS_WIN_VNC_PORT:-5900}"
ENABLE_NET="${ONEOS_WIN_NET:-1}"
ENABLE_SOUND="${ONEOS_WIN_SOUND:-1}"
ENABLE_GPU="${ONEOS_WIN_GPU:-0}"
ENABLE_VPU="${ONEOS_WIN_VPU:-0}"
DRM_HOST_MB="${ONEOS_WIN_DRM_HOST_MB:-16}"
GPU_GUEST_MB="${ONEOS_WIN_GPU_GUEST_MB:-0}"
MEDIA_HOST_MB="${ONEOS_WIN_MEDIA_HOST_MB:-64}"
MEDIA_GUEST_MB="${ONEOS_WIN_MEDIA_GUEST_MB:-0}"
MEDIA_UID="${ONEOS_WIN_MEDIA_UID:-2000}"
DAEMON=0

usage() {
    cat <<'EOF'
Usage: windows/s25/run-win11.sh [options]

Options:
  --install             Attach win11-arm64-installer.img (ro, virtio-scsi) alongside win11-arm64-system.img
  --push                Push crosvm and edk2-gunyah-release-ecam.fd from out/windows/ to S25
  --mem MB|auto         Guest RAM in MiB or 'auto' to match 100% 2 MiB hugepage pool (default: auto)
  --cpus N              Guest vCPU count (default: 8)
  --swiotlb MB          Gunyah restricted DMA swiotlb size in MiB (default: 256)
  --width PX            Display width in pixels (default: 1280; must be multiple of 16)
  --height PX           Display height in pixels (default: 720)
  --vnc-port PORT       Local & device VNC port (default: 5900; auto-forwarded via adb forward)
  --no-net              Disable virtio-net TAP/NAT internet bridge
  --no-sound            Disable virtio-snd AAudio output
  --gpu                 Enable Adreno 830 3D GPU (virglrenderer drm2kgsl native-context)
  --gpu-guest-mb MB     Guest-allocated Adreno 830 GPU pool in MiB (default: 512)
  --drm-host-mb MB      drm2kgsl host shmem ring arena in MiB (default: 16)
  --vpu                 Enable Android MediaCodec hardware VPU (virtio-media decoder + encoder)
  --media-host-mb MB    virtio-media host-owned frame pool in MiB (default: 64)
  --media-guest-mb MB   virtio-media guest-owned buffer pool in MiB (default: 32)
  --daemon              Run crosvm detached on the device and log to /data/local/tmp/oneos-win/crosvm.log
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --install)        MODE="install"; shift ;;
        --push)           PUSH=1; shift ;;
        --mem)            MEM_MB="${2:-auto}"; shift 2 ;;
        --cpus)           CPUS="${2:-8}"; shift 2 ;;
        --swiotlb)        SWIOTLB_MB="${2:-256}"; shift 2 ;;
        --width)          WIDTH="${2:-1280}"; shift 2 ;;
        --height)         HEIGHT="${2:-720}"; shift 2 ;;
        --vnc-port)       VNC_PORT="${2:-5900}"; shift 2 ;;
        --no-net)         ENABLE_NET=0; shift ;;
        --no-sound)       ENABLE_SOUND=0; shift ;;
        --gpu)            ENABLE_GPU=1; shift ;;
        --gpu-guest-mb)   GPU_GUEST_MB="${2:-512}"; shift 2 ;;
        --drm-host-mb)    DRM_HOST_MB="${2:-16}"; shift 2 ;;
        --vpu)            ENABLE_VPU=1; shift ;;
        --media-host-mb)  MEDIA_HOST_MB="${2:-64}"; shift 2 ;;
        --media-guest-mb) MEDIA_GUEST_MB="${2:-32}"; shift 2 ;;
        --daemon)         DAEMON=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

adb shell su -c sh <<EOF
mkdir -p "${STAGE}"
chmod 0777 "${STAGE}"
EOF

if [ "${PUSH}" = "1" ]; then
    CROSVM_BIN="${REPO_ROOT}/out/windows/crosvm/crosvm-android-arm64"
    FD_BIN="${REPO_ROOT}/out/windows/edk2/edk2-gunyah-release-ecam.fd"
    INST_IMG="${REPO_ROOT}/out/windows/image/win11-arm64-installer.img"
    [ -x "${CROSVM_BIN}" ] || { echo "ERROR: missing ${CROSVM_BIN} (run windows/crosvm/build.sh --docker)" >&2; exit 1; }
    [ -f "${FD_BIN}" ]     || { echo "ERROR: missing ${FD_BIN} (run windows/edk2/build.sh --pci-mode ecam --docker)" >&2; exit 1; }
    adb push "${CROSVM_BIN}" "${STAGE}/crosvm"
    adb push "${FD_BIN}"     "${STAGE}/edk2-gunyah.fd"
    if [ "${PUSH}" = "1" ]; then
        HOST_MOD_DIR="${REPO_ROOT}/out/windows/host-mods/android15-6.6"
        for ko in gunyah-host-share-gki-6.6.ko gh-unmovable-gki-6.6.ko udmabuf-gki-6.6.ko; do
            if [ -f "${HOST_MOD_DIR}/\${ko}" ]; then
                adb push "${HOST_MOD_DIR}/\${ko}" "${STAGE}/\${ko}" >/dev/null
            fi
        done
    fi
fi

adb forward "tcp:${VNC_PORT}" "tcp:${VNC_PORT}" >/dev/null
echo "==> VNC forwarded: connect a VNC viewer to 127.0.0.1:${VNC_PORT}"
if [ "${ENABLE_GPU}" = "1" ]; then
    GPU_VNC_PORT=$((VNC_PORT + 1))
    adb forward "tcp:${GPU_VNC_PORT}" "tcp:${GPU_VNC_PORT}" >/dev/null
    echo "==> GPU VNC forwarded: connect to 127.0.0.1:${GPU_VNC_PORT} (screen=gpu-0)"
fi

adb shell su -c sh <<EOF
set -e
chmod +x "${STAGE}/crosvm"
ulimit -l unlimited

# Samsung One UI defaults shmem_enabled and defrag to [never], which blocks
# 2 MiB shmem THP backing for Gunyah guest RAM and causes Gunyah Stage-2
# page-table pool exhaustion (GH_ERROR_NOMEM / attempt: -12) during boot.
echo advise > /sys/kernel/mm/transparent_hugepage/shmem_enabled 2>/dev/null || true
echo madvise > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true

# Load Gunyah host kernel modules if staged and not yet loaded (safe for RAM temp-root)
if [ "${ENABLE_GPU}" = "1" ] || [ "${ENABLE_VPU}" = "1" ]; then
    [ ! -e /dev/gunyah_share ] && [ -f "${STAGE}/gunyah-host-share-gki-6.6.ko" ] && insmod "${STAGE}/gunyah-host-share-gki-6.6.ko" 2>/dev/null || true
    [ ! -e /dev/gh_unmovable ] && [ -f "${STAGE}/gh-unmovable-gki-6.6.ko" ] && insmod "${STAGE}/gh-unmovable-gki-6.6.ko" 2>/dev/null || true
    [ -f "${STAGE}/udmabuf-gki-6.6.ko" ] && [ ! -d /sys/module/udmabuf_gki_6.6 ] && insmod "${STAGE}/udmabuf-gki-6.6.ko" 2>/dev/null || true
fi

# Raise udmabuf limit from 64 MiB -> 4096 MiB for Adreno 830 / GPU blob sharing
if [ -w /sys/module/udmabuf/parameters/size_limit_mb ]; then
    echo 4096 > /sys/module/udmabuf/parameters/size_limit_mb 2>/dev/null || true
fi

if [ ! -f "${STAGE}/win11-arm64-system.img" ]; then
    truncate -s 40G "${STAGE}/win11-arm64-system.img"
fi

# Auto-size RAM to fit 100% inside gh_hugepage_reserve's 2 MiB folio pool
MEM_ACTUAL="${MEM_MB}"
if [ "\${MEM_ACTUAL}" = "auto" ]; then
    AVAIL_2M=\$(sed -n 's/^pool_avail=//p' /sys/module/gh_hugepage_reserve/parameters/refill_stat 2>/dev/null || echo 0)
    if [ -n "\${AVAIL_2M}" ] && [ "\${AVAIL_2M}" -ge 512 ] 2>/dev/null; then
        POOL_MB=\$(( AVAIL_2M * 2 ))
        SHARE_RSV=0
        if [ "${ENABLE_GPU}" = "1" ]; then
            SHARE_RSV=\$(( SHARE_RSV + ${DRM_HOST_MB} + ${GPU_GUEST_MB} ))
        fi
        if [ "${ENABLE_VPU}" = "1" ]; then
            SHARE_RSV=\$(( SHARE_RSV + ${MEDIA_HOST_MB} + ${MEDIA_GUEST_MB} ))
        fi
        # Reserve swiotlb + 16 MiB safety margin (simplefb + rounding)
        # Total 2 MiB pool covers: (MEM_ACTUAL - SWIOTLB) [LEND] + SWIOTLB [SHARE] + SHARE_RSV [GPU/VPU] + simplefb
        MEM_ACTUAL=\$(( POOL_MB - SHARE_RSV - 16 ))
        [ "\${MEM_ACTUAL}" -lt 1536 ] && MEM_ACTUAL=1536
        # Round down to 16 MiB boundary, cap at 6144 MiB (safe on 12 GB S25 under --mode full)
        MEM_ACTUAL=\$(( (MEM_ACTUAL / 16) * 16 ))
        [ "\${MEM_ACTUAL}" -gt 6144 ] && MEM_ACTUAL=6144
        echo "==> Auto-sized guest RAM: \${MEM_ACTUAL} MiB (pool_avail=\${AVAIL_2M} x 2MiB = \${POOL_MB} MiB, gpu/vpu_pools=\${SHARE_RSV} MiB)"
    else
        MEM_ACTUAL=2464
        echo "==> gh_hugepage_reserve pool low/absent (\${AVAIL_2M:-0}); defaulting guest RAM to \${MEM_ACTUAL} MiB"
    fi
fi

# --- TAP + NAT + DHCP/DNS bridge (virtio-net -> Android Wi-Fi/5G) ---
IFNAME="oneos_win_tap"
SUBNET="10.203.0.0/24"
HOST_IP="10.203.0.1/24"
DNSMASQ_PID=""
WAN_PID=""
NET_ARGS=""

cleanup() {
    [ -n "\${WAN_PID}" ] && kill "\${WAN_PID}" 2>/dev/null || true
    [ -n "\${DNSMASQ_PID}" ] && kill "\${DNSMASQ_PID}" 2>/dev/null || true
    # Reconcile and refill Gunyah 2 MiB hugepage pool cleanly after crosvm exits
    if [ -w /sys/module/gh_hugepage_reserve/parameters/reconcile ]; then
        sleep 1
        echo 1 > /sys/module/gh_hugepage_reserve/parameters/reconcile 2>/dev/null || true
        echo 1 > /sys/module/gh_hugepage_reserve/parameters/manual_refill 2>/dev/null || true
    fi
}
    if [ "${DAEMON}" = "0" ]; then
        trap cleanup EXIT INT TERM
    fi

if [ "${ENABLE_NET}" = "1" ] && [ -e /dev/tun ]; then
    if [ ! -d "/sys/class/net/\${IFNAME}" ]; then
        ip tuntap add mode tap vnet_hdr "\${IFNAME}"
    fi
    ip addr replace "\${HOST_IP}" dev "\${IFNAME}" 2>/dev/null || true
    ip link set "\${IFNAME}" up
    iptables -D INPUT -j ACCEPT -i "\${IFNAME}" 2>/dev/null || true
    iptables -D OUTPUT -j ACCEPT -o "\${IFNAME}" 2>/dev/null || true
    iptables -I INPUT -j ACCEPT -i "\${IFNAME}"
    iptables -I OUTPUT -j ACCEPT -o "\${IFNAME}"
    iptables -t nat -D POSTROUTING -j MASQUERADE -s "\${SUBNET}" 2>/dev/null || true
    iptables -t nat -I POSTROUTING -j MASQUERADE -s "\${SUBNET}"
    iptables -D FORWARD -j ACCEPT -i "\${IFNAME}" 2>/dev/null || true
    iptables -D FORWARD -j ACCEPT -o "\${IFNAME}" -m state --state ESTABLISHED,RELATED 2>/dev/null || true
    iptables -I FORWARD -j ACCEPT -i "\${IFNAME}"
    iptables -I FORWARD -j ACCEPT -o "\${IFNAME}" -m state --state ESTABLISHED,RELATED
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || echo 1 > /proc/sys/net/ipv4/ip_forward

    while ip rule del to "\${SUBNET}" lookup main priority 100 2>/dev/null; do :; done
    ip rule add to "\${SUBNET}" lookup main priority 100 2>/dev/null || true

    get_wan_table() {
        ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* table \([^ ]*\).*/\1/p' | head -n1
    }
    WAN_TBL="\$(get_wan_table)"
    [ -z "\${WAN_TBL}" ] && WAN_TBL="main"
    while ip rule del iif "\${IFNAME}" priority 9999 2>/dev/null; do :; done
    ip rule add iif "\${IFNAME}" lookup "\${WAN_TBL}" priority 9999 2>/dev/null || true

    (
        CUR="\${WAN_TBL}"
        while true; do
            sleep 5
            NEW="\$(get_wan_table)"
            [ -z "\${NEW}" ] && NEW="main"
            if [ "\${NEW}" != "\${CUR}" ]; then
                ip rule del iif "\${IFNAME}" lookup "\${CUR}" priority 9999 2>/dev/null || true
                ip rule add iif "\${IFNAME}" lookup "\${NEW}" priority 9999
                CUR="\${NEW}"
            fi
        done
    ) </dev/null >/dev/null 2>&1 &
    WAN_PID=\$!

    pkill -f "dnsmasq.*--interface=\${IFNAME}" 2>/dev/null || true
    dnsmasq --interface="\${IFNAME}" --bind-interfaces \
        --listen-address=10.203.0.1 \
        --dhcp-range=10.203.0.2,10.203.0.20,255.255.255.0,12h \
        --dhcp-option=option:router,10.203.0.1 \
        --dhcp-option=option:dns-server,8.8.8.8,1.1.1.1 \
        --dhcp-leasefile="${STAGE}/dnsmasq.leases" \
        --pid-file="${STAGE}/dnsmasq.pid" \
        --no-resolv --no-daemon </dev/null >/dev/null 2>&1 &
    DNSMASQ_PID=\$!
    NET_ARGS="--net tap-name=\${IFNAME}"
    echo "==> Networking enabled: \${IFNAME} (10.203.0.1/24 -> WAN table \${WAN_TBL}, DHCP+DNS active)"
fi

SND_ARGS=""
if [ "${ENABLE_SOUND}" = "1" ]; then
    SND_ARGS="--virtio-snd backend=aaudio,uid=${MEDIA_UID},gid=${MEDIA_UID}"
    echo "==> Audio enabled: virtio-snd (Android AAudio, uid=${MEDIA_UID})"
fi

PREALLOC_ITEMS=""
GPU_ARGS=""
VNC_ARGS="--vnc-server host=127.0.0.1,port=${VNC_PORT},screen=simplefb"
PROTECT_FLAG="--protected-vm-without-firmware"
SWIOTLB_ARGS="--swiotlb ${SWIOTLB_MB}"
if [ "${ENABLE_GPU}" = "1" ] || [ "${ENABLE_VPU}" = "1" ]; then
    # virtio_wddm_rs (Adreno 830 WDDM 2.0) and virtio_media (VPU) allocate virtqueues and
    # DRM BOs from ordinary contiguous Windows RAM; pseudo-unprotected SHAREs guest RAM with
    # the host via Gunyah (/dev/gunyah_share) so zero-copy host access succeeds without a
    # bounce pool (omitting --swiotlb is required for EDK2 under pseudo-unprotected).
    PROTECT_FLAG="--protected-vm-pseudo-unprotected"
    SWIOTLB_ARGS=""
fi
if [ "${ENABLE_GPU}" = "1" ]; then
    PREALLOC_ITEMS="drm-host-mb=${DRM_HOST_MB}"
    if [ "${GPU_GUEST_MB}" -gt 0 ] 2>/dev/null; then
        PREALLOC_ITEMS="\${PREALLOC_ITEMS},gpu-guest-mb=${GPU_GUEST_MB}"
    fi
    GPU_ARGS="--gpu backend=virglrenderer,context-types=drm,egl=true,gles=true,external-blob=true,udmabuf=true,pci-bar-size=0x10000000,displays=[[mode=windowed[${WIDTH},${HEIGHT}],dpi=[160,160],refresh-rate=60]]"
    VNC_ARGS="--vnc-server host=127.0.0.1,port=${VNC_PORT},screen=simplefb --vnc-server host=127.0.0.1,port=\$(( ${VNC_PORT} + 1 )),screen=gpu-0"
    echo "==> Adreno 830 3D GPU enabled: virglrenderer drm2kgsl (drm-host=${DRM_HOST_MB} MiB, gpu-guest=${GPU_GUEST_MB} MiB)"
    echo "==> VNC screens: simplefb=127.0.0.1:${VNC_PORT}, gpu-0=127.0.0.1:\$(( ${VNC_PORT} + 1 ))"
fi

VPU_ARGS=""
if [ "${ENABLE_VPU}" = "1" ]; then
    VPU_PRE="media-host-mb=${MEDIA_HOST_MB}"
    if [ "${MEDIA_GUEST_MB}" -gt 0 ] 2>/dev/null; then
        VPU_PRE="\${VPU_PRE},media-guest-mb=${MEDIA_GUEST_MB}"
    fi
    if [ -n "\${PREALLOC_ITEMS}" ]; then
        PREALLOC_ITEMS="\${PREALLOC_ITEMS},\${VPU_PRE}"
    else
        PREALLOC_ITEMS="\${VPU_PRE}"
    fi
    VPU_ARGS="--virtio-media kind=decoder,card=droidvm-dec,uid=${MEDIA_UID},gid=${MEDIA_UID} --virtio-media kind=encoder,card=droidvm-enc,uid=${MEDIA_UID},gid=${MEDIA_UID}"
    echo "==> Hardware VPU enabled: virtio-media MediaCodec decoder+encoder (uid=${MEDIA_UID}, media-host=${MEDIA_HOST_MB} MiB, media-guest=${MEDIA_GUEST_MB} MiB)"
fi

PREALLOC_ARGS=""
if [ -n "\${PREALLOC_ITEMS}" ]; then
    PREALLOC_ARGS="--pre-alloc \${PREALLOC_ITEMS}"
fi

EXTRA_DISKS=""
if [ "${MODE}" = "install" ]; then
    EXTRA_DISKS="--scsi-block ${STAGE}/win11-arm64-installer.img,ro=true,lock=false"
fi
if [ -f "${STAGE}/gpu-drivers.img" ]; then
    EXTRA_DISKS="\${EXTRA_DISKS} --block ${STAGE}/gpu-drivers.img,ro=true,lock=false"
    echo "==> Attached read-only GPU+VPU drivers disk: ${STAGE}/gpu-drivers.img (D:\\ in Windows)"
fi

echo "==> Starting Windows 11 ARM64 (${MODE}) on S25 Gunyah (${CPUS} vCPUs, \${MEM_ACTUAL} MiB RAM, ${WIDTH}x${HEIGHT}@60Hz)..."
if [ "${DAEMON}" = "1" ]; then
    nohup "${STAGE}/crosvm" run \
        --disable-sandbox \
        --hypervisor gunyah \
        "\${PROTECT_FLAG}" \
        --prepare-lend-mthp-mode chunked \
        --no-balloon \
        --no-usb \
        --mem "\${MEM_ACTUAL}" \
        \${SWIOTLB_ARGS} \
        --cpus "${CPUS}" \
        --simplefb "width=${WIDTH},height=${HEIGHT},poll-hz=60" \
        \${VNC_ARGS} \
        --serial type=stdout,hardware=serial,num=1,earlycon \
        --block "${STAGE}/win11-arm64-system.img,lock=false" \
        \${EXTRA_DISKS} \
        \${NET_ARGS} \
        \${SND_ARGS} \
        \${PREALLOC_ARGS} \
        \${GPU_ARGS} \
        \${VPU_ARGS} \
        "${STAGE}/edk2-gunyah.fd" </dev/null >"${STAGE}/crosvm.log" 2>&1 &
    echo \$! > "${STAGE}/crosvm.pid"
    echo "==> crosvm started in background (PID \$(cat "${STAGE}/crosvm.pid"), log: ${STAGE}/crosvm.log)"
else
    "${STAGE}/crosvm" run \
        --disable-sandbox \
        --hypervisor gunyah \
        "\${PROTECT_FLAG}" \
        --prepare-lend-mthp-mode chunked \
        --no-balloon \
        --no-usb \
        --mem "\${MEM_ACTUAL}" \
        \${SWIOTLB_ARGS} \
        --cpus "${CPUS}" \
        --simplefb "width=${WIDTH},height=${HEIGHT},poll-hz=60" \
        \${VNC_ARGS} \
        --serial type=stdout,hardware=serial,num=1,earlycon \
        --block "${STAGE}/win11-arm64-system.img,lock=false" \
        \${EXTRA_DISKS} \
        \${NET_ARGS} \
        \${SND_ARGS} \
        \${PREALLOC_ARGS} \
        \${GPU_ARGS} \
        \${VPU_ARGS} \
        "${STAGE}/edk2-gunyah.fd"
fi
EOF
