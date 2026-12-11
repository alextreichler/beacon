import AppKit
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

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

/// Which display the launcher opens on.
enum LauncherScreen: String, CaseIterable {
    case mouse, activeWindow, primary

    var title: String {
        switch self {
        case .mouse: "Screen with mouse"
        case .activeWindow: "Screen with active window"
        case .primary: "Primary display"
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

    /// Terminal apps offered in Settings when installed. Any other app can be
    /// picked with "Choose…".
    static let knownTerminals = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
    ]

    /// The app "Open in Terminal" hands folders to. Falls back to Apple's
    /// Terminal when nothing was chosen or the chosen app has been removed.
    static var terminal: URL? {
        get {
            if let path = defaults.string(forKey: "terminalPath"), FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
        }
        set { defaults.set(newValue?.path, forKey: "terminalPath") }
    }

    static var terminalName: String {
        terminal?.deletingPathExtension().lastPathComponent ?? "Terminal"
    }

    /// Stored under "appearance", the key used when the only choices were
    /// system, light and dark, so that earlier choice carries over.
    static var theme: Theme {
        get { defaults.string(forKey: "appearance").flatMap(Theme.init(rawValue:)) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: "appearance") }
    }

    /// Whether the launcher shows a line of shortcut hints after a few idle seconds.
    static var showHints: Bool {
        get { defaults.object(forKey: "showHints") == nil ? true : defaults.bool(forKey: "showHints") }
        set { defaults.set(newValue, forKey: "showHints") }
    }

    /// Folders (full paths) left out of the file-name index.
    static var excludedFolders: [String] {
        get { defaults.stringArray(forKey: "excludedFolders") ?? [] }
        set { defaults.set(newValue, forKey: "excludedFolders") }
    }

    static var doubleTap: DoubleTapKey {
        get { defaults.string(forKey: "doubleTapKey").flatMap(DoubleTapKey.init(rawValue:)) ?? .command }
        set { defaults.set(newValue.rawValue, forKey: "doubleTapKey") }
    }

    static var launcherScreen: LauncherScreen {
        get { defaults.string(forKey: "launcherScreen").flatMap(LauncherScreen.init(rawValue:)) ?? .mouse }
        set { defaults.set(newValue.rawValue, forKey: "launcherScreen") }
    }

    /// Base URL of the OpenAI-compatible LLM server (e.g. `http://wallfacer.local:9931`).
    static var llmEndpoint: String {
        get { defaults.string(forKey: "llmEndpoint") ?? "" }
        set { defaults.set(newValue, forKey: "llmEndpoint") }
    }

    /// Optional model identifier. When empty, `"model"` is omitted so single-model
    /// servers like `llama-server` answer with whichever GGUF is currently loaded.
    static var llmModel: String {
        get { defaults.string(forKey: "llmModel") ?? "" }
        set { defaults.set(newValue, forKey: "llmModel") }
    }

    /// System instructions prepended to every new Ask AI conversation.
    static var llmSystemPrompt: String {
        get {
            guard defaults.object(forKey: "llmSystemPrompt") != nil else {
                return LLMConfiguration.defaultSystemPrompt
            }
            return defaults.string(forKey: "llmSystemPrompt") ?? ""
        }
        set { defaults.set(newValue, forKey: "llmSystemPrompt") }
    }
}

/// The launcher's keys, for the reference list in Settings and the hover
/// sheet in the launcher. The hotkey that opens Beacon is not listed here
/// because it is configurable.
enum KeyBindings {
    static let all: [(keys: String, action: String)] = [
        ("↑  ↓", "Move the selection"),
        ("↩", "Open, or step into a folder"),
        ("⌘↩", "Reveal in Finder"),
        ("⇥  or  →", "Step into a folder, or complete a name"),
        ("←  or  ⌫", "Go up a folder (after a slash)"),
        ("Space  or  ⌘Y", "Quick Look"),
        ("⇧⌘C", "Copy the path"),
        ("⌥⌘C", "Copy the file itself"),
        ("⌘⌫", "Move to the Trash (while browsing a folder)"),
        ("⌘1 – ⌘8", "Open that row"),
        ("⌘T", "Open in your terminal"),
        ("⌘I", "Ask AI about selected file, folder, or clip"),
        ("⌘O", "Actions and Open With"),
        ("⌃W  ⌃U  ⌃K", "Delete word / to start / to end"),
        ("⌃A", "Select all"),
        ("⌃N  ⌃P", "Next / previous result"),
        ("⌥↑  ⌥↓", "Previous / next query in history"),
        ("⎋", "Close the preview or the launcher"),
        ("quit …  forcequit …", "List running apps; ↩ quits one"),
        ("close …  focus/win …", "List open windows; ↩ closes or switches to one"),
        ("clip …", "Clipboard history; ↩ copies, ⌘Y previews"),
        ("eject  lock  sleep", "Eject a disk, lock the screen, sleep"),
        ("emptytrash  trash  dark", "Empty or browse Trash, switch dark mode"),
        ("caffeinate  screensaver", "Keep Mac awake, start screen saver"),
        ("uuid  ip", "Generate UUIDv4, copy local IP address"),
        ("ai …", "Ask your local or OpenAI-compatible LLM (@clip adds clipboard)"),
        ("g …  ddg …  gh …", "Web search (or type https://… / localhost:…)"),
        ("1920*1080  72f to c", "Sums, sizes & unit conversions; ↩ copies"),
    ]

