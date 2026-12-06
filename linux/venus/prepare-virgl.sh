#!/bin/sh
# Makes out/virgl: Droid-VM's virglrenderer at pinned commit 7e17c8e plus this branch's five patches (x400/venus/*.patch).
# Reproducible: if VIRGL_SRC is not provided, fetches the pinned commit from https://github.com/Droid-VM/virglrenderer into out/virgl-git.
set -eu
X=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$X/../.." && pwd)
OUT=${1:-$ROOT/out/virgl}
COMMIT=7e17c8e
REPO_URL=${VIRGL_REPO_URL:-https://github.com/Droid-VM/virglrenderer.git}
SRC=${VIRGL_SRC:-}
if [ -z "$SRC" ]; then
    if [ -d "$HOME/virglrenderer/.git" ] || [ -f "$HOME/virglrenderer/.git" ]; then
        SRC="$HOME/virglrenderer"
    else
        SRC="$ROOT/out/virgl-git"
    fi
fi
if [ ! -d "$SRC/.git" ] && [ ! -f "$SRC/.git" ]; then
    echo "Fetching Droid-VM/virglrenderer ($COMMIT) into $SRC ..."
    mkdir -p "$SRC"
    git -C "$SRC" init -q
    git -C "$SRC" remote add origin "$REPO_URL"
    git -C "$SRC" fetch --depth=1 origin "$COMMIT" || git -C "$SRC" fetch origin
fi
git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null || {
    echo "Commit $COMMIT not present in $SRC; fetching..."
    git -C "$SRC" fetch origin
    git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null || { echo "ERROR: commit $COMMIT not found in $SRC" >&2; exit 1; }
}
rm -rf "$OUT"; mkdir -p "$OUT"
git -C "$SRC" archive "$COMMIT" | tar -x -C "$OUT"
cd "$OUT"
patch -p1 -s < "$X/vkr-dma-heap.patch"
patch -p1 -s < "$X/vtest-x400.patch"
patch -p1 -s < "$X/vtest-import.patch"
patch -p1 -s < "$X/vtest-segv-tombstone.patch"
patch -p1 -s < "$X/vtest-sync-lock.patch"
echo "prepared $OUT (commit $(git -C "$SRC" rev-parse --short "$COMMIT"))"
