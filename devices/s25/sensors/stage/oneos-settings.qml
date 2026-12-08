// OneOS Linux (Galaxy S25): Unified OneOS Settings (Dual-SIM · Security PIN/FP · Hardware & Display)
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.networkmanagement.cellular as Cellular
import org.kde.plasma.plasma5support as Plasma5Support

Kirigami.ApplicationWindow {
    id: win
    title: "Ajustes OneOS"
    width: 360
    height: 760
    visible: true

    property int tabIndex: 0

    // --- SIM state ---
    Cellular.CellularModemList { id: modemList }
    property int dataSlot: 0
    property int voiceSlot: -1
    property int smsSlot: 0

    // --- Security state ---
    property bool autoLock: true
    property int lockTimeout: 5
    property bool fpAvailable: false
    property int fpEnrolled: 0
    property bool fpTesting: false
    property string pinMsg: ""
    property bool pinOk: false
    property string fpMsg: ""

    // --- Hardware & Display state ---
    property bool abEnabled: true
    property bool nfcEnabled: false
    property bool torchEnabled: false
    property string dolbyMode: "auto"
    property string lastDolbyProfile: "auto"
    property bool dpConnected: false
    property string dpMode: ""
    property string lastNfc: ""
    property string hwMsg: ""
    property bool confirmOneUI: false
    property bool returningOneUI: false

    function shQuote(s) { return "'" + s.replace(/'/g, "'\\''") + "'"; }

    function loadSimPrefs() {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", "file:///home/x400/.config/oneos-sim.conf", true);
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.responseText) {
                var lines = xhr.responseText.split("\n");
                for (var i = 0; i < lines.length; i++) {
                    var ln = lines[i].trim();
                    if (ln.indexOf("data_slot=") === 0) dataSlot = parseInt(ln.substring(10)) || 0;
                    else if (ln.indexOf("voice_slot=") === 0) voiceSlot = parseInt(ln.substring(11));
                    else if (ln.indexOf("sms_slot=") === 0) smsSlot = parseInt(ln.substring(9)) || 0;
                }
            }
        };
        xhr.send();
    }

    function loadLastNfc() {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", "file:///run/x400-hw/last_nfc", true);
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.responseText) {
                try {
                    var j = JSON.parse(xhr.responseText);
                    win.lastNfc = (j.tech || "NFC") + " · " + (j.ndef || j.uid || "");
                } catch (e) {}
            }
        };
        xhr.send();
    }

    function simLabel(idx) {
        var ms = modemList.modems;
        if (ms && ms.length > idx && ms[idx]) {
            var m = ms[idx];
            if (m.details && m.details.model && m.details.model.length > 0) return m.details.model;
            if (m.operatorName && m.operatorName.length > 0) return "SIM " + (idx + 1) + " · " + m.operatorName;
        }
        return "SIM " + (idx + 1);
    }

    function ratText(m) {
        if (!m || !m.details || !m.details.accessTechnologies || m.details.accessTechnologies.length === 0) return "Sin red";
        var s = String(m.details.accessTechnologies[0]).toUpperCase();
        if (s.indexOf("5G") >= 0 || s.indexOf("NR") >= 0) return "5G";
        if (s.indexOf("LTE") >= 0) return "LTE (4G)";
        if (s.indexOf("HSPA") >= 0) return "H+ (3G)";
        if (s.indexOf("UMTS") >= 0) return "3G";
        if (s.indexOf("EDGE") >= 0) return "EDGE (2G)";
        return s;
    }

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            if (sourceName.indexOf("oneos-security-ctl status") !== -1) {
                try {
                    var j = JSON.parse(out);
                    win.autoLock = !!j.autolock;
                    win.lockTimeout = j.timeout || 5;
                    win.fpAvailable = !!j.fp_available;
                    win.fpEnrolled = j.fp_enrolled || 0;
                } catch (e) {}
            } else if (sourceName.indexOf("oneos-security-ctl change-pin") !== -1) {
                try {
                    var r = JSON.parse(out);
                    win.pinOk = !!r.ok;
                    win.pinMsg = r.msg || "";
                    if (win.pinOk) { oldField.text = ""; newField.text = ""; cfmField.text = ""; }
                } catch (e) {}
            } else if (sourceName.indexOf("oneos-security-ctl test-fp") !== -1) {
                win.fpTesting = false;
                try {
                    var f = JSON.parse(out);
                    if (f.matched) win.fpMsg = "✓ Huella reconocida (ID " + f.enrollment_id + ")";
                    else if (f.status === "timeout") win.fpMsg = "Tiempo agotado sin detectar dedo";
                    else win.fpMsg = "✗ Huella no reconocida (" + (f.status || "error") + ")";
                } catch (e) { win.fpMsg = "Error probando lector"; }
            } else if (sourceName.indexOf("--autobrightness") !== -1) {
                if (out === "1" || out === "0") win.abEnabled = (out === "1");
            } else if (sourceName.indexOf("--nfc") !== -1) {
                if (out === "1" || out === "0") win.nfcEnabled = (out === "1");
            } else if (sourceName.indexOf("--torch") !== -1) {
                if (out === "1" || out === "0") win.torchEnabled = (out === "1");
            } else if (sourceName.indexOf("--dolby") !== -1) {
                if (out === "off" || out === "auto" || out === "movie" || out === "music" || out === "voice") {
                    win.dolbyMode = out;
                    if (out !== "off") win.lastDolbyProfile = out;
                }
            } else if (sourceName.indexOf("oneos-display-ctl status") !== -1) {
                try {
                    var d = JSON.parse(out);
                    win.dpConnected = !!d.connected;
                    win.dpMode = d.mode || "";
                } catch (e) {}
            } else if (sourceName.indexOf("oneos-sim-ctl") !== -1) {
                win.loadSimPrefs();
            } else if (sourceName.indexOf("oneos-display-ctl") !== -1 && out === "ok") {
                win.hwMsg = "Pantalla externa actualizada";
                hwMsgTimer.restart();
            }
            disconnectSource(sourceName);
        }
    }

    Timer { id: hwMsgTimer; interval: 2200; onTriggered: win.hwMsg = "" }

    function refreshAll() {
        loadSimPrefs();
        loadLastNfc();
        exec.connectSource("/usr/local/bin/oneos-security-ctl status");
        exec.connectSource("/usr/local/bin/oneos-display-ctl status");
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --autobrightness status");
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --nfc status");
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --torch status");
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --dolby status");
    }

    function saveLock(al, to) {
        win.autoLock = al;
        win.lockTimeout = to;
        exec.connectSource("/usr/local/bin/oneos-security-ctl set-lock " + (al ? "1" : "0") + " " + to);
    }

    Component.onCompleted: refreshAll()

    Timer { interval: 3500; running: true; repeat: true; onTriggered: { win.loadSimPrefs(); win.loadLastNfc(); } }

    pageStack.initialPage: Kirigami.Page {
        title: "Ajustes OneOS"
        padding: 0

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // Top tab bar
            Controls.TabBar {
                id: tabBar
                Layout.fillWidth: true
                currentIndex: win.tabIndex
                onCurrentIndexChanged: win.tabIndex = currentIndex

                Controls.TabButton { text: "SIM y Red"; icon.name: "network-mobile-100" }
                Controls.TabButton { text: "Seguridad"; icon.name: "preferences-desktop-user-password" }
                Controls.TabButton { text: "Hardware"; icon.name: "video-display" }
            }

            StackLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                currentIndex: win.tabIndex

                // ================= TAB 0: SIM y Red =================
                Controls.ScrollView {
                    contentWidth: availableWidth
                    ColumnLayout {
                        width: parent.width - 24
                        x: 12; y: 12
                        spacing: 12

                        Kirigami.Heading { text: "Tarjetas SIM activas"; level: 3 }

                        Repeater {
                            model: modemList.modems
                            delegate: Kirigami.AbstractCard {
                                required property var modelData
                                required property int index
                                readonly property var m: modelData
                                readonly property bool dataOn: m ? m.mobileDataEnabled : false
                                readonly property string ownNum: (m && m.details && m.details.ownNumbers && m.details.ownNumbers.length > 0) ? m.details.ownNumbers[0] : ""
                                Layout.fillWidth: true
                                contentItem: RowLayout {
                                    spacing: 10
                                    Kirigami.Icon {
                                        source: "network-mobile-" + Math.floor((m ? m.signalStrength : 0) / 20) * 20
                                        Layout.preferredWidth: 28; Layout.preferredHeight: 28
                                    }
                                    ColumnLayout {
                                        Layout.fillWidth: true; spacing: 2
                                        Controls.Label { text: win.simLabel(index); font.bold: true; elide: Text.ElideRight; Layout.fillWidth: true }
                                        Controls.Label {
                                            text: win.ratText(m) + " · Señal " + (m ? m.signalStrength : 0) + "%" + (dataOn ? " · Datos ⇅" : "")
                                            opacity: 0.78; font.pointSize: 9; wrapMode: Text.WordWrap; Layout.fillWidth: true
                                        }
                                        Controls.Label {
                                            visible: ownNum.length > 0
                                            text: "VoLTE activo · " + ownNum
                                            color: Kirigami.Theme.positiveTextColor; font.pointSize: 9
                                        }
                                    }
                                }
                            }
                        }

                        Kirigami.Heading { text: "Datos móviles"; level: 4 }
                        RowLayout {
                            Layout.fillWidth: true; spacing: 6
                            Controls.Button {
                                text: win.simLabel(0); highlighted: win.dataSlot === 0; Layout.fillWidth: true
                                onClicked: { win.dataSlot = 0; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-data 0"); }
                            }
                            Controls.Button {
                                text: win.simLabel(1); highlighted: win.dataSlot === 1; Layout.fillWidth: true
                                onClicked: { win.dataSlot = 1; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-data 1"); }
                            }
                        }

                        Kirigami.Heading { text: "Llamadas (VoLTE)"; level: 4 }
                        RowLayout {
                            Layout.fillWidth: true; spacing: 6
                            Controls.Button {
                                text: "Preguntar"; highlighted: win.voiceSlot === -1; Layout.fillWidth: true
                                onClicked: { win.voiceSlot = -1; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-voice -1"); }
                            }
                            Controls.Button {
                                text: "SIM 1"; highlighted: win.voiceSlot === 0; Layout.fillWidth: true
                                onClicked: { win.voiceSlot = 0; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-voice 0"); }
                            }
                            Controls.Button {
                                text: "SIM 2"; highlighted: win.voiceSlot === 1; Layout.fillWidth: true
                                onClicked: { win.voiceSlot = 1; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-voice 1"); }
                            }
                        }

                        Kirigami.Heading { text: "Mensajes SMS"; level: 4 }
                        RowLayout {
                            Layout.fillWidth: true; spacing: 6
                            Controls.Button {
                                text: "SIM 1"; highlighted: win.smsSlot === 0; Layout.fillWidth: true
                                onClicked: { win.smsSlot = 0; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-sms 0"); }
                            }
                            Controls.Button {
                                text: "SIM 2"; highlighted: win.smsSlot === 1; Layout.fillWidth: true
                                onClicked: { win.smsSlot = 1; exec.connectSource("/usr/local/bin/oneos-sim-ctl set-sms 1"); }
                            }
                        }
                        Item { height: 24 }
                    }
                }

                // ================= TAB 1: Seguridad (PIN y Huella) =================
                Controls.ScrollView {
                    contentWidth: availableWidth
                    ColumnLayout {
                        width: parent.width - 24
                        x: 12; y: 12
                        spacing: 12

                        Kirigami.Heading { text: "Bloqueo de pantalla"; level: 3 }
                        RowLayout {
                            Layout.fillWidth: true
                            Controls.Label { text: "Bloqueo automático"; Layout.fillWidth: true }
                            Controls.Switch { checked: win.autoLock; onToggled: win.saveLock(checked, win.lockTimeout) }
                        }
                        RowLayout {
                            Layout.fillWidth: true; spacing: 4
                            Controls.Label { text: "Tiempo:"; font.pointSize: 9 }
                            Repeater {
                                model: [1, 2, 5, 15]
                                delegate: Controls.Button {
                                    text: modelData + "m"; highlighted: win.lockTimeout === modelData; Layout.fillWidth: true
                                    onClicked: win.saveLock(win.autoLock, modelData)
                                }
                            }
                        }
                        Controls.Button {
                            text: "Bloquear pantalla ahora"; icon.name: "system-lock-screen"; Layout.fillWidth: true
                            onClicked: exec.connectSource("/usr/local/bin/oneos-security-ctl lock-now")
                        }

                        Kirigami.Separator { Layout.fillWidth: true }
                        Kirigami.Heading { text: "Cambiar PIN o contraseña"; level: 3 }
                        Controls.TextField {
                            id: oldField; placeholderText: "PIN actual (por defecto: 147147)"
                            echoMode: TextInput.Password; Layout.fillWidth: true
                        }
                        Controls.TextField {
                            id: newField; placeholderText: "Nuevo PIN o contraseña (mín. 4 caracteres)"
                            echoMode: TextInput.Password; Layout.fillWidth: true
                        }
                        Controls.TextField {
                            id: cfmField; placeholderText: "Confirmar nuevo PIN"
                            echoMode: TextInput.Password; Layout.fillWidth: true
                        }
                        Controls.Button {
                            text: "Guardar nuevo PIN"; icon.name: "dialog-ok-apply"; Layout.fillWidth: true
                            onClicked: {
                                if (newField.text.length < 4) { win.pinOk = false; win.pinMsg = "Mínimo 4 caracteres"; return; }
                                if (newField.text !== cfmField.text) { win.pinOk = false; win.pinMsg = "Los nuevos PIN no coinciden"; return; }
                                win.pinMsg = "Actualizando...";
                                exec.connectSource("/usr/local/bin/oneos-security-ctl change-pin " +
                                                   win.shQuote(oldField.text) + " " + win.shQuote(newField.text));
                            }
                        }
                        Controls.Label {
                            visible: win.pinMsg.length > 0; text: win.pinMsg
                            color: win.pinOk ? Kirigami.Theme.positiveTextColor : Kirigami.Theme.negativeTextColor
                            wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }

                        Kirigami.Separator { Layout.fillWidth: true }
                        Kirigami.Heading { text: "Huella ultrasónica (3D Sonic)"; level: 3 }
                        Controls.Label {
                            text: win.fpAvailable
                                  ? ("Sensor activo · Huellas guardadas: " + win.fpEnrolled)
                                  : "Sensor no disponible"
                            font.bold: true; Layout.fillWidth: true
                        }
                        Controls.Label {
                            text: "Registra tu huella una vez en One UI; al volver a Plasma aparecerá automáticamente el círculo indicador en la pantalla de bloqueo para desbloquear con el dedo o con tu PIN."
                            opacity: 0.78; font.pointSize: 9; wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }
                        Controls.Button {
                            text: win.fpTesting ? "Coloca el dedo en el sensor..." : "Probar huella ahora"
                            icon.name: "fingerprint"; enabled: win.fpAvailable && !win.fpTesting; Layout.fillWidth: true
                            onClicked: {
                                win.fpTesting = true;
                                win.fpMsg = "Coloca el dedo en la zona del sensor ultrasónico (10 s)...";
                                exec.connectSource("/usr/local/bin/oneos-security-ctl test-fp");
                            }
                        }
                        Controls.Label {
                            visible: win.fpMsg.length > 0; text: win.fpMsg
                            wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }
                        Item { height: 24 }
                    }
                }

                // ================= TAB 2: Hardware y Pantalla externa =================
                Controls.ScrollView {
                    contentWidth: availableWidth
                    ColumnLayout {
                        width: parent.width - 24
                        x: 12; y: 12
                        spacing: 12

                        Kirigami.Heading { text: "Pantalla externa USB-C (DP-1)"; level: 3 }
                        Controls.Label {
                            text: win.dpConnected
                                  ? ("Conectada · " + (win.dpMode || "DisplayPort"))
                                  : "Sin monitor externo conectado"
                            font.bold: true
                            color: win.dpConnected ? Kirigami.Theme.positiveTextColor : Kirigami.Theme.disabledTextColor
                        }
                        RowLayout {
                            Layout.fillWidth: true; spacing: 6
                            Controls.Button { text: "DeX Dual"; Layout.fillWidth: true; onClicked: exec.connectSource("/usr/local/bin/oneos-display-ctl dex-dual") }
                            Controls.Button { text: "Extender →"; Layout.fillWidth: true; onClicked: exec.connectSource("/usr/local/bin/oneos-display-ctl extend-right") }
                        }
                        Controls.Button {
                            text: "Abrir Touchpad DeX"; icon.name: "input-touchpad"; Layout.fillWidth: true
                            onClicked: exec.connectSource("/usr/local/bin/oneos-dex-pad &")
                        }
                        Controls.Button {
                            visible: win.dpConnected
                            text: "Solo monitor externo (apagar pantalla del teléfono)"
                            icon.name: "video-display"
                            Layout.fillWidth: true
                            onClicked: exec.connectSource("/usr/local/bin/oneos-display-ctl dex-only")
                        }
                        Controls.Label {
                            visible: win.hwMsg.length > 0; text: win.hwMsg
                            color: Kirigami.Theme.positiveTextColor; font.pointSize: 9
                        }

                        Kirigami.Separator { Layout.fillWidth: true }
                        Kirigami.Heading { text: "Hardware del S25"; level: 3 }

                        RowLayout {
                            Layout.fillWidth: true
                            Controls.Label { text: "Brillo automático (TMD4914)"; Layout.fillWidth: true }
                            Controls.Switch {
                                checked: win.abEnabled
                                onToggled: exec.connectSource("/tmp/x400/sensors/oneos-hwd --autobrightness " + (checked ? "on" : "off"))
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Controls.Label { text: "Lector NFC (URL / Wi-Fi / Texto)"; Layout.fillWidth: true }
                            Controls.Switch {
                                checked: win.nfcEnabled
                                onToggled: exec.connectSource("/tmp/x400/sensors/oneos-hwd --nfc " + (checked ? "on" : "off"))
                            }
                        }
                        Controls.Label {
                            visible: win.lastNfc.length > 0
                            text: "Última etiqueta NFC: " + win.lastNfc
                            opacity: 0.78; font.pointSize: 9; wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Controls.Label { text: "Linterna LED trasera"; Layout.fillWidth: true }
                            Controls.Switch {
                                checked: win.torchEnabled
                                onToggled: exec.connectSource("/tmp/x400/sensors/oneos-hwd --torch " + (checked ? "on" : "off"))
                            }
                        }

                        Kirigami.Separator { Layout.fillWidth: true }
                        Kirigami.Heading { text: "Audio · Dolby Atmos"; level: 3 }
                        RowLayout {
                            Layout.fillWidth: true
                            Controls.Label { text: "Dolby Atmos (Samsung DAX3)"; Layout.fillWidth: true }
                            Controls.Switch {
                                checked: win.dolbyMode !== "off"
                                onToggled: {
                                    var target = checked ? (win.lastDolbyProfile || "auto") : "off";
                                    win.dolbyMode = target;
                                    exec.connectSource("/tmp/x400/sensors/oneos-hwd --dolby " + target);
                                }
                            }
                        }
                        RowLayout {
                            Layout.fillWidth: true; spacing: 4
                            enabled: win.dolbyMode !== "off"
                            opacity: enabled ? 1.0 : 0.45
                            Repeater {
                                model: [
                                    { id: "auto",  label: "Auto" },
                                    { id: "movie", label: "Cine" },
                                    { id: "music", label: "Música" },
                                    { id: "voice", label: "Voz" }
                                ]
                                delegate: Controls.Button {
                                    required property var modelData
                                    text: modelData.label
                                    highlighted: win.dolbyMode === modelData.id
                                    Layout.fillWidth: true
                                    onClicked: {
                                        win.dolbyMode = modelData.id;
                                        win.lastDolbyProfile = modelData.id;
                                        exec.connectSource("/tmp/x400/sensors/oneos-hwd --dolby " + modelData.id);
                                    }
                                }
                            }
                        }
                        Controls.Label {
                            text: "Usa el motor nativo Dolby Atmos del S25 en altavoces y audífonos. Se desactiva automáticamente durante llamadas."
                            opacity: 0.78; font.pointSize: 9; wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }

                        Kirigami.Separator { Layout.fillWidth: true }
                        Kirigami.Heading { text: "Sistema · One UI"; level: 3 }
                        Controls.Label {
                            text: "Cierra Plasma Mobile y regresa a Samsung One UI en caliente (sin reiniciar). Todos tus archivos y ajustes en Linux se conservan."
                            opacity: 0.78; font.pointSize: 9; wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }
                        Controls.Button {
                            visible: !win.confirmOneUI && !win.returningOneUI
                            text: "Volver a One UI"
                            icon.name: "system-log-out"
                            Layout.fillWidth: true
                            onClicked: win.confirmOneUI = true
                        }
                        RowLayout {
                            visible: win.confirmOneUI && !win.returningOneUI
                            Layout.fillWidth: true; spacing: 8
                            Controls.Button {
                                text: "Cancelar"
                                Layout.fillWidth: true
                                onClicked: win.confirmOneUI = false
                            }
                            Controls.Button {
                                text: "Sí, volver ahora"
                                icon.name: "dialog-ok-apply"
                                highlighted: true
                                Layout.fillWidth: true
                                onClicked: {
                                    win.confirmOneUI = false;
                                    win.returningOneUI = true;
                                    exec.connectSource("DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket /tmp/x400/sensors/oneos-hwd --return-oneui");
                                }
                            }
                        }
                        Controls.Label {
                            visible: win.returningOneUI
                            text: "Regresando a One UI... (la pantalla se pondrá negra unos segundos)"
                            color: Kirigami.Theme.positiveTextColor
                            font.bold: true; wrapMode: Text.WordWrap; Layout.fillWidth: true
                        }
                        Item { height: 24 }
                    }
                }
            }
        }
    }
}
