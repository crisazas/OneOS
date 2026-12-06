#!/usr/bin/env python3
"""Patch Omarchy A shell QML files for SM-X400 (idempotent).

Fixes:
1. Launcher.qml / shell.qml deadlock after bottom-swipe follow():
   - Clearing root.following in close() and allowing close() whenever root.mapped is true
     prevents the launcher from getting stuck in (opened=false, mapped=true, reveal=1),
     where tapping apps launches them behind the launcher without dismissing it.
   - Handling Socket disconnect in shell.qml prevents PeerClosedError from stranding
     appGrid.following = true.
2. Launcher open responsiveness:
   - Defer background probes (refreshIcons, evaluateGuards, wallpaperProc, opaqueProc)
     via Qt.callLater after root.mapped = true instead of stalling the UI thread before
     mapping the surface.
   - Load app tile icons asynchronously so mapping does not synchronously rasterize all
     SVGs on the GUI thread.
"""
import pathlib
import sys


def patch_file(path: pathlib.Path, replacements: list[tuple[str, str | tuple[str, ...], str]]) -> None:
    text = path.read_text(encoding="utf-8")
    changed = False
    for label, old, new in replacements:
        if new in text:
            continue
        candidates = (old,) if isinstance(old, str) else old
        matched = None
        for cand in candidates:
            if cand in text:
                matched = cand
                break
        if matched is None:
            raise RuntimeError(f"{path}: expected snippet not found for '{label}'")
        text = text.replace(matched, new, 1)
        changed = True
    if changed:
        path.write_text(text, encoding="utf-8")
        print(f"patched {path}")
    else:
        print(f"already patched {path}")


