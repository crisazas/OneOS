#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: applies versioned Plasma Mobile QML overrides & patches with explicit context checks.
# Reusable both at image build time (build-rootfs.sh --root "$R") and at runtime (kde.sh --root /).
# Reports every action (applied / already-applied / context-mismatch) loudly to stdout/stderr
# instead of silently running blind sed replacements.
set -eu

ROOT="/"
SENSORS_DIR="/tmp/x400/sensors"
STRICT=0

while [ $# -gt 0 ]; do
    case "$1" in
        --root)        ROOT=${2:-/}; shift 2 ;;
        --sensors-dir) SENSORS_DIR=${2:-}; shift 2 ;;
        --strict)      STRICT=1; shift ;;
        *) echo "usage: $0 [--root DIR] [--sensors-dir DIR] [--strict]" >&2; exit 2 ;;
    esac
done
ROOT=${ROOT%/}
PATCH_DIR="$(cd "$(dirname "$0")/patches" && pwd)"

RC=0
warn_or_fail() {
    echo "qml-patches: WARNING: $*" >&2
    [ "$STRICT" = 1 ] && RC=1
    return 0
}

install_qml_file() {
    src=$1; dst=$2; label=$3
    [ -f "$src" ] || return 0
    dst_dir=$(dirname "$dst")
    [ -d "$dst_dir" ] || return 0
    if [ ! -w "$dst_dir" ] && [ ! -w "$dst" ]; then
        warn_or_fail "$label target not writable: $dst"
        return 0
    fi
    if [ -f "$dst" ] && cmp -s "$src" "$dst" 2>/dev/null; then
        echo "qml-patches: $label already up to date"
        return 0
    fi
    cp -f "$src" "$dst"
    chmod 644 "$dst"
    echo "qml-patches: installed $label -> $dst"
}

# 1. Staged device QML overrides (per-screen DeX convergentwindows, DSI-1-only mobiletaskswitcher, clean Desktop.qml)
install_qml_file "$SENSORS_DIR/convergentwindows-main.qml" \
    "$ROOT/usr/share/kwin/scripts/convergentwindows/contents/ui/main.qml" \
    "convergentwindows/main.qml"

install_qml_file "$SENSORS_DIR/mobiletaskswitcher-main.qml" \
    "$ROOT/usr/share/kwin/effects/mobiletaskswitcher/contents/ui/main.qml" \
    "mobiletaskswitcher/main.qml"

install_qml_file "$SENSORS_DIR/Desktop.qml" \
    "$ROOT/usr/share/plasma/shells/org.kde.plasma.mobileshell/contents/views/Desktop.qml" \
    "mobileshell/Desktop.qml"

# 2. Versioned KScreenOSDProvider.qml (prevents DP-1 hotplug from forcing global convergence on DSI-1)
install_qml_file "$PATCH_DIR/KScreenOSDProvider.qml" \
    "$ROOT/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/KScreenOSDProvider.qml" \
    "mobileshell/KScreenOSDProvider.qml"

# 3. Upstream Plasma Mobile 6.8.3 + Qt 6.12 QML syntax fix in mobiletaskswitcher
#    (Qt 6.12 rejects typed parameters with defaults like `function openApp(idx: int, x = 0): void {`)
MTS_UI="$ROOT/usr/share/kwin/effects/mobiletaskswitcher/contents/ui"
for qf in "$MTS_UI/TaskList.qml" "$MTS_UI/TaskSwitcherHelpers.qml"; do
    [ -f "$qf" ] && [ -w "$qf" ] || continue
    if grep -qE 'function (setTaskOffsetValue|openApp|animateGoToTaskIndex)\([a-zA-Z0-9_]+: [a-zA-Z0-9_]+,.*\): void \{' "$qf"; then
        sed -i -E \
            's/function (setTaskOffsetValue|openApp|animateGoToTaskIndex)\(([a-zA-Z0-9_]+): [a-zA-Z0-9_]+,(.*)\): void \{/function \1(\2,\3) {/' \
            "$qf"
        echo "qml-patches: patched Qt 6.12 function annotation in $(basename "$qf")"
    else
        echo "qml-patches: $(basename "$qf") already clean"
    fi
done

# 4. Upstream Plasma Mobile 6.8.3 + Qt 6.12 QuickSettings minimized-row startup race
#    Applied from versioned unified diff ($PATCH_DIR/quicksettings-minimized.patch) with strict context check.
MS_QML="$ROOT/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell"
QS_FILE="$MS_QML/actiondrawer/private/QuickSettings.qml"
QS_PATCH="$PATCH_DIR/quicksettings-minimized.patch"
if [ -f "$MS_QML/qmldir" ] && [ -f "$QS_FILE" ] && [ -f "$QS_PATCH" ] && [ -w "$QS_FILE" ]; then
    if grep -q 'id: minimizedModel' "$QS_FILE" 2>/dev/null; then
        echo "qml-patches: QuickSettings.qml already patched"
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$QS_FILE" "$QS_PATCH" "$MS_QML/qmldir" <<'PY' || warn_or_fail "QuickSettings.qml context mismatch (Plasma Mobile QML changed upstream — review $QS_PATCH)"
import sys

qs_path, patch_path, qmldir_path = sys.argv[1], sys.argv[2], sys.argv[3]
old_lines, new_lines = [], []
for raw in open(patch_path, "r", encoding="utf-8"):
    if raw.startswith(("--- ", "+++ ", "@@ ")):
        continue
    if raw.startswith("-"):
        old_lines.append(raw[1:])
    elif raw.startswith("+"):
        new_lines.append(raw[1:])
    elif raw.startswith(" "):
        old_lines.append(raw[1:])
        new_lines.append(raw[1:])

old_block = "".join(old_lines)
new_block = "".join(new_lines)
src = open(qs_path, "r", encoding="utf-8").read()
if old_block not in src:
    sys.exit(2)

# Disable qrc resource preference so patched QML on disk is loaded
qmldir = open(qmldir_path, "r", encoding="utf-8").read()
qmldir_new = qmldir.replace(
    "\nprefer :/org/kde/plasma/private/mobileshell/",
    "\n# prefer :/org/kde/plasma/private/mobileshell/",
)
if qmldir_new.startswith("prefer :/org/kde/plasma/private/mobileshell/"):
    qmldir_new = "# " + qmldir_new
if qmldir_new != qmldir:
    open(qmldir_path, "w", encoding="utf-8").write(qmldir_new)

open(qs_path, "w", encoding="utf-8").write(src.replace(old_block, new_block, 1))
print("qml-patches: applied quicksettings-minimized.patch cleanly")
PY
    else
        warn_or_fail "python3 unavailable; skipped quicksettings-minimized.patch"
    fi
fi

exit "$RC"
