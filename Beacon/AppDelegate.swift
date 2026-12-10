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
    private lazy var launcher = LauncherPanelController(indexer: indexer)
    private var hotkey: HotkeyManager?
    private var doubleTap: ModifierDoubleTap?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()
        installStatusItem()

        indexer.onChange = { [weak self] in self?.launcher.indexDidChange() }
        indexer.start()

        let hotkey = HotkeyManager { [weak self] in self?.launcher.toggle() }
        let status = hotkey.register()
        if status != noErr {
            NSLog("Beacon: could not register the Option+Space hotkey (OSStatus %d); use the menu bar item instead", status)
        }
        self.hotkey = hotkey

        let doubleTap = ModifierDoubleTap(modifier: .command) { [weak self] in self?.launcher.toggle() }
        if !doubleTap.start() {
            NSLog("Beacon: double-tap Command is off until Beacon is allowed under Privacy & Security > Accessibility; relaunch after granting")
        }
        self.doubleTap = doubleTap

        // Development aid: `Beacon --show [query]` opens the launcher straight
        // away, optionally with a query already typed.
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--show") {
            launcher.show(query: arguments.dropFirst(flag + 1).first ?? "")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey?.unregister()
        doubleTap?.stop()
        indexer.stop()
    }

    @objc private func showLauncher() {
        launcher.show()
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "light.beacon.max", accessibilityDescription: "Beacon")
            ?? NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Beacon")
        image?.isTemplate = true
        item.button?.image = image

        let menu = NSMenu()
        let show = NSMenuItem(title: "Show Launcher", action: #selector(showLauncher), keyEquivalent: " ")
        show.keyEquivalentModifierMask = .option   // displays the hotkey as a hint
        show.target = self
        menu.addItem(show)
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
        let mainMenu = NSMenu()
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }
}
