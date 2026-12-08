// OneOS Linux (Galaxy S25): DeX-style Touchpad & USB-C External Display Controller
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtWebSockets
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as Plasma5Support

Kirigami.ApplicationWindow {
    id: win
    title: "Touchpad y Pantalla externa"
    width: 360
    height: 760
    visible: true

    property bool dpConnected: false
    property string dpMode: ""
    property bool showDisplayPanel: false
    property bool dragLock: false
    property real sensitivity: 2.0
    property string statusMsg: ""

    WebSocket {
        id: ws
        url: "ws://127.0.0.1:47471"
        active: true
        onStatusChanged: {
            if (ws.status === WebSocket.Error || ws.status === WebSocket.Closed) {
                reconnectTimer.restart();
            }
        }
    }

    Timer {
        id: reconnectTimer
        interval: 1500
        repeat: false
        onTriggered: {
            ws.active = false;
            ws.active = true;
        }
    }

    function sendPad(msg) {
        if (ws.status === WebSocket.Open) ws.sendTextMessage(msg);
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
                } catch (e) {}
            } else if (out === "ok") {
                win.statusMsg = "Configuración aplicada";
                clearMsgTimer.restart();
                pollDisplay();
            }
            disconnectSource(sourceName);
        }
    }

    Timer { id: clearMsgTimer; interval: 2200; onTriggered: win.statusMsg = "" }
    Timer { interval: 2500; running: true; repeat: true; onTriggered: pollDisplay() }

    function pollDisplay() { exec.connectSource("/usr/local/bin/oneos-display-ctl status"); }
    function runDisp(args) { exec.connectSource("/usr/local/bin/oneos-display-ctl " + args); }

    Component.onCompleted: pollDisplay()

    pageStack.initialPage: Kirigami.Page {
        title: "Touchpad DeX"
        padding: 0
        globalToolBarStyle: Kirigami.ApplicationHeaderStyle.None

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // Top bar: External display status + quick panel toggle
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: topCol.implicitHeight + 16
                color: Kirigami.Theme.backgroundColor

                ColumnLayout {
                    id: topCol
                    anchors.fill: parent
                    anchors.margins: 8
                    spacing: 6

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8

                        Rectangle {
                            width: 10; height: 10; radius: 5
                            color: win.dpConnected ? "#2ecc71" : "#95a5a6"
                        }
                        Controls.Label {
                            text: win.dpConnected
                                  ? ("Monitor DP-1" + (win.dpMode ? " (" + win.dpMode + ")" : ""))
                                  : "Sin monitor externo"
                            font.bold: true
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                        Controls.ToolButton {
                            icon.name: win.showDisplayPanel ? "arrow-up" : "video-display"
                            text: "Pantalla"
                            onClicked: win.showDisplayPanel = !win.showDisplayPanel
                        }
                    }

                    // Collapsible External Display Controls
                    ColumnLayout {
                        Layout.fillWidth: true
                        visible: win.showDisplayPanel
                        spacing: 6

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Controls.Button {
                                text: "Extender →"
                                Layout.fillWidth: true
                                onClicked: win.runDisp("extend-right")
                            }
                            Controls.Button {
                                text: "← Extender"
                                Layout.fillWidth: true
                                onClicked: win.runDisp("extend-left")
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Controls.Button {
                                text: "Externa principal"
                                Layout.fillWidth: true
                                onClicked: win.runDisp("external-primary")
                            }
                            Controls.Button {
                                text: "Duplicar"
                                Layout.fillWidth: true
                                onClicked: win.runDisp("mirror")
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Controls.Label { text: "Escala:"; font.pointSize: 9 }
                            Controls.Button { text: "1×"; Layout.fillWidth: true; onClicked: win.runDisp("scale 1") }
                            Controls.Button { text: "1.25×"; Layout.fillWidth: true; onClicked: win.runDisp("scale 1.25") }
                            Controls.Button { text: "1.5×"; Layout.fillWidth: true; onClicked: win.runDisp("scale 1.5") }
                            Controls.Button { text: "2×"; Layout.fillWidth: true; onClicked: win.runDisp("scale 2") }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 6
                            Controls.Label { text: "Velocidad"; font.pointSize: 9 }
                            Controls.Slider {
                                from: 0.8; to: 4.0; value: win.sensitivity
                                Layout.fillWidth: true
                                onMoved: win.sensitivity = value
                            }
                            Controls.Button {
                                text: "Más ajustes"
                                onClicked: win.runDisp("open-kcm")
                            }
                        }
                    }

                    Controls.Label {
                        visible: win.statusMsg.length > 0
                        text: win.statusMsg
                        color: Kirigami.Theme.positiveTextColor
                        font.pointSize: 9
                    }
                }
            }

            // Full DeX-style multi-touch trackpad surface
            Rectangle {
                id: padSurface
                Layout.fillWidth: true
                Layout.fillHeight: true
                color: "#15181e"
                border.color: ws.status === WebSocket.Open ? "#2d3748" : "#c0392b"
                border.width: 1

                Column {
                    anchors.centerIn: parent
                    spacing: 6
                    opacity: 0.35
                    Kirigami.Icon {
                        source: "input-touchpad"
                        width: 48; height: 48
                        anchors.horizontalCenter: parent.horizontalCenter
                    }
                    Controls.Label {
                        text: ws.status === WebSocket.Open
                              ? "1 dedo: mover / tocar = clic izq.\n2 dedos: scroll / tocar = clic der."
                              : "Conectando touchpad..."
                        horizontalAlignment: Text.AlignHCenter
                        color: "#cbd5e1"
                        font.pointSize: 10
                    }
                }

                MultiPointTouchArea {
                    id: mpta
                    anchors.fill: parent
                    maximumTouchPoints: 2

                    property real lastX: 0
                    property real lastY: 0
                    property real startX: 0
                    property real startY: 0
                    property real scrollAcc: 0
                    property real fracX: 0
                    property real fracY: 0
                    property double pressTime: 0
                    property int maxPts: 0
                    property bool moved: false

                    onPressed: (pts) => {
                        var now = Date.now();
                        if (maxPts === 0) {
                            pressTime = now;
                            moved = false;
                            scrollAcc = 0;
                            fracX = 0;
                            fracY = 0;
                            startX = pts[0].x;
                            startY = pts[0].y;
                        }
                        if (pts.length > maxPts) maxPts = pts.length;
                        if (touchPoints.length >= 2) maxPts = 2;
                        lastX = pts[0].x;
                        lastY = pts[0].y;
                    }

                    onUpdated: (pts) => {
                        if (pts.length === 0) return;
                        if (pts.length >= 2) {
                            maxPts = 2;
                            var dy2 = pts[0].y - lastY;
                            lastX = pts[0].x;
                            lastY = pts[0].y;
                            if (Math.abs(dy2) > 2) moved = true;
                            scrollAcc += dy2;
                            if (Math.abs(scrollAcc) >= 24) {
                                var steps = Math.trunc(scrollAcc / 24);
                                scrollAcc -= steps * 24;
                                if (steps !== 0) win.sendPad("W " + steps);
                            }
                            return;
                        }
                        var dx = pts[0].x - lastX;
                        var dy = pts[0].y - lastY;
                        lastX = pts[0].x;
                        lastY = pts[0].y;
                        if (Math.abs(pts[0].x - startX) > 10 || Math.abs(pts[0].y - startY) > 10)
                            moved = true;

                        // Gentle pointer acceleration
                        var spd = Math.sqrt(dx * dx + dy * dy);
                        var gain = win.sensitivity * (1.0 + Math.min(spd / 28.0, 1.5));
                        fracX += dx * gain;
                        fracY += dy * gain;
                        var ix = Math.trunc(fracX);
                        var iy = Math.trunc(fracY);
                        fracX -= ix;
                        fracY -= iy;
                        if (ix !== 0 || iy !== 0) win.sendPad("M " + ix + " " + iy);
                    }

                    onReleased: (pts) => {
                        if (touchPoints.length > 0) return; // wait until all fingers lifted
                        var dt = Date.now() - pressTime;
                        if (!moved && dt < 260) {
                            if (maxPts >= 2) win.sendPad("C 2");
                            else win.sendPad("C 1");
                        }
                        maxPts = 0;
                        moved = false;
                    }
                }
            }

            // Bottom tactile mouse buttons
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 62
                color: "#1e222b"

                RowLayout {
                    anchors.fill: parent
                    anchors.margins: 8
                    spacing: 8

                    Controls.Button {
                        text: "Clic izquierdo"
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        onPressed: win.sendPad("B 1 1")
                        onReleased: win.sendPad("B 1 0")
                    }
                    Controls.Button {
                        text: win.dragLock ? "Soltar" : "Arrastrar"
                        checked: win.dragLock
                        checkable: true
                        Layout.preferredWidth: 96
                        Layout.fillHeight: true
                        onClicked: {
                            win.dragLock = checked;
                            win.sendPad("B 1 " + (win.dragLock ? "1" : "0"));
                        }
                    }
                    Controls.Button {
                        text: "Clic derecho"
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        onPressed: win.sendPad("B 2 1")
                        onReleased: win.sendPad("B 2 0")
                    }
                }
            }
        }
    }
}