    /// A two-column grid of the bindings, keys right-aligned.
    @MainActor
    static func grid(fontSize: CGFloat, keyColor: NSColor, actionColor: NSColor) -> NSGridView {
        let rows = all.map { binding -> [NSView] in
            let keys = NSTextField(labelWithString: binding.keys)
            keys.font = .systemFont(ofSize: fontSize, weight: .medium)
            keys.textColor = keyColor
            let action = NSTextField(labelWithString: binding.action)
            action.font = .systemFont(ofSize: fontSize)
            action.textColor = actionColor
            return [keys, action]
        }
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 4
        grid.columnSpacing = 12
        return grid
    }
}

/// The apps and files most recently opened through Beacon, newest first.
/// Shown when the launcher opens with nothing typed.
@MainActor
enum Recents {
    private static let key = "recentPaths"
    private static let limit = 8
    /// Cached `AppItem` metadata per path so opening the launcher on an empty
    /// query avoids repeated LaunchServices `isFilePackage` lookups.
    private static var cachedItems: [String: (isDirectory: Bool, item: AppItem)] = [:]

    static func record(_ path: String) {
        var paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        paths.removeAll { $0 == path }
        paths.insert(path, at: 0)
        UserDefaults.standard.set(Array(paths.prefix(limit)), forKey: key)
        Frecency.record(path)
    }

    static func clear() {
        cachedItems.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// Entries that have since been deleted or moved are left out.
    static func items(apps: ContiguousArray<AppItem> = []) -> [AppItem] {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap { path in
            var isDirectory = false
            guard exists(path, isDirectory: &isDirectory) else {
                cachedItems[path] = nil
                return nil
            }
            if let app = apps.first(where: { $0.bundlePath == path }) { return app }
            if let cached = cachedItems[path], cached.isDirectory == isDirectory {
                return cached.item
            }
            let fileName = (path as NSString).lastPathComponent
            let item: AppItem
            if fileName.lowercased().hasSuffix(".app") {
                item = AppItem(
                    name: (fileName as NSString).deletingPathExtension,
                    bundlePath: path,
                    lastModified: .distantPast,
                    kind: .app
                )
            } else {
                var isFolder = isDirectory
                if isFolder, !path.hasPrefix("/Volumes/"),
                   FileBrowser.isPackageDirectory(name: fileName, path: path) {
                    isFolder = false
                }
                item = AppItem(
                    name: fileName,
                    bundlePath: path,
                    lastModified: .distantPast,
                    kind: isFolder ? .folder : .file
                )
            }
            cachedItems[path] = (isDirectory, item)
            return item
        }
    }
}

extension Recents {
    /// Asking whether a file exists on a network volume that has dropped off
    /// can hang for many seconds. For anything under /Volumes, the list of
    /// mounted volumes (which macOS already has in memory) is consulted
    /// instead, and the file itself is not touched.
    fileprivate static func exists(_ path: String, isDirectory: inout Bool) -> Bool {
        guard path.hasPrefix("/Volumes/") else {
            var info = Darwin.stat()
            guard stat(path, &info) == 0 else { return false }
            isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
            return true
        }
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        return mounted.contains { path == $0.path || path.hasPrefix($0.path + "/") }
    }
}

/// How often and how recently each app has been opened through Beacon, used
/// to break ties in app search: among names that match equally well, the one
/// you actually open comes first.
@MainActor
enum Frecency {
    private static let key = "usage"
    /// An opening counts for half as much after this long.
    private static let halfLife: TimeInterval = 30 * 24 * 3600
    private static let limit = 200

    /// Stored per path as [uses, when]. `uses` is already faded to its value at `when`.
    private static func faded(_ entry: [Double], now: TimeInterval) -> Double {
        guard entry.count == 2 else { return 0 }
        return entry[0] * pow(0.5, max(0, now - entry[1]) / halfLife)
    }

