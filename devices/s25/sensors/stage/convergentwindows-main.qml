// SPDX-FileCopyrightText: 2023 Plata Hill <plata.hill@kdemail.net>
// SPDX-FileCopyrightText: 2023 Devin Lin <devin@kde.org>
// SPDX-FileCopyrightText: 2026 OneOS Linux (per-output independent docked mode)
// SPDX-License-Identifier: LGPL-2.1-or-later

import QtQuick
import org.kde.kwin as KWinComponents
import org.kde.plasma.private.mobileshell.shellsettingsplugin as ShellSettings

Loader {
    id: root

    property int cascadeStep: 0
    // Track per-window state in JS maps (never assign expando properties onto C++ KWin::Window QObjects!)
    property var watchedMap: ({})
    property var dockedOutMap: ({})

    function winKey(window) {
        if (!window) return "";
        if (window.internalId !== undefined && window.internalId !== null) {
            return String(window.internalId);
        }
        return String(window.resourceClass || "") + ":" + String(window.caption || "");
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

    function applyDesktopGeometry(window) {
        if (!window || window.fullScreen) return;
        const output = window.output;
        const desktop = (window.desktops && window.desktops.length > 0)
            ? window.desktops[0]
            : KWinComponents.Workspace.currentDesktop;
        if (!output || !desktop) return;
        const area = KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, output, desktop);
        if (!area || area.width < 200 || area.height < 200) return;

        window.setMaximize(false, false);
        window.noBorder = false;

        const targetW = Math.max(540, Math.min(1260, Math.round(area.width * 0.76)));
        const targetH = Math.max(380, Math.min(820, Math.round(area.height * 0.80)));
        const offset = (root.cascadeStep % 5) * 28;
        root.cascadeStep = (root.cascadeStep + 1) % 5;

        const x = Math.max(area.x + 12, Math.min(area.x + area.width - targetW - 12, area.x + Math.round((area.width - targetW) / 2) + offset - 40));
        const y = Math.max(area.y + 12, Math.min(area.y + area.height - targetH - 12, area.y + Math.round((area.height - targetH) / 2) + offset - 30));
        window.frameGeometry = Qt.rect(x, y, targetW, targetH);
    }

    function run(window, fromOutputChange) {
        if (!window || !window.normalWindow) {
            return;
        }
        if (window.resourceClass === 'xwaylandvideobridge') {
            return;
        }
        const key = winKey(window);

        // Always keep Touchpad DeX on the phone screen (DSI-1), never on DP-1
        if (window.caption && window.caption.indexOf("Touchpad DeX") >= 0 && isExternalOutput(window)) {
            const screens = KWinComponents.Workspace.screens;
            for (let i = 0; i < screens.length; i++) {
                if (screens[i] && screens[i].name === "DSI-1") {
                    const desktop = (window.desktops && window.desktops.length > 0)
                        ? window.desktops[0]
                        : KWinComponents.Workspace.currentDesktop;
                    if (desktop) {
                        window.noBorder = true;
                        window.frameGeometry = KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, screens[i], desktop);
                        window.setMaximize(true, true);
                    }
                    return;
                }
            }
        }

        if (isDocked(window)) {
            const outName = (window.output && window.output.name) ? window.output.name : "EXT";
            window.noBorder = false;
            const prevOut = key ? root.dockedOutMap[key] : "";
            if (!prevOut || prevOut !== outName) {
                if (key) root.dockedOutMap[key] = outName;
                if (!window.fullScreen) {
                    const desktop = (window.desktops && window.desktops.length > 0)
                        ? window.desktops[0]
                        : KWinComponents.Workspace.currentDesktop;
                    const area = (window.output && desktop)
                        ? KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, window.output, desktop)
                        : null;
                    const looksMobileOrMax = (window.frameGeometry.width <= 420) ||
                        (area && window.frameGeometry.width >= area.width - 8 && window.frameGeometry.height >= area.height - 8);
                    if (fromOutputChange || looksMobileOrMax || !prevOut) {
                        applyDesktopGeometry(window);
                    }
                }
            }
        } else {
            if (key && root.dockedOutMap[key]) {
                delete root.dockedOutMap[key];
            }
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
        window.interactiveMoveResizeFinished.connect(() => {
            if (!root.isDocked(window)) {
                root.run(window, false);
            }
        });
        window.fullScreenChanged.connect(() => {
            if (!root.isDocked(window)) {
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
                delete root.dockedOutMap[key];
            }
        }

        function onWindowActivated(window) {
            if (window && window.normalWindow) {
                root.watchWindow(window);
                if (!root.isDocked(window)) {
                    root.run(window, false);
                } else {
                    window.noBorder = false;
                }
            }
        }

        function onScreensChanged() {
            root.refreshAll(true);
        }
    }
}
