#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Stage locally built iOS 27.0.1 (24A446) APFS disk images (os.img, systemos.img, app.img, data.seed)
# onto the Galaxy S25 under /data/local/tmp/oneos-ios/ with size + SHA-256 skip-if-matching.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=../VERSIONS.env
source "${REPO_ROOT}/ios/VERSIONS.env"

STAGE="/data/local/tmp/oneos-ios"
IMG_DIR="${REPO_ROOT}/out/ios/src/OneiOS/out/image-gunyah/${IOS_BUILD:-24A446}"
DATA_SIZE_GB="${DATA_SIZE_GB:-16}"
FORCE=0

usage() {
    cat <<'EOF'
Usage: ios/scripts/stage-images.sh [options]

Options:
  --img-dir PATH        Override source image directory (default: out/ios/src/OneiOS/out/image-gunyah/24A446)
  --data-gb N           Sparse data.img size in GiB if not yet present on device (default: 16)
  --force               Re-push images even if size + SHA-256 already match on device
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --img-dir) IMG_DIR="${2:-}"; shift 2 ;;
        --data-gb) DATA_SIZE_GB="${2:-16}"; shift 2 ;;
        --force)   FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

for f in os.img systemos.img app.img data.seed; do
    [ -f "${IMG_DIR}/${f}" ] || { echo "ERROR: missing ${IMG_DIR}/${f} (run ios/scripts/build-oneios.sh --stage images)" >&2; exit 1; }
done

echo "==> Checking ADB connection..."
adb get-state >/dev/null
adb shell "mkdir -p ${STAGE}/logs ${STAGE}/mods"

for f in os.img systemos.img app.img data.seed; do
    src="${IMG_DIR}/${f}"
    dst="${STAGE}/${f}"
    local_sz="$(stat -c%s "${src}")"
    if [ "${FORCE}" = "0" ]; then
        remote_sz="$(adb shell "stat -c%s '${dst}' 2>/dev/null || echo 0" | tr -d '\r\n ')"
        if [ "${remote_sz}" = "${local_sz}" ]; then
            echo "==> Checking SHA-256 of existing ${f} (${local_sz} bytes)..."
            local_sha="$(sha256sum "${src}" | awk '{print $1}')"
            remote_sha="$(adb shell "sha256sum '${dst}' 2>/dev/null | awk '{print \$1}'" | tr -d '\r\n ')"
            if [ "${remote_sha}" = "${local_sha}" ]; then
                echo "    [skip] ${f} already matches (${local_sha:0:16}...)"
                continue
            fi
        fi
    fi
    echo "==> Pushing ${f} ($(numfmt --to=iec-i --suffix=B "${local_sz}"))..."
    adb push "${src}" "${dst}"
done

echo "==> Ensuring sparse ${DATA_SIZE_GB} GiB ${STAGE}/data.img exists..."
adb shell "if [ ! -f ${STAGE}/data.img ]; then truncate -s ${DATA_SIZE_GB}G ${STAGE}/data.img; echo '    created ${STAGE}/data.img (${DATA_SIZE_GB} GiB sparse)'; else echo '    keeping existing ${STAGE}/data.img'; fi"
adb shell "ls -lh ${STAGE}/os.img ${STAGE}/systemos.img ${STAGE}/app.img ${STAGE}/data.seed ${STAGE}/data.img"
