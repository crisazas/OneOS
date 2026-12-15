#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds Droid-VM/gunyah_host_mod GKI 6.6 host modules for OneOS iOS (S25 Gunyah).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
source "${REPO_ROOT}/ios/VERSIONS.env"

KMI="${GH_HUGEPAGE_KMI}"
if [ -n "${DDK_IMAGE_DIGEST:-}" ]; then
    DDK_IMG="ghcr.io/ylarod/ddk-min:${KMI}@${DDK_IMAGE_DIGEST}"
else
    DDK_IMG="ghcr.io/ylarod/ddk-min:${KMI}"
fi
SRC_DIR="${REPO_ROOT}/out/ios/src/gunyah_host_mod"
OUT_DIR="${REPO_ROOT}/out/ios/host-mods/${KMI}"
mkdir -p "$(dirname "${SRC_DIR}")" "${OUT_DIR}"

if [ ! -d "${SRC_DIR}/.git" ]; then
    git clone "${GUNYAH_HOST_MOD_URL}" "${SRC_DIR}"
fi
git -C "${SRC_DIR}" checkout -f -q "${GUNYAH_HOST_MOD_COMMIT}"
git -C "${SRC_DIR}" checkout -- .
for p in "${REPO_ROOT}"/ios/patches/host-mods/*.patch; do
    [ -f "$p" ] || continue
    git -C "${SRC_DIR}" apply "$p"
done

build_mod() {
    local srcdir="$1" srcfile="$2" mod="$3"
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
cat "${OUT_DIR}/SHA256SUMS"
