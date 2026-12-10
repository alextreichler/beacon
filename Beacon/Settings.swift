import AppKit
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Model

/// A key plus modifiers, in the form Carbon's `RegisterEventHotKey` wants.
struct Hotkey: Equatable {
    var keyCode: UInt32
    /// Carbon masks (`cmdKey`, `optionKey`, `controlKey`, `shiftKey`).
    var modifiers: UInt32
    /// What to call the key in the UI. Captured when the shortcut is recorded,
    /// because a key code alone does not say what is printed on the key.
    var keyLabel: String

    static let standard = Hotkey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey), keyLabel: "Space")

    /// For example "⌥Space" or "⌃⇧K", in the order macOS menus use.
    var displayString: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + keyLabel
    }

    /// True when the shortcut includes Command, Option or Control. Without one
    /// of those it would swallow a key people type all the time.
    var hasStrongModifier: Bool {
        modifiers & UInt32(cmdKey | optionKey | controlKey) != 0
    }

    init(keyCode: UInt32, modifiers: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    /// Builds a hotkey from a key-down event, translating AppKit modifier flags
    /// into Carbon masks.
    init(event: NSEvent) {
        var carbon = 0
        if event.modifierFlags.contains(.command) { carbon |= cmdKey }
        if event.modifierFlags.contains(.option) { carbon |= optionKey }
        if event.modifierFlags.contains(.control) { carbon |= controlKey }
        if event.modifierFlags.contains(.shift) { carbon |= shiftKey }
        self.init(
            keyCode: UInt32(event.keyCode),
            modifiers: UInt32(carbon),
            keyLabel: Self.label(forKeyCode: Int(event.keyCode), characters: event.charactersIgnoringModifiers)
        )
    }

    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    private static func label(forKeyCode keyCode: Int, characters: String?) -> String {
        if let name = namedKeys[keyCode] { return name }
        // Printable keys report their character; anything else (media keys and
        // the like) falls back to the raw code.
        if let characters, let scalar = characters.unicodeScalars.first,
           scalar.properties.generalCategory != .privateUse, scalar.value > 0x20 {
            return characters.uppercased()
        }
        return "Key \(keyCode)"
    }
}

/// Which modifier, tapped twice, opens the launcher.
enum DoubleTapKey: String, CaseIterable {
    case off, command, option, control, shift

    var title: String {
        switch self {
        case .off: "Off"
        case .command: "Command ⌘"
        case .option: "Option ⌥"
        case .control: "Control ⌃"
        case .shift: "Shift ⇧"
        }
    }

    var flag: NSEvent.ModifierFlags? {
        switch self {
        case .off: nil
        case .command: .command
        case .option: .option
        case .control: .control
        case .shift: .shift
        }
    }
}

/// The user's choices, kept in `UserDefaults`.
@MainActor
enum Preferences {
    private static let defaults = UserDefaults.standard

    static var hotkey: Hotkey {
        get {
            guard let label = defaults.string(forKey: "hotkeyLabel"),
                  defaults.object(forKey: "hotkeyKeyCode") != nil
            else { return .standard }
            return Hotkey(
                keyCode: UInt32(defaults.integer(forKey: "hotkeyKeyCode")),
                modifiers: UInt32(defaults.integer(forKey: "hotkeyModifiers")),
                keyLabel: label
            )
        }
        set {
            defaults.set(Int(newValue.keyCode), forKey: "hotkeyKeyCode")
            defaults.set(Int(newValue.modifiers), forKey: "hotkeyModifiers")
            defaults.set(newValue.keyLabel, forKey: "hotkeyLabel")
        }
    }

    static var doubleTap: DoubleTapKey {
        get { defaults.string(forKey: "doubleTapKey").flatMap(DoubleTapKey.init(rawValue:)) ?? .command }
        set { defaults.set(newValue.rawValue, forKey: "doubleTapKey") }
    }
}

/// The apps and files most recently opened through Beacon, newest first.
/// Shown when the launcher opens with nothing typed.
@MainActor
enum Recents {
    private static let key = "recentPaths"
    private static let limit = 8