    static func record(_ path: String) {
        let now = Date().timeIntervalSince1970
        var usage = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
        usage[path] = [faded(usage[path] ?? [], now: now) + 1, now]
        if usage.count > limit {
            // Drop whatever has faded the most.
            let keep = usage.sorted { faded($0.value, now: now) > faded($1.value, now: now) }.prefix(limit)
            usage = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(usage, forKey: key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// Points to add to each path's match score. One opening is worth 200,
    /// each doubling another 200, up to 900: enough to reorder matches of
    /// the same kind, never enough to lift a weaker kind of match over a
    /// stronger one (see `FuzzyMatcher`).
    static func boosts() -> [String: Int] {
        let now = Date().timeIntervalSince1970
        let usage = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
        return usage.compactMapValues { entry in
            let points = Int(200 * log2(1 + faded(entry, now: now)))
            return points > 0 ? min(points, 900) : nil
        }
    }
}

// MARK: - Window

/// The settings window: a sidebar of sections on the left, the selected
/// section's controls on the right. It only collects choices; the app delegate
/// applies them and reports back whether they worked.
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
    /// The theme choice was saved; restyle the launcher.
    var onThemeChange: (() -> Void)?
    /// The shortcut-hints choice was saved.
    var onHintsChange: (() -> Void)?
    /// The list of folders left out of file search was saved.
    var onExcludedChange: (() -> Void)?

    private enum Pane: Int, CaseIterable {
        case general, shortcuts, files, ai, appearance

        var title: String {
            switch self {
            case .general: "General"
            case .shortcuts: "Shortcuts"
            case .files: "Files"
            case .ai: "AI"
            case .appearance: "Appearance"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .shortcuts: "keyboard"
            case .files: "folder"
            case .ai: "sparkles"
            case .appearance: "paintpalette"
            }
        }
    }

    private let window = SettingsWindow(
        contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: true
    )
    private let sidebar = NSTableView()
    private let themeList = NSTableView()
    private var panes: [NSView] = []
    /// A flat fill over the sidebar for themes with their own colours.
    private let sidebarTint = NSView()
    /// Labels that take the theme's text colour.
    private var textLabels: [NSTextField] = []
    private var colors = ThemeColors.system

    private let recorder = NSButton(title: "", target: nil, action: nil)
    private let doubleTapPopup = NSPopUpButton()
    private let shortcutStatus = NSTextField(wrappingLabelWithString: "")
    private let screenPopup = NSPopUpButton()
    private let terminalPopup = NSPopUpButton()
    private let loginCheckbox = NSButton(checkboxWithTitle: "Open Beacon at login", target: nil, action: nil)
    private let generalStatus = NSTextField(wrappingLabelWithString: "")
    private let hintsCheckbox = NSButton(
        checkboxWithTitle: "Show shortcut hints in the launcher", target: nil, action: nil
    )
    /// Small explanatory lines under the controls; they take the theme's secondary colour.
    private var noteLabels: [NSTextField] = []
    /// Rebuilt on every theme change so its two columns take the theme's colours.
    private let bindingsBox = NSStackView()
    /// One row per excluded folder; rebuilt whenever the list changes.
    private let excludedList = NSStackView()
    private let llmEndpointField = NSTextField()
    private let llmApiKeyField = NSSecureTextField()
    private let clearApiKeyButton = NSButton(title: "Clear", target: nil, action: nil)
    private let llmModelCombo = NSComboBox()
    private let testLLMButton = NSButton(title: "Test Connection", target: nil, action: nil)
    private let llmStatusLabel = NSTextField(wrappingLabelWithString: "")
    private var llmStatusIsError = false
    private let llmSystemPromptField = NSTextField()
    private let resetPromptButton = NSButton(title: "Reset Default", target: nil, action: nil)
    private var keyMonitor: Any?
    /// Suppresses `tableViewSelectionDidChange` during programmatic reloads and selection syncs.
    private var isUpdatingTables = false

    private static let accessibilityHelp =
        "Double-tap needs Accessibility access. Allow Beacon under System Settings > Privacy & Security > Accessibility; it switches on by itself a moment later."

    override init() {
        super.init()
        buildViews()
    }

    /// `doubleTapActive` says whether the saved double-tap choice is actually
    /// running. `pane` optionally names the section to open on.
    func show(doubleTapActive: Bool, pane: String? = nil) {
        recorder.title = Preferences.hotkey.displayString
        doubleTapPopup.selectItem(at: DoubleTapKey.allCases.firstIndex(of: Preferences.doubleTap) ?? 0)
        setStatus(shortcutStatus, doubleTapActive || Preferences.doubleTap == .off ? "" : Self.accessibilityHelp)
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
        hintsCheckbox.state = Preferences.showHints ? .on : .off
        screenPopup.selectItem(at: LauncherScreen.allCases.firstIndex(of: Preferences.launcherScreen) ?? 0)
        setStatus(generalStatus, "")
        llmEndpointField.stringValue = Preferences.llmEndpoint
        llmApiKeyField.stringValue = ""
        refreshApiKeyControls()
        llmModelCombo.stringValue = Preferences.llmModel
        llmSystemPromptField.stringValue = Preferences.llmSystemPrompt
        llmStatusIsError = false
        setStatus(llmStatusLabel, "")
        rebuildTerminalMenu()
        rebuildExcludedList()
        applyTheme()
        if let wanted = Pane.allCases.first(where: { $0.title.lowercased() == pane?.lowercased() }) {
            sidebar.selectRowIndexes(IndexSet(integer: wanted.rawValue), byExtendingSelection: false)
            showPane(wanted)
        }

        // An agent app is never frontmost on its own; without activating, the
        // window would open behind whatever the user is working in.
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    /// Dresses the settings window in the chosen theme, so picking one shows
    /// what it looks like straight away. Buttons and pop-ups stay standard
    /// macOS controls in the theme's light or dark variant.
    private func applyTheme() {
        let theme = Preferences.theme
        colors = theme.colors
        window.appearance = theme.appearance
        window.backgroundColor = colors.background ?? .windowBackgroundColor
        sidebarTint.layer?.backgroundColor = colors.separator.cgColor
        sidebarTint.isHidden = colors.background == nil

        textLabels.forEach { $0.textColor = colors.text }
        shortcutStatus.textColor = colors.secondaryText
        generalStatus.textColor = colors.secondaryText
        llmStatusLabel.textColor = llmStatusIsError ? .systemRed : colors.secondaryText
        noteLabels.forEach { $0.textColor = colors.secondaryText }
        for checkbox in [loginCheckbox, hintsCheckbox] {
            checkbox.attributedTitle = NSAttributedString(
                string: checkbox.title,
                attributes: [.foregroundColor: colors.text, .font: checkbox.font ?? .systemFont(ofSize: NSFont.systemFontSize)]
            )
        }
        bindingsBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        bindingsBox.addArrangedSubview(
            KeyBindings.grid(fontSize: 11, keyColor: colors.text, actionColor: colors.secondaryText)
        )
        fitWindowToPane()   // the shortcut list was just rebuilt
        // Update live row colours in place (preserving active mouse tracking)
        // and sync selection without re-entering `tableViewSelectionDidChange`.
        let section = max(sidebar.selectedRow, 0)
        let themeIndex = Theme.allCases.firstIndex(of: theme) ?? 0
        isUpdatingTables = true
        defer { isUpdatingTables = false }
        for table in [sidebar, themeList] {
            table.enumerateAvailableRowViews { rowView, _ in
                if let themedRow = rowView as? ThemedRowView {
                    themedRow.selectionColor = colors.selection
                    themedRow.needsDisplay = true
                }
                if let cell = rowView.view(atColumn: 0) as? ThemedCellView {
                    cell.textColor = colors.text
                    cell.selectedTextColor = colors.selectionText
                }
            }
        }
        if sidebar.selectedRow != section {
            sidebar.selectRowIndexes(IndexSet(integer: section), byExtendingSelection: false)
        }
        if themeList.selectedRow != themeIndex {
            themeList.selectRowIndexes(IndexSet(integer: themeIndex), byExtendingSelection: false)
        }
    }

    /// A one-line explanation shown under a control.
    private func note(_ text: String) -> NSTextField {
        let note = NSTextField(wrappingLabelWithString: text)
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.widthAnchor.constraint(equalToConstant: 330).isActive = true
        noteLabels.append(note)
        return note
    }

    /// Accessibility access arrived and double-tap started while the window was open.
    func doubleTapDidBecomeActive() {
        if shortcutStatus.stringValue == Self.accessibilityHelp { setStatus(shortcutStatus, "") }
    }

    // MARK: Excluded folders

    private func rebuildExcludedList() {
        excludedList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let folders = Preferences.excludedFolders
        if folders.isEmpty {
            let none = NSTextField(labelWithString: "None")
            none.textColor = colors.secondaryText
            excludedList.addArrangedSubview(none)
        }
        for (index, folder) in folders.enumerated() {
            let name = NSTextField(labelWithString: (folder as NSString).abbreviatingWithTildeInPath)
            name.textColor = colors.text
            name.lineBreakMode = .byTruncatingMiddle
            name.widthAnchor.constraint(equalToConstant: 250).isActive = true
            let remove = NSButton(title: "Remove", target: self, action: #selector(removeExcluded(_:)))
            remove.bezelStyle = .rounded
            remove.controlSize = .small
            remove.tag = index
            let row = NSStackView(views: [name, remove])
            row.spacing = 8
            excludedList.addArrangedSubview(row)
        }
        fitWindowToPane()
    }

    @objc private func addExcluded() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = true
        picker.directoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        picker.prompt = "Exclude"
        picker.message = "Choose folders to leave out of file search."
        guard picker.runModal() == .OK else { return }
        var folders = Preferences.excludedFolders
        for url in picker.urls where !folders.contains(url.path) { folders.append(url.path) }
        Preferences.excludedFolders = folders
        rebuildExcludedList()
        onExcludedChange?()
    }

    @objc private func removeExcluded(_ sender: NSButton) {
        var folders = Preferences.excludedFolders
        guard folders.indices.contains(sender.tag) else { return }
        folders.remove(at: sender.tag)
        Preferences.excludedFolders = folders
        rebuildExcludedList()
        onExcludedChange?()
    }

    @objc private func hintsChanged() {
        Preferences.showHints = hintsCheckbox.state == .on
        onHintsChange?()
    }

    // MARK: AI / Local LLM

    private func refreshApiKeyControls() {
        let hasStored = LLMKeychain.hasKey()
        llmApiKeyField.placeholderString = hasStored
            ? "Stored in Keychain — type to replace"
            : "Optional (Bearer token)"
        clearApiKeyButton.isHidden = !hasStored && llmApiKeyField.stringValue.isEmpty
    }

    @objc private func clearApiKeyPressed() {
        llmApiKeyField.stringValue = ""
        _ = LLMKeychain.setKey("")
        refreshApiKeyControls()
        llmStatusIsError = false
        setStatus(llmStatusLabel, "Removed API key from Keychain.")
    }

    @objc private func resetSystemPromptPressed() {
        Preferences.llmSystemPrompt = LLMConfiguration.defaultSystemPrompt
        llmSystemPromptField.stringValue = Preferences.llmSystemPrompt
    }

    @objc private func testLLMConnectionPressed() {
        Preferences.llmEndpoint = llmEndpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Preferences.llmModel = llmModelCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        testLLMButton.isEnabled = false
        llmStatusIsError = false
        llmStatusLabel.textColor = colors.secondaryText
        setStatus(llmStatusLabel, "Connecting…")

        LLMClient.testConnection(endpoint: Preferences.llmEndpoint, apiKey: LLMKeychain.apiKey()) { [weak self] result in
            guard let self else { return }
            self.testLLMButton.isEnabled = true
            switch result {
            case .success(let report):
                self.llmModelCombo.removeAllItems()
                if !report.models.isEmpty {
                    self.llmModelCombo.addItems(withObjectValues: report.models)
                }
                self.llmStatusIsError = false
                self.llmStatusLabel.textColor = self.colors.secondaryText
                self.setStatus(self.llmStatusLabel, "✓ " + report.summary)
            case .failure(let error):
                self.llmStatusIsError = true
                self.llmStatusLabel.textColor = .systemRed
                self.setStatus(self.llmStatusLabel, error.localizedDescription)
            }
        }
    }

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        textLabels.append(label)
        return label
    }

    private func showPane(_ pane: Pane) {
        stopRecording(cancelled: true)
        for (index, view) in panes.enumerated() { view.isHidden = index != pane.rawValue }
        fitWindowToPane()
    }

    private func setStatus(_ label: NSTextField, _ text: String) {
        label.stringValue = text
        fitWindowToPane()
    }

    /// Makes the window exactly tall enough for the section on show. Sections
    /// differ a lot in height, and a status message appearing adds lines, so
    /// a fixed height either wastes space or cuts the bottom off. The title
    /// bar stays where it is; the window grows and shrinks at the bottom.
    private func fitWindowToPane() {
        guard let content = window.contentView, let pane = panes.first(where: { !$0.isHidden }) else { return }
        content.layoutSubtreeIfNeeded()
        var height = max(Self.minimumHeight, pane.fittingSize.height + Self.paneTopMargin + 26)
        if let screen = window.screen ?? NSScreen.main {
            height = min(height, screen.visibleFrame.height - 60)
        }
        let top = window.frame.maxY
        window.setContentSize(NSSize(width: Self.windowWidth, height: height))
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }

    private static let windowWidth: CGFloat = 680
    private static let minimumHeight: CGFloat = 300
    private static let paneTopMargin: CGFloat = 22

    // MARK: Recording

    @objc private func recorderClicked() {
        if keyMonitor == nil { startRecording() } else { stopRecording(cancelled: true) }
    }

    private func startRecording() {
        recorder.title = "Press shortcut…"
        setStatus(shortcutStatus, "Press the keys you want. Escape cancels.")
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
            setStatus(shortcutStatus, "Include ⌘, ⌥ or ⌃ in the shortcut. Escape cancels.")
            return
        }
        stopRecording(cancelled: false)
        if onHotkeyChange?(hotkey) == true {
            setStatus(shortcutStatus, "")
        } else {
            setStatus(shortcutStatus, "macOS would not register \(hotkey.displayString). The previous shortcut is still active.")
        }
        recorder.title = Preferences.hotkey.displayString
    }

    private func stopRecording(cancelled: Bool) {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
        if cancelled {
            recorder.title = Preferences.hotkey.displayString
            setStatus(shortcutStatus, "")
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
        setStatus(shortcutStatus, active || choice == .off ? "" : Self.accessibilityHelp)
    }

    // MARK: Launcher screen

    @objc private func screenChanged() {
        let index = screenPopup.indexOfSelectedItem
        guard LauncherScreen.allCases.indices.contains(index) else { return }
        Preferences.launcherScreen = LauncherScreen.allCases[index]
    }

    // MARK: Terminal

    /// Lists the installed terminals, the current choice if it is some other
    /// app, and a "Choose…" item for picking any application.
    private func rebuildTerminalMenu() {
        var applications = Preferences.knownTerminals.compactMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
        let current = Preferences.terminal
        if let current, !applications.contains(where: { $0.path == current.path }) {
            applications.append(current)
        }

        terminalPopup.removeAllItems()
        for application in applications {
            terminalPopup.addItem(withTitle: application.deletingPathExtension().lastPathComponent)
            terminalPopup.lastItem?.representedObject = application
            let icon = NSWorkspace.shared.icon(forFile: application.path)
            icon.size = NSSize(width: 16, height: 16)
            terminalPopup.lastItem?.image = icon
        }
        terminalPopup.menu?.addItem(.separator())
        terminalPopup.addItem(withTitle: "Choose…")
        if let index = applications.firstIndex(where: { $0.path == current?.path }) {
            terminalPopup.selectItem(at: index)
        }
    }

    @objc private func terminalChanged() {
        if let application = terminalPopup.selectedItem?.representedObject as? URL {
            Preferences.terminal = application
            return
        }
        // "Choose…": let the user pick any app, then show it in the list.
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.application]
        picker.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        picker.prompt = "Choose"
        picker.message = "Choose the app that \"Open in Terminal\" should use."
        if picker.runModal() == .OK, let application = picker.url {
            Preferences.terminal = application
        }
        rebuildTerminalMenu()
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
            setStatus(generalStatus, "")
        } catch {
            setStatus(generalStatus, "Could not change the login item: \(error.localizedDescription)")
        }
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // MARK: Views

    private func buildViews() {
        window.title = "Beacon Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self

        // Sidebar
        configure(sidebar, rowHeight: 30)
        sidebar.style = .sourceList
        let sidebarScroll = scroll(for: sidebar)
        let sidebarBackground = NSVisualEffectView()
        sidebarBackground.material = .sidebar
        sidebarBackground.blendingMode = .behindWindow
        sidebarTint.wantsLayer = true
        sidebarTint.autoresizingMask = [.width, .height]
        sidebarBackground.addSubview(sidebarTint)
        sidebarBackground.addSubview(sidebarScroll)

        // Panes
        recorder.bezelStyle = .rounded
        recorder.target = self
        recorder.action = #selector(recorderClicked)
        recorder.widthAnchor.constraint(equalToConstant: 180).isActive = true
        doubleTapPopup.addItems(withTitles: DoubleTapKey.allCases.map(\.title))
        doubleTapPopup.target = self
        doubleTapPopup.action = #selector(doubleTapChanged)
        screenPopup.addItems(withTitles: LauncherScreen.allCases.map(\.title))
        screenPopup.target = self
        screenPopup.action = #selector(screenChanged)
        terminalPopup.target = self
        terminalPopup.action = #selector(terminalChanged)
        loginCheckbox.target = self
        loginCheckbox.action = #selector(loginChanged)
        hintsCheckbox.target = self
        hintsCheckbox.action = #selector(hintsChanged)
        for label in [shortcutStatus, generalStatus, llmStatusLabel] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.widthAnchor.constraint(equalToConstant: 330).isActive = true
        }

        // AI controls
        llmEndpointField.placeholderString = "http://wallfacer.local:9931"
        llmEndpointField.lineBreakMode = .byTruncatingTail
        llmEndpointField.usesSingleLineMode = true
        llmEndpointField.delegate = self
        llmEndpointField.widthAnchor.constraint(equalToConstant: 310).isActive = true

        llmApiKeyField.usesSingleLineMode = true
        llmApiKeyField.delegate = self
        llmApiKeyField.widthAnchor.constraint(equalToConstant: 245).isActive = true
        clearApiKeyButton.bezelStyle = .rounded
        clearApiKeyButton.controlSize = .small
        clearApiKeyButton.target = self
        clearApiKeyButton.action = #selector(clearApiKeyPressed)
        let apiKeyRow = NSStackView(views: [llmApiKeyField, clearApiKeyButton])
        apiKeyRow.spacing = 8

        llmModelCombo.placeholderString = "Optional (uses server default)"
        llmModelCombo.completes = true
        llmModelCombo.delegate = self
        llmModelCombo.widthAnchor.constraint(equalToConstant: 200).isActive = true
        testLLMButton.bezelStyle = .rounded
        testLLMButton.target = self
        testLLMButton.action = #selector(testLLMConnectionPressed)
        let modelRow = NSStackView(views: [llmModelCombo, testLLMButton])
        modelRow.spacing = 8

        llmSystemPromptField.placeholderString = LLMConfiguration.defaultSystemPrompt
        llmSystemPromptField.usesSingleLineMode = false
        llmSystemPromptField.cell?.wraps = true
        llmSystemPromptField.cell?.isScrollable = false
        llmSystemPromptField.delegate = self
        llmSystemPromptField.widthAnchor.constraint(equalToConstant: 310).isActive = true
        llmSystemPromptField.heightAnchor.constraint(equalToConstant: 58).isActive = true
        resetPromptButton.bezelStyle = .rounded
        resetPromptButton.controlSize = .small
        resetPromptButton.target = self
        resetPromptButton.action = #selector(resetSystemPromptPressed)

        configure(themeList, rowHeight: 34)
        themeList.style = .plain   // the row view draws its own rounded highlight
        let themeScroll = scroll(for: themeList)
        themeScroll.borderType = .bezelBorder
        themeScroll.widthAnchor.constraint(equalToConstant: 320).isActive = true
        themeScroll.heightAnchor.constraint(equalToConstant: CGFloat(Theme.allCases.count) * 34 + 12).isActive = true

        excludedList.orientation = .vertical
        excludedList.alignment = .leading
        excludedList.spacing = 6
        let addExcludedButton = NSButton(title: "Add Folder…", target: self, action: #selector(addExcluded))
        addExcludedButton.bezelStyle = .rounded

        let bindingsHeading = label("In the launcher")
        bindingsHeading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        panes = [
            pane("General", grid([
                [label("Show launcher on:"), screenPopup],
                [NSGridCell.emptyContentView, note("Which display Beacon opens on when you have more than one.")],
                [label("Terminal:"), terminalPopup],
                [NSGridCell.emptyContentView, note("Where ⌘T in the launcher opens the selected folder.")],
                [NSGridCell.emptyContentView, loginCheckbox],
                [NSGridCell.emptyContentView, note("Starts Beacon in the menu bar when you log in.")],
                [NSGridCell.emptyContentView, generalStatus],
            ])),
            pane("Shortcuts", grid([
                [label("Open launcher:"), recorder],
                [NSGridCell.emptyContentView, note("Shows or hides Beacon from any app. Click, then press a new shortcut.")],
                [label("Double-tap:"), doubleTapPopup],
                [NSGridCell.emptyContentView, note("Tapping this key twice quickly also opens Beacon.")],
                [NSGridCell.emptyContentView, shortcutStatus],
                [NSGridCell.emptyContentView, hintsCheckbox],
                [NSGridCell.emptyContentView, note("After 3 idle seconds, lists the keys for the selected item. The keyboard icon in the launcher always shows them all.")],
                [bindingsHeading, bindingsBox],
            ])),
            pane("Files", grid([
                [label("Not searched:"), excludedList],
                [NSGridCell.emptyContentView, addExcludedButton],
                [NSGridCell.emptyContentView, note("File search covers your home folder. Folders listed here, and everything inside them, are left out. Hidden files, ~/Library and build folders such as node_modules are always left out.")],
                [NSGridCell.emptyContentView, note("The first time Beacon reads Desktop, Documents or Downloads, macOS asks whether to allow it. Exclude a folder to avoid being asked for it.")],
            ])),
            pane("AI", grid([
                [label("Server URL:"), llmEndpointField],
                [NSGridCell.emptyContentView, note("Base URL of your llama.cpp, Ollama, LM Studio, or OpenAI-compatible server (for example http://wallfacer.local:9931).")],
                [label("API key:"), apiKeyRow],
                [NSGridCell.emptyContentView, note("Optional. Kept in the macOS Keychain and sent as Authorization: Bearer.")],
                [label("Model:"), modelRow],
                [NSGridCell.emptyContentView, note("Leave blank for single-model servers like llama-server. Test Connection checks /v1/models and lists available IDs.")],
                [NSGridCell.emptyContentView, llmStatusLabel],
                [label("System prompt:"), llmSystemPromptField],
                [NSGridCell.emptyContentView, resetPromptButton],
                [NSGridCell.emptyContentView, note("Type \"ai <question>\" in Beacon to open a floating answer window. Include @clip to attach your latest clipboard text.")],
            ])),
            pane("Appearance", themeScroll),
        ]

        let content = NSView()
        sidebarBackground.translatesAutoresizingMaskIntoConstraints = false
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(sidebarBackground)
        NSLayoutConstraint.activate([
            sidebarBackground.topAnchor.constraint(equalTo: content.topAnchor),
            sidebarBackground.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarBackground.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebarBackground.widthAnchor.constraint(equalToConstant: 170),
            sidebarScroll.topAnchor.constraint(equalTo: sidebarBackground.topAnchor, constant: 10),
            sidebarScroll.bottomAnchor.constraint(equalTo: sidebarBackground.bottomAnchor),
            sidebarScroll.leadingAnchor.constraint(equalTo: sidebarBackground.leadingAnchor),
            sidebarScroll.trailingAnchor.constraint(equalTo: sidebarBackground.trailingAnchor),
        ])
        for pane in panes {
            pane.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.paneTopMargin),
                pane.leadingAnchor.constraint(equalTo: sidebarBackground.trailingAnchor, constant: 28),
                // Keeps a pane that grows wider (longer text, larger type) inside the window.
                pane.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -28),
            ])
        }
        window.contentView = content
        window.setContentSize(NSSize(width: 680, height: 560))

        isUpdatingTables = true
        sidebar.reloadData()
        themeList.reloadData()
        sidebar.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let savedThemeIndex = Theme.allCases.firstIndex(of: Preferences.theme) ?? 0
        themeList.selectRowIndexes(IndexSet(integer: savedThemeIndex), byExtendingSelection: false)
        isUpdatingTables = false
        showPane(.general)
    }

    /// A section: its heading with the controls underneath.
    private func pane(_ title: String, _ body: NSView) -> NSView {
        let heading = label(title)
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        let stack = NSStackView(views: [heading, body])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        return stack
    }

    private func grid(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        return grid
    }

    private func configure(_ table: NSTableView, rowHeight: CGFloat) {
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("column")))
        table.headerView = nil
        table.rowHeight = rowHeight
        table.allowsEmptySelection = false
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
    }

    private func scroll(for table: NSTableView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        return scroll
    }
}

