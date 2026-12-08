// OneOS Linux (Galaxy S25): Independent External Monitor (DP-1) Docked Desktop Taskbar & App Launcher
// Anchors EXCLUSIVELY to DP-1 via wlr-layer-shell (LayerShellQt) with exclusiveZone=48.
// DSI-1 (phone screen) remains 100% normal Plasma Mobile!
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Window
import org.kde.layershell 1.0 as LayerShell
import org.kde.taskmanager as TaskManager
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as Plasma5Support

Item {
    id: root

    property var extScreen: findExternalScreen()
    property bool menuOpen: false
    property var allApps: []
    property string searchQuery: ""
    property string clockTime: ""
    property string clockDate: ""
    property int batteryPct: -1
    property bool batteryCharging: false
    property int volumePct: -1
    property bool volumeMuted: false

    function findExternalScreen() {
        var screens = Qt.application.screens;
        if (!screens) return null;
        for (var i = 0; i < screens.length; i++) {
            if (screens[i] && screens[i].name && screens[i].name !== "DSI-1") {
                return screens[i];
            }
        }
        return null;
    }

    Connections {
        target: Qt.application
        function onScreensChanged() {
            root.extScreen = root.findExternalScreen();
            if (!root.extScreen) {
                root.menuOpen = false;
                Qt.quit();
            }
        }
    }

    function refreshClock() {
        var now = new Date();
        root.clockTime = Qt.formatDateTime(now, "HH:mm");
        root.clockDate = Qt.formatDateTime(now, "ddd d MMM");
    }

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            if (sourceName.indexOf("--list-apps") !== -1) {
                try { root.allApps = JSON.parse(out); } catch (e) {}
            } else if (sourceName.indexOf("--status") !== -1) {
                try {
                    var j = JSON.parse(out);
                    root.batteryPct = j.bat !== undefined ? j.bat : -1;
                    root.batteryCharging = !!j.chg;
                    root.volumePct = j.vol !== undefined ? j.vol : -1;
                    root.volumeMuted = !!j.muted;
                } catch (e) {}
            }
            disconnectSource(sourceName);
        }
    }

    function loadApps() {
        exec.connectSource("/usr/local/bin/oneos-dex-dock-helper --list-apps");
    }
    function pollStatus() {
        exec.connectSource("/usr/local/bin/oneos-dex-dock-helper --status");
    }
    function launchApp(desktopId) {
        root.menuOpen = false;
        root.searchQuery = "";
        exec.connectSource("/usr/local/bin/oneos-dex-dock-helper --launch " + JSON.stringify(desktopId));
    }
    function toggleMute() {
        exec.connectSource("/usr/local/bin/oneos-dex-dock-helper --toggle-mute");
        statusRefreshSoon.restart();
    }
    function showDesktopOnExternal() {
        root.menuOpen = false;
        for (var i = 0; i < tasksModel.count; i++) {
            var idx = tasksModel.index(i, 0);
            if (!tasksModel.data(idx, TaskManager.AbstractTasksModel.IsMinimized)) {
                tasksModel.requestToggleMinimized(idx);
            }
        }
    }

    function filteredApps() {
        var q = root.searchQuery.trim().toLowerCase();
        if (!q) return root.allApps;
        var out = [];
        for (var i = 0; i < root.allApps.length; i++) {
            var a = root.allApps[i];
            if ((a.name && a.name.toLowerCase().indexOf(q) !== -1) ||
                (a.generic && a.generic.toLowerCase().indexOf(q) !== -1) ||
                (a.id && a.id.toLowerCase().indexOf(q) !== -1)) {
                out.push(a);
            }
        }
        return out;
    }

    Timer { id: statusRefreshSoon; interval: 250; repeat: false; onTriggered: root.pollStatus() }
    Timer { interval: 5000; running: true; repeat: true; onTriggered: { root.refreshClock(); root.pollStatus(); } }

    Component.onCompleted: {
        refreshClock();
        loadApps();
        pollStatus();
        if (!root.extScreen) {
            exitIfNoExt.start();
        }
    }

    Timer {
        id: exitIfNoExt
        interval: 2500
        repeat: false
        onTriggered: {
            root.extScreen = root.findExternalScreen();
            if (!root.extScreen) Qt.quit();
        }
    }

    // Per-screen TasksModel: strictly shows ONLY windows on DP-1!
    TaskManager.TasksModel {
        id: tasksModel
        filterByScreen: true
        filterByVirtualDesktop: false
        filterByActivity: false
        filterMinimized: false
        groupMode: TaskManager.TasksModel.GroupDisabled
        sortMode: TaskManager.TasksModel.SortManual
        screenGeometry: root.extScreen
            ? Qt.rect(root.extScreen.virtualX, root.extScreen.virtualY, root.extScreen.width, root.extScreen.height)
            : Qt.rect(0, 0, 0, 0)
    }

    // 1. Bottom Docked Taskbar anchored exclusively to DP-1
    Window {
        id: dockWin
        visible: root.extScreen !== null
        screen: root.extScreen
        color: "transparent"
        width: root.extScreen ? root.extScreen.width : 1280
        height: 48

        LayerShell.Window.screenConfiguration: LayerShell.Window.ScreenFromQWindow
        LayerShell.Window.layer: LayerShell.Window.LayerTop
        LayerShell.Window.anchors: LayerShell.Window.AnchorBottom | LayerShell.Window.AnchorLeft | LayerShell.Window.AnchorRight
        LayerShell.Window.exclusionZone: 48
        LayerShell.Window.keyboardInteractivity: LayerShell.Window.KeyboardInteractivityNone
        LayerShell.Window.scope: "oneos-dex-dock"

        Rectangle {
            anchors.fill: parent
            color: "#ec0b1120"

            // Crisp top hairline border
            Rectangle {
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.right: parent.right
                height: 1
                color: "#334155"
            }

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 10
                anchors.rightMargin: 12
                spacing: 8

                // Start / Applications Launcher Button
                Rectangle {
                    id: startBtn
                    Layout.preferredHeight: 36
                    Layout.preferredWidth: startRow.implicitWidth + 22
                    radius: 9
                    color: root.menuOpen ? "#2563eb" : (startMa.containsMouse ? "#1e293b" : "#172033")
                    border.color: root.menuOpen ? "#60a5fa" : "#334155"
                    border.width: 1

                    RowLayout {
                        id: startRow
                        anchors.centerIn: parent
                        spacing: 7
                        Kirigami.Icon {
                            source: "start-here-kde-symbolic"
                            implicitWidth: 18; implicitHeight: 18
                            color: "#f8fafc"
                            isMask: true
                        }
                        Text {
                            text: "Apps"
                            color: "#f8fafc"
                            font.pixelSize: 13
                            font.bold: true
                        }
                    }

                    MouseArea {
                        id: startMa
                        anchors.fill: parent
                        hoverEnabled: true
                        onClicked: {
                            root.menuOpen = !root.menuOpen;
                            if (root.menuOpen) {
                                root.loadApps();
                                searchInput.forceActiveFocus();
                            }
                        }
                    }
                }

                // Subtle divider
                Rectangle { Layout.preferredWidth: 1; Layout.preferredHeight: 24; color: "#334155" }

                // Open Windows on DP-1 (scrollable strip)
                ListView {
                    id: taskList
                    Layout.fillWidth: true
                    Layout.preferredHeight: 36
                    orientation: ListView.Horizontal
                    spacing: 6
                    clip: true
                    model: tasksModel

                    delegate: Rectangle {
                        id: taskItem
                        height: 36
                        width: Math.min(210, Math.max(120, taskRow.implicitWidth + 18))
                        radius: 8
                        readonly property bool activeWin: !!model.IsActive
                        readonly property bool minWin: !!model.IsMinimized
                        color: activeWin ? "#1e3a8a" : (taskMa.containsMouse ? "#1e293b" : "#111827")
                        border.color: activeWin ? "#60a5fa" : (minWin ? "#1e293b" : "#334155")
                        border.width: 1
                        opacity: minWin ? 0.72 : 1.0

                        // Active bottom indicator bar
                        Rectangle {
                            visible: taskItem.activeWin
                            anchors.bottom: parent.bottom
                            anchors.horizontalCenter: parent.horizontalCenter
                            width: parent.width - 20
                            height: 2
                            radius: 1
                            color: "#60a5fa"
                        }

                        MouseArea {
                            id: taskMa
                            anchors.fill: parent
                            hoverEnabled: true
                            acceptedButtons: Qt.LeftButton | Qt.MiddleButton
                            onClicked: (ev) => {
                                var idx = tasksModel.index(index, 0);
                                if (ev.button === Qt.MiddleButton) {
                                    tasksModel.requestClose(idx);
                                } else if (taskItem.activeWin && !taskItem.minWin) {
                                    tasksModel.requestToggleMinimized(idx);
                                } else {
                                    tasksModel.requestActivate(idx);
                                }
                            }
                        }

                        RowLayout {
                            id: taskRow
                            anchors.fill: parent
                            anchors.leftMargin: 8
                            anchors.rightMargin: 6
                            spacing: 6

                            Kirigami.Icon {
                                source: model.decoration || "application-x-executable"
                                implicitWidth: 18; implicitHeight: 18
                            }

                            Text {
                                Layout.fillWidth: true
                                text: model.display || model.AppName || "Ventana"
                                color: "#f8fafc"
                                font.pixelSize: 12
                                font.bold: taskItem.activeWin
                                elide: Text.ElideRight
                            }

                            Rectangle {
                                implicitWidth: 20; implicitHeight: 20; radius: 5
                                color: closeMa.containsMouse ? "#dc2626" : "transparent"
                                Text {
                                    anchors.centerIn: parent
                                    text: "×"
                                    color: closeMa.containsMouse ? "#ffffff" : "#94a3b8"
                                    font.pixelSize: 14; font.bold: true
                                }
                                MouseArea {
                                    id: closeMa
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    onClicked: tasksModel.requestClose(tasksModel.index(index, 0))
                                }
                            }
                        }
                    }

                    // Helpful hint when no apps are open on DP-1 yet
                    Text {
                        visible: tasksModel.count === 0
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.left: parent.left
                        anchors.leftMargin: 6
                        text: "Escritorio DeX independiente · Pulsa \"Apps\" para abrir ventanas aquí"
                        color: "#64748b"
                        font.pixelSize: 12
                    }
                }

                // Right System Tray (Volume, Battery, Clock, Show Desktop)
                Rectangle { Layout.preferredWidth: 1; Layout.preferredHeight: 24; color: "#334155" }

                // Volume pill
                Rectangle {
                    visible: root.volumePct >= 0
                    Layout.preferredHeight: 32
                    Layout.preferredWidth: volRow.implicitWidth + 14
                    radius: 7
                    color: volMa.containsMouse ? "#1e293b" : "transparent"
                    RowLayout {
                        id: volRow
                        anchors.centerIn: parent
                        spacing: 4
                        Text {
                            text: root.volumeMuted ? "🔇" : (root.volumePct > 50 ? "🔊" : "🔉")
                            font.pixelSize: 13
                        }
                        Text {
                            text: root.volumeMuted ? "0%" : (root.volumePct + "%")
                            color: "#e2e8f0"
                            font.pixelSize: 12
                        }
                    }
                    MouseArea {
                        id: volMa
                        anchors.fill: parent
                        hoverEnabled: true
                        onClicked: root.toggleMute()
                    }
                }

                // Battery pill
                Rectangle {
                    visible: root.batteryPct >= 0
                    Layout.preferredHeight: 32
                    Layout.preferredWidth: batRow.implicitWidth + 14
                    radius: 7
                    color: "transparent"
                    RowLayout {
                        id: batRow
                        anchors.centerIn: parent
                        spacing: 4
                        Text {
                            text: root.batteryCharging ? "⚡" : "🔋"
                            font.pixelSize: 13
                        }
                        Text {
                            text: root.batteryPct + "%"
                            color: root.batteryPct <= 15 ? "#f87171" : "#e2e8f0"
                            font.pixelSize: 12
                        }
                    }
                }

                // Clock + Date
                Column {
                    Layout.alignment: Qt.AlignVCenter
                    spacing: 0
                    Text {
                        text: root.clockTime
                        color: "#f8fafc"
                        font.pixelSize: 13; font.bold: true
                        anchors.horizontalCenter: parent.horizontalCenter
                    }
                    Text {
                        text: root.clockDate
                        color: "#94a3b8"
                        font.pixelSize: 10
                        anchors.horizontalCenter: parent.horizontalCenter
                    }
                }

                // Show Desktop button
                Rectangle {
                    Layout.preferredWidth: 28; Layout.preferredHeight: 32
                    radius: 7
                    color: sdMa.containsMouse ? "#1e293b" : "#111827"
                    border.color: "#334155"; border.width: 1
                    Text { anchors.centerIn: parent; text: "▭"; color: "#cbd5e1"; font.pixelSize: 13 }
                    MouseArea {
                        id: sdMa
                        anchors.fill: parent
                        hoverEnabled: true
                        onClicked: root.showDesktopOnExternal()
                    }
                }
            }
        }
    }

    // 2. Floating Start Menu / App Launcher Popup on DP-1 ONLY
    Window {
        id: menuWin
        visible: root.extScreen !== null && root.menuOpen
        screen: root.extScreen
        color: "transparent"
        width: 520
        height: 520

        LayerShell.Window.screenConfiguration: LayerShell.Window.ScreenFromQWindow
        LayerShell.Window.layer: LayerShell.Window.LayerOverlay
        LayerShell.Window.anchors: LayerShell.Window.AnchorBottom | LayerShell.Window.AnchorLeft
        LayerShell.Window.margins.bottom: 54
        LayerShell.Window.margins.left: 10
        LayerShell.Window.exclusionZone: -1
        LayerShell.Window.keyboardInteractivity: LayerShell.Window.KeyboardInteractivityOnDemand
        LayerShell.Window.scope: "oneos-dex-menu"

        Rectangle {
            anchors.fill: parent
            radius: 14
            color: "#f50f172a"
            border.color: "#334155"
            border.width: 1

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 12
                spacing: 10

                // Search bar + Close button
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: 38
                        radius: 9
                        color: "#1e293b"
                        border.color: searchInput.activeFocus ? "#3b82f6" : "#334155"
                        border.width: 1

                        TextInput {
                            id: searchInput
                            anchors.fill: parent
                            anchors.margins: 9
                            color: "#f8fafc"
                            font.pixelSize: 13
                            verticalAlignment: TextInput.AlignVCenter
                            text: root.searchQuery
                            onTextChanged: root.searchQuery = text
                            Keys.onEscapePressed: root.menuOpen = false
                            Keys.onReturnPressed: {
                                var list = root.filteredApps();
                                if (list.length > 0) root.launchApp(list[0].id);
                            }

                            Text {
                                anchors.fill: parent
                                verticalAlignment: Text.AlignVCenter
                                text: "Buscar aplicaciones para abrir en el monitor..."
                                color: "#64748b"
                                font.pixelSize: 12
                                visible: searchInput.text.length === 0
                            }
                        }
                    }

                    Rectangle {
                        implicitWidth: 36; implicitHeight: 38; radius: 9
                        color: closeMenuMa.containsMouse ? "#334155" : "#1e293b"
                        Text { anchors.centerIn: parent; text: "✕"; color: "#e2e8f0"; font.pixelSize: 14; font.bold: true }
                        MouseArea {
                            id: closeMenuMa
                            anchors.fill: parent; hoverEnabled: true
                            onClicked: root.menuOpen = false
                        }
                    }
                }

                // Applications Grid
                GridView {
                    id: appGrid
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    cellWidth: Math.floor(width / 4)
                    cellHeight: 88
                    clip: true
                    model: root.filteredApps()

                    delegate: Item {
                        width: appGrid.cellWidth
                        height: appGrid.cellHeight

                        Rectangle {
                            anchors.fill: parent
                            anchors.margins: 4
                            radius: 10
                            color: appMa.containsMouse ? "#1e293b" : "transparent"
                            border.color: appMa.containsMouse ? "#3b82f6" : "transparent"
                            border.width: 1

                            ColumnLayout {
                                anchors.fill: parent
                                anchors.margins: 6
                                spacing: 5

                                Kirigami.Icon {
                                    Layout.alignment: Qt.AlignHCenter
                                    source: modelData.icon || "application-x-executable"
                                    implicitWidth: 36; implicitHeight: 36
                                }
                                Text {
                                    Layout.fillWidth: true
                                    text: modelData.name || ""
                                    color: "#f8fafc"
                                    font.pixelSize: 11
                                    horizontalAlignment: Text.AlignHCenter
                                    maximumLineCount: 2
                                    wrapMode: Text.Wrap
                                    elide: Text.ElideRight
                                }
                            }

                            MouseArea {
                                id: appMa
                                anchors.fill: parent
                                hoverEnabled: true
                                onClicked: root.launchApp(modelData.id)
                            }
                        }
                    }
                }

                // Footer quick buttons
                Rectangle { Layout.fillWidth: true; height: 1; color: "#1e293b" }
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8
                    Text {
                        text: "Modo Escritorio independiente (" + (root.extScreen ? root.extScreen.name : "DP-1") + ")"
                        color: "#94a3b8"
                        font.pixelSize: 11
                        Layout.fillWidth: true
                    }
                    Rectangle {
                        implicitWidth: 110; implicitHeight: 30; radius: 7
                        color: cfgMa.containsMouse ? "#2563eb" : "#1e293b"
                        Text { anchors.centerIn: parent; text: "Ajustes OneOS"; color: "#f8fafc"; font.pixelSize: 11; font.bold: true }
                        MouseArea {
                            id: cfgMa
                            anchors.fill: parent; hoverEnabled: true
                            onClicked: root.launchApp("oneos-settings.desktop")
                        }
                    }
                }
            }
        }
    }
}
