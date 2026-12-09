import AppKit
import Carbon
import ClipnpasteCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var environment: AppEnvironment?
    private var panel: PanelController?
    private var shortcuts: ShortcutController?
    private var statusMenu: StatusMenu?
    private var settings: SettingsWindowController?
    private var appMenu: AppMenu?
    private var updater: Updater?
    private var welcome: WelcomeController?
    private let prefs = Preferences.app

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UpdateDebug.runIfAsked() { return }
        if let dir = DebugFlags.welcomeShots {
            applyAppearance()
            WelcomeShots.render(into: dir)
            exit(0)
        }
        applyAppearance()
        let env: AppEnvironment
        do {
            env = try AppEnvironment.make()
        } catch {
            appLog("Could not open the clip store: \(error)")
            env = AppEnvironment.fallback()
        }
        environment = env
        let panel = PanelController(store: env.store, watcher: env.watcher)
        self.panel = panel
        OverviewHooks.openPanel = { [weak panel] in panel?.open() }
        WelcomeHooks.show = { [weak self] in self?.showWelcome() }
        // The chosen shortcut (⌃⌘V by default) toggles the panel. A debug run (any check flag) gets no
        // global shortcut (the manager is not live in sandbox mode) and no menu bar icon, so an
        // installed copy that is running keeps ⌃⌘V and nothing it shows changes.
        let shortcuts = ShortcutController(useClassicBlur: { [weak panel] in panel?.useClassicBlur ?? false }) { [weak self] in
            self?.hotKeyPressed()
        }
        self.shortcuts = shortcuts
        shortcuts.start()
        let updater = Updater(prefs: prefs)
        // Never in the middle of a paste or a drag.
        updater.isIdle = { [weak panel] in panel?.isIdleForUpdate ?? true }
        self.updater = updater
        let settings = SettingsWindowController(env: env, shortcuts: shortcuts, updater: updater)
        self.settings = settings
        panel.onOpenSettings = { [weak self] in self?.showSettings() }
        appMenu = AppMenu(openSettings: { [weak self] in self?.showSettings() },
                          showAbout: { [weak self] in self?.showSettings(.about) },
                          panelIsKey: { [weak panel] in panel?.panel.isKeyWindow ?? false })
        if !DebugFlags.usesDemoStore {
            let menu = StatusMenu(panel: panel, shortcuts: shortcuts)
            menu.onOpenSettings = { [weak self] in self?.showSettings() }
            menu.onShowWelcome = { [weak self] in self?.showWelcome() }
            menu.onCheckForUpdates = { [weak self] in
                self?.showSettings(.about)
                self?.updater?.check()
            }
            menu.onShowUpdate = { [weak self] in self?.showSettings(.about) }
            updater.onPendingChange = { [weak menu] in menu?.pendingUpdate = $0?.version }
            menu.pendingUpdate = updater.pending?.version
            menu.isVisible = prefs.showMenuBarIcon
            statusMenu = menu
        } else {
            debugLog("debug run: in-memory store, no watcher, no hotkey, no menu bar icon")
        }
        applyDock()
        // Automatic checks only in the real app (or a --fake-update check), never in other debug runs.
        if !DebugFlags.usesDemoStore || UpdateDebug.fakeDMG != nil { updater.start() }
        prefs.observe { [weak self] key in
            guard let self else { return }
            switch key {
            case .appearance: applyAppearance()
            case .showInDock: applyDock()
            case .showMenuBarIcon: statusMenu?.isVisible = prefs.showMenuBarIcon
            default: break
            }
        }

        if let name = DebugFlags.showSettings {
            showSettings(SettingsSection(rawValue: name) ?? .overview)
        } else if let n = DebugFlags.welcomeStep {
            showWelcome(at: WelcomeStep(number: n) ?? .welcome)
        } else if !prefs.hasSeenWelcome, !DebugFlags.usesDemoStore {
            // Once, on the first launch: the welcome tour teaches the app, then opens the panel.
            prefs.hasSeenWelcome = true
            prefs.welcomed = true
            showWelcome()
        }
        if DebugFlags.showPanel || DebugFlags.selfTest || DebugFlags.scene != nil {
            Task {
                if DebugFlags.selfTest { await runWelcomeSelfTest() }
                panel.open()
                if DebugFlags.selfTest { await panel.runSelfTest() }
                if let scene = DebugFlags.scene { await panel.showScene(scene) }
            }
        }
        ClipsPreview.showIfAsked(env: env)
    }

    /// Opened again from Applications, Spotlight or the Dock while running: Settings, the way back
    /// when both the menu-bar icon and the Dock icon are off.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    /// ⌘Q never quits Clipnpaste, whatever had the keyboard (the menu bar menu, Settings, the panel).
    /// Quit is a click on Quit Clipnpaste; logout, restart and the updater's relaunch are not keys.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let event = NSApp.currentEvent, event.type == .keyDown,
           event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "q" {
            appLog("quit: ignored ⌘Q")
            return .terminateCancel
        }
        appLog("quit: terminating")
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        environment?.watcher.stop()
        DemoExtras.cleanUp()
        DragPasteboard.cleanUp()
    }

    /// The global shortcut: on the tour's last step it ends the tour and opens the panel;
    /// otherwise it toggles the panel.
    private func hotKeyPressed() {
        if let welcome, welcome.isVisible, welcome.step == .tryIt {
            welcome.tryIt()
        } else {
            panel?.toggle()
        }
    }

    /// The welcome tour, from the start or a given step. Closes the panel first.
    func showWelcome(at step: WelcomeStep = .welcome) {
        if let panel, panel.isOpen { panel.close() }
        guard let shortcuts else { return }
        let tour = welcome ?? WelcomeController(shortcuts: shortcuts)
        tour.onFinish = { [weak self] tried in
            guard let self else { return }
            self.welcome = nil
            if tried { self.openPanelAfterTour() }
        }
        welcome = tour
        tour.show(at: step)
    }

    /// `--self-test`: the tour's checks run first; a failure ends the run with exit code 1.
    private func runWelcomeSelfTest() async {
        guard let shortcuts, let panel else { return }
        let ok = await WelcomeSelfTest.run(shortcuts: shortcuts, panel: panel) { [weak self] step in
            self?.showWelcome(at: step)
            return self?.welcome
        }
        if !ok { exit(1) }
    }

    /// The tour's last step: the real panel rises, with a small "You're all set" above it.
    private func openPanelAfterTour() {
        guard let panel else { return }
        // The app that was in front gets a moment to take the keyboard back, so a paste lands there.
        DispatchQueue.main.asyncAfter(deadline: .now() + (Sandbox.isOn ? 0 : 0.12)) {
            panel.open()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45 * MotionClock.shared.timeScale) {
                guard panel.isOpen else { return }
                panel.toast.show("You're all set", on: panel.screen, material: panel.material,
                                 increaseContrast: panel.model.theme.increaseContrast, above: panel.glassScreenRect)
            }
        }
    }

    /// Closes the panel first, then shows Settings (on its last section unless one is given).
    func showSettings(_ section: SettingsSection? = nil) {
        if let panel, panel.isOpen { panel.close() }
        settings?.show(section)
    }

    /// `--appearance light|dark` wins over the setting, for screenshots.
    private func applyAppearance() {
        let choice = DebugFlags.appearance ?? prefs.appearance.rawValue
        switch choice {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    /// Settings › General › Show in Dock, live. Switching the policy can drop the app from the
    /// front, so an open Settings window is brought back.
    private func applyDock() {
        let policy: NSApplication.ActivationPolicy = prefs.showInDock ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if let settings, settings.isVisible {
            DispatchQueue.main.async { settings.show() }
        }
    }
}
