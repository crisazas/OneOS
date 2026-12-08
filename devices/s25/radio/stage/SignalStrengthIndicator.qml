/*
 *  SPDX-FileCopyrightText: 2021 Devin Lin <espidev@gmail.com>
 *  SPDX-FileCopyrightText: 2015 Marco Martin <mart@kde.org>
 *  OneOS Dual-SIM + RAT (5G/LTE/H+/3G/E) + Active Data status bar indicator.
 *
 *  SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Layouts

import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.components 3.0 as PlasmaComponents
import org.kde.kirigami as Kirigami
import org.kde.plasma.private.mobileshell as MobileShell

Item {
    id: root
    property InternetIndicator internetIndicator

    readonly property bool isInternetIndicatorMobileData: internetIndicator && internetIndicator.icon && internetIndicator.icon.startsWith('network-mobile-')

    property bool showLabel: true
    property real textPixelSize: Kirigami.Units.gridUnit * 0.6

    implicitWidth: contentRow.implicitWidth
    width: implicitWidth
    Layout.minimumWidth: implicitWidth

    function ratBadge(modem) {
        if (!modem || !modem.details) return "";
        var techs = modem.details.accessTechnologies;
        if (!techs || techs.length === 0) return "";
        var t = String(techs[0]).toUpperCase();
        if (t.indexOf("5G") >= 0 || t.indexOf("NR") >= 0) return "5G";
        if (t.indexOf("LTE") >= 0) return "LTE";
        if (t.indexOf("HSPA+") >= 0 || t.indexOf("HSPA_PLUS") >= 0) return "H+";
        if (t.indexOf("HSPA") >= 0 || t.indexOf("HSDPA") >= 0 || t.indexOf("HSUPA") >= 0) return "H";
        if (t.indexOf("UMTS") >= 0 || t.indexOf("WCDMA") >= 0) return "3G";
        if (t.indexOf("EDGE") >= 0) return "E";
        if (t.indexOf("GPRS") >= 0 || t.indexOf("GSM") >= 0) return "G";
        return "";
    }

    function isDataConnected(modem) {
        if (!modem || !modem.details) return false;
        var st = String(modem.details.state || "").toLowerCase();
        return modem.mobileDataEnabled || st === "connected" || st === "conectado";
    }

    RowLayout {
        id: contentRow
        anchors.verticalCenter: parent.verticalCenter
        height: parent.height
        spacing: Math.round(Kirigami.Units.smallSpacing * 0.9)

        Repeater {
            model: MobileShell.SignalStrengthInfo._modemList.modems
            delegate: RowLayout {
                required property var modelData
                required property int index
                readonly property var modem: modelData
                readonly property string rat: root.ratBadge(modem)
                readonly property bool dataActive: root.isDataConnected(modem)
                readonly property int sigStep: Math.floor((modem ? modem.signalStrength : 0) / 20) * 20

                Layout.fillHeight: true
                spacing: 1
                visible: MobileShell.SignalStrengthInfo.showIndicator

                PlasmaComponents.Label {
                    visible: rat.length > 0
                    text: dataActive ? (rat + "⇅") : rat
                    font.pixelSize: Math.max(8, Math.round(root.height * 0.48))
                    font.bold: dataActive
                    color: dataActive ? Kirigami.Theme.highlightColor : Kirigami.Theme.textColor
                    opacity: dataActive ? 1.0 : 0.72
                    Layout.alignment: Qt.AlignVCenter
                }

                Kirigami.Icon {
                    Layout.preferredWidth: root.height
                    Layout.preferredHeight: root.height
                    Layout.alignment: Qt.AlignVCenter
                    source: "network-mobile-" + sigStep
                }
            }
        }

        PlasmaComponents.Label {
            id: label
            visible: root.showLabel && text.length > 0
            Layout.alignment: Qt.AlignVCenter
            text: MobileShell.SignalStrengthInfo.label
            color: Kirigami.Theme.textColor
            font.pixelSize: root.textPixelSize
        }
    }
}