extension SettingsWindowController: NSTextFieldDelegate, NSComboBoxDelegate {
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === llmEndpointField {
            Preferences.llmEndpoint = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if field === llmApiKeyField {
            let ok = LLMKeychain.setKey(field.stringValue)
            field.textColor = ok ? .labelColor : .systemRed
            refreshApiKeyControls()
        } else if field === llmModelCombo {
            Preferences.llmModel = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if field === llmSystemPromptField {
            Preferences.llmSystemPrompt = field.stringValue
        }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        let idx = llmModelCombo.indexOfSelectedItem
        if idx >= 0, let chosen = llmModelCombo.itemObjectValue(at: idx) as? String {
            Preferences.llmModel = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

extension SettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === sidebar ? Pane.allCases.count : Theme.allCases.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let image: NSImage?
        let title: String
        if tableView === sidebar {
            let pane = Pane.allCases[row]
            image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil)
            title = pane.title
        } else {
            let theme = Theme.allCases[row]
            image = theme.swatch
            title = theme.title
        }

        let cell = ThemedCellView()
        let imageView = NSImageView()
        imageView.image = image
        // Sidebar symbols are template images; tint them like the text.
        imageView.contentTintColor = colors.text
        let label = NSTextField(labelWithString: title)
        cell.imageView = imageView
        cell.textField = label
        cell.textColor = colors.text
        cell.selectedTextColor = colors.selectionText
        let stack = NSStackView(views: [imageView, label])
        stack.spacing = tableView === sidebar ? 6 : 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = ThemedRowView()
        rowView.selectionColor = colors.selection
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingTables,
              let table = notification.object as? NSTableView,
              table.selectedRow >= 0 else { return }
        if table === sidebar {
            showPane(Pane.allCases[table.selectedRow])
        } else {
            let theme = Theme.allCases[table.selectedRow]
            guard theme != Preferences.theme else { return }
            Preferences.theme = theme
            applyTheme()
            onThemeChange?()
        }
    }
}

/// A list row whose highlight is the theme's selection colour.
private final class ThemedRowView: NSTableRowView {
    var selectionColor: NSColor = .selectedContentBackgroundColor

    // Always report "emphasized", so the highlight and the cell's text colour
    // do not change with which list has keyboard focus.
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        selectionColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
}

/// A list cell that switches its text and symbol colour on the highlighted row.
private final class ThemedCellView: NSTableCellView {
    var textColor: NSColor = .labelColor {
        didSet { applyColors() }
    }
    var selectedTextColor: NSColor = .alternateSelectedControlTextColor {
        didSet { applyColors() }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let color = backgroundStyle == .emphasized ? selectedTextColor : textColor
        textField?.textColor = color
        imageView?.contentTintColor = color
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
