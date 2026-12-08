#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: verifies the implicit contract between upstream switcher/assets/*.sh
# and linux/common/{deploy.sh,guest_prepare.sh,guest_start.sh,session-inner.sh},
# plus security defaults and modular QML patcher behavior.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
FAIL=0

check() {
    desc=$1; shift
    if "$@"; then
        echo "  OK: $desc"
    else
        echo "FAIL: $desc" >&2
        FAIL=1
    fi
}

echo "== [1/4] Switcher <-> Linux contract checks"
check "switcher/assets/oneos_switch.sh exists" test -f "$ROOT/switcher/assets/oneos_switch.sh"
check "switcher/assets/return_to_oneui.sh exists" test -f "$ROOT/switcher/assets/return_to_oneui.sh"
check "oneos_switch.sh invokes guest_prepare.sh" grep -q 'guest_prepare\.sh' "$ROOT/switcher/assets/oneos_switch.sh"
check "oneos_switch.sh invokes guest_start.sh" grep -q 'guest_start\.sh' "$ROOT/switcher/assets/oneos_switch.sh"
check "oneos_switch.sh watches GUEST_RETURN_REQ path" \
    grep -q 'data/user/0/com\.fahadali\.oneos\.guest/files/oneos_return' "$ROOT/switcher/assets/oneos_switch.sh"
check "guest_start.sh binds matching return path" \
    grep -q 'data/user/0/com\.fahadali\.oneos\.guest/files' "$ROOT/linux/common/guest_start.sh"
check "guest_start.sh handles oneos_rec_stop" \
    grep -q 'data/oneos_rec_stop' "$ROOT/linux/common/guest_start.sh"
check "guest_start.sh stops OneOSBootStatus cleanly" \
    grep -q 'data/oneos_bootui/stop' "$ROOT/linux/common/guest_start.sh"
check "guest_start.sh installs EXIT cleanup trap" \
    grep -q '^trap cleanup EXIT' "$ROOT/linux/common/guest_start.sh"
check "deploy.sh deploys guest_prepare.sh, guest_start.sh, persist-reset.sh" \
    grep -q 'guest_prepare\.sh.*guest_start\.sh.*persist-reset\.sh' "$ROOT/linux/common/deploy.sh"
check "deploy.sh validates device.env via check-device.sh" \
    grep -q 'check-device\.sh' "$ROOT/linux/common/deploy.sh"
check "deploy.sh stages linux/session modules" \
    grep -q 'linux/session' "$ROOT/linux/common/deploy.sh"

# Verify every helper listed in deploy.sh actually exists under switcher/assets/
for h in OneOSBootStatus.dex oneos_boot_icon.png zygote_exec OneOSEdmStub.dex oneos_btaudio OneOSOverlayDimen.dex; do
    check "switcher/assets/$h exists" test -f "$ROOT/switcher/assets/$h"
done

echo "== [2/4] Security default & ONEOS_* / X400_* compat checks"
check "guest_start.sh defaults ONEOS_SHARE to ro" \
    grep -q 'SHARE_MODE=\${ONEOS_SHARE:-ro}' "$ROOT/linux/common/guest_start.sh"
check "guest_start.sh preserves legacy X400_SHARE fallback" \
    grep -q 'ONEOS_SHARE=\${ONEOS_SHARE:-\${X400_SHARE:-}}' "$ROOT/linux/common/guest_start.sh"
check "guest_start.sh loads optional user.env" \
    grep -q 'LSTAGE/user\.env' "$ROOT/linux/common/guest_start.sh"
check "guest_start.sh saves and restores device node permissions" \
    grep -q 'restore_dev_nodes' "$ROOT/linux/common/guest_start.sh"
check "deploy.sh does not hardcode KSU busybox" \
    sh -c "! grep -q '/data/adb/ksu/bin/busybox tar' '$ROOT/linux/common/deploy.sh'"
check "build-host-bins.sh exists and passes sh -n" \
    sh -n "$ROOT/linux/common/build-host-bins.sh"
