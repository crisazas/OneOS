// SPDX-License-Identifier: LGPL-2.0-or-later
// OneOS Linux (Galaxy S25): Ambient-light Auto-Brightness quick setting via oneos-hwd.

import QtQuick 2.15
import org.kde.plasma.plasma5support as Plasma5Support
import org.kde.plasma.private.mobileshell.quicksettingsplugin as QS

QS.QuickSetting {
    id: root
    property bool abEnabled: true

    text: i18n("Auto Brightness")
    icon: root.abEnabled ? "brightness-high" : "brightness-low"
    enabled: root.abEnabled
    available: true

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            if (out === "1") root.abEnabled = true;
            else if (out === "0") root.abEnabled = false;
            disconnectSource(sourceName);
        }
    }

    Component.onCompleted: {
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --autobrightness status");
    }

    function toggle() {
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --autobrightness toggle");
    }
}
