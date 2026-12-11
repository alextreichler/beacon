import AppKit

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Explicit entry point: with no storyboard or nib there is nothing to
    /// instantiate the delegate for us. `run()` never returns, which keeps the
    /// (weakly held) delegate alive for the life of the process.
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // matches LSUIElement when run unbundled
        app.run()
    }

    private let indexer = AppIndexer()
    private let clipboard = ClipboardHistory()
    private lazy var launcher = LauncherPanelController(indexer: indexer, clipboard: clipboard)
    private var hotkey: HotkeyManager?
    private var doubleTap: ModifierDoubleTap?
    private var doubleTapActive = false
    /// Runs while double-tap is waiting for Accessibility access.
    private var accessibilityTimer: Timer?
    private var statusItem: NSStatusItem?
    private var showItem: NSMenuItem?
    private lazy var settings = makeSettings()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()
        installStatusItem()

        indexer.onChange = { [weak self] in self?.launcher.indexDidChange() }
        launcher.onOpenSettings = { [weak self] pane in
            guard let self else { return }
            self.settings.show(doubleTapActive: self.doubleTapActive, pane: pane)
        }
        ChatWindow.onOpenAISettings = { [weak self] in
            guard let self else { return }
            self.settings.show(doubleTapActive: self.doubleTapActive, pane: "AI")
        }
        indexer.start()
        clipboard.start()
        launcher.prewarm()

        if !registerHotkey(Preferences.hotkey) {
            NSLog("Beacon: could not register the hotkey %@; choose another in Settings", Preferences.hotkey.displayString)
        }
        if !startDoubleTap(Preferences.doubleTap) {
            NSLog("Beacon: double-tap is off until Beacon is allowed under Privacy & Security > Accessibility")
        }

        // Development aids: `Beacon --show [query]` opens the launcher straight
        // away, optionally with a query already typed; `--settings [section]` opens
        // Settings, optionally on a named section.
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--show") {
            launcher.show(query: arguments.dropFirst(flag + 1).first ?? "")
        }
        if let flag = arguments.firstIndex(of: "--settings") {
            settings.show(doubleTapActive: doubleTapActive, pane: arguments.dropFirst(flag + 1).first)
        }
        #if SELFTEST
        if arguments.contains("--selftest") { SelfTest.run(launcher) }
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey?.unregister()
        doubleTap?.stop()
        clipboard.stop()
        launcher.shutdown()
        indexer.stop()
    }

    @objc private func showLauncher() {
        launcher.show()
    }

    @objc private func showAskAI() {
        if LLMClient.normalizeEndpoint(Preferences.llmEndpoint).isEmpty {
            settings.show(doubleTapActive: doubleTapActive, pane: "AI")
        } else {
            ChatWindow.start()
        }
    }

    @objc private func showSettings() {
        settings.show(doubleTapActive: doubleTapActive)
    }

    // MARK: Hotkeys

    /// Replaces the registered hotkey. Returns false if macOS refused it, in
    /// which case nothing is registered.
    private func registerHotkey(_ choice: Hotkey) -> Bool {
        hotkey?.unregister()
        let manager = HotkeyManager(keyCode: Int(choice.keyCode), modifiers: Int(choice.modifiers)) { [weak self] in
            self?.launcher.toggle()
        }
        hotkey = manager
        return manager.register() == noErr
    }

    /// Replaces the double-tap monitor. Returns true when the choice is in
    /// effect (including "off"), false when it is waiting on Accessibility access.
    private func startDoubleTap(_ choice: DoubleTapKey) -> Bool {
        doubleTap?.stop()
        doubleTap = nil
        doubleTapActive = false
        guard let flag = choice.flag else {
            watchForAccessibility(needed: false)
            return true
        }
        let monitor = ModifierDoubleTap(modifier: flag) { [weak self] in self?.launcher.toggle() }
        doubleTap = monitor
        doubleTapActive = monitor.start()
        watchForAccessibility(needed: !doubleTapActive)
        return doubleTapActive
    }

    /// While double-tap is waiting for the user to allow Beacon under
    /// Accessibility, look every couple of seconds whether they have, and
    /// switch it on as soon as they do: no quitting and reopening.
    private func watchForAccessibility(needed: Bool) {
        accessibilityTimer?.invalidate()
        accessibilityTimer = nil
        guard needed else { return }
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, AXIsProcessTrusted() else { return }
                if self.startDoubleTap(Preferences.doubleTap) { self.settings.doubleTapDidBecomeActive() }
            }
        }
    }

    private func makeSettings() -> SettingsWindowController {
        let settings = SettingsWindowController()
        settings.onRecordingChange = { [weak self] recording in
            guard let self else { return }
            // Off while the user presses keys to record; back on if they cancel.
            if recording { hotkey?.unregister() } else { _ = registerHotkey(Preferences.hotkey) }
        }
        settings.onHotkeyChange = { [weak self] choice in
            guard let self else { return false }
            guard registerHotkey(choice) else {
                _ = registerHotkey(Preferences.hotkey)   // fall back to the one that worked
                return false
            }
            Preferences.hotkey = choice
            updateShowItemTitle()
            return true
        }
        settings.onThemeChange = { [weak self] in
            self?.launcher.applyTheme()
            ChatWindow.applyThemeToAll()
        }
        settings.onHintsChange = { [weak self] in self?.launcher.hintsPreferenceChanged() }
        settings.onExcludedChange = { [weak self] in self?.launcher.excludedFoldersChanged() }
        settings.onDoubleTapChange = { [weak self] choice in
            guard let self else { return false }
            Preferences.doubleTap = choice
            return startDoubleTap(choice)
        }
        return settings
    }

    private func updateShowItemTitle() {
        showItem?.title = "Show Launcher (\(Preferences.hotkey.displayString))"
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "light.beacon.max", accessibilityDescription: "Beacon")
            ?? NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Beacon")
        image?.isTemplate = true
        item.button?.image = image

        let menu = NSMenu()
        let show = NSMenuItem(title: "", action: #selector(showLauncher), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        showItem = show
        updateShowItemTitle()
        let askAIItem = NSMenuItem(title: "Ask AI…", action: #selector(showAskAI), keyEquivalent: "")
        askAIItem.target = self
        menu.addItem(askAIItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Beacon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    /// An agent app shows no menu bar, but AppKit still routes key equivalents
    /// through the main menu. Without these items Cmd+V, Cmd+A, Cmd+Z and
    /// friends would do nothing in the search field.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit

        let windowMenu = NSMenu(title: "Window")
        let floatItem = NSMenuItem(
            title: "Float on Top",
            action: #selector(ChatWindow.toggleFloatOnTop(_:)),
            keyEquivalent: "t"
        )
        floatItem.keyEquivalentModifierMask = [.control, .command]
        windowMenu.addItem(floatItem)
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu

        let mainMenu = NSMenu()
        mainMenu.addItem(editItem)
        mainMenu.addItem(windowItem)
        NSApp.mainMenu = mainMenu
    }
}
