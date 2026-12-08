#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: writes or verifies BUILD.stamp (git_rev, timestamp, compiler, sha256) for guest binary directories.
# Usage:
#   sh linux/common/stamp-bins.sh write  <distro> <bins_dir> [compiler]
#   sh linux/common/stamp-bins.sh verify <bins_dir>
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
CMD=${1:-}

case "$CMD" in
    write)
        DISTRO=${2:-}; DIR=${3:-}; COMP=${4:-aarch64-linux-gnu-gcc}
        [ -n "$DISTRO" ] && [ -d "$DIR" ] || { echo "usage: $0 write <distro> <bins_dir> [compiler]" >&2; exit 2; }
        GIT_REV=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
        GIT_DIRTY=0
        if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ] && GIT_DIRTY=1
        fi
        BUILT_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        COMP_VER=$("$COMP" --version 2>/dev/null | head -n 1 || echo "$COMP")
        TMP=$(mktemp)
        {
            echo "# OneOS Linux binary build stamp (verified by linux/common/deploy.sh)"
            echo "distro=$DISTRO"
            echo "git_rev=$GIT_REV"
            echo "git_dirty=$GIT_DIRTY"
            echo "built_utc=$BUILT_UTC"
            echo "compiler=$COMP_VER"
            (
                cd "$DIR"
                find . -maxdepth 1 -type f ! -name 'BUILD.stamp' -printf '%f\n' | LC_ALL=C sort | while IFS= read -r fn; do
                    [ -n "$fn" ] && sha256sum "$fn"
                done
            )
        } > "$TMP"
        mv -f "$TMP" "$DIR/BUILD.stamp"
        chmod 644 "$DIR/BUILD.stamp"
        echo "== [$DISTRO] wrote $DIR/BUILD.stamp (git=$GIT_REV dirty=$GIT_DIRTY)"
        ;;
    verify)
        DIR=${2:-}
        [ -d "$DIR" ] || { echo "usage: $0 verify <bins_dir>" >&2; exit 2; }
        STAMP="$DIR/BUILD.stamp"
        [ -f "$STAMP" ] || { echo "FAIL: missing $STAMP" >&2; exit 1; }
        (cd "$DIR" && grep -E '^[0-9a-f]{64}  ' BUILD.stamp | sha256sum -c --quiet -) || {
            echo "FAIL: checksum mismatch in $STAMP" >&2
            exit 1
        }
        echo "OK: $STAMP verified"
        ;;
    *)
        echo "usage: $0 write <distro> <bins_dir> [compiler] | verify <bins_dir>" >&2
        exit 2
        ;;
esac
