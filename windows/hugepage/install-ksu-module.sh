#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Installs (or removes) our source-built Droid-VM/gh-hugepage-reserve module into
# /data/adb/modules/gh-hugepage-reserve on the Samsung Galaxy S25 (KernelSU).
# Includes upstream crash-stamp auto-disable protection (post-fs-data.sh + clear_stamp.sh)
# and BTF ABI preflight (kapi_check).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

SRC_PKG="${REPO_ROOT}/out/windows/src/gh-hugepage-reserve/package"
SRC_MOD="${SRC_PKG}/module"
KO_FILE="${REPO_ROOT}/out/windows/hugepage/gh_hugepage_reserve-${GH_HUGEPAGE_KMI}.ko"
CHK_FILE="${REPO_ROOT}/out/windows/hugepage/kapi_check"
MOD_DIR="/data/adb/modules/gh-hugepage-reserve"
STAGE="/data/local/tmp/oneos-win/ksu-hugepage"

POOL_PAGES="${ONEOS_WIN_POOL_PAGES:-2048}"         # 2048 * 2 MiB = 4096 MiB
SYS_RESERVE_MB="${ONEOS_WIN_SYS_RESERVE_MB:-3584}" # Leave >= 3.5 GiB for Android/One UI
REMOVE=0

usage() {
    cat <<'EOF'
Usage: windows/hugepage/install-ksu-module.sh [options]

Options:
  --pool-pages N        Number of 2 MiB pages to reserve at boot (default: 2048 = 4096 MiB)
  --system-reserve MB   Minimum RAM left for Android (default: 4096 MiB)
  --remove              Remove /data/adb/modules/gh-hugepage-reserve completely
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --pool-pages)     POOL_PAGES="${2:-2048}"; shift 2 ;;
        --system-reserve) SYS_RESERVE_MB="${2:-4096}"; shift 2 ;;
        --remove)         REMOVE=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [ "${REMOVE}" = "1" ]; then
    adb shell su -c sh <<EOF
rm -rf "${MOD_DIR}"
echo "Removed ${MOD_DIR}. Reboot to unload if currently active."
EOF
    exit 0
fi

[ -f "${KO_FILE}" ]  || { echo "ERROR: missing ${KO_FILE} (run windows/hugepage/build.sh)" >&2; exit 1; }
[ -f "${CHK_FILE}" ] || { echo "ERROR: missing ${CHK_FILE} (run windows/hugepage/build.sh)" >&2; exit 1; }
[ -d "${SRC_MOD}" ]  || { echo "ERROR: missing ${SRC_MOD}" >&2; exit 1; }

adb shell su -c sh <<EOF
rm -rf "${STAGE}"
mkdir -p "${STAGE}"
chmod 0777 "${STAGE}"
EOF

adb push "${KO_FILE}"  "${STAGE}/gh_hugepage_reserve.ko" >/dev/null
adb push "${CHK_FILE}" "${STAGE}/kapi_check" >/dev/null
[ -f "${SRC_PKG}/module.prop" ] && adb push "${SRC_PKG}/module.prop" "${STAGE}/module.prop" >/dev/null
for f in post-fs-data.sh service.sh load.sh clear_stamp.sh boot-completed.sh action.sh; do
    [ -f "${SRC_MOD}/${f}" ] && adb push "${SRC_MOD}/${f}" "${STAGE}/${f}" >/dev/null
done

adb shell su -c sh <<EOF
set -e
mkdir -p "${MOD_DIR}"
cp -f "${STAGE}"/* "${MOD_DIR}/"
chmod 0755 "${MOD_DIR}"/*.sh "${MOD_DIR}/kapi_check" 2>/dev/null || true
chmod 0644 "${MOD_DIR}/gh_hugepage_reserve.ko" "${MOD_DIR}/module.prop"
rm -f "${MOD_DIR}/stamp" "${MOD_DIR}/crash" "${MOD_DIR}/disable"

cat > "${MOD_DIR}/settings.prop" <<'PROP'
pool_want=${POOL_PAGES}
pool_want_with_cma=0
system_reserve_mb=${SYS_RESERVE_MB}
boot_acquire=3
boot_acquire_runs=2
boot_acquire_wait=25
PROP
chmod 0644 "${MOD_DIR}/settings.prop"
rm -rf "${STAGE}"
echo "=== Installed ${MOD_DIR} ==="
ls -la "${MOD_DIR}"
cat "${MOD_DIR}/settings.prop"
EOF
