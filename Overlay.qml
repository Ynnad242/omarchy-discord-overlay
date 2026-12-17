import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Widgets

// Discord-style overlay with four widgets:
//  - Voice: who's in your voice channel (via discord_voice.py, which reads
//    Discord's local RPC). People light up while talking, faded otherwise.
//  - Stream: a live capture of a Go Live stream. When you leave the Discord
//    workspace while watching one, discord_a11y.py presses Discord's own
//    "Pop Out" button through the accessibility bus; the pop-out is tucked away
//    on a hidden special workspace in grid view, and every stream in it except
//    your own is cropped out and tiled: side by side, stacked, or auto
//    (1 → full, 2 → side by side, 3-4 → 2×2, …). Coming back to Discord closes that pop-out so the stream drops back
//    into Discord.
//  - Cameras: everyone's webcam, cropped out of the same hidden pop-out as the
//    streams and tiled the same way. Your own camera only if you ask for it.
//  - Controller: a live drawing of the connected gamepad (via controller.py),
//    PS5 or Xbox style depending on what's plugged in.
//
// Normal mode: click-through, widgets float on top of every workspace.
// Edit mode (Super+Tab): screen dims, widgets can be dragged, the stream
// resized from its corner grip, and either removed with ×. The ⚙ next to the
// hint opens settings: when to show the overlay (always / only while a game is
// running) and buttons to add removed widgets back.
// The overlay always steps aside while the main Discord window is on screen.
// Widgets on screen never overlap: dragging slides along whatever is in the
// way. Where you put a widget is its home; if another one appears or grows
// over it, the one with the lower priority steps to the nearest free spot for
// as long as it has to, then goes back home. The widget you last moved or
// resized has the highest priority; one you just added back, the lowest.
Item {
  id: root

  property bool opened: true
  property bool editing: false
  property bool settingsOpen: false

  // Title regex for the stream window. Empty = Discord's pop-out window
  // (initial title "Discord Popout").
  property string match: ""
  property bool hideSource: true
  readonly property string stashWorkspace: "special:discord-stream"

  // ── Persisted settings ──────────────────────────────────────────────────
  property string showMode: "always" // "always" | "gaming"
  property bool voiceEnabled: true
  property bool streamEnabled: true
  property bool autoPopout: true
  // Extra window classes (regex) to treat as games, on top of the built-ins.
  property string extraGameClasses: ""
  property real streamX: -1
  property real streamY: -1
  property real streamWidth: 480
  property string streamLayout: "auto" // "auto" | "side" | "stacked"
  readonly property var streamLayouts: [
    { id: "auto", label: "Auto grid" }, { id: "side", label: "Side by side" }, { id: "stacked", label: "Stacked" }
  ]
  property bool cameraEnabled: true
  property bool showOwnCamera: false
  property real cameraX: -1
  property real cameraY: -1
  property real cameraWidth: 320
  property string cameraLayout: "auto" // same choices as streamLayout
  property real voiceX: -1
  property real voiceY: -1
  property bool controllerEnabled: true
  property string controllerStyle: "auto" // "auto" | "playstation" | "xbox"
  property real controllerX: -1
  property real controllerY: -1
  property real controllerWidth: 280
  readonly property int minStreamWidth: 240
  readonly property int minCameraWidth: 160
  readonly property int minControllerWidth: 170

  // ── Live state ──────────────────────────────────────────────────────────
  property string voiceChannel: ""
  property var voiceMembers: []
  property var selfNames: [] // every name you show up as, to leave your stream out
  property var liveNames: [] // people in your voice channel who are streaming
  property var pad: ({ connected: false })
  // From discord_a11y.py
  property bool a11yDiscord: false
  property bool canPopout: false
  property var popoutGeom: null // { width, height, tile: { x, y, width, height } | null }
  property real lastPopoutPress: 0
  property real lastGridPress: 0
  // Address of the pop-out we opened ourselves; only that one gets closed
  // again when you return to Discord.
  property string autoPopoutAddress: ""

  function windowClass(t) {
    return (t.lastIpcObject && t.lastIpcObject.class) || ""
  }

  function isMainDiscord(t) {
    return /^discord$/i.test(windowClass(t)) && !isPopout(t) && !/updater/i.test(t.title)
  }

  // Discord usually opens a pop-out titled "Discord Popout", but sometimes it
  // already has the channel name ("General") when it maps. Then fall back to
  // the window the accessibility helper sees as the pop-out.
  function isPopout(t) {
    if (!/discord/i.test(windowClass(t)) || !t.lastIpcObject) return false
    if (t.lastIpcObject.initialTitle === "Discord Popout") return true
    const a11yTitle = root.popoutGeom ? (root.popoutGeom.title || "") : ""
    return a11yTitle !== "" && a11yTitle !== "Discord" && !/ - Discord$/.test(a11yTitle) && t.title === a11yTitle
  }

  readonly property var source: {
    const list = Hyprland.toplevels.values
    for (let i = 0; i < list.length; i++) {
      const t = list[i]
      if (!/discord/i.test(windowClass(t)) || !t.wayland) continue
      if (root.match !== "") {
        if (new RegExp(root.match, "i").test(t.title)) return t
      } else {
        // Only Discord's real pop-out; the main window briefly has other
        // titles while starting up, so title guessing isn't safe.
        if (isPopout(t)) return t
      }
    }
    return null
  }

  // First window that looks like a game: Steam games (steam_app_<id>),
  // Proton/Wine (*.exe), gamescope, native games like Skate 3, common
  // emulators, plus any user-supplied classes.
  readonly property var knownGames: /skate|rpcs3|pcsx2|dolphin-emu|ryujinx|yuzu|citra|cemu|retroarch|ppsspp|duckstation|minecraft/i
  readonly property var game: {
    const extra = root.extraGameClasses !== "" ? new RegExp(root.extraGameClasses, "i") : null
    const list = Hyprland.toplevels.values
    for (let i = 0; i < list.length; i++) {
      const t = list[i]
      const ipc = t.lastIpcObject || {}
      const classes = [ipc.class || "", ipc.initialClass || ""]
      for (const c of classes) {
        if (/^steam_app_\d+$|\.exe$|^gamescope$/i.test(c) || root.knownGames.test(c)
            || (extra && extra.test(c)))
          return t
      }
    }
    return null
  }

  // True while the main Discord window's workspace is on screen.
  readonly property bool discordOnScreen: {
    const list = Hyprland.toplevels.values
    const monitors = Hyprland.monitors.values
    for (let i = 0; i < list.length; i++) {
      const t = list[i]
      if (!isMainDiscord(t) || !t.workspace) continue
      for (let j = 0; j < monitors.length; j++)
        if (monitors[j].activeWorkspace === t.workspace) return true
    }
    return false
  }

  readonly property bool active: root.opened && !root.discordOnScreen && !root.jarvisOnScreen
    && (root.showMode === "always" || root.game !== null)

  // The Jarvis home screen (ynnad.jarvis) says when it is on screen by
  // writing 1 or 0 to this file; the overlay stays out of its way meanwhile.
  property bool jarvisOnScreen: false
  FileView {
    path: Quickshell.env("XDG_RUNTIME_DIR") + "/jarvis-onscreen"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.jarvisOnScreen = text().trim() === "1"
    onLoadFailed: root.jarvisOnScreen = false
  }
  readonly property bool hasStream: root.source !== null
  readonly property bool hasVoice: root.voiceChannel !== ""
  readonly property bool streamShown: root.streamEnabled
    && (root.editing || (root.active && root.hasStream && (!root.hasTileInfo || root.streamTiles.length > 0)))
  readonly property bool voiceShown: root.voiceEnabled
    && (root.editing || (root.active && root.hasVoice && root.voiceMembers.length > 0))
  readonly property bool cameraShown: root.cameraEnabled
    && (root.editing || (root.active && root.hasStream && root.cameraTiles.length > 0))
  readonly property bool controllerShown: root.controllerEnabled
    && (root.editing || (root.active && root.pad.connected === true))
  readonly property string controllerKind: root.controllerStyle !== "auto" ? root.controllerStyle
    : (root.pad.kind || "xbox")

  // Stream tiles to show: everyone's stream in the pop-out except yours. With
  // no accessibility info the whole pop-out window is one tile. If the pop-out
  // is seen but holds no stream tiles, nobody is streaming: show nothing.
  readonly property bool hasTileInfo: root.popoutGeom !== null && root.popoutGeom.width > 0
  readonly property var streamTiles: {
    if (!root.hasTileInfo) return []
    const mine = root.selfNames.map(n => n.toLowerCase())
    return (root.popoutGeom.tiles || []).filter(t => mine.indexOf(t.name.toLowerCase()) < 0)
  }
  readonly property var cameraTiles: {
    if (!root.hasTileInfo) return []
    const mine = root.showOwnCamera ? [] : root.selfNames.map(n => n.toLowerCase())
    return (root.popoutGeom.cameras || []).filter(t => mine.indexOf(t.name.toLowerCase()) < 0)
  }
  // The hidden pop-out feeds both the stream and the camera widget.
  readonly property bool popoutWanted: root.streamEnabled || root.cameraEnabled

  onSourceChanged: {
    if (root.source && Date.now() - root.lastPopoutPress < 5000) root.autoPopoutAddress = root.source.address
    stash()
  }
  onDiscordOnScreenChanged: root.discordOnScreen ? popIn() : (tryPopout(), stash())
  onActiveChanged: tryPopout()
  onCanPopoutChanged: tryPopout()
  onPopoutWantedChanged: root.popoutWanted ? (tryPopout(), stash()) : unstash()
  onEditingChanged: if (!root.editing) root.settingsOpen = false
  // Switched off from the bar icon: give the stream back to Discord. Closing
  // the pop-out only puts the stream back in the main window if that window
  // is on screen; otherwise Discord drops to a text channel and the stream is
  // gone, so then the pop-out is brought to you instead.
  onOpenedChanged: {
    if (root.opened || root.tearingDown) return
    if (root.discordOnScreen && root.source && root.source.address === root.autoPopoutAddress) popIn()
    else unstash()
  }

  // Plugin reloads (any file in the plugin changing) tear the overlay down.
  // Leave the pop-out alone then; the reloaded overlay picks it up again.
  property bool tearingDown: false
  Component.onDestruction: root.tearingDown = true
  property bool stateLoaded: false
  onAutoPopoutAddressChanged: if (root.stateLoaded) saveState()

  function dispatchWindow(fn, address, extra) {
    Hyprland.dispatch("hl.dsp.window." + fn + "({ window = \"address:0x" + address + "\"" + (extra ? ", " + extra : "") + " })")
  }

  function dispatchMove(address, workspace) {
    dispatchWindow("move", address, "workspace = \"" + workspace + "\", follow = false")
  }

  // Hide the pop-out on a special workspace. It's kept tiled there so it fills
  // the space and the stream is captured at a decent size.
  function stash() {
    if (!root.opened || !root.hideSource || !root.popoutWanted || !root.source || root.discordOnScreen) return
    dispatchMove(root.source.address, root.stashWorkspace)
    if (root.source.lastIpcObject && root.source.lastIpcObject.floating)
      dispatchWindow("float", root.source.address, "action = \"toggle\"")
  }

  // Bring the real pop-out back so it can be watched, closed or reused.
  function unstash() {
    if (!root.source || !Hyprland.focusedWorkspace) return
    dispatchMove(root.source.address, Hyprland.focusedWorkspace.name)
  }

  // Left Discord while in a call with streams or cameras: press Discord's Pop
  // Out button.
  function tryPopout() {
    if (!root.autoPopout || !root.popoutWanted || !root.active || root.hasStream || !root.canPopout) return
    if (Date.now() - root.lastPopoutPress < 5000) return
    root.lastPopoutPress = Date.now()
    a11yHelper.write("popout\n")
  }

  readonly property bool wantsGrid: root.popoutWanted && root.active && root.hasStream && root.hideSource

  // A focused (blown-up) stream only shows one person; switch the hidden
  // pop-out back to Discord's grid so every stream can be tiled.
  function ensureGrid() {
    if (!root.popoutGeom || !root.popoutGeom.focused || !root.wantsGrid) return
    if (!root.source.workspace || root.source.workspace.name !== root.stashWorkspace) return
    if (Date.now() - root.lastGridPress < 3000) return
    root.lastGridPress = Date.now()
    a11yHelper.write("grid\n")
  }
  // A pop-out that opens straight onto the hidden workspace is never laid
  // out: its stream tiles are 0 pixels tall. Resizing it (float at half
  // size, then back to tiled) makes Discord lay it out, even while hidden.
  // Floating alone isn't enough when the tiled pop-out already fills the
  // screen: it floats at the same size and Discord sees no resize.
  property real lastNudge: 0
  function ensureLaidOut() {
    if (!root.popoutGeom || !root.popoutGeom.collapsed || !root.source) return
    if (!root.source.workspace || root.source.workspace.name !== root.stashWorkspace) return
    if (Date.now() - root.lastNudge < 3000) return
    root.lastNudge = Date.now()
    const addr = root.source.address
    dispatchWindow("float", addr, "action = \"on\"")
    dispatchWindow("resize", addr, "x = " + Math.max(640, Math.round(win.width / 2))
                   + ", y = " + Math.max(360, Math.round(win.height / 2)))
    unfloat.address = addr
    unfloat.start()
  }
  Timer {
    id: unfloat
    property string address
    interval: 500
    onTriggered: root.dispatchWindow("float", address, "action = \"off\"")
  }
  Timer {
    interval: 2000
    repeat: true
    running: root.popoutGeom !== null && root.popoutGeom.collapsed === true
    onTriggered: root.ensureLaidOut()
  }
  onPopoutGeomChanged: { ensureGrid(); ensureLaidOut() }
  onWantsGridChanged: ensureGrid()

  // Back on Discord: close the pop-out we opened so the stream drops back
  // into the main window. Pop-outs you opened yourself are left alone.
  function popIn() {
    if (root.tearingDown || !root.source || root.source.address !== root.autoPopoutAddress) return
    dispatchWindow("close", root.source.address)
    root.autoPopoutAddress = ""
  }

  // Payload: {"action": "edit" | "show" | "hide" | "toggle" | "init"} plus
  // optional width/match/hideSource overrides. "show", "hide" and "toggle"
  // switch the overlay on or off and remember it; "init" (used at login) keeps
  // whatever was saved.
  function open(payloadJson) {
    let p = {}
    try { p = JSON.parse(payloadJson || "{}") } catch (e) {}
    if (p.width !== undefined) root.streamWidth = p.width
    if (p.match !== undefined) root.match = p.match
    if (p.hideSource !== undefined) root.hideSource = p.hideSource
    Hyprland.refreshToplevels()
    if (p.action === "edit") {
      root.opened = true
      root.editing = !root.editing
    } else if (p.action === "hide" || p.action === "show" || p.action === "toggle") {
      setEnabled(p.action === "toggle" ? !root.opened : p.action === "show")
    } else if (p.action !== "init") {
      root.opened = true
    }
    stash()
  }

  // omarchy-shell shell call ynnad.discord-stream debugState ""
  function debugState() {
    return JSON.stringify({
      opened: root.opened, active: root.active, discordOnScreen: root.discordOnScreen,
      showMode: root.showMode, game: root.game ? root.game.title : null,
      streamEnabled: root.streamEnabled, autoPopout: root.autoPopout,
      hasStream: root.hasStream, canPopout: root.canPopout, a11yDiscord: root.a11yDiscord,
      sinceLastPress: Date.now() - root.lastPopoutPress, autoPopoutAddress: root.autoPopoutAddress,
      popoutGeom: root.popoutGeom, selfNames: root.selfNames, liveNames: root.liveNames,
      streamTiles: root.streamTiles.map(t => t.name), cameraTiles: root.cameraTiles.map(t => t.name),
      cameraEnabled: root.cameraEnabled, pad: root.pad, priority: root.priority, displaced: root.displaced,
      layout: root.widgets().map(w => ({ key: w.key, x: w.item.x, y: w.item.y, w: w.item.width, h: w.item.height,
                                          homeX: w.item.homeX, homeY: w.item.homeY }))
    })
  }

  function close() { root.editing = false; root.opened = false }
  function toggle() { root.opened ? close() : open("{}") }

  function setEnabled(on) {
    root.editing = false
    root.opened = on
    saveState()
  }

  function saveState() {
    state.setText(JSON.stringify({
      enabled: root.opened,
      showMode: root.showMode,
      voiceEnabled: root.voiceEnabled,
      streamEnabled: root.streamEnabled,
      autoPopout: root.autoPopout,
      autoPopoutAddress: root.autoPopoutAddress,
      priority: root.priority,
      extraGameClasses: root.extraGameClasses,
      cameraEnabled: root.cameraEnabled,
      showOwnCamera: root.showOwnCamera,
      controllerEnabled: root.controllerEnabled,
      controllerStyle: root.controllerStyle,
      stream: { x: root.streamX, y: root.streamY, width: root.streamWidth, layout: root.streamLayout },
      voice: { x: root.voiceX, y: root.voiceY },
      camera: { x: root.cameraX, y: root.cameraY, width: root.cameraWidth, layout: root.cameraLayout },
      controller: { x: root.controllerX, y: root.controllerY, width: root.controllerWidth }
    }, null, 2))
  }

  FileView {
    id: state
    path: Quickshell.env("HOME") + "/.local/state/discord-stream-overlay.json"
    blockLoading: true
    printErrors: false
    Component.onCompleted: {
      try {
        const s = JSON.parse(state.text())
        if (s.showMode) root.showMode = s.showMode
        if (s.voiceEnabled !== undefined) root.voiceEnabled = s.voiceEnabled
        if (s.streamEnabled !== undefined) root.streamEnabled = s.streamEnabled
        if (s.autoPopout !== undefined) root.autoPopout = s.autoPopout
        if (s.autoPopoutAddress) root.autoPopoutAddress = s.autoPopoutAddress
        if (s.extraGameClasses) root.extraGameClasses = s.extraGameClasses
        if (Array.isArray(s.priority)) root.priority = s.priority
        if (s.cameraEnabled !== undefined) root.cameraEnabled = s.cameraEnabled
        if (s.showOwnCamera !== undefined) root.showOwnCamera = s.showOwnCamera
        if (s.camera) {
          if (s.camera.width) root.cameraWidth = s.camera.width
          if (s.camera.layout) root.cameraLayout = s.camera.layout
          if (s.camera.x !== undefined) root.cameraX = s.camera.x
          if (s.camera.y !== undefined) root.cameraY = s.camera.y
        }
        if (s.controllerEnabled !== undefined) root.controllerEnabled = s.controllerEnabled
        if (s.controllerStyle) root.controllerStyle = s.controllerStyle
        if (s.controller) {
          if (s.controller.width) root.controllerWidth = s.controller.width
          if (s.controller.x !== undefined) root.controllerX = s.controller.x
          if (s.controller.y !== undefined) root.controllerY = s.controller.y
        }
        if (s.stream) {
          if (s.stream.width) root.streamWidth = s.stream.width
          if (s.stream.layout) root.streamLayout = s.stream.layout
          if (s.stream.x !== undefined) root.streamX = s.stream.x
          if (s.stream.y !== undefined) root.streamY = s.stream.y
        }
        if (s.voice) {
          if (s.voice.x !== undefined) root.voiceX = s.voice.x
          if (s.voice.y !== undefined) root.voiceY = s.voice.y
        }
        if (s.enabled !== undefined) root.opened = s.enabled
      } catch (e) {}
      root.stateLoaded = true
    }
  }

  Process {
    id: voiceHelper
    command: ["python3", "-I", Qt.resolvedUrl("discord_voice.py").toString().replace(/^file:\/\//, "")]
    running: true
    stdout: SplitParser {
      onRead: line => {
        try {
          const msg = JSON.parse(line)
          root.voiceChannel = msg.connected ? (msg.channel || "") : ""
          root.voiceMembers = msg.connected ? (msg.members || []) : []
          if (msg.self) root.selfNames = msg.self
          // Share the voice state with other plugins (Jarvis) without a
          // second Discord connection. tmpfs, so nothing touches the disk.
          voiceShare.setText(line + "\n")
        } catch (e) {}
      }
    }
    onExited: restartHelper.start()
  }

  FileView {
    id: voiceShare
    path: Quickshell.env("XDG_RUNTIME_DIR") + "/discord-voice.json"
    atomicWrites: true
    printErrors: false
  }

  Timer {
    id: restartHelper
    interval: 5000
    onTriggered: voiceHelper.running = true
  }

  Process {
    id: a11yHelper
    command: ["python3", "-I", Qt.resolvedUrl("discord_a11y.py").toString().replace(/^file:\/\//, "")]
    running: true
    stdinEnabled: true
    stdout: SplitParser {
      onRead: line => {
        try {
          const msg = JSON.parse(line)
          root.a11yDiscord = msg.discord === true
          root.canPopout = msg.canPopout === true
          root.popoutGeom = msg.popout || null
          root.liveNames = msg.live || []
        } catch (e) {}
      }
    }
    onExited: restartA11y.start()
  }

  Timer {
    id: restartA11y
    interval: 5000
    onTriggered: a11yHelper.running = true
  }

  Process {
    id: padHelper
    command: ["python3", "-I", Qt.resolvedUrl("controller.py").toString().replace(/^file:\/\//, "")]
    running: true
    stdout: SplitParser {
      onRead: line => {
        try { root.pad = JSON.parse(line) } catch (e) {}
      }
    }
    onExited: restartPad.start()
  }

  Timer {
    id: restartPad
    interval: 5000
    onTriggered: padHelper.running = true
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (event.name === "openwindow" || event.name === "closewindow" || event.name === "windowtitlev2"
          || event.name === "movewindowv2")
        Hyprland.refreshToplevels()
    }
  }

  // ── Small building blocks ───────────────────────────────────────────────
  component CloseButton: Rectangle {
    signal clicked()
    width: 24; height: 24; radius: 12
    color: closeArea.containsMouse ? "#ED4245" : Qt.rgba(0, 0, 0, 0.75)
    Text { anchors.centerIn: parent; text: "×"; color: "white"; font.pixelSize: 18 }
    MouseArea {
      id: closeArea
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: parent.clicked()
    }
  }

  component Button: Rectangle {
    id: btn
    property string label
    property bool clickable: true
    property bool selected: false
    signal clicked()
    width: btnLabel.implicitWidth + 24; height: 32; radius: 8
    color: !btn.clickable ? "#3a3c43" : btn.selected ? "#5865F2"
      : btnArea.containsMouse ? "#4e5058" : "#41434a"
    Text {
      id: btnLabel
      anchors.centerIn: parent
      text: btn.label
      color: btn.clickable ? "white" : "#949ba4"
      font.pixelSize: 14
    }
    MouseArea {
      id: btnArea
      anchors.fill: parent
      hoverEnabled: true
      enabled: btn.clickable
      cursorShape: Qt.PointingHandCursor
      onClicked: btn.clicked()
    }
  }

  // A capture of the hidden pop-out with each tile in it cropped out (a
  // ShaderEffectSource per tile) and laid out in a grid sized to the count.
  // Used by both the stream and the camera widget; height follows the width.
  component TileWall: Item {
    id: wall
    property var tiles: []
    property string layout: "auto"
    property real srcW: 16
    property real srcH: 9
    property var captureSource: null
    readonly property alias sourceSize: wallView.sourceSize
    readonly property int count: Math.max(1, tiles.length)
    readonly property int cols: layout === "side" ? count : layout === "stacked" ? 1 : Math.ceil(Math.sqrt(count))
    readonly property int rows: Math.ceil(count / cols)
    readonly property real gap: 6
    readonly property real cellW: (width - (cols - 1) * gap) / cols
    readonly property real cellH: Math.round(cellW * (tiles.length ? tiles[0].height / tiles[0].width : 9 / 16))
    readonly property real captureScale: tiles.length ? cellW / tiles[0].width : 1
    height: rows * cellH + (rows - 1) * gap

    ScreencopyView {
      id: wallView
      width: wall.srcW * wall.captureScale
      height: wall.srcH * wall.captureScale
      captureSource: wall.captureSource
      live: true
      paintCursor: false
      visible: wall.tiles.length > 0
    }

    Repeater {
      model: wall.tiles
      delegate: ClippingRectangle {
        id: cell
        required property var modelData
        required property int index
        readonly property int row: Math.floor(index / wall.cols)
        // Centre a short last row (e.g. the third of three).
        readonly property int inRow: row === wall.rows - 1 ? wall.tiles.length - row * wall.cols : wall.cols
        x: (index % wall.cols) * (wall.cellW + wall.gap) + (wall.cols - inRow) * (wall.cellW + wall.gap) / 2
        y: row * (wall.cellH + wall.gap)
        width: wall.cellW
        height: wall.cellH
        radius: 10
        color: "#000000"

        ShaderEffectSource {
          anchors.fill: parent
          sourceItem: wallView
          hideSource: true
          live: true
          sourceRect: Qt.rect(cell.modelData.x * wall.captureScale, cell.modelData.y * wall.captureScale,
                              cell.modelData.width * wall.captureScale, cell.modelData.height * wall.captureScale)
        }

        Rectangle {
          visible: cell.modelData.name !== "" && wall.tiles.length > 1
          anchors { left: parent.left; bottom: parent.bottom; margins: 6 }
          width: tileName.implicitWidth + 12
          height: 20
          radius: 5
          color: Qt.rgba(0, 0, 0, 0.6)
          Text {
            id: tileName
            anchors.centerIn: parent
            text: cell.modelData.name
            color: "white"
            font.pixelSize: 12
          }
        }
      }
    }
  }

  // Edit-mode pill that cycles a widget's layout: auto grid → side by side → stacked.
  component LayoutPill: Rectangle {
    id: pill
    property string layout
    signal picked(string layout)
    visible: root.editing
    width: pillLabel.implicitWidth + 20
    height: 24
    radius: 12
    color: pillArea.containsMouse ? "#5865F2" : Qt.rgba(0, 0, 0, 0.75)
    Text {
      id: pillLabel
      anchors.centerIn: parent
      text: "▦ " + root.streamLayouts.find(l => l.id === pill.layout).label
      color: "white"
      font.pixelSize: 12
    }
    MouseArea {
      id: pillArea
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: {
        const ids = root.streamLayouts.map(l => l.id)
        pill.picked(ids[(ids.indexOf(pill.layout) + 1) % ids.length])
      }
    }
  }

  // ── Keeping widgets apart ───────────────────────────────────────────────
  readonly property int widgetGap: 10

  // Widgets on screen right now (all enabled ones while editing).
  function widgets() {
    return [
      { key: "stream", item: stream, on: root.streamShown, place: (x, y) => { root.streamX = x; root.streamY = y } },
      { key: "camera", item: camera, on: root.cameraShown, place: (x, y) => { root.cameraX = x; root.cameraY = y } },
      { key: "voice", item: voice, on: root.voiceShown, place: (x, y) => { root.voiceX = x; root.voiceY = y } },
      { key: "controller", item: controller, on: root.controllerShown, place: (x, y) => { root.controllerX = x; root.controllerY = y } }
    ].filter(w => w.on)
  }

  function rectOf(item, x, y) {
    return { x: x === undefined ? item.x : x, y: y === undefined ? item.y : y, w: item.width, h: item.height }
  }

  function touches(a, b) {
    const g = root.widgetGap
    return a.x < b.x + b.w + g && b.x < a.x + a.w + g && a.y < b.y + b.h + g && b.y < a.y + a.h + g
  }

  function isClear(r, others) { return others.every(o => !touches(r, o)) }

  function clampRect(r) {
    return { x: Math.max(0, Math.min(r.x, win.width - r.w)), y: Math.max(0, Math.min(r.y, win.height - r.h)), w: r.w, h: r.h }
  }

  // Nearest on-screen spot for r that keeps clear of every rect in others:
  // tries lining up beside, above or below each of them and the screen edges.
  function freeSpot(r, others) {
    if (isClear(r, others)) return r
    const g = root.widgetGap
    const xs = [r.x, 0, win.width - r.w], ys = [r.y, 0, win.height - r.h]
    for (const o of others) {
      xs.push(o.x - r.w - g, o.x + o.w + g, o.x)
      ys.push(o.y - r.h - g, o.y + o.h + g, o.y)
    }
    let best = null, bestDist = Infinity
    for (const x of xs) {
      for (const y of ys) {
        const c = clampRect({ x: x, y: y, w: r.w, h: r.h })
        if (!isClear(c, others)) continue
        const d = Math.hypot(c.x - r.x, c.y - r.y)
        if (d < bestDist) { best = c; bestDist = d }
      }
    }
    return best || r // screen too full: leave it be
  }

  // Dragging: go where the mouse says if that's clear, otherwise slide along
  // the one axis that still is.
  function dragTo(item, x, y) {
    const list = root.widgets()
    const me = list.find(w => w.item === item)
    if (!me) return
    if (root.displaced[me.key]) {
      const d = Object.assign({}, root.displaced)
      delete d[me.key]
      root.displaced = d
    }
    const others = list.filter(w => w !== me).map(w => rectOf(w.item))
    const stuck = !isClear(rectOf(item), others) // already overlapping: let it out
    for (const c of [[x, y], [x, item.y], [item.x, y]]) {
      if (stuck || isClear(rectOf(item, c[0], c[1]), others)) { me.place(c[0], c[1]); return }
    }
  }

  // Who keeps its home when two widgets want the same space: first in the
  // list wins. Saved, so it survives restarts.
  property var priority: ["voice", "controller", "camera", "stream"]
  // Where widgets were moved to make room: { key: { x, y } }. Never saved;
  // recomputed from the homes whenever anything changes.
  property var displaced: ({})

  function keyOf(item) {
    return item === stream ? "stream" : item === camera ? "camera" : item === voice ? "voice" : "controller"
  }

  // keep: widget the user just moved or resized, goes first; last: widget
  // just added back, goes last. Plain size changes (someone joined, started
  // their camera) don't change who goes first.
  function queueResolve(keep, last) {
    let order = root.priority.slice()
    if (keep) { const k = keyOf(keep); order = [k].concat(order.filter(o => o !== k)) }
    if (last) { const k = keyOf(last); order = order.filter(o => o !== k).concat([k]) }
    if (order.join() !== root.priority.join()) { root.priority = order; if (root.stateLoaded) root.saveState() }
    resolveTimer.restart()
  }

  function resolveOverlaps() {
    if (win.width <= 0 || win.height <= 0) return
    const rank = w => { const i = root.priority.indexOf(w.key); return i < 0 ? 99 : i }
    const list = root.widgets().sort((a, b) => rank(a) - rank(b))
    const placed = [], moved = {}
    for (const w of list) {
      const r = { x: w.item.homeX, y: w.item.homeY, w: w.item.width, h: w.item.height }
      const f = freeSpot(r, placed)
      if (f.x !== r.x || f.y !== r.y) moved[w.key] = { x: f.x, y: f.y }
      placed.push(f)
    }
    if (JSON.stringify(moved) !== JSON.stringify(root.displaced)) root.displaced = moved
  }
  // Anything shown or hidden: work the layout out again.
  readonly property string shownSet: [root.streamShown, root.cameraShown, root.voiceShown, root.controllerShown].join()
  onShownSetChanged: queueResolve(null, null)

  Timer {
    id: resolveTimer
    interval: 120
    onTriggered: root.resolveOverlaps()
  }

  // Drag-to-move handler; position is written back via onMoved.
  component MoveArea: MouseArea {
    required property Item target
    signal moved(real x, real y)
    anchors.fill: parent
    enabled: root.editing
    cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
    property point start
    property point origin
    onPressed: mouse => {
      start = mapToItem(null, mouse.x, mouse.y)
      origin = Qt.point(target.x, target.y)
      root.queueResolve(target, null)
    }
    onPositionChanged: mouse => {
      const p = mapToItem(null, mouse.x, mouse.y)
      moved(Math.max(0, Math.min(origin.x + p.x - start.x, win.width - target.width)),
            Math.max(0, Math.min(origin.y + p.y - start.y, win.height - target.height)))
    }
    onReleased: root.saveState()
  }

  // Bottom-right grip that drags a widget's width; height follows its content.
  component ResizeGrip: Rectangle {
    id: grip
    required property Item target
    signal pinned()
    signal resized(real width)
    visible: root.editing
    anchors { right: parent.right; bottom: parent.bottom }
    width: 18; height: 18
    color: "#5865F2"
    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.SizeFDiagCursor
      property real startX
      property real startWidth
      onPressed: mouse => {
        startX = mapToItem(null, mouse.x, mouse.y).x
        startWidth = grip.target.width
        grip.pinned()
      }
      onPositionChanged: mouse => {
        const dx = mapToItem(null, mouse.x, mouse.y).x - startX
        grip.resized(Math.min(startWidth + dx, win.width - grip.target.x))
      }
      onReleased: root.saveState()
    }
  }

  PanelWindow {
    id: win
    visible: root.editing || (root.active && (root.streamShown || root.cameraShown || root.voiceShown || root.controllerShown))
    screen: Quickshell.screens.find(s => Hyprland.focusedMonitor && s.name === Hyprland.focusedMonitor.name) || Quickshell.screens[0]
    color: "transparent"
    anchors { top: true; bottom: true; left: true; right: true }
    WlrLayershell.namespace: "discord-overlay"
    onWidthChanged: root.queueResolve(null, null)
    onHeightChanged: root.queueResolve(null, null)
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.editing ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore
    // Click-through unless editing.
    mask: Region { item: root.editing ? backdrop : noInput }

    Item { id: noInput; width: 0; height: 0 }

    Rectangle {
      id: backdrop
      anchors.fill: parent
      color: Qt.rgba(0, 0, 0, root.editing ? 0.55 : 0)
      Behavior on color { ColorAnimation { duration: 150 } }
      focus: root.editing
      Keys.onEscapePressed: root.settingsOpen ? root.settingsOpen = false : root.editing = false

      MouseArea {
        anchors.fill: parent
        enabled: root.editing
        onClicked: root.settingsOpen ? root.settingsOpen = false : root.editing = false
      }

      // Hint + settings gear
      Row {
        visible: root.editing
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 40
        spacing: 12

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: "Drag to move · drag the corner to resize · × to remove · Esc or Super+Tab when done"
          color: "white"
          font.pixelSize: 16
        }

        Rectangle {
          anchors.verticalCenter: parent.verticalCenter
          width: 36; height: 36; radius: 18
          color: root.settingsOpen ? "#5865F2" : gearArea.containsMouse ? "#4e5058" : Qt.rgba(0, 0, 0, 0.6)
          Text {
            anchors.centerIn: parent
            text: "" // nf-fa-cog
            font.family: "JetBrainsMono Nerd Font"
            font.pixelSize: 18
            color: "white"
          }
          MouseArea {
            id: gearArea
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.settingsOpen = !root.settingsOpen
          }
        }
      }
    }

    // ── Voice ─────────────────────────────────────────────────────────────
    Rectangle {
      id: voice
      onWidthChanged: root.queueResolve(null, null)
      onHeightChanged: root.queueResolve(null, null)
      visible: root.voiceShown
      readonly property real homeX: root.voiceX >= 0 ? Math.min(root.voiceX, win.width - width) : 20
      readonly property real homeY: root.voiceY >= 0 ? Math.min(root.voiceY, win.height - height) : 20
      onHomeXChanged: root.queueResolve(null, null)
      onHomeYChanged: root.queueResolve(null, null)
      x: root.displaced.voice ? root.displaced.voice.x : homeX
      y: root.displaced.voice ? root.displaced.voice.y : homeY
      width: Math.max(voiceList.width, placeholder.visible ? placeholder.implicitWidth : 0) + 16
      height: (placeholder.visible ? placeholder.implicitHeight : voiceList.height) + 16
      radius: 10
      color: root.editing ? Qt.rgba(0, 0, 0, 0.5) : "transparent"
      border.width: root.editing ? 2 : 0
      border.color: "#5865F2"

      MoveArea {
        target: voice
        onMoved: (x, y) => root.dragTo(voice, x, y)
      }

      Text {
        id: placeholder
        visible: root.voiceMembers.length === 0
        x: 8; y: 8
        text: "Voice list · not in a voice channel"
        color: "#b5bac1"
        font.pixelSize: 14
      }

      Column {
        id: voiceList
        x: 8; y: 8
        spacing: 6

        Repeater {
          model: root.voiceMembers
          delegate: Row {
            required property var modelData
            spacing: 8
            opacity: modelData.speaking || root.editing ? 1.0 : 0.35
            Behavior on opacity { NumberAnimation { duration: 120 } }

            Rectangle {
              width: 36; height: 36; radius: 18
              color: modelData.speaking ? "#23A55A" : "transparent"
              ClippingRectangle {
                anchors.centerIn: parent
                width: 32; height: 32; radius: 16
                color: "#313338"
                Image {
                  anchors.fill: parent
                  source: modelData.avatar
                  sourceSize: Qt.size(64, 64)
                  asynchronous: true
                  cache: true
                }
              }
            }

            Rectangle {
              anchors.verticalCenter: parent.verticalCenter
              width: nameRow.implicitWidth + 16
              height: 24
              radius: 6
              color: Qt.rgba(0, 0, 0, 0.7)
              Row {
                id: nameRow
                anchors.centerIn: parent
                spacing: 6
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: modelData.name
                  color: "white"
                  font.pixelSize: 14
                  font.bold: modelData.speaking
                }
                // Muted and deafened each show their own icon, side by side.
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  visible: !!modelData.muted
                  text: "󰍭" // nf-md-microphone_off
                  font.family: "JetBrainsMono Nerd Font"
                  font.pixelSize: 15
                  color: "#ED4245"
                }
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  visible: !!modelData.deafened
                  text: "󰟎" // nf-md-headphones_off
                  font.family: "JetBrainsMono Nerd Font"
                  font.pixelSize: 15
                  color: "#ED4245"
                }
                // Discord's red LIVE pill while they're streaming.
                Rectangle {
                  anchors.verticalCenter: parent.verticalCenter
                  // Discord's sidebar adds the status to the name while
                  // muted or deafened ("alice, Muted"), so match the prefix.
                  visible: root.liveNames.some(n => {
                    const live = n.toLowerCase(), name = modelData.name.toLowerCase()
                    return live === name || live.startsWith(name + ", ")
                  })
                  width: liveText.implicitWidth + 8
                  height: 16
                  radius: 4
                  color: "#ED4245"
                  Text {
                    id: liveText
                    anchors.centerIn: parent
                    text: "LIVE"
                    color: "white"
                    font.pixelSize: 11
                    font.bold: true
                  }
                }
              }
            }
          }
        }
      }

      CloseButton {
        visible: root.editing
        anchors { top: parent.top; right: parent.right; margins: -10 }
        onClicked: { root.voiceEnabled = false; root.saveState() }
      }
    }

    // ── Stream ────────────────────────────────────────────────────────────
    // One capture of the hidden pop-out; each stream tile in it is cropped out
    // and laid out in a grid sized to the count.
    Item {
      id: stream
      onWidthChanged: root.queueResolve(null, null)
      onHeightChanged: root.queueResolve(null, null)
      visible: root.streamShown
      readonly property real homeX: root.streamX >= 0 ? Math.min(root.streamX, win.width - width) : win.width - width - 20
      readonly property real homeY: root.streamY >= 0 ? Math.min(root.streamY, win.height - height) : 20
      onHomeXChanged: root.queueResolve(null, null)
      onHomeYChanged: root.queueResolve(null, null)
      x: root.displaced.stream ? root.displaced.stream.x : homeX
      y: root.displaced.stream ? root.displaced.stream.y : homeY
      width: root.streamWidth
      height: streamWall.height

      // With no accessibility info the whole pop-out window is one tile.
      readonly property real srcW: root.hasTileInfo ? root.popoutGeom.width : (streamWall.sourceSize.width || 16)
      readonly property real srcH: root.hasTileInfo ? root.popoutGeom.height : (streamWall.sourceSize.height || 9)
      readonly property var tiles: root.hasTileInfo ? root.streamTiles
        : root.hasStream ? [{ name: "", x: 0, y: 0, width: srcW, height: srcH }] : []

      TileWall {
        id: streamWall
        width: parent.width
        tiles: stream.tiles
        layout: root.streamLayout
        srcW: stream.srcW
        srcH: stream.srcH
        captureSource: root.streamShown && root.hasStream ? root.source.wayland : null
      }

      // Keep nudging a focused pop-out back to the grid in case a press is lost.
      Timer {
        interval: 3000
        repeat: true
        running: root.wantsGrid && root.popoutGeom !== null && root.popoutGeom.focused === true
        onTriggered: root.ensureGrid()
      }

      Rectangle {
        visible: stream.tiles.length === 0
        anchors.fill: parent
        radius: 10
        color: "#000000"
        Text {
          anchors.centerIn: parent
          width: parent.width - 32
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: root.hasStream
            ? "Streams · only your own stream is open"
            : root.autoPopout
              ? "Streams · watch streams in Discord, then leave the Discord workspace"
              : "Streams · click Pop Out on a stream in Discord and it shows here"
          color: "#b5bac1"
          font.pixelSize: 14
        }
      }

      Rectangle {
        anchors.fill: parent
        radius: 10
        color: "transparent"
        border.width: root.editing ? 2 : 0
        border.color: "#5865F2"
      }

      MoveArea {
        target: stream
        onMoved: (x, y) => root.dragTo(stream, x, y)
      }

      CloseButton {
        visible: root.editing
        anchors { top: parent.top; right: parent.right; margins: 8 }
        onClicked: { root.streamEnabled = false; root.saveState() }
      }

      LayoutPill {
        anchors { top: parent.top; left: parent.left; margins: 8 }
        layout: root.streamLayout
        onPicked: l => { root.streamLayout = l; root.saveState() }
      }

      ResizeGrip {
        target: stream
        onPinned: { root.streamX = stream.x; root.streamY = stream.y; root.queueResolve(stream, null) }
        onResized: w => root.streamWidth = Math.max(root.minStreamWidth, w)
      }
    }

    // ── Cameras ───────────────────────────────────────────────────────────
    // Same hidden pop-out as the streams; the tiles with a camera on.
    Item {
      id: camera
      onWidthChanged: root.queueResolve(null, null)
      onHeightChanged: root.queueResolve(null, null)
      visible: root.cameraShown
      readonly property real homeX: root.cameraX >= 0 ? Math.min(root.cameraX, win.width - width) : win.width - width - 20
      readonly property real homeY: root.cameraY >= 0 ? Math.min(root.cameraY, win.height - height) : win.height - height - 20
      onHomeXChanged: root.queueResolve(null, null)
      onHomeYChanged: root.queueResolve(null, null)
      x: root.displaced.camera ? root.displaced.camera.x : homeX
      y: root.displaced.camera ? root.displaced.camera.y : homeY
      width: root.cameraWidth
      height: camWall.height

      TileWall {
        id: camWall
        width: parent.width
        tiles: root.cameraTiles
        layout: root.cameraLayout
        srcW: root.hasTileInfo ? root.popoutGeom.width : 16
        srcH: root.hasTileInfo ? root.popoutGeom.height : 9
        captureSource: root.cameraShown && root.hasStream && root.cameraTiles.length > 0 ? root.source.wayland : null
      }

      Rectangle {
        visible: root.cameraTiles.length === 0
        anchors.fill: parent
        radius: 10
        color: "#000000"
        Text {
          anchors.centerIn: parent
          width: parent.width - 32
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: "Cameras · turn up when someone in your call has theirs on"
          color: "#b5bac1"
          font.pixelSize: 14
        }
      }

      Rectangle {
        anchors.fill: parent
        radius: 10
        color: "transparent"
        border.width: root.editing ? 2 : 0
        border.color: "#5865F2"
      }

      MoveArea {
        target: camera
        onMoved: (x, y) => root.dragTo(camera, x, y)
      }

      CloseButton {
        visible: root.editing
        anchors { top: parent.top; right: parent.right; margins: 8 }
        onClicked: { root.cameraEnabled = false; root.saveState() }
      }

      LayoutPill {
        anchors { top: parent.top; left: parent.left; margins: 8 }
        layout: root.cameraLayout
        onPicked: l => { root.cameraLayout = l; root.saveState() }
      }

      ResizeGrip {
        target: camera
        onPinned: { root.cameraX = camera.x; root.cameraY = camera.y; root.queueResolve(camera, null) }
        onResized: w => root.cameraWidth = Math.max(root.minCameraWidth, w)
      }
    }

    // ── Controller ────────────────────────────────────────────────────────
    Rectangle {
      id: controller
      onWidthChanged: root.queueResolve(null, null)
      onHeightChanged: root.queueResolve(null, null)
      visible: root.controllerShown
      readonly property real homeX: root.controllerX >= 0 ? Math.min(root.controllerX, win.width - width) : 20
      readonly property real homeY: root.controllerY >= 0 ? Math.min(root.controllerY, win.height - height) : win.height - height - 20
      onHomeXChanged: root.queueResolve(null, null)
      onHomeYChanged: root.queueResolve(null, null)
      x: root.displaced.controller ? root.displaced.controller.x : homeX
      y: root.displaced.controller ? root.displaced.controller.y : homeY
      width: root.controllerWidth
      height: padView.height + (padNote.visible ? padNote.implicitHeight + 6 : 0)
      radius: 10
      color: root.editing ? Qt.rgba(0, 0, 0, 0.5) : "transparent"
      border.width: root.editing ? 2 : 0
      border.color: "#5865F2"

      ControllerView {
        id: padView
        width: parent.width
        kind: root.controllerKind
        connected: root.pad.connected === true
        buttons: root.pad.buttons || ({})
        axes: root.pad.axes || ({})
      }

      Text {
        id: padNote
        visible: root.editing
        anchors { top: padView.bottom; topMargin: 6; horizontalCenter: parent.horizontalCenter }
        text: root.pad.connected ? root.pad.name : "Controller · none connected"
        color: "#b5bac1"
        font.pixelSize: 12
        elide: Text.ElideRight
        width: Math.min(implicitWidth, parent.width - 16)
      }

      MoveArea {
        target: controller
        onMoved: (x, y) => root.dragTo(controller, x, y)
      }

      CloseButton {
        visible: root.editing
        anchors { top: parent.top; right: parent.right; margins: -10 }
        onClicked: { root.controllerEnabled = false; root.saveState() }
      }

      ResizeGrip {
        target: controller
        onPinned: { root.controllerX = controller.x; root.controllerY = controller.y; root.queueResolve(controller, null) }
        onResized: w => root.controllerWidth = Math.max(root.minControllerWidth, w)
      }
    }

    // ── Settings ──────────────────────────────────────────────────────────
    Rectangle {
      id: settings
      visible: root.editing && root.settingsOpen
      anchors.horizontalCenter: parent.horizontalCenter
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 96
      width: 460
      height: settingsCol.implicitHeight + 40
      radius: 12
      color: "#2b2d31"
      border.width: 1
      border.color: "#3f4147"

      // Swallow clicks so they don't close edit mode.
      MouseArea { anchors.fill: parent }

      Column {
        id: settingsCol
        x: 20; y: 20
        width: parent.width - 40
        spacing: 14

        Text { text: "Overlay settings"; color: "white"; font.pixelSize: 18; font.bold: true }

        Text { text: "Show the overlay"; color: "#b5bac1"; font.pixelSize: 13 }
        Row {
          spacing: 8
          Button {
            label: "All the time"
            selected: root.showMode === "always"
            onClicked: { root.showMode = "always"; root.saveState() }
          }
          Button {
            label: "Only while gaming"
            selected: root.showMode === "gaming"
            onClicked: { root.showMode = "gaming"; root.saveState() }
          }
        }
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          color: "#949ba4"
          font.pixelSize: 12
          text: (root.game
            ? "Game detected: " + (root.game.title || root.windowClass(root.game))
            : "No game detected right now")
            + ". Always hidden while the main Discord window is on screen."
        }

        Rectangle { width: parent.width; height: 1; color: "#3f4147" }

        Text { text: "Streams"; color: "#b5bac1"; font.pixelSize: 13 }
        Row {
          spacing: 8
          Button {
            label: "Pop out automatically"
            selected: root.autoPopout
            onClicked: { root.autoPopout = true; root.saveState() }
          }
          Button {
            label: "Only when I pop out"
            selected: !root.autoPopout
            onClicked: { root.autoPopout = false; root.saveState() }
          }
        }
        Text {
          width: parent.width
          wrapMode: Text.WordWrap
          color: "#949ba4"
          font.pixelSize: 12
          text: !root.a11yDiscord
            ? "Discord isn't exposing its accessibility info, so automatic pop-out can't work. Start Discord with ACCESSIBILITY_ENABLED=1 and --force-renderer-accessibility. (Discord drops the flag when it relaunches itself after an update.)"
            : "When you leave the Discord workspace while watching streams, they pop out into the overlay (everyone's but yours, tiled to fit), and go back into Discord when you return."
        }
        Button {
          visible: !root.a11yDiscord
          label: "Restart Discord with accessibility"
          onClicked: Quickshell.execDetached(["bash", "-c",
            "pkill -x Discord; for i in $(seq 20); do pgrep -x Discord >/dev/null || break; sleep 0.5; done; "
            + "ACCESSIBILITY_ENABLED=1 setsid discord --force-renderer-accessibility >/dev/null 2>&1 &"])
        }

        Text { text: "Stream layout"; color: "#b5bac1"; font.pixelSize: 13 }
        Row {
          spacing: 8
          Repeater {
            model: root.streamLayouts
            delegate: Button {
              required property var modelData
              label: modelData.label
              selected: root.streamLayout === modelData.id
              onClicked: { root.streamLayout = modelData.id; root.saveState() }
            }
          }
        }

        Rectangle { width: parent.width; height: 1; color: "#3f4147" }

        Text { text: "Cameras"; color: "#b5bac1"; font.pixelSize: 13 }
        Row {
          spacing: 8
          Button {
            label: "Everyone else's"
            selected: !root.showOwnCamera
            onClicked: { root.showOwnCamera = false; root.saveState() }
          }
          Button {
            label: "Include mine"
            selected: root.showOwnCamera
            onClicked: { root.showOwnCamera = true; root.saveState() }
          }
        }

        Rectangle { width: parent.width; height: 1; color: "#3f4147" }

        Text { text: "Controller style"; color: "#b5bac1"; font.pixelSize: 13 }
        Row {
          spacing: 8
          Repeater {
            model: [
              { id: "auto", label: "Match controller" },
              { id: "playstation", label: "PS5" },
              { id: "xbox", label: "Xbox" }
            ]
            delegate: Button {
              required property var modelData
              label: modelData.label
              selected: root.controllerStyle === modelData.id
              onClicked: { root.controllerStyle = modelData.id; root.saveState() }
            }
          }
        }

        Rectangle { width: parent.width; height: 1; color: "#3f4147" }

        Text { text: "Widgets"; color: "#b5bac1"; font.pixelSize: 13 }

        Repeater {
          model: [
            { name: "Voice list", enabled: root.voiceEnabled,
              note: root.hasVoice ? "In " + root.voiceChannel : "Not in a voice channel",
              add: () => { root.voiceEnabled = true; root.saveState(); root.queueResolve(null, voice) } },
            { name: "Streams", enabled: root.streamEnabled,
              note: !root.hasStream ? "Pop out a stream in Discord to show it"
                : root.streamTiles.length === 1 ? "Showing 1 stream"
                : "Showing " + root.streamTiles.length + " streams",
              add: () => { root.streamEnabled = true; root.saveState(); root.queueResolve(null, stream) } },
            { name: "Cameras", enabled: root.cameraEnabled,
              note: root.cameraTiles.length === 0 ? "Nobody's camera is on"
                : root.cameraTiles.length === 1 ? "Showing 1 camera"
                : "Showing " + root.cameraTiles.length + " cameras",
              add: () => { root.cameraEnabled = true; root.saveState(); root.queueResolve(null, camera) } },
            { name: "Controller", enabled: root.controllerEnabled,
              note: root.pad.connected ? root.pad.name : "No controller connected",
              add: () => { root.controllerEnabled = true; root.saveState(); root.queueResolve(null, controller) } }
          ]
          delegate: Item {
            required property var modelData
            width: settingsCol.width
            height: 36
            Column {
              anchors.verticalCenter: parent.verticalCenter
              Text { text: modelData.name; color: "white"; font.pixelSize: 14 }
              Text { text: modelData.note; color: "#949ba4"; font.pixelSize: 12 }
            }
            Button {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              label: modelData.enabled ? "✓ On screen" : "Add"
              clickable: !modelData.enabled
              selected: !modelData.enabled
              onClicked: modelData.add()
            }
          }
        }
      }
    }
  }
}
