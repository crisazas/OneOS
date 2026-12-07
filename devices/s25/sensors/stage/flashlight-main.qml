// SPDX-FileCopyrightText: 2022 Devin Lin <devin@kde.org>
// SPDX-License-Identifier: LGPL-2.0-or-later
// OneOS Linux (Galaxy S25): PM8550 rear torch LED quick setting via oneos-hwd.

import QtQuick 2.15
import org.kde.plasma.plasma5support as Plasma5Support
import org.kde.plasma.private.mobileshell.quicksettingsplugin as QS

QS.QuickSetting {
    id: root
    property bool torchOn: false

    text: i18n("Flashlight")
    icon: root.torchOn ? "flashlight-on" : "flashlight-off"
    enabled: root.torchOn
    available: true

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            if (out === "1") root.torchOn = true;
            else if (out === "0") root.torchOn = false;
            disconnectSource(sourceName);
        }
    }

    Component.onCompleted: {
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --torch status");
    }

    function toggle() {
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --torch toggle");
    }
}
