// SPDX-FileCopyrightText: 2022 Devin Lin <devin@kde.org>
// OneOS Dual-SIM Mobile Data quick setting (honors selected Data SIM + opens SIM Manager).
// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick 2.15

import org.kde.plasma.networkmanagement.cellular as Cellular
import org.kde.plasma.private.mobileshell as MobileShell
import org.kde.plasma.private.mobileshell.quicksettingsplugin as QS

QS.QuickSetting {
    id: root

    Cellular.CellularModemList {
        id: modemList
    }

    property int dataSlot: 0

    function reloadPrefs() {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", "file:///home/x400/.config/oneos-sim.conf", true);
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.responseText) {
                var lines = xhr.responseText.split("\n");
                for (var i = 0; i < lines.length; i++) {
                    var ln = lines[i].trim();
                    if (ln.indexOf("data_slot=") === 0) {
                        var v = parseInt(ln.substring(10));
                        if (!isNaN(v)) root.dataSlot = v;
                    }
                }
            }
        };
        xhr.send();
    }

    Component.onCompleted: reloadPrefs()

    Timer {
        interval: 2500
        running: true
        repeat: true
        onTriggered: root.reloadPrefs()
    }

    readonly property var selectedModem: {
        var ms = modemList.modems;
        if (ms && ms.length > root.dataSlot) return ms[root.dataSlot];
        return modemList.primaryModem;
    }

    readonly property bool anyDataOn: {
        var ms = modemList.modems;
        if (ms) {
            for (var i = 0; i < ms.length; i++) {
                if (ms[i] && ms[i].mobileDataEnabled) return true;
            }
        }
        return selectedModem ? selectedModem.mobileDataEnabled : false;
    }

    readonly property string ratName: {
        if (!selectedModem || !selectedModem.details) return "";
        var t = selectedModem.details.accessTechnologies;
        if (!t || t.length === 0) return "";
        var s = String(t[0]).toUpperCase();
        if (s.indexOf("5G") >= 0 || s.indexOf("NR") >= 0) return "5G";
        if (s.indexOf("LTE") >= 0) return "LTE";
        if (s.indexOf("HSPA") >= 0) return "H+";
        if (s.indexOf("UMTS") >= 0) return "3G";
        if (s.indexOf("EDGE") >= 0) return "E";
        return s;
    }

    text: i18n("Mobile Data")
    icon: "network-modem"
    status: {
        if (!modemList.modemAvailable || !selectedModem) {
            return i18n("Not Available");
        }
        var name = (selectedModem.details && selectedModem.details.model) ? selectedModem.details.model : ("SIM " + (root.dataSlot + 1));
        var net = ratName.length > 0 ? (" · " + ratName) : "";
        return (anyDataOn ? "ON · " : "OFF · ") + name + net;
    }

    settingsCommand: "/usr/local/bin/oneos-sim-manager"
    enabled: anyDataOn

    function toggle() {
        MobileShell.ShellUtil.executeCommand("/usr/local/bin/oneos-sim-ctl toggle-data");
    }
}