    static func record(_ path: String) {
        var paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        paths.removeAll { $0 == path }
        paths.insert(path, at: 0)
        UserDefaults.standard.set(Array(paths.prefix(limit)), forKey: key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// Entries that have since been deleted or moved are left out.
    static func items() -> [AppItem] {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap { path in
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let fileName = (path as NSString).lastPathComponent
            let isApp = fileName.lowercased().hasSuffix(".app")
            return AppItem(
                name: isApp ? (fileName as NSString).deletingPathExtension : fileName,
                bundlePath: path,
                lastModified: .distantPast,
                kind: isApp ? .app : .file
            )
        }
    }
}

// MARK: - Window

/// The settings window: a shortcut recorder and a double-tap picker. It only
/// collects choices; the app delegate applies them and reports back whether
/// they worked.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    /// Called with `true` when recording starts and `false` when it ends
    /// without a new shortcut. The live hotkey has to be switched off while
    /// recording, or pressing it would open the launcher instead of being captured.
    var onRecordingChange: ((Bool) -> Void)?
    /// Apply a newly recorded hotkey. Return false if macOS refused it.
    var onHotkeyChange: ((Hotkey) -> Bool)?
    /// Apply a double-tap choice. Return false if it cannot run yet
    /// (Accessibility permission missing).
    var onDoubleTapChange: ((DoubleTapKey) -> Bool)?

    private let window = SettingsWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 160),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: true
    )
    private let recorder = NSButton(title: "", target: nil, action: nil)
    private let doubleTapPopup = NSPopUpButton()
    private let loginCheckbox = NSButton(checkboxWithTitle: "Open Beacon at login", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var keyMonitor: Any?

    private static let accessibilityHelp =
        "Double-tap needs Accessibility access. Allow Beacon under System Settings > Privacy & Security > Accessibility, then quit and reopen Beacon."

    override init() {
        super.init()
        buildViews()
    }

    /// `doubleTapActive` says whether the saved double-tap choice is actually running.
    func show(doubleTapActive: Bool) {
        recorder.title = Preferences.hotkey.displayString
        doubleTapPopup.selectItem(at: DoubleTapKey.allCases.firstIndex(of: Preferences.doubleTap) ?? 0)
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
        setStatus(doubleTapActive || Preferences.doubleTap == .off ? "" : Self.accessibilityHelp)

        // An agent app is never frontmost on its own; without activating, the
        // window would open behind whatever the user is working in.
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Recording

    @objc private func recorderClicked() {
        if keyMonitor == nil { startRecording() } else { stopRecording(cancelled: true) }
    }

    private func startRecording() {
        recorder.title = "Press shortcut…"
        setStatus("Press the keys you want. Escape cancels.")
        onRecordingChange?(true)
        // A local monitor sees key presses headed for this window before any
        // view does; returning nil swallows them so they do not also beep or
        // trigger buttons.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.record(event)
            return nil
        }
    }

    private func record(_ event: NSEvent) {
        let hotkey = Hotkey(event: event)
        if hotkey.keyCode == UInt32(kVK_Escape), hotkey.modifiers == 0 {
            stopRecording(cancelled: true)
            return
        }
        guard hotkey.hasStrongModifier else {
            setStatus("Include ⌘, ⌥ or ⌃ in the shortcut. Escape cancels.")
            return
        }
        stopRecording(cancelled: false)
        if onHotkeyChange?(hotkey) == true {
            setStatus("")
        } else {
            setStatus("macOS would not register \(hotkey.displayString). The previous shortcut is still active.")
        }
        recorder.title = Preferences.hotkey.displayString
    }

    private func stopRecording(cancelled: Bool) {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
        if cancelled {
            recorder.title = Preferences.hotkey.displayString
            setStatus("")
            onRecordingChange?(false)
        }
    }

    // Leaving the window mid-recording must not leave the hotkey switched off.
    func windowDidResignKey(_ notification: Notification) {
        stopRecording(cancelled: true)
    }

    func windowWillClose(_ notification: Notification) {
        stopRecording(cancelled: true)
    }

    // MARK: Double-tap

    @objc private func doubleTapChanged() {
        let choice = DoubleTapKey.allCases[doubleTapPopup.indexOfSelectedItem]
        let active = onDoubleTapChange?(choice) ?? false
        setStatus(active || choice == .off ? "" : Self.accessibilityHelp)
    }

    // MARK: Login item

    /// macOS keeps the list of login items; `SMAppService` asks it to add or
    /// remove this app. The checkbox always ends up showing what macOS says,
    /// not what was clicked, in case the request was refused.
    @objc private func loginChanged() {
        do {
            if loginCheckbox.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            setStatus("")
        } catch {
            setStatus("Could not change the login item: \(error.localizedDescription)")
        }
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // MARK: Views

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        // The label wraps, so its height (and the window's) depends on the text.
        if let content = window.contentView {
            content.layoutSubtreeIfNeeded()
            window.setContentSize(content.fittingSize)
        }
    }

    private func buildViews() {
        window.title = "Beacon Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self

        recorder.bezelStyle = .rounded
        recorder.target = self
        recorder.action = #selector(recorderClicked)
        recorder.widthAnchor.constraint(equalToConstant: 180).isActive = true

        doubleTapPopup.addItems(withTitles: DoubleTapKey.allCases.map(\.title))
        doubleTapPopup.target = self
        doubleTapPopup.action = #selector(doubleTapChanged)

        loginCheckbox.target = self
        loginCheckbox.action = #selector(loginChanged)

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.preferredMaxLayoutWidth = 260
        statusLabel.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Open launcher:"), recorder],
            [NSTextField(labelWithString: "Double-tap:"), doubleTapPopup],
            [NSGridCell.emptyContentView, loginCheckbox],
            [NSGridCell.emptyContentView, statusLabel],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
        ])
        window.contentView = content
    }
}

/// Beacon has no visible menu bar, so nothing would handle Command-W. This
/// gives the settings window the standard close shortcut.
private final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
