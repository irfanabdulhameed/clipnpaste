import AppKit
import Carbon
import SwiftUI
import ClipnpasteCore

/// Owns the panel: built once at launch, then only ordered in and out. Routes every key and
/// click itself (the views only draw), and runs the paste path.
@MainActor
final class PanelController {
    static let clipLimit = 200
    private static let toastText = "Copied. Press ⌘V to paste."
    /// Older clips page into history this many at a time.
    static var historyPage: Int { DebugFlags.historyPage ?? 200 }

    let store: any ClipStore
    let watcher: any ClipboardWatcher
    /// The window. Replaced by a fresh one when macOS won't show it on the Space in front (`showOnActiveSpace`).
    private(set) var panel = ClipPanel()
    let root = PanelRootView()
    let model: PanelModel
    let surface: GlassSurface
    let content: PanelContentView
    let board: Board
    let toast = Toast()
    /// The preview modal (the eye button or Space). See PreviewController.swift.
    private(set) lazy var preview = PreviewController(controller: self)
    private var storeToken: UUID?
    private var clickMonitor: Any?
    private var moveMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    var stale = true
    var screen: NSScreen?
    /// The app that was in front when the panel opened; the paste goes there.
    private var previousApp: NSRunningApplication?
    var press: Press?
    private var markTokens: [UUID: UUID] = [:]
    private var saveTokens: [UUID: UUID] = [:]
    /// Downloads; the self-test saves into a temporary folder instead.
    var saveFolder: URL? = ImageSaver.downloads

    // Height, mode and gestures (see PanelController+Height.swift and CardDrag.swift).
    var rows = 1
    var strip: Strip = .full
    private(set) lazy var glass = GlassMotion(controller: self)
    var pill: PillDrag?
    var pillHovered = false
    /// The History button is held; true while the pointer is still on it.
    var historyPress: Bool?
    var history = HistoryState()
    var drag: CardDrag?
    let dragSource = DragSource()
    /// `--self-test`: records a paste instead of making one, so the clipboard is never touched.
    var pasteInterceptor: ((UUID) -> Void)?
    /// `--self-test`: records a copy instead of writing the clipboard.
    var copyInterceptor: ((UUID) -> Void)?
    /// `--self-test`: an intercepted paste still runs the exit, as a real one does.
    var interceptedPasteCloses = false
    /// ⌘, in the panel: it closes, and Settings opens.
    var onOpenSettings: (() -> Void)?
    /// Every setting, read live (Settings › Panel and Motion).
    let prefs = Preferences.app

    /// Closed, opening, open or closing (see PanelMotion.swift).
    var phase: PanelPhase = .closed {
        didSet { if phase != oldValue, phase == .opening || phase == .closing { watchTransition() } }
    }
    /// Counts phase changes, so a watchdog that fires late knows the transition it was set for is over.
    private var transitionToken = 0
    /// Opening or open: the panel takes keys and clicks. A closing panel is still on screen.
    var isOpen: Bool { phase == .opening || phase == .open }
    /// When the last paste was picked; an update waits a moment after it so the ⌘V lands first.
    var lastPasteAt: CFTimeInterval = 0
    /// Closed and still, no drag, no paste in the last 3 s: an update may replace the app now.
    var isIdleForUpdate: Bool { phase == .closed && drag == nil && CACurrentMediaTime() - lastPasteAt > 3 }
    private(set) lazy var rise = RiseMotion(controller: self)

    struct Press {
        let id: UUID
        let button: CardButton?
        let start: NSPoint
        var moved = false
    }

    enum Hit {
        case outside, panel, pill, history
        case card(UUID)
        case button(UUID, CardButton)
    }

    /// Full height, the 40 pt strip, or slid out of sight while a card is dragged out (Settings › Motion).
    enum Strip { case full, strip, slid }

    /// The menu's "Use classic blur": the Glass setting's classic blur, or Liquid Glass.
    var useClassicBlur: Bool {
        get { prefs.glass == .classic }
        set { prefs.glass = newValue ? .classic : .liquid }
    }

    /// `--self-test`: runs the panel on a given surface without touching the saved setting.
    var materialOverride: GlassSurface.Material?

    var material: GlassSurface.Material {
        if let m = materialOverride { return m }
        switch prefs.glass {
        case .liquid: return .glass
        case .classic: return model.theme.reduceTransparency ? .opaque : .classic
        case .solid: return .opaque
        }
    }

