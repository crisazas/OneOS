// OneOS Linux (Galaxy S25): DeX Touchpad, Keyboard & External Display Controller
// Clean high-contrast AMOLED UI (100% legible in both Dark & Light Plasma themes, zero theme clash)
import QtQuick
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
    property bool internalOff: false
    property bool dexGrab: false
    property string jumpDir: "L"
    property bool jumpedOnce: false
    property bool showDisplayPanel: false
    property bool showKeyboard: false
    property bool dragLock: false
    property real sensitivity: 2.3
    property string statusMsg: ""
    property bool statusWarn: false

    visibility: (internalOff || dexGrab) ? Window.FullScreen : Window.AutomaticVisibility

    // Reusable high-contrast dark-safe pill button (never inherits illegible Breeze dark-on-dark colors)
    component PadBtn: Rectangle {
        id: btn
        property string label: ""
        property bool primary: false
        property bool active: false
        property bool danger: false
        property bool btnEnabled: true
        signal clicked()
        signal pressedDown()
        signal releasedUp()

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
            onPressed: btn.pressedDown()
            onReleased: btn.releasedUp()
        }
    }

    WebSocket {
        id: ws
        url: "ws://127.0.0.1:47471"
        active: true
        onStatusChanged: {
            if (ws.status === WebSocket.Open) {
                if (win.dpConnected && !win.jumpedOnce) {
                    win.jumpedOnce = true;
                    win.sendPad("JUMP " + win.jumpDir);
                }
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
                    var wasConn = win.dpConnected;
                    win.dpConnected = !!j.connected;
                    win.dpMode = j.mode || "";
                    win.internalOff = !!j.internal_off;
                    win.dexGrab = !!j.dex_grab;
                    if (j.side === "L" || j.side === "R") win.jumpDir = j.side;
                    if (win.dpConnected && (!wasConn || !win.jumpedOnce) && ws.status === WebSocket.Open) {
                        win.jumpedOnce = true;
                        win.sendPad("JUMP " + win.jumpDir);
                    }
                    if (!win.dpConnected) win.jumpedOnce = false;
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

    // Fullscreen Pure #000000 AMOLED Blackout overlay (0.000 nit pixels OFF, NEVER disables DSI-1 DRM!)
    Rectangle {
        anchors.fill: parent
        z: 999
        visible: win.internalOff
        color: "#000000"
    }

    // Fullscreen Raw EVIOCGRAB Trackpad Mode overlay (bottom 10% matches oneos-hwd.c raw bar)
    Rectangle {
        anchors.fill: parent
        z: 500
        visible: win.dexGrab && !win.internalOff
        color: "#070a10"

        Column {
            anchors.centerIn: parent
            anchors.verticalCenterOffset: -30
            spacing: 12
            width: parent.width - 36

            Rectangle {
                width: 58; height: 58; radius: 29
                color: "#172554"; border.color: "#3b82f6"; border.width: 2
                anchors.horizontalCenter: parent.horizontalCenter
                Text { anchors.centerIn: parent; text: "🖱"; font.pixelSize: 26 }
            }
            Text {
                text: "Touchpad DeX activo"
                color: "#f8fafc"
                font.pixelSize: 18; font.bold: true
                anchors.horizontalCenter: parent.horizontalCenter
            }
            Text {
                text: "Cursor 100% visible en el monitor externo"
                color: "#60a5fa"
                font.pixelSize: 13; font.bold: true
                anchors.horizontalCenter: parent.horizontalCenter
            }
            Text {
                text: "1 dedo: mover · toque: clic izq.\nDoble toque y mantener: arrastrar\n2 dedos: scroll · toque: clic der.\nBotón Power o \"✕ Salir\" abajo para volver"
                color: "#94a3b8"
                font.pixelSize: 12
                lineHeight: 1.35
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

    // Main Clean Portrait Layout
    ColumnLayout {
        anchors.fill: parent
        visible: !win.internalOff && !win.dexGrab
        spacing: 0

        // 1. Clean Top Header + Always-Visible Primary Action Row
        Rectangle {
            Layout.fillWidth: true
            implicitHeight: headerCol.implicitHeight + 20
            color: "#111827"

            ColumnLayout {
                id: headerCol
                anchors.fill: parent
                anchors.margins: 10
                spacing: 10

                // Status row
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
                            text: win.dpConnected ? "Monitor externo (DP-1)" : "Sin monitor externo"
                            color: "#f8fafc"
                            font.pixelSize: 14; font.bold: true
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                        Text {
                            text: win.dpConnected
                                  ? (win.dpMode ? win.dpMode + " · Listo" : "DisplayPort conectado")
                                  : "Conecta un cable USB-C a HDMI/DP"
                            color: "#94a3b8"
                            font.pixelSize: 11
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                    }
                    PadBtn {
                        label: win.showDisplayPanel ? "Pantalla ▲" : "Pantalla ▾"
                        implicitWidth: 96
                        implicitHeight: 34
                        active: win.showDisplayPanel
                        onClicked: win.showDisplayPanel = !win.showDisplayPanel
                    }
                }

                // Always-visible 2-button primary actions: Activar Touchpad + Apagar pantalla
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    PadBtn {
                        label: "Activar Touchpad"
                        primary: true
                        btnEnabled: ws.status === WebSocket.Open
                        Layout.fillWidth: true
                        implicitHeight: 44
                        onClicked: {
                            win.sendPad("SENS " + win.sensitivity.toFixed(2));
                            win.sendPad("GRAB 1");
                            win.dexGrab = true;
                        }
                    }
                    PadBtn {
                        label: "Apagar pantalla"
                        Layout.fillWidth: true
                        implicitHeight: 44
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

                        PadBtn {
                            label: "Reiniciar barra DeX (Monitor)"
                            Layout.fillWidth: true
                            implicitHeight: 38
                            onClicked: {
                                win.runDisp("dock-restart");
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 6
                            PadBtn {
                                label: "Monitor →"
                                Layout.fillWidth: true; implicitHeight: 36
                                onClicked: { win.jumpDir = "R"; win.runDisp("extend-right"); win.sendPad("JUMP R"); }
                            }
                            PadBtn {
                                label: "← Monitor"
                                Layout.fillWidth: true; implicitHeight: 36
                                onClicked: { win.jumpDir = "L"; win.runDisp("extend-left"); win.sendPad("JUMP L"); }
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 5
                            Text { text: "Escala:"; color: "#cbd5e1"; font.pixelSize: 12; font.bold: true }
                            PadBtn { label: "1×"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.runDisp("scale 1") }
                            PadBtn { label: "1.25×"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.runDisp("scale 1.25") }
                            PadBtn { label: "1.5×"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.runDisp("scale 1.5") }
                            PadBtn { label: "2×"; Layout.fillWidth: true; implicitHeight: 34; onClicked: win.runDisp("scale 2") }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8
                            Text { text: "Velocidad"; color: "#cbd5e1"; font.pixelSize: 12 }
                            Controls.Slider {
                                from: 0.8; to: 4.5; value: win.sensitivity
                                Layout.fillWidth: true
                                onMoved: {
                                    win.sensitivity = value;
                                    win.sendPad("SENS " + value.toFixed(2));
                                }
                            }
                            PadBtn {
                                label: "Más"
                                implicitWidth: 56; implicitHeight: 34
                                onClicked: win.runDisp("open-kcm")
                            }
                        }
                    }
                }

                // Feedback toast
                Text {
                    visible: win.statusMsg.length > 0
                    text: win.statusMsg
                    color: win.statusWarn ? "#fbbf24" : "#4ade80"
                    font.pixelSize: 12
                    font.bold: true
                    Layout.fillWidth: true
                }
            }
        }

        // Subtle divider
        Rectangle { Layout.fillWidth: true; height: 1; color: "#1e293b" }

        // 2. Spacious Touchpad Area
        Rectangle {
            id: padSurface
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.margins: 10
            radius: 14
            color: mpta.tapDragging ? "#172554" : "#0f172a"
            border.color: ws.status === WebSocket.Open
                          ? (mpta.tapDragging ? "#3b82f6" : "#1e293b")
                          : "#dc2626"
            border.width: mpta.tapDragging ? 2 : 1

            Column {
                anchors.centerIn: parent
                spacing: 8
                width: parent.width - 32

                Text {
                    text: ws.status === WebSocket.Open
                          ? "Área de Touchpad"
                          : "Conectando servicio touchpad..."
                    color: "#e2e8f0"
                    font.pixelSize: 15; font.bold: true
                    anchors.horizontalCenter: parent.horizontalCenter
                }
                Text {
                    text: "Pulsa \"Activar Touchpad\" arriba para\nmantener el cursor 100% visible en el monitor.\n\nAl apagar pantalla, pulsa el botón Power\npara volver a encenderla."
                    color: "#94a3b8"
                    font.pixelSize: 12
                    lineHeight: 1.35
                    horizontalAlignment: Text.AlignHCenter
                    anchors.horizontalCenter: parent.horizontalCenter
                }
            }

            Rectangle {
                visible: mpta.activeTouch
                x: mpta.visX - 14
                y: mpta.visY - 14
                width: 28; height: 28; radius: 14
                color: mpta.tapDragging ? "#663b82f6" : "#33ffffff"
                border.color: "#93c5fd"
                border.width: 1
            }

            Timer {
                id: singleTapTimer
                interval: 210
                repeat: false
                onTriggered: {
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

                property var activeMap: ({})
                property int activeCount: 0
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

                function countKeys(obj) {
                    var n = 0;
                    for (var k in obj) { if (obj.hasOwnProperty(k)) n++; }
                    return n;
                }
                function firstId(obj) {
                    for (var k in obj) { if (obj.hasOwnProperty(k)) return Number(k); }
                    return -1;
                }

                onPressed: (pts) => {
                    if (!pts || pts.length === 0) return;
                    var now = Date.now();
                    for (var i = 0; i < pts.length; i++) {
                        activeMap[pts[i].pointId] = { x: pts[i].x, y: pts[i].y };
                    }
                    activeCount = countKeys(activeMap);
                    activeTouch = true;
                    if (primaryId === -1) {
                        var p0 = pts[0];
                        primaryId = p0.pointId;
                        lastX = startX = visX = p0.x;
                        lastY = startY = visY = p0.y;
                        pressTime = now;
                        moved = false;
                        maxPts = activeCount;
                        scrollAccY = scrollAccX = fracX = fracY = 0;
                        if (pendingTap && maxPts === 1) {
                            singleTapTimer.stop();
                            pendingTap = false;
                            tapDragging = true;
                            win.sendPad("B 1 1");
                        }
                    } else {
                        if (activeCount > maxPts) maxPts = activeCount;
                        var cur = activeMap[primaryId];
                        if (cur) { lastX = cur.x; lastY = cur.y; }
                    }
                }

                onUpdated: (pts) => {
                    if (!pts || pts.length === 0) return;
                    for (var i = 0; i < pts.length; i++) {
                        activeMap[pts[i].pointId] = { x: pts[i].x, y: pts[i].y };
                    }
                    activeCount = countKeys(activeMap);
                    if (activeCount === 0) return;
                    if (primaryId === -1 || !activeMap.hasOwnProperty(primaryId)) {
                        primaryId = firstId(activeMap);
                        var np = activeMap[primaryId];
                        if (!np) return;
                        lastX = np.x; lastY = np.y;
                    }
                    var p = activeMap[primaryId];
                    if (!p) return;
                    visX = p.x; visY = p.y;
                    var dx = p.x - lastX, dy = p.y - lastY;
                    lastX = p.x; lastY = p.y;
                    if (dx === 0 && dy === 0) return;

                    if (activeCount >= 2) {
                        if (activeCount > maxPts) maxPts = activeCount;
                        if (Math.abs(dx) > 1.5 || Math.abs(dy) > 1.5) moved = true;
                        scrollAccY += dy; scrollAccX += dx;
                        var sy = 0, sx = 0;
                        if (Math.abs(scrollAccY) >= 16) { sy = Math.trunc(scrollAccY / 16); scrollAccY -= sy * 16; }
                        if (Math.abs(scrollAccX) >= 22) { sx = Math.trunc(scrollAccX / 22); scrollAccX -= sx * 22; }
                        if (sy !== 0 || sx !== 0) win.sendPad("W " + sy + " " + (-sx));
                        return;
                    }
                    if (Math.abs(p.x - startX) > 5 || Math.abs(p.y - startY) > 5) moved = true;
                    var spd = Math.sqrt(dx * dx + dy * dy);
                    var gain = win.sensitivity * (1.0 + Math.min(spd / 20.0, 1.8));
                    fracX += dx * gain; fracY += dy * gain;
                    var ix = Math.trunc(fracX), iy = Math.trunc(fracY);
                    fracX -= ix; fracY -= iy;
                    if (ix !== 0 || iy !== 0) win.sendPad("M " + ix + " " + iy);
                }

                onReleased: (pts) => {
                    if (pts) { for (var i = 0; i < pts.length; i++) delete activeMap[pts[i].pointId]; }
                    activeCount = countKeys(activeMap);
                    if (activeCount > 0) {
                        if (!activeMap.hasOwnProperty(primaryId)) {
                            primaryId = firstId(activeMap);
                            var np = activeMap[primaryId];
                            if (np) { lastX = np.x; lastY = np.y; }
                        }
                        return;
                    }
                    activeMap = ({}); activeTouch = false; primaryId = -1;
                    var dt = Date.now() - pressTime;
                    if (tapDragging) {
                        tapDragging = false;
                        win.sendPad("B 1 0");
                        if (!moved && dt < 220) win.sendPad("C 1");
                    } else if (!moved && dt < 260) {
                        if (maxPts >= 3) win.sendPad("C 3");
                        else if (maxPts === 2) win.sendPad("C 2");
                        else { pendingTap = true; singleTapTimer.restart(); }
                    }
                    maxPts = 0; moved = false;
                }

                onCanceled: (pts) => {
                    activeMap = ({}); activeCount = 0; activeTouch = false; primaryId = -1;
                    if (tapDragging) { tapDragging = false; win.sendPad("B 1 0"); }
                    maxPts = 0; moved = false;
                }
            }
        }

        // 3. Collapsible On-Screen Keyboard Bar (high contrast dark input)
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

                            Text {
                                anchors.fill: parent
                                verticalAlignment: Text.AlignVCenter
                                text: "Escribe aquí para enviar al monitor..."
                                color: "#64748b"
                                font.pixelSize: 12
                                visible: kbdInput.text.length === 0
                            }

                            onTextChanged: {
                                if (text.length > prevText.length && text.indexOf(prevText) === 0) {
                                    win.sendPad("T " + text.substring(prevText.length));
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
                    }
                    PadBtn { label: "⌫"; implicitWidth: 42; implicitHeight: 38; onClicked: win.sendPad("K 14") }
                    PadBtn {
                        label: "↵"; implicitWidth: 42; implicitHeight: 38
                        onClicked: { win.sendPad("K 28"); kbdInput.prevText = ""; kbdInput.text = ""; }
                    }
                }
            }
        }

        // 4. Clean Bottom Tactile Bar
        Rectangle {
            Layout.fillWidth: true
            implicitHeight: 58
            color: "#111827"

            RowLayout {
                anchors.fill: parent
                anchors.margins: 8
                spacing: 6

                PadBtn {
                    label: "Clic Izq."
                    Layout.fillWidth: true; Layout.fillHeight: true
                    onPressedDown: win.sendPad("B 1 1")
                    onReleasedUp: win.sendPad("B 1 0")
                }
                PadBtn {
                    label: "Teclado"
                    active: win.showKeyboard
                    implicitWidth: 78; Layout.fillHeight: true
                    onClicked: {
                        win.showKeyboard = !win.showKeyboard;
                        if (win.showKeyboard) kbdInput.forceActiveFocus();
                    }
                }
                PadBtn {
                    label: win.dragLock ? "Soltar" : "Arrastrar"
                    active: win.dragLock
                    implicitWidth: 82; Layout.fillHeight: true
                    onClicked: {
                        win.dragLock = !win.dragLock;
                        win.sendPad("B 1 " + (win.dragLock ? "1" : "0"));
                    }
                }
                PadBtn {
                    label: "Clic Der."
                    Layout.fillWidth: true; Layout.fillHeight: true
                    onPressedDown: win.sendPad("B 2 1")
                    onReleasedUp: win.sendPad("B 2 0")
                }
            }
        }
    }
}
