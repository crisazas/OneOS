#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# OneOS Windows Switcher for Samsung Galaxy S25 (SM-S931B):
#  1. Cleanly pauses One UI's display (SurfaceFlinger + HWC composer) — safe for Diabl0w RAM temp-root!
#  2. Optional Android background resource mode (--mode fast | freeze | full):
#       - fast:   Pause display only (< 1s return to One UI)
#       - freeze: (default) Trim background apps + SIGSTOP user apps, One UI Home & SystemUI
#                 (~0% UI CPU, frees ~2-3 GB RAM, < 1s return; keeps AAudio, VPU, Wi-Fi/5G alive)
#       - full:   Full OneOS mode (One UI 7 watchdog-safe): kill user apps (u0_a*) + freeze
#                 One UI Home & SystemUI + drop_caches/compact_memory (0% Android UI CPU, max RAM,
#                 keeps zygote/system_server alive so Samsung watchdog never reboots; < 1s return)
#  3. Wakes Samsung sec_tsp multitouch digitizer (2,1)
#  4. Launches oneos-win-drm on /dev/dri/card0 (USB-C DP-1 DeX preferred, DSI-1 landscape fallback)
#  5. On Vol+ + Vol- (1.5 s) or exit, drops DRM master and restores One UI cleanly.
#
# Can attach to an already-running Windows 11 crosvm session (127.0.0.1:5900 or 5901) without restarting it!
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
STAGE="/data/local/tmp/oneos-win"
VNC_PORT="${ONEOS_WIN_VNC_PORT:-5900}"
MODE="${ONEOS_WIN_SWITCH_MODE:-freeze}" # fast | freeze | full
PUSH=0

usage() {
    cat <<'EOF'
Usage: windows/s25/oneos-win-switch.sh [options]

Options:
  --mode fast|freeze|full   One UI background handling (default: freeze)
  --fast                    Alias for --mode fast (pause display only, <1s return)
  --freeze                  Alias for --mode freeze (kill bg apps + freeze One UI/apps, <1s return)
  --full                    Alias for --mode full (kill user apps + freeze One UI + compact RAM, <1s return)
  --port PORT               RFB/VNC port on device (default: 5900=simplefb, 5901=gpu-0)
  --push                    Push out/windows/display/oneos-win-drm to S25 before switching
  -h, --help                Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --push)   PUSH=1; shift ;;
        --port)   VNC_PORT="${2:-5900}"; shift 2 ;;
        --mode)   MODE="${2:-freeze}"; shift 2 ;;
        --fast)   MODE="fast"; shift ;;
        --freeze) MODE="freeze"; shift ;;
        --full)   MODE="full"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "${MODE}" in
    fast|freeze|full) ;;
    *) echo "ERROR: invalid --mode '${MODE}' (expected fast, freeze, or full)" >&2; exit 2 ;;
esac

if [ "${PUSH}" = "1" ]; then
    BIN="${REPO_ROOT}/out/windows/display/oneos-win-drm"
    [ -x "${BIN}" ] || { echo "ERROR: missing ${BIN} (run windows/display/build.sh --docker)" >&2; exit 1; }
    adb push "${BIN}" "${STAGE}/oneos-win-drm" >/dev/null
fi

echo "==> Switching S25 display to OneOS Windows (mode=${MODE}, port=${VNC_PORT}; hold Vol+ + Vol- 1.5s to return to One UI)..."
adb shell su -c sh <<EOF
set -e
chmod +x "${STAGE}/oneos-win-drm"

SWITCH_MODE="${MODE}"
FROZEN_PIDS=""
STOPPED_ZYGOTES=""

COMPOSER_SVC=""
for c in vendor.qti.hardware.display.composer-service vendor.composer-hal-3-0 vendor.hwcomposer-3-0 vendor.hwcomposer-2-4; do
    [ -n "\$(getprop init.svc.\$c)" ] && { COMPOSER_SVC="\$c"; break; }
