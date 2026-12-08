// SPDX-License-Identifier: LGPL-2.1-or-later
// OneOS: per-screen docked mode is handled per-output by convergentwindows + oneos-dex-session,
// so plugging in an external monitor keeps DSI-1 in normal mobile mode instead of toggling global convergence.
import QtQuick
import QtQml

QtObject {
    id: component
    property bool initialConvergenceMode: false
}