    init(store: any ClipStore, watcher: any ClipboardWatcher) {
        self.store = store
        self.watcher = watcher
        let model = PanelModel()
        self.model = model
        content = PanelContentView(model: model)
        board = Board(model: model, content: content)
        surface = GlassSurface(content: content, cornerRadius: PanelGeometry.radius, material: .glass)

        root.wantsLayer = true
        root.addSubview(surface)
        setUpPanel()
        root.onMouseMoved = { [unowned self] p in
            self.hover(at: p)
            self.updatePassThrough(self.panel.convertPoint(toScreen: p))
        }
        root.onMouseExited = { [unowned self] in self.hover(at: nil) }
        board.onScroll = { [unowned self] in
            self.refreshHover()
            self.historyScrolled()
        }
        model.onOpenSettings = { [unowned self] in
            let pasteboard = !self.model.needsAccessibility && self.model.needsPasteboardAccess
            self.close()
            if pasteboard { Self.openPasteboardSettings() } else { Paster.openAccessibilitySettings() }
        }
        dragSource.controller = self
        storeToken = store.addObserver { [weak self] _ in self?.storeChanged() }

        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshDisplayOptions() } })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } })
        // After sleep the display link may be dead; a fresh one is made before anything moves.
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } })
        }
        // Settings apply at once, open or closed.
        prefs.observe { [weak self] key in
            guard let self else { return }
            switch key {
            case .glass, .cardButtons: refreshDisplayOptions()
            case .panelRows: applyRowsSetting()
            default: break
            }
        }

        // One layout pass now, off screen, so the first open has nothing to build.
        applyDisplayOptions()
        layout(on: mouseScreen())
        rows = savedRows()
        model.mode = rows > 1 ? .grid : .row
        reload(.instant)
        glass.h.set(targetHeight)
        MotionClock.shared.flush()
        root.layoutSubtreeIfNeeded()
        warmUp()
    }

    /// Shows the window once at zero alpha and takes it away again, with the visible cards built,
    /// so the first open after launch costs what every later one does.
    private func warmUp() {
        board.updateCells()
        MotionClock.shared.flush()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    // MARK: Open and close

    func toggle() {
        trace("shortcut pressed: \(phase), visible \(panel.isVisible), key \(panel.isKeyWindow), pointer \(Self.point(NSEvent.mouseLocation)), front \(Self.appName(NSWorkspace.shared.frontmostApplication))")
        recoverIfStuck()
        isOpen ? close(because: "shortcut") : open()
    }

    func open() {
        recoverIfStuck()
        if phase == .closing {
            trace("re-aimed mid-exit")
            MotionClock.shared.use(screen: screen)
            return reopenMidExit()
        }
        guard phase == .closed else { return }
        let started = CACurrentMediaTime()
        Diagnostics.shared.triggered()
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        var marks: [(String, Double)] = []
        func mark(_ n: String) { if DebugFlags.logGeometry { marks.append((n, (CACurrentMediaTime() - started) * 1000)) } }
        (watcher as? PasteboardWatcher)?.checkNow()
        mark("watcher")
        layout(on: mouseScreen())
        mark("layout")
        applyDisplayOptions()
        mark("display options")
        model.now = Date()
        model.marks = [:]
        markTokens = [:]
        rows = savedRows()
        strip = .full
        model.mode = rows > 1 ? .grid : .row
        reload(.instant)
        mark("reload")
        model.selectedID = model.clips.first?.id
        model.focus = .card
        model.needsAccessibility = !Paster.canPost
        model.needsPasteboardAccess = Self.pasteboardAsks
        glass.h.set(targetHeight)
        glass.fade.set(1)
        glass.shift.set(0)
        board.scroll(to: .zero, instant: true)
        fitWindow()
        updateChrome()
        MotionClock.shared.use(screen: screen)
        // The from-state is drawn before the window shows, so its first frame starts the rise.
        startRise()
        MotionClock.shared.flush()
        mark("cards placed")

        phase = .opening
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        showOnActiveSpace()
        Diagnostics.shared.orderedFront(on: screen)
        takeInput()
        refreshHover()
        updatePassThrough()
        mark("ordered front")
        openedAt = CACurrentMediaTime()
        trace("opened on \(Self.screenName(screen)) \(Self.rect(screen?.frame ?? .zero)), window \(Self.rect(panel.frame)), on active space \(panel.isOnActiveSpace), key \(panel.isKeyWindow), front \(Self.appName(previousApp))")
        checkShown()
        if DebugFlags.demoStates { applyDemoStates() }
        logOpen(ms: (CACurrentMediaTime() - started) * 1000)
        if DebugFlags.logGeometry { debugLog("open steps: " + marks.map { "\($0.0) \(String(format: "%.1f", $0.1))" }.joined(separator: ", ")) }
    }

    // MARK: The window

    /// Wires the window: the content, the event router and closing when it loses the keyboard.
    private func setUpPanel() {
        panel.testDriven = DebugFlags.drivesPanel
        panel.ignoresMouseEvents = false
        panel.contentView = root
        panel.router = { [unowned self] in self.route($0) }
        panel.onResignKey = { [unowned self] in
            // A drag into another app may take the keyboard; the panel stays for the next drag.
            // The preview modal takes the keyboard while it is open; the panel stays behind it.
            if self.drag == nil, !self.preview.holdsPanel, !DebugFlags.drivesPanel {
                self.close(because: "lost the keyboard to \(self.keyHolder)")
            }
        }
    }

    /// Over a full-screen app, macOS can put the long-lived window on that display's desktop Space
    /// behind it instead of the full-screen Space in front: ordered in and holding the keyboard,
    /// yet out of sight, so the shortcut seemed to do nothing and the next press closed it. A
    /// window made fresh lands on the Space in front, so after asking once more, the window is
    /// replaced (the content moves across) and shown again.
    private func showOnActiveSpace() {
        guard !panel.isOnActiveSpace, !DebugFlags.drivesPanel else { return }
        trace("not on the Space in front; ordering it in again")
        let behavior = panel.collectionBehavior
        panel.orderOut(nil)
        panel.collectionBehavior = []
        panel.collectionBehavior = behavior
        panel.orderFrontRegardless()
        guard !panel.isOnActiveSpace else { return trace("on the Space in front after ordering it in again") }
        let old = panel
        let frame = old.frame
        old.router = nil
        old.onResignKey = nil
        old.orderOut(nil)
        old.contentView = nil
        panel = ClipPanel()
        setUpPanel()
        panel.setFrame(frame, display: false)
        panel.orderFrontRegardless()
        trace("a new window: on the Space in front \(panel.isOnActiveSpace)")
    }

    // MARK: Stuck transitions

    /// The open and the exit end only on the display link's frames. If the link dies mid-way (a
    /// display unplugged or asleep, the Mac waking), the phase would stay opening or closing for
    /// good and every shortcut press would flip between the two with nothing on screen. So each
    /// transition is watched: a fresh link if it runs long, then a jump to its end.
    private func watchTransition() {
        transitionToken += 1
        guard !DebugFlags.drivesPanel else { return }
        let token = transitionToken
        let scale = MotionClock.shared.timeScale
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 * scale) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transitionToken == token, self.isTransitioning else { return }
                appLog("Panel \(self.phase) ran long; reconnecting the display link")
                MotionClock.shared.reconnect()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 * scale) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transitionToken == token, self.isTransitioning else { return }
                appLog("Panel \(self.phase) never finished; ending it now")
                self.forceFinishTransition()
            }
        }
    }

    private var isTransitioning: Bool { phase == .opening || phase == .closing }

    /// Called before acting on the shortcut: a transition far past its length is ended first, so
    /// the press acts on a settled panel.
    private func recoverIfStuck() {
        guard isTransitioning, MotionClock.shared.isStalled else { return }
        appLog("Panel \(phase) stalled; ending it before the shortcut acts")
        forceFinishTransition()
    }

    /// Ends the open or the exit now: every running motion jumps to its end (which runs `opened`
    /// or `finishClose`), and a fresh display link is ready for the next one.
    private func forceFinishTransition() {
        MotionClock.shared.finishAll()
        if phase == .closing { cutExit() }
        if phase == .opening {
            rise.y.set(0); rise.op.set(1); rise.scale.set(1)
            renderRise(sample: false)
            opened()
        }
        MotionClock.shared.reconnect()
    }

    /// Screens changed, or the Mac woke: a new display link, and a panel that was showing goes at
    /// once rather than on an exit that may never get a frame.
    private func screensChanged() {
        MotionClock.shared.reconnect()
        trace("screens changed or woke: \(phase)")
        if isOpen { close(because: "screens changed") }
        if phase == .closing { cutExit() }
    }

    /// The shortcut pressed while the panel leaves: it turns back from where it is.
    private func reopenMidExit() {
        Diagnostics.shared.triggered()
        reaimOpen()
        panel.ignoresMouseEvents = false
        Diagnostics.shared.orderedFront(on: screen)
        takeInput()
        refreshHover()
        updatePassThrough()
    }

    // MARK: Trace

    /// When the panel was last ordered front.
    private var openedAt: CFTimeInterval = 0

    /// One line per shortcut press, open and close, in the unified log (`log show --predicate
    /// 'subsystem == "com.irfanabdulhameed.clipnpaste"'`), so a press that shows nothing can be traced.
    func trace(_ s: String) {
        guard !DebugFlags.drivesPanel else { return }
        appLog("trace: " + s)
    }

    /// A moment after the open: is the panel really on screen, and does it still hold the keyboard?
    private func checkShown() {
        guard !DebugFlags.drivesPanel else { return }
        let at = openedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.openedAt == at else { return }
                let onScreen = self.panel.occlusionState.contains(.visible)
                self.trace("250 ms after the open: \(self.phase), visible \(self.panel.isVisible), unoccluded \(onScreen), on active space \(self.panel.isOnActiveSpace), key \(self.panel.isKeyWindow), opacity \(String(format: "%.2f", self.rise.op.v)), front \(Self.appName(NSWorkspace.shared.frontmostApplication))")
            }
        }
    }

    /// Who has the keyboard now: one of our windows, or the app in front.
    var keyHolder: String {
        if let w = NSApp.keyWindow { return "our window \(type(of: w))" }
        return Self.appName(NSWorkspace.shared.frontmostApplication)
    }

    static func appName(_ app: NSRunningApplication?) -> String { app?.bundleIdentifier ?? app?.localizedName ?? "none" }
    static func screenName(_ s: NSScreen?) -> String { s?.localizedName ?? "no screen" }
    static func point(_ p: NSPoint) -> String { "\(Int(p.x)),\(Int(p.y))" }
    static func rect(_ r: NSRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }

    /// The keyboard and the global monitors, while the panel is open.
    private func takeInput() {
        // A self-test or scene run drives the panel with its own events: it never takes the
        // keyboard, and clicks in other apps don't close it.
        guard !DebugFlags.drivesPanel else { return }
        panel.makeKey()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(because: "click in another app") }
        }
        // Outside the glass the window lets clicks through to the apps below; this notices the
        // pointer coming back over the glass.
        moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMovedElsewhere() }
        }
    }

    /// Input stops at once; the panel then leaves on its exit motion and is ordered out when it
    /// ends (`finishClose`). Clicks go through to the apps below while it leaves.
    func close(because reason: String = "other") {
        guard isOpen else { return }
        let ms = Int((CACurrentMediaTime() - openedAt) * 1000)
        trace("close (\(reason)) \(ms) ms after the open, \(phase), opacity \(String(format: "%.2f", rise.op.v)), key \(panel.isKeyWindow)")
        phase = .closing
        preview.dismiss(returnKeyboard: false)
        for m in [clickMonitor, moveMonitor] { if let m { NSEvent.removeMonitor(m) } }
        clickMonitor = nil
        moveMonitor = nil
        if let d = drag { finishDrag(d) }
        if pill != nil {
            pill = nil
            board.concealOn = false
            board.applyConceal()
        }
        pillHovered = false
        content.topBar.pill.setLook(.rest)
        historyPress = nil
        content.topBar.history.pressed = false
        content.topBar.history.hovered = false
        press = nil
        model.setPressed(nil, nil)
        model.setHover(nil, nil)
        panel.ignoresMouseEvents = true
        NSCursor.arrow.set()
        startExit()
    }

    /// The exit has ended: ordered out, and everything back at rest for the next open.
    func finishClose() {
        guard phase == .closing else { return }
        phase = .closed
        panel.orderOut(nil)
        panel.ignoresMouseEvents = false
        rise.y.set(0)
        rise.op.set(1)
        rise.scale.set(1)
        for m in rise.blurred { m.blur.set(0) }
        rise.blurred = []
        content.emptyFx.reset()
        // The banners flip in again, dot popping, on the next open.
        model.needsAccessibility = false
        model.needsPasteboardAccess = false
        // Next time it opens on the row or grid again, at its remembered height.
        history = HistoryState(token: history.token + 1)
        strip = .full
        model.mode = rows > 1 ? .grid : .row
        glass.h.stop()
        glass.fade.set(1)
        glass.shift.set(0)
        reload(.instant)
        glass.h.set(targetHeight)
        MotionClock.shared.flush()
        Diagnostics.shared.closed()
        trace("ordered out")
    }

    /// Pasteboard privacy set to ask or deny: the second banner.
    static var pasteboardAsks: Bool {
        if DiagnosticFlags.pasteboardBanner { return true }
        guard #available(macOS 15.4, *) else { return false }
        let b = NSPasteboard.general.accessBehavior
        return b == .ask || b == .alwaysDeny
    }

    static func openPasteboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The screen the panel opens on: the one with the pointer, or the main screen (the one with
    /// the menu bar) when Settings › General says so.
    func mouseScreen() -> NSScreen? {
        if prefs.openOn == .main, let main = NSScreen.screens.first { return main }
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Sizes everything from the screen's visible frame, read fresh on every open.
    private func layout(on screen: NSScreen?) {
        guard let screen else { return }
        self.screen = screen
        let vf = screen.visibleFrame
        let g = PanelGeometry(visibleWidth: Int(vf.width), visibleHeight: Int(vf.height), screenHeight: Int(screen.frame.height))
        if g != model.geometry {
            model.geometry = g
            board.reset()
        }
        content.topBar.use(g)
        let f = windowFrame(glassHeight: Double(g.height))
        if panel.frame != f { panel.setFrame(f, display: false) }
    }

    /// A setting changed while the app runs. A new surface (Reduce Transparency's opaque one, or
    /// classic blur) is drawn once off screen while closed, so the next rise keeps its frames.
    func refreshDisplayOptions() {
        let before = surface.material
        applyDisplayOptions()
        if phase == .closed, surface.material != before { warmUp() }
    }

    func applyDisplayOptions() {
        let ws = NSWorkspace.shared
        model.theme = Theme(
            increaseContrast: DebugFlags.increaseContrast || ws.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: DebugFlags.reduceTransparency || ws.accessibilityDisplayShouldReduceTransparency,
            reduceMotion: DebugFlags.reduceMotion || ws.accessibilityDisplayShouldReduceMotion)
        Motion.reduce = model.theme.reduceMotion
        if model.buttonsAlways != (prefs.cardButtons == .always) { model.buttonsAlways = prefs.cardButtons == .always }
        surface.material = material
        surface.increaseContrast = model.theme.increaseContrast
        content.topBar.pill.increaseContrast = model.theme.increaseContrast
    }

    // MARK: Clips

    private func storeChanged() {
        if isOpen { reload(.reflow) } else { stale = true }
    }

    /// Reads the clips for the current mode and lays the cards out.
    func reload(_ kind: Board.Kind = .reflow) {
        stale = false
        model.totalCount = store.count
        if model.mode == .history {
            history.loaded = store.newestByDate(max(history.loaded.count, Self.historyPage))
            history.hasMore = history.loaded.count < store.count
            model.clips = history.loaded
        } else {
            model.clips = store.ordered(Self.clipLimit)
        }
        let ids = Set(model.clips.map(\.id))
        if let sel = model.selectedID, !ids.contains(sel) { model.selectedID = nil }
        if model.selectedID == nil {
            model.selectedID = model.clips.first?.id
            model.focus = .card
        }
        layoutBoard(kind)
        updateChrome()
    }

    /// Lays the cards out; while a card is dragged in the row or grid, with its slot open.
    func layoutBoard(_ kind: Board.Kind) {
        var clips = model.clips
        if let d = drag, d.reorderable, let i = clips.firstIndex(where: { $0.id == d.id }) {
            clips = Reorder.order(clips, moving: i, to: d.slot)
        }
        board.layout(clips, mode: model.mode, kind: kind, placeholders: model.mode == .history && history.hasMore)
    }

    // MARK: Events

    func route(_ event: NSEvent) -> NSEvent? {
        guard isOpen else {
            if phase == .closing, event.type == .keyDown { keyDuringExit(event); return nil }
            return event
        }
        if DebugFlags.traceEvents, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) {
            debugLog("event \(event.type.rawValue) at \(event.locationInWindow) press \(press != nil) drag \(drag != nil) pill \(pill != nil)")
        }
        switch event.type {
        case .keyDown:
            handleKey(event)
            return nil
        case .leftMouseDown:
            return mouseDown(event)
        case .leftMouseDragged:
            return mouseDragged(event)
        case .leftMouseUp:
            return mouseUp(event)
        case .rightMouseDown, .otherMouseDown:
            if case .outside = hit(event.locationInWindow) { close(because: "click outside the glass") }
            return nil
        case .scrollWheel:
            guard strip == .full, pill == nil, drag == nil else { return nil }
            Diagnostics.shared.scrolled()
            board.userScrolled()
            if model.mode == .row, let sideways = Self.wheelAsSideways(event) {
                content.scrollView.scrollWheel(with: sideways)
            } else {
                content.scrollView.scrollWheel(with: event)
            }
            return nil
        default:
            return event
        }
    }

    /// A key typed while the panel leaves belongs to the app below: the exit ends at once (which
    /// hands the keyboard back) and the key is sent on to that app.
    private func keyDuringExit(_ event: NSEvent) {
        cutExit()
        guard !DebugFlags.drivesPanel, Paster.canPost, let cg = event.cgEvent?.copy() else { return }
        cg.post(tap: .cgSessionEventTap)
    }

    private func handleKey(_ e: NSEvent) {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmd = flags.contains(.command), opt = flags.contains(.option), ctrl = flags.contains(.control)
        // A held pill or card takes no keys, except Esc to drop a card back.
        if pill != nil { return }
        if let d = drag {
            if Int(e.keyCode) == kVK_Escape, d.phase == .drag { cancelDrag(d) }
            return
        }
        switch Int(e.keyCode) {
        case kVK_Escape:
            close(because: "Esc")
        case kVK_LeftArrow, kVK_RightArrow:
            let d = Int(e.keyCode) == kVK_LeftArrow ? -1 : 1
            if cmd && opt {
                moveSelected(by: d)
            } else if cmd {
                selectIndex(d < 0 ? 0 : model.clips.count - 1)
            } else {
                step(d)
            }
        case kVK_UpArrow, kVK_DownArrow:
            let up = Int(e.keyCode) == kVK_UpArrow
            if opt && !cmd {
                stepRows(up ? 1 : -1)
            } else if !cmd {
                moveVertically(up ? -1 : 1)
            }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if !e.isARepeat { activateFocus() }
        case kVK_Space:
            // Space on a card opens its preview, as Quick Look does in Finder.
            guard !e.isARepeat else { return }
            if model.focus == .card, let id = model.selectedID { showPreview(id) } else { activateFocus() }
        case kVK_Tab:
            cycleFocus(flags.contains(.shift) ? -1 : 1)
        case kVK_Delete, kVK_ForwardDelete:
            // Only ⌘⌫ removes; a plain Delete does nothing here.
            if cmd, !ctrl, !opt, !e.isARepeat, let id = model.selectedID { remove(id) }
        default:
            let key = e.charactersIgnoringModifiers?.lowercased()
            if cmd, !ctrl, !opt, key == ",", !e.isARepeat {
                openSettings()
            } else if cmd, !ctrl, !opt, key == "c", let id = model.selectedID {
                copy(id)
            } else if cmd, !ctrl, !opt, key == "y", !e.isARepeat {
                toggleHistory()
            }
        }
    }

    /// ⌘,: the panel closes first, then Settings opens.
    func openSettings() {
        close()
        onOpenSettings?()
    }

    private func mouseDown(_ event: NSEvent) -> NSEvent? {
        let p = event.locationInWindow
        switch hit(p) {
        case .outside:
            close(because: "click outside the glass")
            return nil
        case .panel:
            return event
        case .pill:
            if pillEnabled, strip == .full, drag == nil { pillDown(event) }
            return nil
        case .history:
            if historyEnabled {
                historyPress = true
                content.topBar.history.pressed = true
            }
            return nil
        case .card(let id):
            press = Press(id: id, button: nil, start: p)
            model.setPressed(id, nil)
            return nil
        case .button(let id, let b):
            if b != .remove, model.missing.contains(id) { return nil }
            press = Press(id: id, button: b, start: p)
            model.setPressed(id, b)
            return nil
        }
    }

    private func mouseDragged(_ event: NSEvent) -> NSEvent? {
        if pill != nil {
            pillMove(event)
            return nil
        }
        if let d = drag {
            if d.phase == .drag { dragDragged(d, event) }
            return nil
        }
        if historyPress != nil {
            var inside = false
            if case .history = hit(event.locationInWindow) { inside = true }
            historyPress = inside
            content.topBar.history.pressed = inside
            return nil
        }
        guard var p = press else { return event }
        let loc = event.locationInWindow
        if p.button == nil, !p.moved, hypot(loc.x - p.start.x, loc.y - p.start.y) >= PanelGrid.dragThreshold {
            p.moved = true
            press = p
            model.setPressed(nil, nil)
            // Past 4 pt the press is a drag: the card lifts. A missing image can only be removed.
            if let clip = clip(p.id), !model.missing.contains(clip.id) {
                liftDrag(clip, grabbedAt: p.start, event: event)
            } else {
                press = nil
            }
        }
        return nil
    }

    private func mouseUp(_ event: NSEvent) -> NSEvent? {
        if pill != nil {
            pillUp(event)
            return nil
        }
        if let d = drag {
            if d.phase == .drag { dragReleased(d, event) }
            return nil
        }
        if let inside = historyPress {
            historyPress = nil
            content.topBar.history.pressed = false
            if inside { toggleHistory() }
            refreshHover()
            return nil
        }
        guard let p = press else { return event }
        press = nil
        model.setPressed(nil, nil)
        if let b = p.button {
            if case .button(let id, let upOn) = hit(event.locationInWindow), upOn == b, id == p.id {
                switch b {
                case .save: saveImage(p.id)
                case .preview: showPreview(p.id)
                case .copy: copy(p.id)
                case .remove: remove(p.id)
                }
            }
        } else if !p.moved {
            select(p.id, pop: .none)
            paste(p.id)
        }
        refreshHover()
        return nil
    }

    /// A mouse wheel's vertical notches, as a sideways scroll for the row. Nil for trackpad
    /// scrolls and horizontal wheels, which pass through untouched.
    private static func wheelAsSideways(_ event: NSEvent) -> NSEvent? {
        guard !event.hasPreciseScrollingDeltas, abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
              let cg = event.cgEvent?.copy() else { return nil }
        let ints: [(CGEventField, CGEventField)] = [
            (.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2),
            (.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2),
        ]
        for (v, h) in ints {
            cg.setIntegerValueField(h, value: cg.getIntegerValueField(v))
            cg.setIntegerValueField(v, value: 0)
        }
        let fixed = (CGEventField.scrollWheelEventFixedPtDeltaAxis1, CGEventField.scrollWheelEventFixedPtDeltaAxis2)
        cg.setDoubleValueField(fixed.1, value: cg.getDoubleValueField(fixed.0))
        cg.setDoubleValueField(fixed.0, value: 0)
        return NSEvent(cgEvent: cg)
    }

    /// What is under a point in window coordinates.
    func hit(_ p: NSPoint) -> Hit {
        let f = surface.frame
        guard f.contains(p) else { return .outside }
        guard strip == .full else { return .panel }
        let x = p.x - f.minX, y = f.maxY - p.y
        let local = NSPoint(x: x, y: y)
        if pillVisible, PillView.hitRect(panelWidth: f.width).contains(local) { return .pill }
        if y < CGFloat(CardLayout.topBar), HistoryButtonView.rect(panelWidth: f.width).contains(local) { return .history }
        let sy = y - CGFloat(PanelGrid.scrollTop)
        guard sy >= 0, !model.clips.isEmpty else { return .panel }
        let v = board.viewport
        guard let (id, l) = board.card(at: CGPoint(x: x + v.minX, y: sy + v.minY)) else { return .panel }
        // 28 pt buttons, 6 pt from the right edge and 4 pt apart, centred in the 34 pt header:
        // save (image cards only), preview, copy, remove.
        if l.y >= 3, l.y < 31 {
            let right = CGFloat(model.geometry.cardWidth - 6)
            if l.x >= right - 28, l.x < right { return .button(id, .remove) }
            if l.x >= right - 60, l.x < right - 32 { return .button(id, .copy) }
            if l.x >= right - 92, l.x < right - 64 { return .button(id, .preview) }
            if l.x >= right - 124, l.x < right - 96, clip(id)?.kind == .image { return .button(id, .save) }
        }
        return .card(id)
    }

    private func hover(at p: NSPoint?) {
        guard isOpen, press == nil, pill == nil, drag == nil, historyPress == nil else { return }
        var overPill = false, overHistory = false
        if let p {
            switch hit(p) {
            case .card(let id): model.setHover(id, nil)
            case .button(let id, let b): model.setHover(id, b)
            case .pill:
                overPill = true
                model.setHover(nil, nil)
            case .history:
                overHistory = true
                model.setHover(nil, nil)
            default: model.setHover(nil, nil)
            }
        } else {
            model.setHover(nil, nil)
        }
        setPillHover(overPill)
        content.topBar.history.hovered = overHistory && historyEnabled
    }

    func refreshHover() {
        guard isOpen, !DebugFlags.drivesPanel else { return }
        hover(at: panel.convertPoint(fromScreen: NSEvent.mouseLocation))
    }

    private func setPillHover(_ on: Bool) {
        guard on != pillHovered else { return }
        pillHovered = on
        content.topBar.pill.setLook(on ? .hover : .rest)
        (on ? Self.resizeCursor(.all) : NSCursor.arrow).set()
    }

    /// Outside the glass, clicks go through to the apps below; over it, the panel takes them.
    func updatePassThrough(_ point: NSPoint? = nil) {
        guard isOpen else { return }
        if let d = drag, d.phase == .session { return }
        if pill != nil || press != nil || historyPress != nil || drag != nil {
            if panel.ignoresMouseEvents { panel.ignoresMouseEvents = false }
            return
        }
        let p = point ?? NSEvent.mouseLocation
        let pass = !glassScreenRect.contains(p)
        if panel.ignoresMouseEvents != pass { panel.ignoresMouseEvents = pass }
    }

    private func pointerMovedElsewhere() {
        guard isOpen else { return }
        let p = NSEvent.mouseLocation
        updatePassThrough(p)
        if !panel.ignoresMouseEvents { hover(at: panel.convertPoint(fromScreen: p)) } else { hover(at: nil) }
    }

    /// The glass on screen, as drawn now.
    var glassScreenRect: NSRect { panel.convertToScreen(surface.frame) }

    // MARK: Selection and focus

    private func step(_ d: Int) {
        guard !model.clips.isEmpty else { return }
        let i = model.selectedIndex.map { $0 + d } ?? 0
        selectIndex(min(max(i, 0), model.clips.count - 1))
    }

    func selectIndex(_ i: Int) {
        guard model.clips.indices.contains(i) else { return }
        select(model.clips[i].id)
    }

    func select(_ id: UUID, pop: Board.Pop = .normal) {
        let changed = model.selectedID != id
        if changed { model.selectedID = id }
        if changed || pop == .force { board.selected(id, pop: pop) }
        if model.focus != .card { model.focus = .card }
        scrollToSelection()
    }

    /// ↑ and ↓ in the grid and history: the same column in the row above or below (or its last card).
    private func moveVertically(_ d: Int) {
        guard model.mode != .row, let id = model.selectedID else { return }
        let rows = board.rows
        guard let r = rows.firstIndex(where: { $0.contains(id) }), let col = rows[r].firstIndex(of: id),
              rows.indices.contains(r + d), !rows[r + d].isEmpty else { return }
        select(rows[r + d][min(col, rows[r + d].count - 1)])
    }

    /// Keeps the selected card in view with one card of margin, on `quick`.
    func scrollToSelection(instant: Bool = false) {
        guard let id = model.selectedID, let r = board.restingRect(id) else { return }
        let g = model.geometry.grid
        let dest = board.scrollDestination
        if model.mode == .row {
            let m = CGFloat(g.pitchX), pad = CGFloat(g.sidePadding), w = CGFloat(model.geometry.width)
            var t = dest.x
            if r.minX - m < t + pad {
                t = r.minX - m - pad
            } else if r.maxX + m > t + w - pad {
                t = r.maxX + m - w + pad
            }
            if abs(t - dest.x) > 0.5 { board.scroll(to: CGPoint(x: t, y: 0), instant: instant) }
        } else {
            let viewH = CGFloat(glass.h.dest) - CGFloat(PanelGrid.scrollTop)
            let head = CGFloat(model.mode == .history ? PanelGrid.headerHeight : 0)
            let m = min(CGFloat(g.pitchY), max(0, (viewH - CGFloat(g.cardHeight) - head) / 2))
            let top = r.minY - m - head, bottom = r.maxY + m
            var t = dest.y
            if top < t {
                t = top
            } else if bottom > t + viewH {
                t = bottom - viewH
            }
            let maxY = max(0, board.contentSize.height - viewH)
            t = min(max(t, 0), maxY)
            if abs(t - dest.y) > 0.5 { board.scroll(to: CGPoint(x: 0, y: t), instant: instant) }
        }
    }

    /// ⌥⌘← / ⌥⌘→ move the selected card one place (not in history, which stays by date).
    private func moveSelected(by d: Int) {
        guard model.mode != .history, let id = model.selectedID, let i = model.selectedIndex,
              model.clips.indices.contains(i + d) else { return }
        store.move(id: id, toIndex: i + d)
        if stale { reload() }
        scrollToSelection()
    }

    private func cycleFocus(_ d: Int) {
        guard let id = model.selectedID else { return }
        var zones: [FocusZone] = [.card]
        if !model.missing.contains(id) {
            if clip(id)?.kind == .image { zones.append(.save) }
            zones += [.preview, .copy]
        }
        zones.append(.remove)
        if historyEnabled { zones.append(.history) }
        let i = zones.firstIndex(of: model.focus) ?? 0
        model.focus = zones[(i + d + zones.count) % zones.count]
        content.topBar.history.focused = model.focus == .history
    }

    private func activateFocus() {
        if model.focus == .history {
            toggleHistory()
            return
        }
        guard let id = model.selectedID else { return }
        switch model.focus {
        case .card: paste(id)
        case .save: saveImage(id)
        case .preview: showPreview(id)
        case .copy: copy(id)
        case .remove: remove(id)
        case .history: break
        }
    }

    // MARK: Actions

    func clip(_ id: UUID) -> Clip? { model.clips.first { $0.id == id } }

    /// An image clip whose file has gone is disabled: it can only be removed.
    private func isUsable(_ clip: Clip) -> Bool {
        if model.missing.contains(clip.id) { return false }
        guard clip.kind == .image else { return true }
        if let url = clip.imageURL, FileManager.default.fileExists(atPath: url.path) { return true }
        model.markMissing(clip.id)
        return false
    }

    /// Opens the preview modal for a clip, grown out of its card. The card is selected first.
    func showPreview(_ id: UUID) {
        guard let clip = clip(id), isUsable(clip) else { return }
        if model.selectedID != id { select(id, pop: .none) }
        model.setHover(nil, nil)
        preview.show(clip, from: cardScreenRect(id))
    }

    /// Where a card is drawn on screen now, if it is in view.
    func cardScreenRect(_ id: UUID) -> NSRect? {
        guard let r = board.currentRect(id) ?? board.restingRect(id) else { return nil }
        let f = surface.frame, v = board.viewport
        let top = f.maxY - CGFloat(PanelGrid.scrollTop) - (r.minY - v.minY)
        let local = NSRect(x: f.minX + r.minX - v.minX, y: top - r.height, width: r.width, height: r.height)
        guard local.intersects(f) else { return nil }
        return panel.convertToScreen(local)
    }

    /// The preview's Return: paste the clip into the app you were in.
    func pasteFromPreview(_ id: UUID) { paste(id) }

    /// The preview's copy button or ⌘C with nothing selected: the card's own copy, checkmark included.
    func copyFromPreview(_ id: UUID) { copy(id) }

    /// The preview has gone: the panel takes the keyboard back.
    func previewClosed() {
        guard isOpen, !DebugFlags.drivesPanel else { return }
        panel.makeKey()
        refreshHover()
    }

    /// Paste: order the panel out, hand focus back to the app you were in, write the clip,
    /// then send ⌘V once that app is active. Without permission, or under Secure Input,
    /// the clip stays on the clipboard and a toast says so.
    private func paste(_ id: UUID) {
        preview.dismiss(returnKeyboard: false)
        guard let clip = clip(id), isUsable(clip) else { return }
        if let intercept = pasteInterceptor {
            intercept(id)
            if interceptedPasteCloses { close() }
            return
        }
        let started = CACurrentMediaTime()
        lastPasteAt = started
        let target = previousApp
        let screen = self.screen
        close(because: "paste")
        if let target, !target.isTerminated, !target.isActive { target.activate() }
        guard let count = Paster.write(clip) else { return }
        watcher.markOwnWrite(changeCount: count)
        guard Paster.canPost else {
            Paster.promptOnce()
            showToast(on: screen)
            return
        }
        guard let target, !target.isTerminated, !Paster.secureInputOn else {
            showToast(on: screen)
            return
        }
        Task { [weak self] in
            var waited = 0
            while !target.isActive && waited < 500 {
                try? await Task.sleep(for: .milliseconds(10))
                waited += 10
            }
            guard target.isActive else {
                self?.showToast(on: screen)
                return
            }
            // A beat for the app's window to take the keyboard back from the panel.
            try? await Task.sleep(for: .milliseconds(30))
            // The same for a preview that was open when the paste was picked.
            if let self, self.preview.isKey {
                self.preview.cut()
                try? await Task.sleep(for: .milliseconds(30))
            }
            // If the leaving panel kept the keyboard, the ⌘V would land in it: order it out now.
            if let self, self.panel.isKeyWindow {
                self.cutExit()
                appLog("paste: the panel still had the keyboard; ordered out before ⌘V")
                debugLog("paste: the panel still had the keyboard; ordered out before ⌘V")
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard !Paster.secureInputOn else {
                self?.showToast(on: screen)
                return
            }
            Paster.postCommandV()
            debugLog("paste: ⌘V sent \(Int((CACurrentMediaTime() - started) * 1000)) ms after the pick")
        }
    }

    /// Copy keeps the panel open; the button shows a checkmark for 1.5 s.
    private func copy(_ id: UUID) {
        guard let clip = clip(id), isUsable(clip) else { return }
        if let intercept = copyInterceptor {
            intercept(id)
            model.marks[id] = .done
        } else if let count = Paster.write(clip) {
            watcher.markOwnWrite(changeCount: count)
            model.marks[id] = .done
        } else {
            model.marks[id] = .failed
        }
        board.copyConfirmed(id)
        let token = UUID()
        markTokens[id] = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.markTokens[id] == token else { return }
            self.markTokens[id] = nil
            self.model.marks[id] = nil
        }
    }

    /// Save to Downloads keeps the panel open; the button shows a checkmark for 1.5 s, as copy does.
    /// Returns what happened, so the preview's own save button can show the same mark.
    @discardableResult
    func saveImage(_ id: UUID) -> CopyMark? {
        guard let clip = clip(id), clip.kind == .image, isUsable(clip) else { return nil }
        let saved = ImageSaver.save(clip, to: saveFolder)
        trace(saved.map { "saved the image to \($0.path)" } ?? "could not save the image")
        let mark: CopyMark = saved == nil ? .failed : .done
        model.saveMarks[id] = mark
        board.saveConfirmed(id)
        let token = UUID()
        saveTokens[id] = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.saveTokens[id] == token else { return }
            self.saveTokens[id] = nil
            self.model.saveMarks[id] = nil
        }
        return mark
    }

    /// The selection moves to the right neighbour, or the left one if the card was last.
    /// The neighbours close the gap on `settle`.
    func remove(_ id: UUID) {
        guard let i = model.clips.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = model.selectedID == id
        store.remove(id: id)
        if stale { reload() }
        model.marks[id] = nil
        model.missing.remove(id)
        if wasSelected, !model.clips.isEmpty { select(model.clips[min(i, model.clips.count - 1)].id, pop: .force) }
        refreshHover()
    }

    func showToast(on screen: NSScreen?) {
        toast.show(Self.toastText, on: screen, material: material, increaseContrast: model.theme.increaseContrast)
    }

    // MARK: Debug

    /// `--demo-states`: shows hover, a pressed card, a confirmed copy and Tab focus at once.
    private func applyDemoStates() {
        let c = model.clips
        guard c.count >= 4 else { return }
        model.setHover(c[2].id, .remove)
        model.marks[c[2].id] = .done
        model.setPressed(c[3].id, nil)
        model.focus = .copy
    }

    private func logOpen(ms: Double) {
        guard DebugFlags.logGeometry, let screen else { return }
        let g = model.geometry, vf = screen.visibleFrame
        debugLog("open took \(String(format: "%.1f", ms)) ms; key \(panel.isKeyWindow); front app \(previousApp?.localizedName ?? "none")")
        debugLog("screen \(screen.frame) visible \(vf) scale \(screen.backingScaleFactor)")
        debugLog("window \(panel.frame); glass on screen \(glassScreenRect)")
        debugLog("panel height \(g.height) = screen height \(Int(screen.frame.height)) ÷ 6 → \(Int(screen.frame.height) / 6); width \(g.width)")
        debugLog("cards \(g.cardWidth) × \(g.cardHeight), \(g.layout.count) across, gap \(CardLayout.gap), side padding \(g.sidePadding), lines \(g.lines), rows that fit \(g.grid.maxRows), heights \((1...g.grid.maxRows).map { g.grid.height(rows: $0) })")
        debugLog("clips \(model.clips.count); rows \(rows); mode \(model.mode); material \(material); theme \(model.theme)")
        for (i, r) in board.cellFrames(3).enumerated() {
            debugLog("card \(i) in the scroll content: x \(r.minX) y \(r.minY) w \(r.width) h \(r.height)")
        }
    }
}
