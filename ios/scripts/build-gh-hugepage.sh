#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducible source build (and optional S25 installation) of Droid-VM/gh-hugepage-reserve
# for GKI android15-6.6 using pinned DDK container digest + Android NDK kapi_check.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

INSTALL=0
usage() {
    cat <<'EOF'
Usage: ios/scripts/build-gh-hugepage.sh [options]

Options:
  --install             Push and install module to /data/adb/modules/gh-hugepage-reserve on S25
  -h, --help            Show this help

Outputs:
  out/ios/gh-hugepage-reserve/gh_hugepage_reserve.ko
  out/ios/gh-hugepage-reserve/kapi_check
  out/ios/gh-hugepage-reserve/module/   (complete KernelSU module directory)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --install) INSTALL=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

KMI="${GH_HUGEPAGE_KMI}"
if [ -n "${DDK_IMAGE_DIGEST:-}" ]; then
    DDK_IMG="ghcr.io/ylarod/ddk-min:${KMI}@${DDK_IMAGE_DIGEST}"
else
    DDK_IMG="ghcr.io/ylarod/ddk-min:${KMI}"
fi
BUILDER_IMG="${ONEOS_IOS_DOCKER_IMAGE:-oneos-ios-builder:24.04}"
SRC_DIR="${REPO_ROOT}/out/ios/src/gh-hugepage-reserve"
OUT_DIR="${REPO_ROOT}/out/ios/gh-hugepage-reserve"
MOD_OUT="${OUT_DIR}/module"
mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

if [ ! -d "${SRC_DIR}/.git" ]; then
    echo "==> Cloning pinned Droid-VM/gh-hugepage-reserve (${GH_HUGEPAGE_COMMIT:0:12})..."
    git clone --depth 1 "${GH_HUGEPAGE_URL}" "${SRC_DIR}"
fi
if [ "$(git -C "${SRC_DIR}" rev-parse HEAD)" != "${GH_HUGEPAGE_COMMIT}" ]; then
    git -C "${SRC_DIR}" fetch --depth 1 origin "${GH_HUGEPAGE_COMMIT}"
    git -C "${SRC_DIR}" checkout -f --detach "${GH_HUGEPAGE_COMMIT}"
fi

# 1. Regenerate ABI single-source header from TSV
if [ -f "${SRC_DIR}/abi/gen_kapi.awk" ] && [ -f "${SRC_DIR}/abi/kapi_abi.tsv" ]; then
    awk -f "${SRC_DIR}/abi/gen_kapi.awk" "${SRC_DIR}/abi/kapi_abi.tsv" > "${SRC_DIR}/abi/kapi_abi.gen.h"
fi

# 2. Build gh_hugepage_reserve.ko against pinned GKI android15-6.6 DDK
echo "==> Building gh_hugepage_reserve.ko for ${KMI} (${DDK_IMG})..."
mkdir -p "${OUT_DIR}/ko"
docker run --rm \
    -v "${SRC_DIR}:/src:ro" \
    -v "${OUT_DIR}/ko:/out_gh_hugepage_reserve" \
    "${DDK_IMG}" sh /src/docker_exec.sh "gh_hugepage_reserve.c:gh_hugepage_reserve"

KO_FILE="${OUT_DIR}/ko/${KMI}.ko"
[ -f "${KO_FILE}" ] || { echo "ERROR: expected ${KO_FILE} not produced" >&2; exit 1; }
cp -f "${KO_FILE}" "${OUT_DIR}/gh_hugepage_reserve.ko"

# 3. Build static aarch64 abi/kapi_check (BTF preflight binary required by load.sh for v10 CMA + kCFI checks)
if [ -f "${SRC_DIR}/abi/kapi_check.c" ]; then
    echo "==> Building static aarch64 kapi_check (libbpf + libelf + zlib + zstd)..."
    docker run --rm --platform linux/arm64 \
        -v "${SRC_DIR}:/src:ro" \
        -v "${OUT_DIR}:/out" \
        debian:bookworm bash -c '
            set -e
            apt-get update -qq >/dev/null
            apt-get install -y -qq --no-install-recommends gcc libbpf-dev libelf-dev zlib1g-dev libzstd-dev >/dev/null
            gcc -O2 -Wall -I/src/abi /src/abi/kapi_check.c -lbpf -lelf -lz -lzstd -static -o /out/kapi_check
            strip /out/kapi_check
        '
    chown "$(id -u):$(id -g)" "${OUT_DIR}/kapi_check" 2>/dev/null || true
    file "${OUT_DIR}/kapi_check"
fi

# 4. Assemble ready-to-install KernelSU module tree
rm -rf "${MOD_OUT}"
mkdir -p "${MOD_OUT}"
cp -a "${SRC_DIR}/package/module/." "${MOD_OUT}/"
cp -f "${SRC_DIR}/package/module.prop" "${MOD_OUT}/module.prop"
cp -f "${OUT_DIR}/gh_hugepage_reserve.ko" "${MOD_OUT}/gh_hugepage_reserve.ko"
[ -f "${OUT_DIR}/kapi_check" ] && cp -f "${OUT_DIR}/kapi_check" "${MOD_OUT}/kapi_check"
cat > "${MOD_OUT}/settings.prop" <<'EOF'
# OneOS iOS S25 defaults (managed dynamically by /data/local/tmp/oneos-ios/run-kms.sh)
system_reserve_mb=768
pool_want_with_cma=2048
cma_reservoir_floor_mb=1536
EOF

sha256sum "${OUT_DIR}/gh_hugepage_reserve.ko" > "${OUT_DIR}/SHA256SUMS"
echo "==> Built gh-hugepage-reserve module in ${MOD_OUT}:"
ls -lh "${MOD_OUT}/gh_hugepage_reserve.ko"

if [ "${INSTALL}" = "1" ]; then
    echo "==> Installing gh-hugepage-reserve to /data/adb/modules/gh-hugepage-reserve on S25..."
    adb shell 'su -c id' | grep -q 'uid=0' || { echo "ERROR: root not active on S25." >&2; exit 1; }
    TMP_STAGE="/data/local/tmp/oneos-gh-hp-stage"
    adb shell "rm -rf ${TMP_STAGE} && mkdir -p ${TMP_STAGE}"
    adb push "${MOD_OUT}/." "${TMP_STAGE}/" >/dev/null
    adb shell "su -c '
        set -e
        DST=/data/adb/modules/gh-hugepage-reserve
        mkdir -p \"\${DST}\"
        cp -a ${TMP_STAGE}/. \"\${DST}/\"
        chmod 0755 \"\${DST}\"/*.sh \"\${DST}/kapi_check\" 2>/dev/null || true
        chmod 0644 \"\${DST}/gh_hugepage_reserve.ko\" \"\${DST}/module.prop\" \"\${DST}/settings.prop\"
        rm -rf ${TMP_STAGE} \"\${DST}/disable\" \"\${DST}/remove\" \"\${DST}/crash\" \"\${DST}/stamp\"
        sync
        ls -la \"\${DST}\"
    '"
    echo "==> Installed /data/adb/modules/gh-hugepage-reserve cleanly."
fi
