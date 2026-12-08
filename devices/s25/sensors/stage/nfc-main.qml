// SPDX-License-Identifier: LGPL-2.0-or-later
// OneOS Linux (Galaxy S25): Hardware NFC reader quick setting via oneos-hwd (INfc/default NCI 2.0).

import QtQuick 2.15
import org.kde.plasma.plasma5support as Plasma5Support
import org.kde.plasma.private.mobileshell.quicksettingsplugin as QS

QS.QuickSetting {
    id: root
    property bool nfcOn: false

    text: i18n("NFC")
    icon: "network-wireless-signal-excellent"
    enabled: root.nfcOn
    available: true

    Plasma5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            var out = (data["stdout"] || "").trim();
            if (out === "1") root.nfcOn = true;
            else if (out === "0") root.nfcOn = false;
            disconnectSource(sourceName);
        }
    }

    Component.onCompleted: {
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --nfc status");
    }

    function toggle() {
        exec.connectSource("/tmp/x400/sensors/oneos-hwd --nfc toggle");
    }
}
