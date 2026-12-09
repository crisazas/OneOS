#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Reproducibly compiles Droid-VM/gh-hugepage-reserve (gh_hugepage_reserve.ko + kapi_check)
# from the pinned commit in windows/VERSIONS.env for Samsung Galaxy S25 (android15-6.6).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

SRC_DIR="${REPO_ROOT}/out/windows/src/gh-hugepage-reserve"
OUT_DIR="${REPO_ROOT}/out/windows/hugepage"
KMI="${1:-${GH_HUGEPAGE_KMI}}"

mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

if [ ! -d "${SRC_DIR}/.git" ]; then
    git clone --depth 1 "${GH_HUGEPAGE_URL}" "${SRC_DIR}"
fi
ACTUAL="$(git -C "${SRC_DIR}" rev-parse HEAD)"
if [ "${ACTUAL}" != "${GH_HUGEPAGE_COMMIT}" ]; then
    git -C "${SRC_DIR}" fetch --depth 1 origin "${GH_HUGEPAGE_COMMIT}"
    git -C "${SRC_DIR}" checkout --detach "${GH_HUGEPAGE_COMMIT}"
fi

echo "==> Building gh_hugepage_reserve.ko (${KMI}) via ${GH_HUGEPAGE_DDK_IMAGE}:${KMI}..."
rm -f "${OUT_DIR}/${KMI}.ko" "${OUT_DIR}/gh_hugepage_reserve-${KMI}.ko"
docker run --rm \
    -v "${SRC_DIR}:/src:ro" \
    -v "${OUT_DIR}:/out_gh_hugepage_reserve" \
    "${GH_HUGEPAGE_DDK_IMAGE}:${KMI}" \
    sh /src/docker_exec.sh gh_hugepage_reserve.c:gh_hugepage_reserve

mv -f "${OUT_DIR}/${KMI}.ko" "${OUT_DIR}/gh_hugepage_reserve-${KMI}.ko"

echo "==> Building aarch64 static kapi_check (BTF ABI preflight)..."
docker run --rm \
    -v "${SRC_DIR}:/src:ro" \
    -v "${OUT_DIR}:/out" \
    debian:bookworm \
    bash -c '
        set -e
        dpkg --add-architecture arm64
        apt-get update -qq >/dev/null
        apt-get install -y -qq gcc-aarch64-linux-gnu gawk libbpf-dev:arm64 libelf-dev:arm64 zlib1g-dev:arm64 libzstd-dev:arm64 >/dev/null
        mkdir -p /tmp/abi
        cp /src/abi/* /tmp/abi/
        awk -f /tmp/abi/gen_kapi.awk /tmp/abi/kapi_abi.tsv > /tmp/abi/kapi_abi.gen.h
        aarch64-linux-gnu-gcc -O2 -Wall -I/tmp/abi /tmp/abi/kapi_check.c -lbpf -lelf -lz -lzstd -static -o /out/kapi_check
        aarch64-linux-gnu-strip /out/kapi_check
    '

KO_SHA="$(sha256sum "${OUT_DIR}/gh_hugepage_reserve-${KMI}.ko" | awk '{print $1}')"
CHK_SHA="$(sha256sum "${OUT_DIR}/kapi_check" | awk '{print $1}')"
{
    echo "built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "gh_hugepage_commit=${GH_HUGEPAGE_COMMIT}"
    echo "kmi=${KMI}"
    echo "ddk_image=${GH_HUGEPAGE_DDK_IMAGE}:${KMI}"
    echo "ko_file=gh_hugepage_reserve-${KMI}.ko"
    echo "ko_sha256=${KO_SHA}"
    echo "kapi_check_sha256=${CHK_SHA}"
} > "${OUT_DIR}/BUILD-${KMI}.stamp"

echo "==> Done:"
ls -lh "${OUT_DIR}/gh_hugepage_reserve-${KMI}.ko" "${OUT_DIR}/kapi_check" "${OUT_DIR}/BUILD-${KMI}.stamp"