def main() -> int:
    root = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("/")
    shell_qml = root / "usr/share/omarchy/shell/shell.qml"
    launcher_qml = root / "usr/share/omarchy/shell/launcher/Launcher.qml"

    patch_file(
        shell_qml,
        [
            (
                "closeApps when mapped + guard against late overview-opened race",
                (
                    "    function closeApps(): void { if (appGrid.opened) appGrid.close() }",
                    "    function closeApps(): void { if (appGrid.opened || appGrid.mapped) appGrid.close() }",
                ),
                """    function closeApps(): void {
      if (appGrid.following || (Date.now() - appGrid.lastFollowMs) < 700) return
      if (appGrid.opened || appGrid.mapped) appGrid.close()
    }""",
            ),
            (
                "launcher follow socket disconnect cleanup + overview action",
                (
                    """    handler: Socket {
      parser: SplitParser {
        onRead: function(line) {
          var parts = String(line).trim().split(" ")
          if (parts[0] === "p") appGrid.follow(Number(parts[1]) || 0)
          else if (parts[0] === "end") appGrid.followEnd(parts[1] === "1")
        }
      }
    }""",
                    """    handler: Socket {
      onConnectedChanged: if (!connected && appGrid.following) appGrid.followEnd(appGrid.reveal >= 0.35)
      parser: SplitParser {
        onRead: function(line) {
          var parts = String(line).trim().split(" ")
          if (parts[0] === "p") appGrid.follow(Number(parts[1]) || 0)
          else if (parts[0] === "end") appGrid.followEnd(parts[1] === "1")
        }
      }
    }""",
                    """    handler: Socket {
      onConnectedChanged: if (!connected && appGrid.following) appGrid.followEnd(appGrid.followProgress >= 0.12)
      parser: SplitParser {
        onRead: function(line) {
          var parts = String(line).trim().split(" ")
          if (parts[0] === "p") appGrid.follow(Number(parts[1]) || 0)
          else if (parts[0] === "end") appGrid.followEnd(parts[1] === "1")
        }
      }
    }""",
                    """    handler: Socket {
      onConnectedChanged: if (!connected && appGrid.following) appGrid.followEnd(appGrid.followProgress >= 0.5)
      parser: SplitParser {
        onRead: function(line) {
          var parts = String(line).trim().split(" ")
          if (parts[0] === "p") appGrid.follow(Number(parts[1]) || 0)
          else if (parts[0] === "end") appGrid.followEnd(parts[1] === "1")
        }
      }
    }""",
                ),
                """    handler: Socket {
      onConnectedChanged: if (!connected && appGrid.following) appGrid.followEnd(appGrid.followProgress >= 0.5)
      parser: SplitParser {
        onRead: function(line) {
          var parts = String(line).trim().split(" ")
          if (parts[0] === "p") appGrid.follow(Number(parts[1]) || 0)
          else if (parts[0] === "end") appGrid.followEnd(parts[1] === "1")
          else if (parts[0] === "overview") {
            appGrid.reveal = 0
            appGrid.followEnd(false)
            Quickshell.execDetached(["labwc", "--overview"])
          }
        }
      }
    }""",
            ),
        ],
    )

    patch_file(
        launcher_qml,
        [
            (
                "keep screen dimensions stable when unmapped to avoid phone/tablet Loader thrash",
                """  readonly property real screenWidth: panel.width
  readonly property real screenHeight: panel.height""",
                """  readonly property real screenWidth: panel.width > 0 ? panel.width : (backdropScreen ? backdropScreen.width : 1408)
  readonly property real screenHeight: panel.height > 0 ? panel.height : (backdropScreen ? backdropScreen.height : 880)""",
            ),
            (
                "publish omarchy-launcher-open runtime note for bottom-swipe pass-through",
                """  property bool opened: false
  // The search field has focus: the tabs make way for search.""",
                """  property bool opened: false
  readonly property string openNote: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-launcher-open"
  property bool openNoteWritten: true
  function writeOpenNote() {
    var want = root.opened && !root.following
    if (launcherNoteWriter.running || root.openNoteWritten === want) return
    launcherNoteWriter.writing = want
    launcherNoteWriter.command = want ? ["touch", root.openNote] : ["rm", "-f", root.openNote]
    launcherNoteWriter.running = true
  }
  Process {
    id: launcherNoteWriter
    property bool writing: false
    Component.onCompleted: root.writeOpenNote()
    onExited: { root.openNoteWritten = writing; root.writeOpenNote() }
  }
  onOpenedChanged: writeOpenNote()
  onFollowingChanged: writeOpenNote()
  // The search field has focus: the tabs make way for search.""",
            ),
            (
                "defer open background probes",
                """    if (root.appLibrary) root.appLibrary.refreshIcons()
    if (root.appsStale || root.apps.length === 0) root.rebuild()
    // Stop Screenrecording and the session list follow what is true now.
    if (root.menu) root.menu.evaluateGuards()
    // A wallpaper changed since: the next open shows it.
    wallpaperProc.running = true
    opaqueProc.running = true
    root.endSearch()
    root.pageIndex = 0
    root.zone = ""
    root.cursor = 0
    root.cursorShown = false
    root.menuEntry = null
    root.uninstallEntry = null
    root.now = Date.now()
    if (root.appGridView) root.appGridView.positionViewAtBeginning()
    revealOut.stop()
    root.opened = true
    if (root.mapped && panel.contentRevealed && !root.following) revealIn.restart()
    root.mapped = true
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })""",
                """    if (root.appsStale || root.apps.length === 0) root.rebuild()
    root.endSearch()
    root.pageIndex = 0
    root.zone = ""
    root.cursor = 0
    root.cursorShown = false
    root.menuEntry = null
    root.uninstallEntry = null
    root.now = Date.now()
    if (root.appGridView) root.appGridView.positionViewAtBeginning()
    revealOut.stop()
    root.opened = true
    if (root.mapped && panel.contentRevealed && !root.following) revealIn.restart()
    root.mapped = true
    Qt.callLater(function() {
      keyCatcher.forceActiveFocus()
      if (!root.opened) return
      if (root.appLibrary) root.appLibrary.refreshIcons()
      if (root.menu) root.menu.evaluateGuards()
      wallpaperProc.running = true
      opaqueProc.running = true
    })""",
            ),
            (
                "fix follow/followEnd/close state machine + landscape threshold",
                (
                    """  property bool following: false
  function follow(progress) {
    var p = Math.max(0, Math.min(1, progress))
    if (!root.following) {
      if (p <= 0) return
      root.following = true
      revealIn.stop()
      if (!root.opened) root.open()
    }
    revealOut.stop()
    if (panel.contentRevealed) root.reveal = p
  }
  function followEnd(keep) {
    if (!root.following) return
    root.following = false
    if (keep) { revealOut.stop(); revealIn.restart() }
    else root.close()
  }

  function close() {
    if (!root.opened) return
    root.opened = false
    root.menuEntry = null
    root.uninstallEntry = null
    if (root.searching) Qt.inputMethod.hide()
    revealIn.stop()
    revealOut.restart()
  }""",
                    """  property bool following: false
  function follow(progress) {
    var p = Math.max(0, Math.min(1, progress))
    if (!root.following) {
      if (p <= 0) return
      root.following = true
    }
    if (!root.opened) root.open()
    revealIn.stop()
    revealOut.stop()
    if (panel.contentRevealed) root.reveal = p
  }
  function followEnd(keep) {
    if (!root.following) return
    root.following = false
    if (keep) {
      if (!root.opened) root.open()
      revealOut.stop()
      revealIn.restart()
    } else {
      root.close()
    }
  }

  function close() {
    root.following = false
    if (!root.opened && !root.mapped) return
    root.opened = false
    root.menuEntry = null
    root.uninstallEntry = null
    if (root.searching) Qt.inputMethod.hide()
    revealIn.stop()
    if (root.reveal <= 0) root.mapped = false
    else revealOut.restart()
  }""",
                    """  property bool following: false
  property real followProgress: 0
  property double lastFollowMs: 0
  function follow(progress) {
    var p = Math.max(0, Math.min(1, progress))
    root.lastFollowMs = Date.now()
    if (!root.following) {
      if (p <= 0) return
      root.following = true
    }
    root.followProgress = p
    if (!root.opened) root.open()
    revealIn.stop()
    revealOut.stop()
    if (panel.contentRevealed) root.reveal = p
  }
  function followEnd(keep) {
    if (!root.following) return
    root.following = false
    var stay = keep || root.followProgress >= 0.12
    root.followProgress = 0
    if (stay) {
      root.lastFollowMs = Date.now()
      if (!root.opened) root.open()
      revealOut.stop()
      revealIn.restart()
    } else {
      root.close()
    }
  }

  function close() {
    root.following = false
    root.followProgress = 0
    if (!root.opened && !root.mapped) return
    root.opened = false
    root.menuEntry = null
    root.uninstallEntry = null
    if (root.searching) Qt.inputMethod.hide()
    revealIn.stop()
    if (root.reveal <= 0) root.mapped = false
    else revealOut.restart()
  }""",
                ),
                """  property bool following: false
  property real followProgress: 0
  property double lastFollowMs: 0
  function follow(progress) {
    var p = Math.max(0, Math.min(1, progress))
    root.lastFollowMs = Date.now()
    if (!root.following) {
      if (p <= 0) return
      root.following = true
    }
    root.followProgress = p
    if (!root.opened) root.open()
    revealIn.stop()
    revealOut.stop()
    if (panel.contentRevealed) root.reveal = p
  }
  function followEnd(keep) {
    if (!root.following) return
    root.following = false
    root.followProgress = 0
    if (keep) {
      root.lastFollowMs = Date.now()
      if (!root.opened) root.open()
      revealOut.stop()
      revealIn.restart()
    } else {
      root.close()
    }
  }

  function close() {
    root.following = false
    root.followProgress = 0
    if (!root.opened && !root.mapped) return
    root.opened = false
    root.menuEntry = null
    root.uninstallEntry = null
    if (root.searching) Qt.inputMethod.hide()
    revealIn.stop()
    if (root.reveal <= 0) root.mapped = false
    else revealOut.restart()
  }""",
            ),
            (
                "preserve followProgress on contentRevealed",
                """    onContentRevealedChanged: if (contentRevealed && root.opened) {
      root.reveal = 0
      // Under a finger the reveal is the finger's (follow()).
      if (!root.following) revealIn.restart()""",
                """    onContentRevealedChanged: if (contentRevealed && root.opened) {
      root.reveal = root.following ? root.followProgress : 0
      // Under a finger the reveal is the finger's (follow()).
      if (!root.following) revealIn.restart()""",
            ),
            (
                "snappy launcher revealIn duration",
                """  NumberAnimation {
    id: revealIn
    target: root
    property: "reveal"
    to: 1
    duration: root.gpu ? Style.duration(200) : 0
    easing.type: Easing.OutCubic
  }""",
                """  NumberAnimation {
    id: revealIn
    target: root
    property: "reveal"
    to: 1
    duration: root.gpu ? Style.duration(120) : 0
    easing.type: Easing.OutCubic
  }""",
            ),
            (
                "hide virtual keyboard when opening launcher",
                """    if (root.shell && root.shell.notificationCenter && root.shell.notificationCenter.opened) root.shell.notificationCenter.close()
    if (root.appsStale || root.apps.length === 0) root.rebuild()""",
                """    if (root.shell && root.shell.notificationCenter && root.shell.notificationCenter.opened) root.shell.notificationCenter.close()
    Quickshell.execDetached(["omarchy-keyboard", "hide"])
    if (root.appsStale || root.apps.length === 0) root.rebuild()""",
            ),
            (
                "async app tile icons",
                """      source: cell.app && root.appLibrary ? root.appLibrary.iconSource(cell.app.icon) : ""
      fillMode: Image.PreserveAspectFit
      asynchronous: false""",
                """      source: cell.app && root.appLibrary ? root.appLibrary.iconSource(cell.app.icon) : ""
      fillMode: Image.PreserveAspectFit
      asynchronous: true""",
            ),
        ],
    )

    # Patch menu BarWidget so tapping the top-left icon has a tablet-friendly touch target
    # and calls launcher.toggle() directly in-process (zero bash/socat fork latency)
    bar_widget = root / "usr/share/omarchy/shell/plugins/menu/BarWidget.qml"
    if bar_widget.exists():
        patch_file(
            bar_widget,
            [
                (
                    "tablet touch target width for menu bar button",
                    """  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar""",
                    """  BarIconButton {
    id: button
    anchors.fill: parent
    slotSize: 48
    bar: root.bar""",
                ),
                (
                    "direct in-process launcher toggle on bar icon tap",
                    '      else root.bar.run("omarchy-shell omarchy.dock apps")',
                    '      else if (root.bar.shell && root.bar.shell.launcher) root.bar.shell.launcher.toggle()\n      else root.bar.run("omarchy-shell omarchy.dock apps")',
                ),
            ],
        )

    # Skip useless hyprctl spawns in Style.qml when not running on Hyprland (e.g. labwc)
    style_qml = root / "usr/share/omarchy/shell/Commons/Style.qml"
    if style_qml.exists():
        patch_file(
            style_qml,
            [
                (
                    "skip hyprctl refresh outside Hyprland",
                    """  function refresh() {
    hyprctlProc.running = true
    gapsOutProc.running = true
    animationsProc.running = true
  }""",
                    """  function refresh() {
    if (!Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE")) return
    hyprctlProc.running = true
    gapsOutProc.running = true
    animationsProc.running = true
  }""",
                ),
            ],
        )

    # Patch fastfetch GPU label so About reports native libhybris Mali-G68 instead of hardcoded Zink
    ff_old = (
        '"text": "case ${WLR_RENDERER:-} in gles2) echo \'GPU: OpenGL ES through Zink on Vulkan\' ;; '
        'pixman) echo \'Software (pixman)\' ;; *) echo \'Unknown\' ;; esac",'
    )
    ff_new = (
        '"text": "case ${WLR_RENDERER:-} in gles2) [ \\"${GBM_BACKEND:-}\\" = hybris ] && '
        'echo \'Mali-G68 (libhybris OpenGL ES 3.2)\' || echo \'GPU: OpenGL ES through Zink on Vulkan\' ;; '
        'pixman) echo \'Software (pixman)\' ;; *) echo \'Unknown\' ;; esac",'
    )
    for rel in (
        "usr/share/omarchy/fastfetch/config.jsonc",
        "usr/share/omarchy/config/fastfetch/config.jsonc",
        "home/x400/.config/fastfetch/config.jsonc",
    ):
        p = root / rel
        if p.exists():
            patch_file(p, [("fastfetch GPU label for libhybris", ff_old, ff_new)])
    # Publish omarchy-lock-open runtime note so wlhost never hijacks gestures on the lock screen
    lock_qml = root / "usr/share/omarchy/shell/plugins/lock/Service.qml"
    if lock_qml.exists():
        patch_file(
            lock_qml,
            [
                (
                    "publish omarchy-lock-open runtime note while locked",
                    "  readonly property bool locked: lockRequested || sessionLock.locked || sessionLock.secure",
                    """  readonly property bool locked: lockRequested || sessionLock.locked || sessionLock.secure
  readonly property string lockNote: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/omarchy-lock-open"
  property bool lockNoteWritten: true
  function writeLockNote() {
    var want = root.locked
    if (lockNoteWriter.running || root.lockNoteWritten === want) return
    lockNoteWriter.writing = want
    lockNoteWriter.command = want ? ["touch", root.lockNote] : ["rm", "-f", root.lockNote]
    lockNoteWriter.running = true
  }
  Process {
    id: lockNoteWriter
    property bool writing: false
    Component.onCompleted: root.writeLockNote()
    onExited: { root.lockNoteWritten = writing; root.writeLockNote() }
  }
  onLockedChanged: writeLockNote()""",
                ),
            ],
        )

    # Swap bottom-edge swipe via wlhost (short -> Launcher, long -> Overview):
    # disable labwc's own bottomSwipeOverview so it doesn't race with wlhost.
    rc_old = """  <touch mouseEmulation="no"
    bottomSwipeCommand="omarchy-bottom-swipe"
    bottomSwipeOverview="yes"
    bottomSwipeFarCommand="omarchy-shell omarchy.dock openApps"
    bottomSwipeFarSocket="omarchy-launcher-follow.sock"
    bottomSwipeIgnoreNamespace="omarchy-notification-center,omarchy-control-center,omarchy-dock-apps" />"""
    rc_new = """  <touch mouseEmulation="no"
    bottomSwipeCommand=""
    bottomSwipeOverview="no"
    bottomSwipeIgnoreNamespace="omarchy-notification-center,omarchy-control-center,omarchy-dock-apps" />"""
    for rel in (
        "usr/share/omarchy/labwc-rc.xml",
        "home/x400/.config/labwc/rc.xml",
    ):
        p = root / rel
        if p.exists():
            patch_file(p, [("delegate bottom-edge swipe to wlhost (short->launcher, long->overview)", rc_old, rc_new)])

    # Enable Firefox WebRender GPU acceleration on Mali-G68 in distribution policies.json
    ff_pol = root / "usr/lib/firefox/distribution/policies.json"
    if ff_pol.exists():
        import json
        data = json.loads(ff_pol.read_text(encoding="utf-8"))
        prefs = data.setdefault("policies", {}).setdefault("Preferences", {})
        if prefs.get("gfx.webrender.all", {}).get("Value") is not True:
            prefs["gfx.webrender.all"] = {"Value": True, "Status": "default"}
            ff_pol.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
            print(f"patched {ff_pol}")
        else:
            print(f"already patched {ff_pol}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
