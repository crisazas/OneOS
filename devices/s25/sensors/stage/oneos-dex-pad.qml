// OneOS Linux (Galaxy S25): Native libinput DeX Touchpad, Keyboard & External Display Controller
// Zero fake QML trackpad: tapping the touchpad immediately enters 1:1 kernel uinput -> KWin libinput mode!
import QtQuick
import QtQuick.Window
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtWebSockets
import org.kde.plasma.plasma5support as Plasma5Support

Controls.ApplicationWindow {
    id: win
    title: "Touchpad DeX"
    width: 360
    height: 760
    visible: true
    color: "#0b0f17"

    property bool dpConnected: false
    property string dpMode: ""
    property string dpScale: ""
    property bool internalOff: false
    property bool dexGrab: false
    property string jumpDir: "D"
    property bool showDisplayPanel: false
    property bool showKeyboard: false
    property string statusMsg: ""
    property bool statusWarn: false

    visibility: (internalOff || dexGrab) ? Window.FullScreen : Window.AutomaticVisibility

    component PadBtn: Rectangle {
        id: btn
        property string label: ""
        property bool primary: false
        property bool active: false
        property bool danger: false
        property bool btnEnabled: true
        signal clicked()

        implicitHeight: 42
        radius: 10
        opacity: btnEnabled ? 1.0 : 0.45
        color: {
            if (ma.pressed) return primary ? "#1d4ed8" : (danger ? "#991b1b" : "#334155");
            if (primary) return "#2563eb";
            if (danger) return "#7f1d1d";
            if (active) return "#1d4ed8";
            return "#1e293b";
        }
        border.color: primary ? "#3b82f6" : (active ? "#60a5fa" : (danger ? "#ef4444" : "#334155"))
        border.width: 1

        Text {
            anchors.centerIn: parent
            text: btn.label
            color: "#f8fafc"
            font.pixelSize: 13
            font.bold: btn.primary || btn.active
            elide: Text.ElideRight
            width: Math.min(implicitWidth, parent.width - 12)
            horizontalAlignment: Text.AlignHCenter
        }

        MouseArea {
            id: ma
            anchors.fill: parent
            enabled: btn.btnEnabled
            onClicked: btn.clicked()
        }
    }

    WebSocket {
        id: ws
        url: "ws://127.0.0.1:47471"
        active: true
        onStatusChanged: {
            if (ws.status === WebSocket.Open) {
                win.syncOrientation();
            } else if (ws.status === WebSocket.Error || ws.status === WebSocket.Closed) {
                reconnectTimer.restart();
            }
        }
    }

    Timer {
        id: reconnectTimer
        interval: 1200
        repeat: false
        onTriggered: { ws.active = false; ws.active = true; }
    }

    function sendPad(msg) {
        if (ws.status === WebSocket.Open) ws.sendTextMessage(msg);
    }

    function currentRotDeg() {
        // Verified empirically on Galaxy S25 DSI-1:
        // PortraitOrientation (1)          -> KScreen normal (0°)
        // InvertedLandscapeOrientation (8) -> KScreen left   (90° CCW)
        // InvertedPortraitOrientation (4)  -> KScreen inverted (180°)
        // LandscapeOrientation (2)         -> KScreen right  (270° CCW / 90° CW)
        if (Screen.orientation === Qt.InvertedLandscapeOrientation) return 90;
        if (Screen.orientation === Qt.InvertedPortraitOrientation) return 180;
        if (Screen.orientation === Qt.LandscapeOrientation) return 270;
        return 0;
    }

    function syncOrientation() {
        sendPad("ROT " + currentRotDeg());
    }

    Connections {
        target: Screen
        function onOrientationChanged() { win.syncOrientation(); }
    }

    onWidthChanged: win.syncOrientation()
    onHeightChanged: win.syncOrientation()

    function enterNativeTouchpad() {
        if (ws.status !== WebSocket.Open) {
            toast("Conectando servicio touchpad...", true);
            return;
        }
        syncOrientation();
        sendPad("GRAB 1");
        win.dexGrab = true;
    }

    function toast(msg, isWarn) {
        win.statusMsg = msg;
        win.statusWarn = !!isWarn;
        clearMsgTimer.restart();
    }

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            if (sourceName.indexOf("status") !== -1) {
                try {
                    var j = JSON.parse(out);
                    win.dpConnected = !!j.connected;
                    win.dpMode = j.mode || "";
                    win.dpScale = j.scale || "";
                    win.internalOff = !!j.internal_off;
                    win.dexGrab = !!j.dex_grab;
                    if (j.side === "L" || j.side === "R" || j.side === "D") win.jumpDir = j.side;
                } catch (e) {}
            } else if (out === "ok") {
                win.toast("Configuración aplicada", false);
                pollDisplay();
            }
            disconnectSource(sourceName);
        }
    }

    Timer { id: clearMsgTimer; interval: 2600; onTriggered: win.statusMsg = "" }
    Timer { interval: 700; running: true; repeat: true; onTriggered: pollDisplay() }

    function pollDisplay() { exec.connectSource("/usr/local/bin/oneos-display-ctl status"); }
    function runDisp(args) { exec.connectSource("/usr/local/bin/oneos-display-ctl " + args); }

    Component.onCompleted: pollDisplay()

    // 1. Fullscreen Pure #000000 AMOLED Blackout overlay (0.000 nit pixels OFF, NEVER disables DSI-1 DRM!)
    Rectangle {
        anchors.fill: parent
        z: 999
        visible: win.internalOff
        color: "#000000"
    }

    // 2. Fullscreen Native libinput Multitouch Touchpad Mode (100% handled by KWin's libinput driver!)
    Rectangle {
        anchors.fill: parent
        z: 500
        visible: win.dexGrab && !win.internalOff
        color: "#070a10"

        Column {
            anchors.centerIn: parent
            anchors.verticalCenterOffset: -parent.height * 0.05
            spacing: win.width > win.height ? 6 : 12
            width: parent.width - 36

            Rectangle {
                width: win.width > win.height ? 44 : 58
                height: width; radius: width / 2
                color: "#172554"; border.color: "#3b82f6"; border.width: 2
                anchors.horizontalCenter: parent.horizontalCenter
                Text { anchors.centerIn: parent; text: "🖱"; font.pixelSize: win.width > win.height ? 20 : 26 }
            }
            Text {
                text: "Touchpad nativo libinput"
                color: "#f8fafc"
                font.pixelSize: win.width > win.height ? 15 : 18; font.bold: true
                anchors.horizontalCenter: parent.horizontalCenter
            }
            Text {
                text: "1 dedo: mover · toque: clic izq.\nDoble toque sin soltar: arrastrar\n2 dedos: scroll suave · toque: clic der.\nMantén \"Clic Izq.\" + mueve otro dedo: arrastrar\nPower o \"✕ Salir\" abajo para volver"
                color: "#94a3b8"
                font.pixelSize: win.width > win.height ? 11 : 12
                lineHeight: win.width > win.height ? 1.25 : 1.4
                horizontalAlignment: Text.AlignHCenter
                anchors.horizontalCenter: parent.horizontalCenter
            }
        }

        // Bottom 10% zone aligned 1:1 with oneos-hwd.c bar_y = max_y * 90 / 100
        Row {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: parent.height * 0.10

            Rectangle {
                width: parent.width / 3; height: parent.height
                color: "#111827"; border.color: "#1f2937"; border.width: 1
                Text { anchors.centerIn: parent; text: "Clic Izq."; color: "#f8fafc"; font.pixelSize: 14; font.bold: true }
            }
            Rectangle {
                width: parent.width / 3; height: parent.height
                color: "#3b0a14"; border.color: "#ef4444"; border.width: 1
                Text { anchors.centerIn: parent; text: "✕ Salir"; color: "#fecaca"; font.pixelSize: 14; font.bold: true }
            }
            Rectangle {
                width: parent.width / 3; height: parent.height
                color: "#111827"; border.color: "#1f2937"; border.width: 1
                Text { anchors.centerIn: parent; text: "Clic Der."; color: "#f8fafc"; font.pixelSize: 14; font.bold: true }
            }
        }
    }

    // 3. Clean Main Control Layout (ZERO fake QML touchpad — tapping the pad launches native libinput directly!)
    ColumnLayout {
        anchors.fill: parent
        visible: !win.internalOff && !win.dexGrab
        spacing: 0

        // Top Header + Monitor Config
        Rectangle {
            Layout.fillWidth: true
            implicitHeight: headerCol.implicitHeight + 20
            color: "#111827"

            ColumnLayout {
                id: headerCol
                anchors.fill: parent
                anchors.margins: 10
                spacing: 10

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    Rectangle {
                        width: 10; height: 10; radius: 5
                        color: win.dpConnected ? "#22c55e" : "#64748b"
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 1
                        Text {
                            text: win.dpConnected ? "Monitor externo (DeX)" : "Sin monitor externo"
                            color: "#f8fafc"
                            font.pixelSize: 14; font.bold: true
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                        Text {
                            text: win.dpConnected
                                  ? (win.dpMode + (win.dpScale ? " · Escala " + win.dpScale + "×" : " · KDE Plasma Desktop"))
                                  : "Conecta un cable USB-C a HDMI/DP"
                            color: "#94a3b8"
                            font.pixelSize: 11
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                    }
                    PadBtn {
                        label: win.showDisplayPanel ? "Monitor ▲" : "Monitor ▾"
                        implicitWidth: 96
                        implicitHeight: 34
                        active: win.showDisplayPanel
                        onClicked: win.showDisplayPanel = !win.showDisplayPanel
                    }
                }

                // Collapsible Display Configuration Drawer
                Rectangle {
                    Layout.fillWidth: true
                    visible: win.showDisplayPanel
                    implicitHeight: dispCol.implicitHeight + 16
                    radius: 10
                    color: "#0b0f17"
                    border.color: "#1e293b"
                    border.width: 1

                    ColumnLayout {
                        id: dispCol
                        anchors.fill: parent
                        anchors.margins: 8
                        spacing: 8

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Text { text: "Escala:"; color: "#cbd5e1"; font.pixelSize: 12; font.bold: true }
                            PadBtn { label: "1×"; Layout.fillWidth: true; implicitHeight: 34; active: win.dpScale === "1"; onClicked: win.runDisp("scale 1") }
                            PadBtn { label: "1.25×"; Layout.fillWidth: true; implicitHeight: 34; active: win.dpScale === "1.25"; onClicked: win.runDisp("scale 1.25") }
                            PadBtn { label: "1.5×"; Layout.fillWidth: true; implicitHeight: 34; active: win.dpScale === "1.5"; onClicked: win.runDisp("scale 1.5") }
                            PadBtn { label: "1.75×"; Layout.fillWidth: true; implicitHeight: 34; active: win.dpScale === "1.75"; onClicked: win.runDisp("scale 1.75") }
                            PadBtn { label: "2×"; Layout.fillWidth: true; implicitHeight: 34; active: win.dpScale === "2"; onClicked: win.runDisp("scale 2") }
                        }
                        Text {
                            text: "Cambia la escala desde aquí (reinicia el escritorio DeX con el nuevo DPI)."
                            color: "#94a3b8"
                            font.pixelSize: 10
                            wrapMode: Text.WordWrap
                            Layout.fillWidth: true
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 6
                            PadBtn {
                                label: "Reiniciar escritorio DeX"
                                Layout.fillWidth: true; implicitHeight: 36
                                onClicked: win.runDisp("dex-restart")
                            }
                            PadBtn {
                                label: "Ajustes"
                                implicitWidth: 74; implicitHeight: 36
                                onClicked: win.runDisp("open-kcm")
                            }
                        }
                    }
                }

                Text {
                    visible: win.statusMsg.length > 0
                    text: win.statusMsg
                    color: win.statusWarn ? "#fbbf24" : "#4ade80"
                    font.pixelSize: 12; font.bold: true
                    Layout.fillWidth: true
                }
            }
        }

        Rectangle { Layout.fillWidth: true; height: 1; color: "#1e293b" }

        // Big Single-Tap Launch Surface -> Immediately Enters Native libinput Touchpad!
        Rectangle {
            id: padLaunch
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.margins: 12
            radius: 16
            color: launchMa.pressed ? "#172554" : "#0f172a"
            border.color: ws.status === WebSocket.Open ? "#2563eb" : "#dc2626"
            border.width: 2

            Column {
                anchors.centerIn: parent
                spacing: 12
                width: parent.width - 32

                Rectangle {
                    width: 68; height: 68; radius: 34
                    color: "#1e3a8a"; border.color: "#60a5fa"; border.width: 2
                    anchors.horizontalCenter: parent.horizontalCenter
                    Text { anchors.centerIn: parent; text: "🖱"; font.pixelSize: 30 }
                }
                Text {
                    text: ws.status === WebSocket.Open ? "Toca aquí para usar el Touchpad" : "Conectando servicio..."
                    color: "#f8fafc"
                    font.pixelSize: 16; font.bold: true
                    horizontalAlignment: Text.AlignHCenter
                    anchors.horizontalCenter: parent.horizontalCenter
                    width: parent.width
                    wrapMode: Text.WordWrap
                }
                Text {
                    text: "Usa el driver nativo libinput de Linux:\n• 1 dedo: mover · toque: clic izq.\n• Doble toque sin soltar: arrastrar\n• 2 dedos: scroll suave · toque: clic der.\n• Clic Izq. abajo + otro dedo: arrastrar"
                    color: "#94a3b8"
                    font.pixelSize: 12
                    lineHeight: 1.45
                    horizontalAlignment: Text.AlignHCenter
                    anchors.horizontalCenter: parent.horizontalCenter
                    width: parent.width
                }
            }

            MouseArea {
                id: launchMa
                anchors.fill: parent
                onClicked: win.enterNativeTouchpad()
            }
        }

        // Collapsible On-Screen Keyboard Bar
        Rectangle {
            Layout.fillWidth: true
            visible: win.showKeyboard
            implicitHeight: kbdCol.implicitHeight + 14
            color: "#111827"

            ColumnLayout {
                id: kbdCol
                anchors.fill: parent
                anchors.margins: 7
                spacing: 6

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 4
                    PadBtn { label: "Esc"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 1") }
                    PadBtn { label: "Tab"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 15") }
                    PadBtn { label: "←"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 105") }
                    PadBtn { label: "↑"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 103") }
                    PadBtn { label: "↓"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 108") }
                    PadBtn { label: "→"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 106") }
                    PadBtn { label: "Super"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.sendPad("K 125") }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6
                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: 38
                        radius: 8
                        color: "#0b0f17"
                        border.color: kbdInput.activeFocus ? "#3b82f6" : "#334155"
                        border.width: 1

                        TextInput {
                            id: kbdInput
                            anchors.fill: parent
                            anchors.margins: 8
                            color: "#f8fafc"
                            font.pixelSize: 13
                            verticalAlignment: TextInput.AlignVCenter
                            clip: true
                            property string prevText: ""
                            property bool ignoreChange: false
                            onActiveFocusChanged: if (activeFocus) Qt.inputMethod.show()

                            function clearSilent() {
                                ignoreChange = true;
                                prevText = "";
                                text = "";
                                ignoreChange = false;
                            }

                            Text {
                                anchors.fill: parent
                                verticalAlignment: TextInput.AlignVCenter
                                text: "Escribe aquí para enviar al monitor..."
                                color: "#64748b"
                                font.pixelSize: 12
                                visible: kbdInput.text.length === 0
                            }

                            Keys.onPressed: (ev) => {
                                if (ev.key === Qt.Key_Backspace && text.length === 0) {
                                    win.sendPad("K 14");
                                    ev.accepted = true;
                                }
                            }

                            onTextChanged: {
                                if (ignoreChange) return;
                                var cur = text;
                                var old = prevText;
                                if (cur === old) return;
                                // Compute longest common prefix so autocorrect / IME edits also sync cleanly
                                var pref = 0;
                                var minLen = Math.min(cur.length, old.length);
                                while (pref < minLen && cur.charAt(pref) === old.charAt(pref)) pref++;
                                var delCount = old.length - pref;
                                for (var i = 0; i < delCount; i++) win.sendPad("K 14");
                                var added = cur.substring(pref);
                                if (added.length > 0) win.sendPad("T " + added);
                                prevText = cur;
                                if (cur.length > 48 && cur.charAt(cur.length - 1) === " ") {
                                    clearSilent();
                                }
                            }
                            onAccepted: {
                                win.sendPad("K 28");
                                clearSilent();
                            }
                        }
                    }
                    PadBtn { label: "⌫"; implicitWidth: 42; implicitHeight: 38; onClicked: win.sendPad("K 14") }
                    PadBtn {
                        label: "↵"; implicitWidth: 42; implicitHeight: 38
                        onClicked: { win.sendPad("K 28"); kbdInput.clearSilent(); }
                    }
                }
            }
        }

        // Clean 2-Button Bottom Utility Bar
        Rectangle {
            Layout.fillWidth: true
            implicitHeight: 58
            color: "#111827"

            RowLayout {
                anchors.fill: parent
                anchors.margins: 8
                spacing: 8

                PadBtn {
                    label: "Teclado"
                    active: win.showKeyboard
                    Layout.fillWidth: true; Layout.fillHeight: true
                    onClicked: {
                        win.showKeyboard = !win.showKeyboard;
                        if (win.showKeyboard) {
                            Qt.callLater(() => {
                                kbdInput.forceActiveFocus();
                                Qt.inputMethod.show();
                                exec.connectSource("qdbus6 org.kde.KWin /VirtualKeyboard org.kde.kwin.VirtualKeyboard.forceActivate");
                            });
                        } else {
                            Qt.inputMethod.hide();
                            kbdInput.focus = false;
                        }
                    }
                }
                PadBtn {
                    label: "Apagar pantalla"
                    Layout.fillWidth: true; Layout.fillHeight: true
                    onClicked: {
                        if (!win.dpConnected) {
                            win.toast("Conecta un monitor externo primero", true);
                            return;
                        }
                        win.runDisp("dex-only");
                        win.internalOff = true;
                    }
                }
            }
        }
    }
}
