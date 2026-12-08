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
        const desktop = (window.desktops && window.desktops.length > 0) ? window.desktops[0] : KWinComponents.Workspace.currentDesktop;
        if (!output || !desktop) return;
        const area = KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, output, desktop);
        if (!area || area.width < 200 || area.height < 200) return;

        window.setMaximize(false, false);

        const targetW = Math.max(480, Math.min(1260, Math.round(area.width * 0.78)));
        const targetH = Math.max(360, Math.min(820, Math.round(area.height * 0.82)));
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
        // Always keep Touchpad DeX on the phone screen (DSI-1), never on DP-1
        if (window.caption && window.caption.indexOf("Touchpad DeX") >= 0 && isExternalOutput(window)) {
            const screens = KWinComponents.Workspace.screens;
            for (let i = 0; i < screens.length; i++) {
                if (screens[i] && screens[i].name === "DSI-1") {
                    const desktop = (window.desktops && window.desktops.length > 0) ? window.desktops[0] : KWinComponents.Workspace.currentDesktop;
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
            if (!window._oneosDockedOut || window._oneosDockedOut !== outName) {
                window._oneosDockedOut = outName;
                if (!window.fullScreen) {
                    const area = (window.output && window.desktops && window.desktops.length > 0)
                        ? KWinComponents.Workspace.clientArea(KWinComponents.Workspace.MaximizeArea, window.output, window.desktops[0])
                        : null;
                    const looksMobileSized = (window.frameGeometry.width <= 380) ||
                        (area && window.frameGeometry.width >= area.width - 4 && window.frameGeometry.height >= area.height - 4);
                    if (fromOutputChange || looksMobileSized) {
                        applyDesktopGeometry(window);
                    }
                }
            }
        } else {
            window._oneosDockedOut = "";
            if (!window.fullScreen) {
                const output = window.output;
                const desktop = (window.desktops && window.desktops.length > 0) ? window.desktops[0] : KWinComponents.Workspace.currentDesktop;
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
        if (!window || !window.normalWindow || window._oneosWatched) {
            return;
        }
        window._oneosWatched = true;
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
            if (window.normalWindow) {
                root.watchWindow(window);
                root.run(window, false);
            }
        }

        function onWindowActivated(window) {
            if (window && window.normalWindow) {
                root.watchWindow(window);
                if (!root.isDocked(window)) {
                    root.run(window, false);
                }
            }
        }

        function onScreensChanged() {
            root.refreshAll(true);
        }
    }
}
