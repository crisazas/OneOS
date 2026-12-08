// OneOS Linux (Galaxy S25): Security Manager (PIN/Password, Auto-Lock & Ultrasonic Fingerprint)
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as Plasma5Support

Kirigami.ApplicationWindow {
    id: win
    title: "Seguridad (PIN y Huella)"
    width: 360
    height: 760
    visible: true

    property bool autoLock: true
    property int lockTimeout: 5
    property bool fpAvailable: false
    property int fpEnrolled: 0
    property bool fpTesting: false
    property string pinMsg: ""
    property bool pinOk: false
    property string fpMsg: ""

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            try {
                var j = JSON.parse(out);
                if (sourceName.indexOf("status") !== -1) {
                    win.autoLock = !!j.autolock;
                    win.lockTimeout = j.timeout || 5;
                    win.fpAvailable = !!j.fp_available;
                    win.fpEnrolled = j.fp_enrolled || 0;
                } else if (sourceName.indexOf("change-pin") !== -1) {
                    win.pinOk = !!j.ok;
                    win.pinMsg = j.msg || "";
                    if (win.pinOk) {
                        oldField.text = "";
                        newField.text = "";
                        cfmField.text = "";
                    }
                } else if (sourceName.indexOf("test-fp") !== -1) {
                    win.fpTesting = false;
                    if (j.matched) win.fpMsg = "✓ Huella reconocida (ID " + j.enrollment_id + ")";
                    else if (j.status === "timeout") win.fpMsg = "Tiempo agotado sin detectar dedo";
                    else win.fpMsg = "✗ Huella no reconocida (" + (j.status || "error") + ")";
                }
            } catch (e) {
                if (sourceName.indexOf("test-fp") !== -1) {
                    win.fpTesting = false;
                    win.fpMsg = "Error probando lector";
                }
            }
            disconnectSource(sourceName);
        }
    }

    function shQuote(s) { return "'" + s.replace(/'/g, "'\\''") + "'"; }
    function refresh() { exec.connectSource("/usr/local/bin/oneos-security-ctl status"); }
    function saveLock(al, to) {
        win.autoLock = al;
        win.lockTimeout = to;
        exec.connectSource("/usr/local/bin/oneos-security-ctl set-lock " + (al ? "1" : "0") + " " + to);
    }

    Component.onCompleted: refresh()

    pageStack.initialPage: Kirigami.ScrollablePage {
        title: "Seguridad"

        ColumnLayout {
            spacing: 14
            width: parent.width

            // Section 1: Lockscreen
            Kirigami.Heading { text: "Bloqueo de pantalla"; level: 3 }

            RowLayout {
                Layout.fillWidth: true
                Controls.Label { text: "Bloqueo automático"; Layout.fillWidth: true }
                Controls.Switch {
                    checked: win.autoLock
                    onToggled: win.saveLock(checked, win.lockTimeout)
                }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 4
                Controls.Label { text: "Tiempo:"; font.pointSize: 9 }
                Repeater {
                    model: [1, 2, 5, 15]
                    delegate: Controls.Button {
                        text: modelData + "m"
                        highlighted: win.lockTimeout === modelData
                        Layout.fillWidth: true
                        onClicked: win.saveLock(win.autoLock, modelData)
                    }
                }
            }

            Controls.Button {
                text: "Bloquear pantalla ahora"
                icon.name: "system-lock-screen"
                Layout.fillWidth: true
                onClicked: exec.connectSource("/usr/local/bin/oneos-security-ctl lock-now")
            }

            Kirigami.Separator { Layout.fillWidth: true }

            // Section 2: Change PIN / Password
            Kirigami.Heading { text: "Cambiar PIN o contraseña"; level: 3 }

            Controls.TextField {
                id: oldField
                placeholderText: "PIN o contraseña actual (por defecto: 147147)"
                echoMode: TextInput.Password
                Layout.fillWidth: true
            }
            Controls.TextField {
                id: newField
                placeholderText: "Nuevo PIN o contraseña (mín. 4 caracteres)"
                echoMode: TextInput.Password
                Layout.fillWidth: true
            }
            Controls.TextField {
                id: cfmField
                placeholderText: "Confirmar nuevo PIN o contraseña"
                echoMode: TextInput.Password
                Layout.fillWidth: true
            }

            Controls.Button {
                text: "Guardar nuevo PIN"
                icon.name: "dialog-ok-apply"
                Layout.fillWidth: true
                onClicked: {
                    if (newField.text.length < 4) {
                        win.pinOk = false;
                        win.pinMsg = "El nuevo PIN debe tener al menos 4 caracteres";
                        return;
                    }
                    if (newField.text !== cfmField.text) {
                        win.pinOk = false;
                        win.pinMsg = "Los nuevos PIN no coinciden";
                        return;
                    }
                    win.pinMsg = "Actualizando...";
                    exec.connectSource("/usr/local/bin/oneos-security-ctl change-pin " +
                                       win.shQuote(oldField.text) + " " + win.shQuote(newField.text));
                }
            }

            Controls.Label {
                visible: win.pinMsg.length > 0
                text: win.pinMsg
                color: win.pinOk ? Kirigami.Theme.positiveTextColor : Kirigami.Theme.negativeTextColor
                wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }

            Kirigami.Separator { Layout.fillWidth: true }

            // Section 3: Ultrasonic Fingerprint
            Kirigami.Heading { text: "Huella ultrasónica (3D Sonic)"; level: 3 }

            Controls.Label {
                text: win.fpAvailable
                      ? ("Sensor activo · Huellas en TrustZone: " + win.fpEnrolled)
                      : "Sensor de huella no disponible"
                font.bold: true
                wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }

            Controls.Label {
                text: "El registro inicial requiere firma de TrustZone/Gatekeeper en One UI. Una vez registrada tu huella en One UI, Plasma Mobile la usa automáticamente junto con tu PIN en la pantalla de bloqueo."
                opacity: 0.78
                font.pointSize: 9
                wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }

            Controls.Button {
                text: win.fpTesting ? "Coloca tu dedo en el sensor..." : "Probar huella ahora"
                icon.name: "fingerprint"
                enabled: win.fpAvailable && !win.fpTesting
                Layout.fillWidth: true
                onClicked: {
                    win.fpTesting = true;
                    win.fpMsg = "Coloca el dedo en la zona del lector ultrasónico (10 s)...";
                    exec.connectSource("/usr/local/bin/oneos-security-ctl test-fp");
                }
            }

            Controls.Label {
                visible: win.fpMsg.length > 0
                text: win.fpMsg
                wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }
        }
    }
}
