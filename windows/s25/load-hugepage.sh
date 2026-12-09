#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Safely loads (or unloads) source-built gh_hugepage_reserve.ko on Samsung Galaxy S25
# with BTF ABI preflight (kapi_check) under /data/local/tmp/oneos-win/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

STAGE="/data/local/tmp/oneos-win"
POOL_MB="${ONEOS_WIN_POOL_MB:-4200}"
ACQUIRE_MODE="${ONEOS_WIN_ACQUIRE_MODE:-2}"
UNLOAD=0
PUSH=1

usage() {
    cat <<'EOF'
Usage: windows/s25/load-hugepage.sh [options]

Options:
  --pool-mb MB          Target 2 MiB hugepage pool size in MiB (default: 4200)
  --acquire-mode 0..3   Harvest mode after insmod (default: 2 = whole-zone sweep; 3 = per-window evict)
  --no-push             Reuse .ko and kapi_check already staged on S25
  --unload              Unload gh_hugepage_reserve module cleanly
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --pool-mb)      POOL_MB="${2:-4200}"; shift 2 ;;
        --acquire-mode) ACQUIRE_MODE="${2:-2}"; shift 2 ;;
        --no-push)      PUSH=0; shift ;;
        --unload)       UNLOAD=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)              echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [ "${UNLOAD}" = "1" ]; then
    adb shell su -c sh <<'EOF'
if lsmod | grep -q '^gh_hugepage_reserve '; then
    rmmod gh_hugepage_reserve
    echo "Unloaded gh_hugepage_reserve."
else
    echo "gh_hugepage_reserve is not loaded."
fi
EOF
    exit 0
fi

if [ "${PUSH}" = "1" ]; then
    KO_FILE="${REPO_ROOT}/out/windows/hugepage/gh_hugepage_reserve-${GH_HUGEPAGE_KMI}.ko"
    CHK_FILE="${REPO_ROOT}/out/windows/hugepage/kapi_check"
    [ -f "${KO_FILE}" ]  || { echo "ERROR: missing ${KO_FILE} (run windows/hugepage/build.sh)" >&2; exit 1; }
    [ -f "${CHK_FILE}" ] || { echo "ERROR: missing ${CHK_FILE} (run windows/hugepage/build.sh)" >&2; exit 1; }
    adb shell su -c sh <<EOF
mkdir -p "${STAGE}"
chmod 0777 "${STAGE}"
EOF
    adb push "${KO_FILE}"  "${STAGE}/gh_hugepage_reserve.ko" >/dev/null
    adb push "${CHK_FILE}" "${STAGE}/kapi_check" >/dev/null
fi

POOL_PAGES=$(( POOL_MB / 2 ))
echo "==> Preflighting BTF ABI and loading gh_hugepage_reserve.ko (target=${POOL_MB} MiB = ${POOL_PAGES} x 2 MiB pages)..."

adb shell su -c sh <<EOF
set -e
chmod +x "${STAGE}/kapi_check"

echo advise > /sys/kernel/mm/transparent_hugepage/shmem_enabled 2>/dev/null || true
echo madvise > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true

if ! lsmod | grep -q '^gh_hugepage_reserve '; then
    OUT="\$("${STAGE}/kapi_check" /sys/kernel/btf/vmlinux 2>&1 || true)"
    echo "=== kapi_check ==="
    printf '%s\n' "\${OUT}"
    DISABLE="\$(printf '%s\n' "\${OUT}" | sed -n 's/^disable=//p' | head -n1)"
    MIGRATE_CMA="\$(printf '%s\n' "\${OUT}" | sed -n 's/^migrate_cma=//p' | head -n1)"
    PB_ORDER="\$(sed -n 's/^Page block order:[[:space:]]*//p' /proc/pagetypeinfo 2>/dev/null | head -n1)"

    ARGS="pool_want=${POOL_PAGES} system_reserve_mb=3584 migrate_cma_val=\${MIGRATE_CMA:--1} pageblock_order_val=\${PB_ORDER:--1} pool_want_with_cma=0"
    if [ -n "\${DISABLE}" ]; then
        ARGS="disable_kapi=\${DISABLE} \${ARGS}"
    fi
    echo "==> insmod ${STAGE}/gh_hugepage_reserve.ko \${ARGS}"
    insmod "${STAGE}/gh_hugepage_reserve.ko" \${ARGS}
else
    echo "==> gh_hugepage_reserve already loaded; updating pool_want=${POOL_PAGES}..."
    echo "${POOL_PAGES}" > /sys/module/gh_hugepage_reserve/parameters/pool_want
fi

STAT=/sys/module/gh_hugepage_reserve/parameters/refill_stat
ACQ=/sys/module/gh_hugepage_reserve/parameters/acquire

echo "=== Initial refill_stat ==="
cat "\${STAT}"

if [ "${ACQUIRE_MODE}" -gt 0 ] 2>/dev/null; then
    echo "==> Triggering acquire=${ACQUIRE_MODE} (active 2 MiB harvest)..."
    echo "${ACQUIRE_MODE}" > "\${ACQ}" || true
    for i in \$(seq 1 90); do
        S="\$(cat "\${STAT}" 2>/dev/null || true)"
        case "\${S}" in
            *acquire_active=0*) break ;;
        esac
        sleep 1
    done
    echo "=== Post-acquire refill_stat ==="
    cat "\${STAT}"
fi
EOF
