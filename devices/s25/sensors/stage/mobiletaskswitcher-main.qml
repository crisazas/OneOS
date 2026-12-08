// SPDX-FileCopyrightText: 2025 Devin Lin <devin@kde.org>
// SPDX-FileCopyrightText: 2026 OneOS Linux (restrict task switcher to internal DSI-1)
// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick

import org.kde.kwin

import org.kde.plasma.private.mobileshell.taskswitcherplugin as TaskSwitcherPlugin
import org.kde.plasma.private.mobileshell.shellsettingsplugin as ShellSettings
import org.kde.plasma.private.mobileshell.state as MobileShellState

SceneEffect {
    id: root

    // Created per screen — only instantiate mobile task switcher on internal phone screen (DSI-1)
    // so an external monitor (DP-1) never steals, mirrors, or cancels multitasking on DSI-1.
    delegate: Loader {
        readonly property QtObject targetScreen: SceneView.screen
        active: !targetScreen || !targetScreen.name || targetScreen.name === "DSI-1"
        sourceComponent: TaskSwitcher {
            id: taskSwitcher
            state: taskSwitcherState
        }
    }

    ShortcutHandler {
        name: 'Mobile Task Switcher'
        text: i18n("Toggle Mobile Task Switcher")
        sequence: 'Meta+C'

        onActivated: taskSwitcherState.toggle()
    }

    TaskSwitcherPlugin.MobileTaskSwitcherState {
        id: taskSwitcherState

        gestureEnabled: !ShellSettings.Settings.navigationPanelEnabled
            && !MobileShellState.ShellDBusClient.isActionDrawerOpen
            && !MobileShellState.ShellDBusClient.isVolumeOSDOpen
            && !MobileShellState.ShellDBusClient.isNotificationPopupDrawerOpen

        Component.onCompleted: {
            // Initialize with effect
            taskSwitcherState.init(root);
        }
    }
}
