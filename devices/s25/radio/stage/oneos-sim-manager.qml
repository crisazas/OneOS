// OneOS Linux: Native Plasma Mobile Dual-SIM Manager (Data, VoLTE/Calls, SMS)
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import org.kde.plasma.networkmanagement.cellular as Cellular
import org.kde.plasma.private.mobileshell as MobileShell

Kirigami.ApplicationWindow {
    id: win
    title: "SIM y Red Móvil"
    width: 360
    height: 760
    visible: true

    Cellular.CellularModemList {
        id: modemList
    }

    property int dataSlot: 0
    property int voiceSlot: -1
    property int smsSlot: 0

    function loadPrefs() {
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

    readonly property bool anyDataOn: {
        var ms = modemList.modems;
        if (!ms) return false;
        for (var i = 0; i < ms.length; i++) {
            if (ms[i] && ms[i].mobileDataEnabled) return true;
        }
        return false;
    }

    Component.onCompleted: loadPrefs()

    Timer {
        interval: 2000
        running: true
        repeat: true
        onTriggered: win.loadPrefs()
    }

    pageStack.initialPage: Kirigami.ScrollablePage {
        title: "SIM y Red Móvil"

        ColumnLayout {
            width: parent.width
            spacing: Kirigami.Units.largeSpacing

            // ---- Live SIM status cards ----
            Kirigami.Heading {
                text: "Tarjetas SIM activas"
                level: 4
                Layout.fillWidth: true
            }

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
                        spacing: Kirigami.Units.largeSpacing
                        Kirigami.Icon {
                            source: "network-mobile-" + Math.floor((m ? m.signalStrength : 0) / 20) * 20
                            Layout.preferredWidth: Kirigami.Units.iconSizes.medium
                            Layout.preferredHeight: Kirigami.Units.iconSizes.medium
                        }
                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 2
                            QQC2.Label {
                                text: win.simLabel(index)
                                font.bold: true
                                Layout.fillWidth: true
                                elide: Text.ElideRight
                            }
                            QQC2.Label {
                                text: win.ratText(m) + " · Señal " + (m ? m.signalStrength : 0) + "%" + (dataOn ? " · Datos activos ⇅" : " · Datos inactivos")
                                opacity: 0.78
                                font.pixelSize: Kirigami.Theme.smallFont.pixelSize
                                Layout.fillWidth: true
                                wrapMode: Text.WordWrap
                            }
                            QQC2.Label {
                                visible: ownNum.length > 0
                                text: "VoLTE activo · " + ownNum
                                color: Kirigami.Theme.positiveTextColor
                                font.pixelSize: Kirigami.Theme.smallFont.pixelSize
                                Layout.fillWidth: true
                            }
                        }
                    }
                }
            }

            // ---- Mobile Data selector ----
            Kirigami.Heading {
                text: "Datos móviles"
                level: 4
                Layout.topMargin: Kirigami.Units.smallSpacing
                Layout.fillWidth: true
            }

            Kirigami.AbstractCard {
                Layout.fillWidth: true
                contentItem: ColumnLayout {
                    spacing: Kirigami.Units.smallSpacing
                    RowLayout {
                        Layout.fillWidth: true
                        QQC2.Label {
                            text: "Activar datos móviles"
                            Layout.fillWidth: true
                        }
                        QQC2.Switch {
                            checked: win.anyDataOn
                            onToggled: MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-data-enabled " + (checked ? "1" : "0") + " " + win.dataSlot)
                        }
                    }
                    Kirigami.Separator { Layout.fillWidth: true }
                    QQC2.RadioButton {
                        text: win.simLabel(0)
                        checked: win.dataSlot === 0
                        onClicked: {
                            win.dataSlot = 0;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-data 0");
                        }
                    }
                    QQC2.RadioButton {
                        visible: modemList.modems && modemList.modems.length > 1
                        text: win.simLabel(1)
                        checked: win.dataSlot === 1
                        onClicked: {
                            win.dataSlot = 1;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-data 1");
                        }
                    }
                }
            }

            // ---- Calls SIM selector ----
            Kirigami.Heading {
                text: "Llamadas (VoLTE / Voz)"
                level: 4
                Layout.topMargin: Kirigami.Units.smallSpacing
                Layout.fillWidth: true
            }

            Kirigami.AbstractCard {
                Layout.fillWidth: true
                contentItem: ColumnLayout {
                    spacing: Kirigami.Units.smallSpacing
                    QQC2.RadioButton {
                        text: "Elegir en la app Llamadas (Calls)"
                        checked: win.voiceSlot === -1
                        onClicked: {
                            win.voiceSlot = -1;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-voice -1");
                        }
                    }
                    QQC2.RadioButton {
                        text: "Usar siempre " + win.simLabel(0)
                        checked: win.voiceSlot === 0
                        onClicked: {
                            win.voiceSlot = 0;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-voice 0");
                        }
                    }
                    QQC2.RadioButton {
                        visible: modemList.modems && modemList.modems.length > 1
                        text: "Usar siempre " + win.simLabel(1)
                        checked: win.voiceSlot === 1
                        onClicked: {
                            win.voiceSlot = 1;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-voice 1");
                        }
                    }
                }
            }

            // ---- SMS SIM selector ----
            Kirigami.Heading {
                text: "Mensajes SMS salientes"
                level: 4
                Layout.topMargin: Kirigami.Units.smallSpacing
                Layout.fillWidth: true
            }

            Kirigami.AbstractCard {
                Layout.fillWidth: true
                contentItem: ColumnLayout {
                    spacing: Kirigami.Units.smallSpacing
                    QQC2.RadioButton {
                        text: win.simLabel(0)
                        checked: win.smsSlot === 0
                        onClicked: {
                            win.smsSlot = 0;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-sms 0");
                        }
                    }
                    QQC2.RadioButton {
                        visible: modemList.modems && modemList.modems.length > 1
                        text: win.simLabel(1)
                        checked: win.smsSlot === 1
                        onClicked: {
                            win.smsSlot = 1;
                            MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl set-sms 1");
                        }
                    }
                }
            }

            QQC2.Button {
                text: "Ajustes avanzados de red (APN / Roaming)"
                icon.name: "configure"
                Layout.fillWidth: true
                Layout.topMargin: Kirigami.Units.smallSpacing
                onClicked: MobileShell.ShellUtil.executeCommand("plasma-open-settings kcm_cellular_network")
            }
        }
    }
}
