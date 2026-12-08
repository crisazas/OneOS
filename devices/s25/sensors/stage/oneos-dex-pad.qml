// OneOS Linux (Galaxy S25): DeX-style Multi-Touch Trackpad, Keyboard & External Display Controller
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtWebSockets
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as Plasma5Support

Kirigami.ApplicationWindow {
    id: win
    title: "Touchpad DeX"
    width: 360
    height: 760
    visible: true

    property bool dpConnected: false
    property string dpMode: ""
    property bool showDisplayPanel: false
    property bool showKeyboard: false
    property bool dragLock: false
    property real sensitivity: 2.2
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
        interval: 1200
        repeat: false
        onTriggered: { ws.active = false; ws.active = true; }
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

            // Top bar: External monitor status + jump cursor + display layout toggle
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: topCol.implicitHeight + 14
                color: Kirigami.Theme.backgroundColor

                ColumnLayout {
                    id: topCol
                    anchors.fill: parent
                    anchors.margins: 7
                    spacing: 6

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 6

                        Rectangle {
                            width: 10; height: 10; radius: 5
                            color: win.dpConnected ? "#2ecc71" : "#95a5a6"
                        }
                        Controls.Label {
                            text: win.dpConnected
                                  ? ("DP-1" + (win.dpMode ? " · " + win.dpMode : ""))
                                  : "Sin monitor externo"
                            font.bold: true
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                        Controls.ToolButton {
                            visible: win.dpConnected
                            icon.name: "go-next"
                            text: "Cursor →"
                            onClicked: {
                                win.sendPad("JUMP");
                                win.statusMsg = "Cursor movido a pantalla externa";
                                clearMsgTimer.restart();
                            }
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
                        spacing: 5

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Controls.Button { text: "Extender →"; Layout.fillWidth: true; onClicked: win.runDisp("extend-right") }
                            Controls.Button { text: "← Extender"; Layout.fillWidth: true; onClicked: win.runDisp("extend-left") }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Controls.Button { text: "Externa principal"; Layout.fillWidth: true; onClicked: win.runDisp("external-primary") }
                            Controls.Button { text: "Duplicar"; Layout.fillWidth: true; onClicked: win.runDisp("mirror") }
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
                                from: 0.8; to: 4.5; value: win.sensitivity
                                Layout.fillWidth: true
                                onMoved: win.sensitivity = value
                            }
                            Controls.Button { text: "Más"; onClicked: win.runDisp("open-kcm") }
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

            // Full DeX-style multi-touch trackpad surface (mouseEnabled:false prevents swipe stealing!)
            Rectangle {
                id: padSurface
                Layout.fillWidth: true
                Layout.fillHeight: true
                color: mpta.tapDragging ? "#1b2838" : "#14171d"
                border.color: ws.status === WebSocket.Open ? (mpta.tapDragging ? "#3b82f6" : "#2d3748") : "#c0392b"
                border.width: mpta.tapDragging ? 2 : 1

                Column {
                    anchors.centerIn: parent
                    spacing: 6
                    opacity: 0.36
                    Kirigami.Icon {
                        source: "input-touchpad"
                        width: 46; height: 46
                        anchors.horizontalCenter: parent.horizontalCenter
                    }
                    Controls.Label {
                        text: mpta.tapDragging
                              ? "Arrastrando (suelta para soltar)"
                              : (ws.status === WebSocket.Open
                                 ? "1 dedo: mover · toque: clic izq.\nDoble toque y mantener: arrastrar\n2 dedos: scroll · toque: clic der."
                                 : "Conectando touchpad...")
                        horizontalAlignment: Text.AlignHCenter
                        color: "#cbd5e1"
                        font.pointSize: 9
                    }
                }

                // Visual touch indicator dot
                Rectangle {
                    visible: mpta.activeTouch
                    x: mpta.visX - 14
                    y: mpta.visY - 14
                    width: 28; height: 28; radius: 14
                    color: mpta.tapDragging ? "#663b82f6" : "#33ffffff"
                    border.color: "#88ffffff"
                    border.width: 1
                }

                Timer {
                    id: singleTapTimer
                    interval: 210
                    repeat: false
                    onTriggered: {
                        // Single tap confirmed (no second tap followed for tap-and-drag)
                        if (mpta.pendingTap) {
                            mpta.pendingTap = false;
                            win.sendPad("C 1");
                        }
                    }
                }

                MultiPointTouchArea {
                    id: mpta
                    anchors.fill: parent
                    mouseEnabled: false
                    maximumTouchPoints: 3

                    property int primaryId: -1
                    property real lastX: 0
                    property real lastY: 0
                    property real startX: 0
                    property real startY: 0
                    property real visX: 0
                    property real visY: 0
                    property bool activeTouch: false
                    property real scrollAccY: 0
                    property real scrollAccX: 0
                    property real fracX: 0
                    property real fracY: 0
                    property double pressTime: 0
                    property int maxPts: 0
                    property bool moved: false
                    property bool pendingTap: false
                    property bool tapDragging: false

                    function findPrimary(pts) {
                        for (var i = 0; i < pts.length; i++) {
                            if (pts[i].pointId === primaryId) return pts[i];
                        }
                        return pts.length > 0 ? pts[0] : null;
                    }

                    onPressed: (pts) => {
                        if (pts.length === 0) return;
                        var now = Date.now();
                        activeTouch = true;
                        var totalActive = touchPoints.length;
                        if (primaryId === -1) {
                            primaryId = pts[0].pointId;
                            lastX = pts[0].x;
                            lastY = pts[0].y;
                            startX = pts[0].x;
                            startY = pts[0].y;
                            visX = pts[0].x;
                            visY = pts[0].y;
                            pressTime = now;
                            moved = false;
                            maxPts = Math.max(pts.length, totalActive);
                            scrollAccY = 0;
                            scrollAccX = 0;
                            fracX = 0;
                            fracY = 0;

                            // Tap-and-drag: second tap within 210ms holds left mouse button!
                            if (pendingTap && maxPts === 1) {
                                singleTapTimer.stop();
                                pendingTap = false;
                                tapDragging = true;
                                win.sendPad("B 1 1");
                            }
                        } else {
                            if (totalActive > maxPts) maxPts = totalActive;
                            if (pts.length > maxPts) maxPts = pts.length;
                            // Reset baseline when transitioning to 2-finger scroll
                            var p = findPrimary(touchPoints);
                            if (p) { lastX = p.x; lastY = p.y; }
                        }
                    }

                    onUpdated: (pts) => {
                        if (touchPoints.length === 0) return;
                        var p = findPrimary(touchPoints);
                        if (!p) return;
                        visX = p.x;
                        visY = p.y;

                        var dx = p.x - lastX;
                        var dy = p.y - lastY;
                        lastX = p.x;
                        lastY = p.y;

                        if (touchPoints.length >= 2) {
                            if (touchPoints.length > maxPts) maxPts = touchPoints.length;
                            if (Math.abs(dx) > 1.5 || Math.abs(dy) > 1.5) moved = true;
                            scrollAccY += dy;
                            scrollAccX += dx;
                            var sy = 0, sx = 0;
                            if (Math.abs(scrollAccY) >= 18) {
                                sy = Math.trunc(scrollAccY / 18);
                                scrollAccY -= sy * 18;
                            }
                            if (Math.abs(scrollAccX) >= 24) {
                                sx = Math.trunc(scrollAccX / 24);
                                scrollAccX -= sx * 24;
                            }
                            if (sy !== 0 || sx !== 0) win.sendPad("W " + sy + " " + (-sx));
                            return;
                        }

                        if (Math.abs(p.x - startX) > 6 || Math.abs(p.y - startY) > 6)
                            moved = true;

                        // Smooth acceleration curve with zero dead-zone
                        var spd = Math.sqrt(dx * dx + dy * dy);
                        var gain = win.sensitivity * (1.0 + Math.min(spd / 22.0, 1.8));
                        fracX += dx * gain;
                        fracY += dy * gain;
                        var ix = Math.trunc(fracX);
                        var iy = Math.trunc(fracY);
                        fracX -= ix;
                        fracY -= iy;
                        if (ix !== 0 || iy !== 0) win.sendPad("M " + ix + " " + iy);
                    }

                    onReleased: (pts) => {
                        // If primary finger lifted while another remains, hand off cleanly
                        if (touchPoints.length > 0) {
                            var still = findPrimary(touchPoints);
                            if (!still || still.pointId !== primaryId) {
                                primaryId = touchPoints[0].pointId;
                                lastX = touchPoints[0].x;
                                lastY = touchPoints[0].y;
                            }
                            return;
                        }
                        // All fingers lifted
                        activeTouch = false;
                        primaryId = -1;
                        var dt = Date.now() - pressTime;
                        if (tapDragging) {
                            tapDragging = false;
                            win.sendPad("B 1 0");
                            if (!moved && dt < 220) {
                                // Double-tap!
                                win.sendPad("C 1");
                            }
                        } else if (!moved && dt < 260) {
                            if (maxPts >= 3) {
                                win.sendPad("C 3");
                            } else if (maxPts === 2) {
                                win.sendPad("C 2");
                            } else {
                                pendingTap = true;
                                singleTapTimer.restart();
                            }
                        }
                        maxPts = 0;
                        moved = false;
                    }

                    onCanceled: (pts) => {
                        activeTouch = false;
                        primaryId = -1;
                        if (tapDragging) {
                            tapDragging = false;
                            win.sendPad("B 1 0");
                        }
                        maxPts = 0;
                        moved = false;
                    }
                }
            }

            // On-screen Keyboard bar for typing into the external monitor
            Rectangle {
                Layout.fillWidth: true
                visible: win.showKeyboard
                implicitHeight: kbdCol.implicitHeight + 12
                color: "#1b1f27"

                ColumnLayout {
                    id: kbdCol
                    anchors.fill: parent
                    anchors.margins: 6
                    spacing: 5

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 3
                        Controls.Button { text: "Esc"; Layout.fillWidth: true; onClicked: win.sendPad("K 1") }
                        Controls.Button { text: "Tab"; Layout.fillWidth: true; onClicked: win.sendPad("K 15") }
                        Controls.Button { text: "←"; Layout.fillWidth: true; onClicked: win.sendPad("K 105") }
                        Controls.Button { text: "↑"; Layout.fillWidth: true; onClicked: win.sendPad("K 103") }
                        Controls.Button { text: "↓"; Layout.fillWidth: true; onClicked: win.sendPad("K 108") }
                        Controls.Button { text: "→"; Layout.fillWidth: true; onClicked: win.sendPad("K 106") }
                        Controls.Button { text: "Super"; Layout.fillWidth: true; onClicked: win.sendPad("K 125") }
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 4
                        Controls.TextField {
                            id: kbdInput
                            placeholderText: "Escribe aquí para enviar al monitor..."
                            Layout.fillWidth: true
                            property string prevText: ""
                            onTextChanged: {
                                if (text.length > prevText.length && text.indexOf(prevText) === 0) {
                                    var added = text.substring(prevText.length);
                                    win.sendPad("T " + added);
                                } else if (text.length < prevText.length) {
                                    var del = prevText.length - text.length;
                                    for (var i = 0; i < del; i++) win.sendPad("K 14");
                                }
                                prevText = text;
                            }
                            onAccepted: {
                                win.sendPad("K 28");
                                prevText = "";
                                text = "";
                            }
                        }
                        Controls.Button {
                            text: "⌫"
                            onClicked: win.sendPad("K 14")
                        }
                        Controls.Button {
                            text: "↵"
                            onClicked: {
                                win.sendPad("K 28");
                                kbdInput.prevText = "";
                                kbdInput.text = "";
                            }
                        }
                    }
                }
            }

            // Bottom tactile bar: Left click, Keyboard toggle, Drag-lock, Right click
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 56
                color: "#1e222b"

                RowLayout {
                    anchors.fill: parent
                    anchors.margins: 6
                    spacing: 6

                    Controls.Button {
                        text: "Izq."
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        onPressed: win.sendPad("B 1 1")
                        onReleased: win.sendPad("B 1 0")
                    }
                    Controls.Button {
                        icon.name: "input-keyboard"
                        text: "Teclado"
                        checkable: true
                        checked: win.showKeyboard
                        Layout.fillHeight: true
                        onClicked: {
                            win.showKeyboard = checked;
                            if (checked) kbdInput.forceActiveFocus();
                        }
                    }
                    Controls.Button {
                        text: win.dragLock ? "Soltar" : "Arrastrar"
                        checked: win.dragLock
                        checkable: true
                        Layout.fillHeight: true
                        onClicked: {
                            win.dragLock = checked;
                            win.sendPad("B 1 " + (win.dragLock ? "1" : "0"));
                        }
                    }
                    Controls.Button {
                        text: "Der."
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