done
[ -n "\${COMPOSER_SVC}" ] || COMPOSER_SVC="\$(getprop | sed -n 's/^\[init\.svc\.\([^]]*\)\]: \[running\]\$/\1/p' | grep -m1 -E 'hwcomposer|display\.composer|graphics\.composer' || true)"

restore_oneui() {
    echo "==> Restoring One UI (mode=\${SWITCH_MODE})..."
    if [ -n "\${FROZEN_PIDS}" ]; then
        kill -CONT \${FROZEN_PIDS} 2>/dev/null || true
    fi
    [ -n "\${COMPOSER_SVC}" ] && setprop ctl.start "\${COMPOSER_SVC}" 2>/dev/null || true
    sleep 0.3
    setprop ctl.start surfaceflinger 2>/dev/null || true
    if [ -n "\${STOPPED_ZYGOTES}" ]; then
        for z in \${STOPPED_ZYGOTES}; do
            setprop ctl.start "\$z" 2>/dev/null || true
        done
    fi
    echo "==> Returned to One UI cleanly."
}
trap restore_oneui EXIT INT TERM

if [ "\${SWITCH_MODE}" = "freeze" ]; then
    echo "==> [freeze] Trimming background apps and freezing One UI user processes (keeping AAudio, VPU & Wi-Fi/5G alive)..."
    am kill-all 2>/dev/null || true
    # Collect user app UIDs (u0_a*) plus One UI launcher/SystemUI, excluding critical audio/media/shell/root daemons
    FROZEN_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 ~ /(crosvm|dnsmasq|adbd|oneos-win-drm|audioserver|mediaserver|mediacodec|surfaceflinger|system_server)/ { next }
        \$2 ~ /^u0_a[0-9]+$/ || \$3 == "com.sec.android.app.launcher" || \$3 == "com.android.systemui" { printf "%s ", \$1 }
    ')"
    if [ -n "\${FROZEN_PIDS}" ]; then
        kill -STOP \${FROZEN_PIDS} 2>/dev/null || true
    fi
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
elif [ "\${SWITCH_MODE}" = "full" ]; then
    echo "==> [full] Reclaiming max RAM (deep-killing user apps + freezing One UI/SystemUI; keeping zygote/AAudio/VPU/Wi-Fi alive)..."
    am kill-all 2>/dev/null || true
    KILL_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 ~ /(crosvm|dnsmasq|adbd|oneos-win-drm|audioserver|mediaserver|mediacodec|surfaceflinger|system_server|zygote|ksud|magisk|kernelsu)/ { next }
        \$2 ~ /^u0_a[0-9]+$/ { printf "%s ", \$1 }
    ')"
    if [ -n "\${KILL_PIDS}" ]; then
        kill -9 \${KILL_PIDS} 2>/dev/null || true
    fi
    FROZEN_PIDS="\$(ps -A -o PID,USER,NAME | awk '
        NR==1 { next }
        \$3 == "com.sec.android.app.launcher" || \$3 == "com.android.systemui" { printf "%s ", \$1 }
    ')"
    if [ -n "\${FROZEN_PIDS}" ]; then
        kill -STOP \${FROZEN_PIDS} 2>/dev/null || true
    fi
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
fi

echo "==> Pausing SurfaceFlinger + \${COMPOSER_SVC:-none} for direct DRM/KMS..."
setprop ctl.stop surfaceflinger
n=0
while [ "\$n" -lt 25 ] && pidof surfaceflinger >/dev/null 2>&1; do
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

# Wake Samsung sec_tsp multitouch digitizer when HWC stops
[ -w /sys/class/sec/tsp/enabled ] && echo 2,1 > /sys/class/sec/tsp/enabled 2>/dev/null || true

"${STAGE}/oneos-win-drm" --host 127.0.0.1 --port "${VNC_PORT}" --drm /dev/dri/card0
EOF
