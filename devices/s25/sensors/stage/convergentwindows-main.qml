// SPDX-FileCopyrightText: 2023 Plata Hill <plata.hill@kdemail.net>
// SPDX-FileCopyrightText: 2023 Devin Lin <devin@kde.org>
// SPDX-FileCopyrightText: 2026 OneOS Linux (isolated nested KDE Plasma Desktop on DP-1, pure Plasma Mobile on DSI-1)
// SPDX-License-Identifier: LGPL-2.1-or-later

import QtQuick
import org.kde.kwin as KWinComponents
import org.kde.plasma.private.mobileshell.shellsettingsplugin as ShellSettings

Loader {
    id: root

    property var watchedMap: ({})

    Timer {
        id: dexRepinTimer
        interval: 450
        repeat: false
        onTriggered: {
            const windows = KWinComponents.Workspace.windows;
            for (let i = 0; i < windows.length; i++) {
                const w = windows[i];
                if (w && w.normalWindow && root.isNestedDexWindow(w)) {
                    root.pinNestedDexToExternal(w);
                }
            }
        }
    }

    function winKey(window) {
        if (!window) return "";
        if (window.internalId !== undefined && window.internalId !== null) {
            return String(window.internalId);
        }
        return String(window.resourceClass || "") + ":" + String(window.caption || "");
    }

    function findScreenByPredicate(fn) {
        const screens = KWinComponents.Workspace.screens;
        for (let i = 0; i < screens.length; i++) {
            if (screens[i] && fn(screens[i])) return screens[i];
        }
        return null;
    }

    // KWin 6.8+: Output.geometry is KWin::Rect while Window.frameGeometry requires KWin::RectF.
    // Assigning Output.geometry directly throws "Cannot assign KWin::Rect to KWin::RectF"!
    // Mutating the existing frameGeometry object preserves its KWin::RectF type safely.
    function setWindowRectF(window, rect) {
        if (!window || !rect) return;
        let fg = window.frameGeometry;
        fg.x = rect.x;
        fg.y = rect.y;
        fg.width = rect.width;
        fg.height = rect.height;
        window.frameGeometry = fg;
    }

    function isNestedDexWindow(window) {
        if (!window) return false;
        const rc = String(window.resourceClass || "").toLowerCase();
        const rn = String(window.resourceName || "").toLowerCase();
        const cap = String(window.caption || "").toLowerCase();
        const df = String(window.desktopFileName || "").toLowerCase();
        if (df.indexOf("oneos-dex") >= 0) {
            return true;
        }
        // Never match KWin's own empty-caption lockscreen window (resourceClass === "kwin_wayland", caption === "")
        const hasDexCaption = cap.indexOf("wayland compositor") >= 0
            || cap.indexOf("wayland output") >= 0
            || cap.indexOf("wl-0") >= 0
            || cap.indexOf("wl-1") >= 0;
        if (hasDexCaption) {
            return true;
        }
        return (rc === "kwin_wayland" || rn === "kwin_wayland") && cap.length > 0;
    }

    function isExternalOutput(window) {
        if (!window || !window.output || !window.output.name) {
            return false;
        }
        return window.output.name !== "DSI-1";
    }

    function isDocked(window) {
        return ShellSettings.Settings.convergenceModeEnabled || isExternalOutput(window);
    }

    function pinNestedDexToExternal(window) {
        if (!window) return;
        const extOut = findScreenByPredicate(s => s.name && s.name !== "DSI-1");
        if (!extOut) return;
        const onExt = !!(window.output && window.output.name === extOut.name);
        if (onExt && window.fullScreen && window.noBorder) {
            return;
        }
        window.setMaximize(false, false);
        if (!onExt) {
            if (window.fullScreen) {
                window.fullScreen = false;
            }
            KWinComponents.Workspace.sendClientToScreen(window, extOut);
        }
        window.noBorder = true;
        setWindowRectF(window, extOut.geometry);
        window.fullScreen = true;
        Qt.callLater(() => {
            if (!window) return;
            const outNow = root.findScreenByPredicate(s => s.name && s.name !== "DSI-1");
            if (!outNow) return;
            const nowOnExt = !!(window.output && window.output.name === outNow.name);
            if (!nowOnExt) {
                KWinComponents.Workspace.sendClientToScreen(window, outNow);
            }
            if (!nowOnExt || !window.fullScreen || !window.noBorder) {
                window.noBorder = true;
                root.setWindowRectF(window, outNow.geometry);
                window.fullScreen = true;
                dexRepinTimer.restart();
            }
        });
    }

    function run(window, fromOutputChange) {
        if (!window || !window.normalWindow) {
            return;
        }
        // Never touch windows inside nested DeX kwin_wayland (its output is WL-0 / Virtual-0)
        if (window.output && window.output.name &&
            (window.output.name.indexOf("WL-") === 0 || window.output.name.indexOf("Virtual-") === 0)) {
            return;
        }
        if (window.resourceClass === 'xwaylandvideobridge') {
            return;
        }

        // 1. Nested KDE Plasma Desktop (kwin_wayland DeX): ALWAYS pin fullscreen onto external monitor (DP-1)!
        if (isNestedDexWindow(window)) {
            pinNestedDexToExternal(window);
            return;
        }

        // 2. Touchpad DeX: ALWAYS stay on phone screen (DSI-1), never migrate to DP-1!
        if (window.caption && window.caption.indexOf("Touchpad DeX") >= 0 && isExternalOutput(window)) {
            const dsiOut = findScreenByPredicate(s => s.name === "DSI-1");
            if (dsiOut) {
                const desktop = (window.desktops && window.desktops.length > 0)
                    ? window.desktops[0]
                    : KWinComponents.Workspace.currentDesktop;
                if (desktop) {
                    window.fullScreen = false;
                    window.noBorder = true;
                    KWinComponents.Workspace.sendClientToScreen(window, dsiOut);
                    window.frameGeometry = KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, dsiOut, desktop);
                    window.setMaximize(true, true);
                }
                return;
            }
        }

        // 3. Any other window: external screen gets desktop borders; DSI-1 stays 100% native Plasma Mobile
        if (isDocked(window)) {
            window.noBorder = false;
        } else {
            if (!window.fullScreen) {
                const output = window.output;
                const desktop = (window.desktops && window.desktops.length > 0)
                    ? window.desktops[0]
                    : KWinComponents.Workspace.currentDesktop;
                if (!output || desktop === undefined || desktop === null) {
                    return;
                }
                const maximizeRect = KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, output, desktop);
                window.frameGeometry = maximizeRect;
            }

            window.noBorder = true;

            if (!window.fullScreen) {
                window.setMaximize(true, true);
            }
        }
    }

    function watchWindow(window) {
        if (!window || !window.normalWindow) {
            return;
        }
        const key = winKey(window);
        if (!key || root.watchedMap[key]) {
            return;
        }
        root.watchedMap[key] = true;
        window.outputChanged.connect(() => {
            root.run(window, true);
        });
        if (window.captionChanged) {
            window.captionChanged.connect(() => {
                if (root.isNestedDexWindow(window)) {
                    root.pinNestedDexToExternal(window);
                }
            });
        }
        window.interactiveMoveResizeFinished.connect(() => {
            if (root.isNestedDexWindow(window)) {
                root.pinNestedDexToExternal(window);
            } else if (!root.isDocked(window)) {
                root.run(window, false);
            }
        });
        window.fullScreenChanged.connect(() => {
            if (!root.isDocked(window) && !root.isNestedDexWindow(window)) {
                root.run(window, false);
            }
        });
    }

    function refreshAll(fromOutputChange) {
        const windows = KWinComponents.Workspace.windows;
        for (let i = 0; i < windows.length; i++) {
            if (windows[i].normalWindow) {
                watchWindow(windows[i]);
                run(windows[i], !!fromOutputChange);
            }
        }
    }

    Component.onCompleted: refreshAll(false)

    Connections {
        target: ShellSettings.Settings

        function onConvergenceModeEnabledChanged() {
            root.refreshAll(true);
        }
    }

    Connections {
        target: KWinComponents.Workspace

        function onWindowAdded(window) {
            if (window && window.normalWindow) {
                root.watchWindow(window);
                root.run(window, false);
            }
        }

        function onWindowRemoved(window) {
            const key = root.winKey(window);
            if (key) {
                delete root.watchedMap[key];
            }
        }

        function onWindowActivated(window) {
            if (window && window.normalWindow) {
                root.watchWindow(window);
                if (root.isNestedDexWindow(window)) {
                    root.pinNestedDexToExternal(window);
                } else if (!root.isDocked(window)) {
                    root.run(window, false);
                }
            }
        }

        function onScreensChanged() {
            root.refreshAll(true);
        }
    }
}