check "app-linux root helper passes sh -n" \
    sh -n "$ROOT/app-linux/app/src/main/assets/root/oneos_linux_root.sh"
check "debian guest_start.sh defaults X400_SHARE to ro" \
    grep -q 'SHARE_MODE=\${X400_SHARE:-ro}' "$ROOT/linux/distros/debian/oneos/guest_start.sh"
check "SECURITY.md exists" test -f "$ROOT/SECURITY.md"

echo "== [3/4] Modular session layout & syntax checks"
for mod in common.sh kdp-priv.sh kde.sh omarchy.sh cosmic.sh apply-qml-patches.sh; do
    check "linux/session/$mod exists and passes sh -n" sh -n "$ROOT/linux/session/$mod"
done
check "kdp-priv.sh wires oneos-privd broker for sudo/pkexec/passwd/fusermount3" \
    grep -q 'oneos-privd' "$ROOT/linux/session/kdp-priv.sh"
check "kdp-priv.sh uses O(1) stamp check for KDP SUID scan" \
    grep -q 'oneos-kdp-nosuid\.stamp' "$ROOT/linux/session/kdp-priv.sh"
check "KScreenOSDProvider.qml patch file exists" test -f "$ROOT/linux/session/patches/KScreenOSDProvider.qml"
check "quicksettings-minimized.patch exists" test -f "$ROOT/linux/session/patches/quicksettings-minimized.patch"

echo "== [4/4] QML patcher apply/idempotency/mismatch self-test"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/actiondrawer/private" \
         "$T/usr/share/kwin/effects/mobiletaskswitcher/contents/ui"
printf 'module org.kde.plasma.private.mobileshell\nprefer :/org/kde/plasma/private/mobileshell/\n' \
    > "$T/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/qmldir"
cat > "$T/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/actiondrawer/private/QuickSettings.qml" <<'QML'
Item {
        Repeater {
            id: repeater
            model: QS.PaginateModel {
                sourceModel: root.quickSettingsModel
                pageSize: Math.min(root.pageSize, root.minimizedColumns) // HACK: just root.minimizedColumns appears to end up with an empty model?
            }
            delegate: MobileShell.BaseItem {
                required property var modelData

                implicitHeight: root.minimizedRowHeight
                implicitWidth: root.minimizedColumnWidth
                horizontalPadding: (width - Kirigami.Units.gridUnit * 3) / 2
                verticalPadding: (height - Kirigami.Units.gridUnit * 3) / 2

                contentItem: QuickSettingsMinimizedDelegate {
                    restrictedPermissions: actionDrawer.restrictedPermissions

                    text: modelData.text
                    status: modelData.status
                    icon: modelData.icon
                    enabled: modelData.enabled
                    settingsCommand: modelData.settingsCommand
                    toggleFunction: modelData.toggle
                }
            }
        }
}
QML
printf 'function openApp(idx: int, x = 0): void {\n}\n' \
    > "$T/usr/share/kwin/effects/mobiletaskswitcher/contents/ui/TaskList.qml"

check "apply-qml-patches.sh pass 1 (apply)" \
    sh "$ROOT/linux/session/apply-qml-patches.sh" --root "$T" --sensors-dir "" --strict >/dev/null
check "apply-qml-patches.sh pass 2 (idempotent)" \
    sh "$ROOT/linux/session/apply-qml-patches.sh" --root "$T" --sensors-dir "" --strict >/dev/null
printf 'Item { upstreamChanged: true }\n' \
    > "$T/usr/lib/qt6/qml/org/kde/plasma/private/mobileshell/actiondrawer/private/QuickSettings.qml"
if sh "$ROOT/linux/session/apply-qml-patches.sh" --root "$T" --sensors-dir "" --strict >/dev/null 2>&1; then
    echo "FAIL: apply-qml-patches.sh --strict did not fail on context mismatch" >&2
    FAIL=1
else
    echo "  OK: apply-qml-patches.sh --strict fails loudly on upstream mismatch"
fi

[ "$FAIL" -eq 0 ] || exit 1
echo "== All switcher contract & session checks PASSED"
