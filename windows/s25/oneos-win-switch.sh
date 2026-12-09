#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# OneOS Windows Switcher for Samsung Galaxy S25 (SM-S931B):
#  1. Cleanly pauses One UI's SurfaceFlinger + HWC composer (safe for Diabl0w RAM temp-root!)
#  2. Wakes Samsung sec_tsp multitouch digitizer (2,1)
#  3. Launches oneos-win-drm on /dev/dri/card0 (USB-C DP-1 DeX preferred, DSI-1 landscape fallback)
#  4. On Vol+ + Vol- (400 ms) or exit, drops DRM master and restores HWC + SurfaceFlinger (<1s!)
#
# Can attach to an already-running Windows 11 crosvm session (127.0.0.1:5900) without restarting it!
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
STAGE="/data/local/tmp/oneos-win"
VNC_PORT="${ONEOS_WIN_VNC_PORT:-5900}"
PUSH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --push) PUSH=1; shift ;;
        --port) VNC_PORT="${2:-5900}"; shift 2 ;;
        -h|--help)
            echo "Usage: windows/s25/oneos-win-switch.sh [--push] [--port 5900]"
            exit 0 ;;
        *) echo "ERROR: unknown arg: $1" >&2; exit 2 ;;
    esac
done

if [ "${PUSH}" = "1" ]; then
    BIN="${REPO_ROOT}/out/windows/display/oneos-win-drm"
    [ -x "${BIN}" ] || { echo "ERROR: missing ${BIN} (run windows/display/build.sh)" >&2; exit 1; }
    adb push "${BIN}" "${STAGE}/oneos-win-drm" >/dev/null
fi

echo "==> Switching S25 display to OneOS Windows (press Vol+ + Vol- together to return to One UI)..."
adb shell su -c sh <<EOF
set -e
chmod +x "${STAGE}/oneos-win-drm"

COMPOSER_SVC=""
for c in vendor.qti.hardware.display.composer-service vendor.composer-hal-3-0 vendor.hwcomposer-3-0 vendor.hwcomposer-2-4; do
    [ -n "\$(getprop init.svc.\$c)" ] && { COMPOSER_SVC="\$c"; break; }
done
[ -n "\${COMPOSER_SVC}" ] || COMPOSER_SVC="\$(getprop | sed -n 's/^\[init\.svc\.\([^]]*\)\]: \[running\]\$/\1/p' | grep -m1 -E 'hwcomposer|display\.composer|graphics\.composer' || true)"

restore_oneui() {
    echo "==> Restoring One UI (\${COMPOSER_SVC:-hwc} + surfaceflinger)..."
    [ -n "\${COMPOSER_SVC}" ] && setprop ctl.start "\${COMPOSER_SVC}" 2>/dev/null || true
    sleep 0.3
    setprop ctl.start surfaceflinger 2>/dev/null || true
    echo "==> Returned to One UI cleanly."
}
trap restore_oneui EXIT INT TERM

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
