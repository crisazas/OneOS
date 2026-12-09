#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds Droid-VM/gunyah_host_mod host-side GKI kernel modules from pinned source
# (gunyah_host_share, gh_unmovable, udmabuf) using the official ddk-min container.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/windows/VERSIONS.env"

KMI="${GH_HUGEPAGE_KMI}"
DDK_IMG="${GH_HUGEPAGE_DDK_IMAGE}:${KMI}"
SRC_DIR="${REPO_ROOT}/out/windows/src/gunyah_host_mod"
OUT_DIR="${REPO_ROOT}/out/windows/host-mods/${KMI}"

mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

if [ ! -d "${SRC_DIR}/.git" ]; then
    echo "==> Cloning Droid-VM/gunyah_host_mod..."
    git clone "${GUNYAH_HOST_MOD_URL}" "${SRC_DIR}"
fi
git -C "${SRC_DIR}" fetch --all --tags >/dev/null 2>&1 || true
git -C "${SRC_DIR}" checkout -q "${GUNYAH_HOST_MOD_COMMIT}"

ACTUAL="$(git -C "${SRC_DIR}" rev-parse HEAD)"
if [ "${ACTUAL}" != "${GUNYAH_HOST_MOD_COMMIT}" ]; then
    echo "ERROR: commit mismatch (${ACTUAL} != ${GUNYAH_HOST_MOD_COMMIT})" >&2
    exit 1
fi

build_mod() {
    local srcdir="$1" srcfile="$2" mod="$3"
    echo "==> Building ${mod}.ko for ${KMI} from ${srcdir}/${srcfile}..."
    docker run --rm \
        -v "${SRC_DIR}/${srcdir}:/src:ro" \
        -v "${OUT_DIR}:/out" \
        -e MOD="${mod}" -e SRCFILE="${srcfile}" \
        "${DDK_IMG}" bash -lc '
            set -e
            K=/opt/ddk/kdir/$(ls /opt/ddk/kdir)
            export PATH=$(ls -d /opt/ddk/clang/clang-*)/bin:$PATH
            B=/tmp/build; mkdir -p "$B"
            cp "/src/${SRCFILE}" "$B/${MOD}.c"
            cp /src/*.h "$B/" 2>/dev/null || true
            printf "obj-m += %s.o\n" "$MOD" > "$B/Makefile"
            make -C "$K" -j"$(nproc)" M="$B" ARCH=arm64 LLVM=1 LLVM_IAS=1 modules
            llvm-strip -d "$B/${MOD}.ko"
            cp "$B/${MOD}.ko" "/out/${MOD}.ko"
        '
    ls -lh "${OUT_DIR}/${mod}.ko"
}

build_mod "gunyah_host_share/GKI6.6" "gunyah_share_mod.c" "gunyah-host-share-gki-6.6"
build_mod "gh_unmovable/GKI6.6"      "gh_unmovable.c"     "gh-unmovable-gki-6.6"
build_mod "udmabuf"                  "udmabuf.c"          "udmabuf-gki-6.6"

sha256sum "${OUT_DIR}"/*.ko > "${OUT_DIR}/SHA256SUMS"
echo "==> Done! Built GKI ${KMI} host modules in ${OUT_DIR}:"
cat "${OUT_DIR}/SHA256SUMS"
