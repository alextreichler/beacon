import AppKit
import Quartz   // QLPreviewPanel (Quick Look)
import UniformTypeIdentifiers

private enum Layout {
    static let width: CGFloat = 680
    static let searchAreaHeight: CGFloat = 60
    static let rowHeight: CGFloat = 46
    static let listPadding: CGFloat = 6
    static let iconSize: CGFloat = 32
    /// Rows visible at once; app search never returns more than this.
    static let maxRows = 8
    /// Browsing lists a whole folder and scrolls, up to this many entries.
    static let browseLimit = 500
    /// Height of the shortcut-hint line at the bottom, when it is showing.
    static let hintHeight: CGFloat = 26
    /// Idle time before the hint line appears.
    static let hintDelay: TimeInterval = 3
}

// MARK: - Panel

/// Borderless floating panel. `.nonactivatingPanel` lets it become key and take
/// typing without activating Beacon, so the frontmost app keeps its state and
/// full-screen spaces are not switched away from.
final class LauncherPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Layout.width, height: Layout.searchAreaHeight),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none   // appear instantly
    }

    // Borderless windows refuse key status unless told otherwise.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Gets every key press before the search field does. Return true to
    /// consume it. Used for shortcuts the text system has no binding for
    /// (Control-W, Command-Return, ...).
    var onKeyDown: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true { return }
        super.sendEvent(event)
    }

    // Quick Look asks the key window's responder chain who is in charge of the
    // shared preview panel. Answering here is what entitles the launcher to
    // feed it items.
    weak var previewDataSource: QLPreviewPanelDataSource?

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // Quick Look's Objective-C headers do not say these run on the main thread
    // (they do: it is UI), so the compiler needs telling. The shared panel is
    // fetched inside the block because the parameter cannot be carried into it.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { QLPreviewPanel.shared().dataSource = previewDataSource }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { QLPreviewPanel.shared().dataSource = nil }
    }
}

// MARK: - Controller

/// Builds the panel's views and drives search, selection and launching.
@MainActor
final class LauncherPanelController: NSObject {
    private let indexer: AppIndexer
    private let panel = LauncherPanel()
    private let searchField = NSTextField()
    private let searchIcon = NSImageView()
    private var searchIconSymbol = "magnifyingglass"
    private let separator = NSBox()
    /// A flat fill laid over the system background for themes with their own
    /// background colour; hidden for the macOS light and dark looks.
    private let themeBackground = NSView()
    private let backgroundView = NSVisualEffectView()
    private var colors = ThemeColors.system
    /// Small note beside the search field: how many rows there are when they
    /// do not all fit, and whether the file index is still being built.
    private let statusLabel = NSTextField(labelWithString: "")

    /// Keyboard icon at the right of the search field; hovering shows every shortcut.
    private let shortcutsIcon = HoverImageView()
    private var shortcutSheet: NSPanel?
    /// One line of shortcuts for the selected item, shown after an idle pause.
    private let hintLabel = NSTextField(labelWithString: "")
    private let hintSeparator = NSBox()
    private var hintVisible = false
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private var listHeight: NSLayoutConstraint!

    private var matcher = FuzzyMatcher()
    private let browser = FileBrowser()
    private let commands = CommandProvider()
    private let clipboard: ClipboardHistory
    private let fileSearch = FileSearch()
    /// Set while the query is a command ("quit ...", "close ...").
    private var commandQuery: CommandQuery?
    /// Set while the query is `ai` or `ai <prompt>`.
    private var aiQuery: AIQuery?
    /// Set while the query is a direct URL or web search bang.
    private var webQuery: WebQuery?
    /// Opens Beacon's Settings window, optionally on a named pane (e.g. `"AI"`).
    var onOpenSettings: ((String?) -> Void)?
    /// The current query read as a location on disk; nil when the field is empty.
    private var browseQuery: BrowseQuery?
    private var results: [AppItem] = []
    /// Pre-computed `lstat` metadata for the current `FileSearch` additions.
    private var searchStats: [String: FileStat] = [:]
    /// Cached calendar year for the current render turn, avoiding per-row timezone lookups.
    private var renderYear: Int32 = FileDetail.currentYear()
    /// The answer, when the query is a sum; it is shown as the first row.
    private var calculation: Calculator.Result?
    /// Extra points for apps opened often and recently; read when the panel opens.
    private var boosts: [String: Int] = [:]
    /// Used only to work out which characters of a name to highlight.
    private var highlighter = FuzzyMatcher()
    /// When each indexed app was last modified, to tell which icons are stale.
    private var appStamps: [String: Date] = [:]
    /// True once the arrow keys have moved the selection since the last keystroke.
    private var selectionMovedByUser = false
    /// True while the field is empty and the rows are recently opened items.
    private var showingRecents = false
    /// The file Quick Look is showing, if its panel is up.
    private var previewURL: NSURL?
    /// Dismisses the launcher when clicking outside both panels during Quick Look.
    private var previewClickMonitor: Any?
    /// Row the actions menu was opened for.
    private var menuRow = -1
    private let icons = IconLoader()

    /// Top-left corner the panel hangs from; it grows downward as results appear.
    private var anchor = NSPoint.zero
    /// The panel's width on the screen it was opened on.
    private var anchorWidth = Layout.width
    private var isHiding = false
    /// Set when the panel lost keyboard focus while a folder was still being
    /// read; focus is taken back when the listing arrives. See `listEntries`.
    private var refocusWhenListed = false
    /// Bundle paths of currently running apps, used to draw the running dot on `.app` rows.
    private var runningAppPaths: Set<String> = []
    /// Ring of the last 20 non-empty executed or dismissed queries, oldest to newest.
    private var queryHistory: [String] = []
    private var historyIndex: Int?
    private var historyDraft = ""
    private static let maxHistory = 20

    init(indexer: AppIndexer, clipboard: ClipboardHistory = ClipboardHistory()) {
        self.indexer = indexer
        self.clipboard = clipboard
        super.init()
        buildViews()
        applyTheme()
        icons.onLoad = { [weak self] path, image in self?.showIcon(image, forPath: path) }
        panel.onKeyDown = { [weak self] event in self?.handleShortcut(event) ?? false }
        panel.previewDataSource = self
        fileSearch.onResults = { [weak self] text, items, stats in
            self?.addSearchResults(items, stats: stats, for: text)
        }
        fileSearch.onIndexingChange = { [weak self] in
            // The index has just become complete: search again for what is typed.
            guard let self else { return }
            if panel.isVisible { updateResults() } else { updateStatus() }
        }
        fileSearch.start()
        icons.isWanted = { [weak self] path in self?.isNearVisible(path) ?? false }
        browser.onListingReady = { [weak self] in self?.listingArrived() }
        commands.clipboard = clipboard
        commands.onSetQuery = { [weak self] query in self?.setQuery(query) }
        commands.onUpdate = { [weak self] in
            guard let self, panel.isVisible, commandQuery != nil else { return }
            updateResults()
        }
        clipboard.onChange = { [weak self] in
            guard let self, panel.isVisible, commandQuery?.verb == .clip else { return }
            commands.invalidate()
            updateResults()
        }
        // Follow apps as they launch and exit, both for the quit list and the running dot.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(applicationsChanged),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(applicationsChanged),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil
        )
        refreshRunningApps()
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(listScrolled),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
        prewarm()
    }

    /// Warms the `~/` directory cache and icons for `Recents` off the main path.
    func prewarm() {
        browser.prewarmHome()
        icons.prewarm(paths: Recents.items(apps: indexer.apps).map(\.bundlePath))
    }

    /// The list of excluded folders in Settings changed.
    func excludedFoldersChanged() {
        fileSearch.setExcluded(Preferences.excludedFolders)
    }

    var isVisible: Bool { panel.isVisible }
    var clipboardHistory: ClipboardHistory { clipboard }

    /// Stops background work before the app exits.
    func shutdown() {
        commands.shutdown()
        clipboard.cleanupPreviewFile()
        fileSearch.stop()
    }

    /// Applies the theme chosen in Settings to everything the panel draws.
    func applyTheme() {
        let theme = Preferences.theme
        colors = theme.colors
        panel.appearance = theme.appearance

        themeBackground.layer?.backgroundColor = colors.background?.cgColor
        themeBackground.isHidden = colors.background == nil
        searchField.textColor = colors.text
        searchField.placeholderAttributedString = NSAttributedString(
            string: "Search Beacon",
            attributes: [
                .foregroundColor: colors.background == nil
                    ? NSColor.placeholderTextColor : colors.secondaryText.withAlphaComponent(0.7),
                .font: searchField.font ?? .systemFont(ofSize: 24, weight: .light),
            ]
        )
        updateSearchIcon()
        shortcutsIcon.contentTintColor = colors.secondaryText
        hintLabel.textColor = colors.secondaryText
        statusLabel.textColor = colors.secondaryText
        hintSeparator.fillColor = colors.separator
        refreshBorder()
        shortcutSheet = nil   // rebuilt in the new colours when next needed
        separator.fillColor = colors.separator
        tableView.reloadData()   // rows carry their colours
    }

    /// A hairline around the panel. The window shadow that normally sets it
    /// apart all but disappears over a dark window, and a dark theme then
    /// melts into whatever is behind it.
    private func refreshBorder() {
        backgroundView.layer?.borderWidth = 1
        // Resolved under the panel's own appearance: a layer colour is fixed
        // at the moment it is set and does not follow light/dark by itself.
        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            backgroundView.layer?.borderColor = colors.separator.cgColor
        }
    }

    func toggle() {
        if panel.isVisible { hide() } else { show() }
    }

    func show(query: String = "") {
        guard let visible = targetScreen()?.visibleFrame else { return }

        // Worked out once here, for the screen the panel is about to appear
        // on; until it is on screen the panel itself still reports the screen
        // it was last shown on.
        anchorWidth = min(Layout.width, visible.width - 40)
        anchor = NSPoint(x: visible.midX - anchorWidth / 2, y: visible.maxY - visible.height * 0.25)
        browser.invalidate()   // folders may have changed since the last time
        if BrowseQuery(query)?.namesFolder != true {
            browser.prewarmHome()
        }
        commands.invalidate()
        boosts = Frecency.boosts()
        renderYear = FileDetail.currentYear()
        refreshRunningApps()
        historyIndex = nil
        historyDraft = ""
        refreshBorder()   // macOS may have switched between light and dark
        setQuery(query)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        moveCaretToEnd()
        scheduleHint()
    }

    private func targetScreen() -> NSScreen? {
        switch Preferences.launcherScreen {
        case .mouse:
            let mouse = NSEvent.mouseLocation
            return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
                ?? NSScreen.main ?? NSScreen.screens.first
        case .activeWindow:
            return activeWindowScreen() ?? NSScreen.main ?? NSScreen.screens.first
        case .primary:
            return NSScreen.screens.first ?? NSScreen.main
        }
    }

    /// Finds the screen carrying the frontmost application's top on-screen window.
    private func activeWindowScreen() -> NSScreen? {
        guard let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let primaryHeight = NSScreen.screens.first?.frame.height,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                  as? [[String: Any]]
        else { return nil }
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == frontPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 0, bounds.height > 0
            else { continue }
            let center = NSPoint(x: bounds.midX, y: primaryHeight - bounds.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return screen
            }
            let appKitRect = NSRect(
                x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height
            )
            return NSScreen.screens.max { lhs, rhs in
                let lArea = lhs.frame.intersection(appKitRect)
                let rArea = rhs.frame.intersection(appKitRect)
                return (lArea.width * lArea.height) < (rArea.width * rArea.height)
            }
        }
        return nil
    }

    func hide() {
        // orderOut makes the panel resign key, which calls back into hide().
        guard panel.isVisible, !isHiding else { return }
        isHiding = true
        refocusWhenListed = false
        recordHistory(searchField.stringValue)
        historyIndex = nil
        historyDraft = ""
        fileSearch.cancel()
        icons.cancelPending()
        closePreview()
        hideShortcutSheet()
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showHint), object: nil)
        hintVisible = false
        panel.orderOut(nil)
        setQuery("")
        isHiding = false
    }

    /// The index was swapped; refresh what is on screen.
    func indexDidChange() {
        // A reinstalled app may have a new icon at the same path. Only apps
        // that changed or went away lose their cached icon; the rest stay.
        var stamps: [String: Date] = [:]
        for app in indexer.apps { stamps[app.bundlePath] = app.lastModified }
        icons.remove(paths: appStamps.keys.filter { stamps[$0] != appStamps[$0] })
        appStamps = stamps
        if panel.isVisible { updateResults() }
    }

    // MARK: Search

    private func setQuery(_ query: String, browsingHistory: Bool = false) {
        if !browsingHistory { historyIndex = nil }
        searchField.stringValue = query
        moveCaretToEnd()
        updateResults()
    }

    private func recordHistory(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if let existing = queryHistory.firstIndex(of: trimmed) {
            queryHistory.remove(at: existing)
        }
        queryHistory.append(trimmed)
        if queryHistory.count > Self.maxHistory {
            queryHistory.removeFirst(queryHistory.count - Self.maxHistory)
        }
    }

    private func navigateHistory(older: Bool) {
        if older {
            guard !queryHistory.isEmpty else { return }
            if let current = historyIndex {
                guard current > 0 else { return }
                historyIndex = current - 1
            } else {
                historyDraft = searchField.stringValue
                historyIndex = queryHistory.count - 1
            }
            if let index = historyIndex {
                setQuery(queryHistory[index], browsingHistory: true)
            }
        } else {
            guard let current = historyIndex else { return }
            if current + 1 < queryHistory.count {
                historyIndex = current + 1
                setQuery(queryHistory[current + 1], browsingHistory: true)
            } else {
                historyIndex = nil
                setQuery(historyDraft, browsingHistory: true)
            }
        }
    }

    /// Setting the field's text (or focusing it) selects everything; typing
    /// should continue after the text instead.
    private func moveCaretToEnd() {
        let length = (searchField.stringValue as NSString).length
        searchField.currentEditor()?.selectedRange = NSRange(location: length, length: 0)
    }

    private func updateResults() {
        let query = searchField.stringValue
        fileSearch.cancel()   // whatever was being searched for is out of date now
        searchStats.removeAll(keepingCapacity: true)
        renderYear = FileDetail.currentYear()
        selectionMovedByUser = false
        commandQuery = CommandQuery(query)
        if commandQuery == nil { commands.invalidate() }
        aiQuery = commandQuery == nil ? AIQuery(query) : nil
        calculation = (commandQuery == nil && aiQuery == nil) ? Calculator.evaluate(query) : nil
        webQuery = (commandQuery == nil && aiQuery == nil && calculation == nil) ? WebQuery(query) : nil
        // A command, AI prompt, or direct URL/bang is not a path, so none of the browsing keys apply to it.
        browseQuery = (commandQuery == nil && aiQuery == nil && webQuery == nil) ? BrowseQuery(query) : nil
        showingRecents = browseQuery == nil && commandQuery == nil && aiQuery == nil && webQuery == nil
        if let commandQuery {
            results = commands.results(for: commandQuery, limit: Layout.browseLimit)
        } else if let aiQuery {
            results = makeAIResults(for: aiQuery)
        } else if let webQuery {
            results = [AppItem(
                name: webQuery.title,
                bundlePath: webQuery.url.absoluteString,
                lastModified: .distantPast,
                kind: .web
            )]
        } else if showingRecents {
            // Nothing typed: offer what was opened last.
            results = Recents.items(apps: indexer.apps)
        } else if let browseQuery, browseQuery.namesFolder {
            // A path: list that folder.
            results = listEntries(browseQuery, limit: Layout.browseLimit)
        } else {
            // A bare word: apps first, then matching entries of the home folder
            // in whatever rows are left.
            results = matcher.search(query, in: indexer.apps, limit: Layout.maxRows, boost: boosts)
            if let browseQuery, results.count < Layout.maxRows {
                results += listEntries(browseQuery, limit: Layout.maxRows - results.count)
            }
            // ...and, a moment later, files with that name from anywhere in the
            // home folder (see `addSearchResults`).
            fileSearch.search(query.trimmingCharacters(in: .whitespaces), boosts: boosts)
        }
        if let calculation {
            // A sum: its answer goes first. The Calculator app lends its icon.
            results.insert(AppItem(
                name: "= " + calculation.text, bundlePath: "/System/Applications/Calculator.app",
                lastModified: .distantPast, kind: .calculation
            ), at: 0)
        }
        tableView.reloadData()
        if !results.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
        updateSearchIcon()
        updateHintText()
        updateStatus()
        resizeToFitResults()
    }

    /// Builds the launcher rows for `ai` and `ai <prompt>`. `AppItem.bundlePath`
    /// carries the row's subtitle and `tag` selects the action:
    /// `0` = ask as typed, `1` = attach latest clipboard text, `2` = open AI Settings.
    private func makeAIResults(for query: AIQuery) -> [AppItem] {
        let normalized = LLMClient.normalizeEndpoint(Preferences.llmEndpoint)
        guard !normalized.isEmpty else {
            let title = query.prompt.isEmpty ? "Configure Local LLM…" : "Ask AI: \"\(query.prompt)\""
            return [AppItem(
                name: title,
                bundlePath: "No server URL configured — Return opens Settings → AI",
                lastModified: .distantPast,
                kind: .ai,
                tag: 2
            )]
        }

        let host = LLMClient.hostSummary(for: normalized, model: Preferences.llmModel)
        let recentClipEntry = clipboard.entries.first { entry in
            switch entry.content {
            case .text, .url: true
            case .file: false
            }
        }

        var items: [AppItem] = []
        if query.prompt.isEmpty {
            items.append(AppItem(
                name: "Open Ask AI",
                bundlePath: "\(host) — Open floating chat window",
                lastModified: .distantPast,
                kind: .ai,
                tag: 0
            ))
            if let clip = recentClipEntry {
                items.append(AppItem(
                    name: "Ask AI about Clipboard",
                    bundlePath: "\(host) — \"\(clip.title)\"",
                    lastModified: .distantPast,
                    kind: .ai,
                    tag: 1
                ))
            }
        } else {
            items.append(AppItem(
                name: "Ask AI: \"\(query.prompt)\"",
                bundlePath: "\(host) — Open floating answer",
                lastModified: .distantPast,
                kind: .ai,
                tag: 0
            ))
            if let clip = recentClipEntry,
               query.prompt.range(of: "@clip", options: .caseInsensitive) == nil {
                items.append(AppItem(
                    name: "Ask AI with Clipboard: \"\(query.prompt)\"",
                    bundlePath: "Attaches \"\(clip.title)\" · \(host)",
                    lastModified: .distantPast,
                    kind: .ai,
                    tag: 1
                ))
            }
        }
        return items
    }

    private static func aiRowIcon(colors: ThemeColors) -> NSImage {
        let size = NSSize(width: Layout.iconSize, height: Layout.iconSize)
        return NSImage(size: size, flipped: false) { rect in
            let box = rect.insetBy(dx: 2, dy: 2)
            let fill = colors.background != nil
                ? colors.folder.withAlphaComponent(0.20)
                : NSColor.controlAccentColor.withAlphaComponent(0.16)
            fill.setFill()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()

            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            if let base = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Ask AI")?
                .withSymbolConfiguration(config) {
                let tint = colors.background != nil ? colors.folder : NSColor.controlAccentColor
                let symbol = (base.copy() as? NSImage) ?? base
                symbol.lockFocus()
                tint.set()
                NSRect(origin: .zero, size: symbol.size).fill(using: .sourceAtop)
                symbol.unlockFocus()
                let origin = NSPoint(
                    x: rect.midX - symbol.size.width * 0.5,
                    y: rect.midY - symbol.size.height * 0.5
                )
                symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
    }

    /// Updates the leading search-bar symbol and tint to reflect the active mode.
    private func updateSearchIcon() {
        let symbol: String
        let tint: NSColor
        if commandQuery != nil {
            symbol = "terminal"
            tint = colors.secondaryText
        } else if aiQuery != nil {
            symbol = "sparkles"
            tint = colors.secondaryText
        } else if calculation != nil {
            symbol = "equal.circle"
            tint = colors.secondaryText
        } else if webQuery != nil {
            symbol = "globe"
            tint = colors.secondaryText
        } else if browseQuery?.namesFolder == true {
            symbol = "folder"
            tint = colors.folder
        } else {
            symbol = "magnifyingglass"
            tint = colors.secondaryText
        }
        if symbol != searchIconSymbol {
            searchIconSymbol = symbol
            searchIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        searchIcon.contentTintColor = tint
    }

    /// Says what the rows alone do not: that there are more of them than
    /// fit, that a folder is still loading or empty, that nothing matched, or
    /// that file search is still incomplete while indexing for the first time.
    private func updateStatus() {
        var notes: [String] = []
        let trimmed = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        if commandQuery == nil, let browseQuery, !browseQuery.namesFolder, fileSearch.isIndexing,
           trimmed.count >= 2 {
            notes.append("Indexing files…")
        }
        if results.isEmpty, !trimmed.isEmpty {
            if browser.isLoading {
                notes.append("Loading…")
            } else if let browseQuery, browseQuery.namesFolder, browseQuery.filter.isEmpty, browser.directoryExists {
                notes.append("Empty folder")
            } else {
                notes.append("No matches")
            }
        } else if results.count > Layout.maxRows {
            notes.append(results.count >= Layout.browseLimit ? "\(Layout.browseLimit)+ items" : "\(results.count) items")
        }
        statusLabel.stringValue = notes.joined(separator: " · ")
    }

    /// The text the rows were matched against, for highlighting.
    private var highlightQuery: String {
        if let commandQuery { return commandQuery.filter }
        if let browseQuery { return browseQuery.namesFolder ? browseQuery.filter : searchField.stringValue }
        return ""
    }

    /// Lists a folder. A folder that is slow to read comes back empty at
    /// first and fills in through `listingArrived`.
    ///
    /// The slowest case of all is macOS's "Beacon would like to access..."
    /// prompt, which holds the listing until the user answers and takes
    /// keyboard focus away, which would normally dismiss the launcher the
    /// moment the user clicks Allow. Losing focus while a listing is still
    /// outstanding is therefore forgiven (see `windowDidResignKey`), and
    /// focus is taken back here once the listing is in.
    private func listEntries(_ query: BrowseQuery, limit: Int) -> [AppItem] {
        browser.entries(for: query, limit: limit)
    }

    private func listingArrived() {
        guard panel.isVisible else { return }
        if refocusWhenListed {
            refocusWhenListed = false
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(searchField)
            moveCaretToEnd()
        }
        updateResults()
    }

    /// File-search matches have arrived. They go under the rows already
    /// showing, so nothing the user is looking at moves, and only if the field
    /// still holds the text they were searched for.
    private func addSearchResults(_ items: [AppItem], stats: [String: FileStat], for text: String) {
        guard panel.isVisible, commandQuery == nil, let browseQuery, !browseQuery.namesFolder,
              searchField.stringValue.trimmingCharacters(in: .whitespaces) == text else { return }
        let showing = Set(results.map(\.bundlePath))
        let additions = items.filter { !showing.contains($0.bundlePath) }
        guard !additions.isEmpty else { return }

        for (path, stat) in stats { searchStats[path] = stat }
        renderYear = FileDetail.currentYear()

        let selected = tableView.selectedRow
        results += additions
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: max(selected, 0)), byExtendingSelection: false)
        updateHintText()
        updateStatus()
        resizeToFitResults()
        // Matches that landed below the last visible row: show that the list scrolls.
        if results.count > Layout.maxRows { scrollView.flashScrollers() }
    }

    /// The folder whose contents the current query lists, without a trailing
    /// slash; nil when the rows are not a folder listing.
    private var listedFolder: String? {
        guard let path = browseQuery?.directoryPath else { return nil }
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// True for rows that are not in the listed folder (recent items, file
    /// search matches), which therefore need to say where they are.
    private func isElsewhere(_ item: AppItem) -> Bool {
        (item.bundlePath as NSString).deletingLastPathComponent != listedFolder
    }

    private func resizeToFitResults() {
        // Longer lists (browsing) scroll inside the same eight-row window.
        let rowsHeight = CGFloat(min(results.count, Layout.maxRows)) * Layout.rowHeight
        listHeight.constant = rowsHeight
        separator.isHidden = results.isEmpty
        hintLabel.isHidden = !hintVisible
        hintSeparator.isHidden = !hintVisible
        let height = Layout.searchAreaHeight
            + (results.isEmpty ? 0 : 1 + rowsHeight + Layout.listPadding * 2)
            + (hintVisible ? Layout.hintHeight : 0)
        panel.setFrame(NSRect(x: anchor.x, y: anchor.y - height, width: anchorWidth, height: height), display: true)
        panel.invalidateShadow()   // the shadow follows the rounded, resized shape
    }

    private func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        selectionMovedByUser = true
        let row = max(0, min(results.count - 1, tableView.selectedRow + delta))
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    /// Return on a row: step into a folder, open anything else.
    private func activate(row: Int) {
        guard results.indices.contains(row) else { return }
        let item = results[row]
        let url = URL(fileURLWithPath: item.bundlePath, isDirectory: item.kind != .file)
        switch item.kind {
        case .calculation:
            if let calculation {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(calculation.text, forType: .string)
            }
            hide()
        case .command:
            guard let target = commands.target(for: item) else { return }
            guard target.keepsOpen else {
                hide()
                target.perform()
                return
            }
            // Stay open: quitting or closing several things in a row is the
            // point. Apps leaving the quit list is driven by macOS saying
            // they have exited (`applicationsChanged`); nothing announces a
            // window closing, so that list is rebuilt after a short pause.
            let activeVerb = commandQuery?.verb
            recordHistory(searchField.stringValue)
            target.perform()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.panel.isVisible, let verb = self.commandQuery?.verb,
                          verb == activeVerb, !verb.listsApplications else { return }
                    self.commands.invalidate()
                    self.updateResults()
                }
            }
        case .setting:
            Frecency.record(item.bundlePath)
            hide()
            if let settingURL = URL(string: item.bundlePath) {
                NSWorkspace.shared.open(settingURL)
            }
        case .web:
            hide()
            if let targetURL = URL(string: item.bundlePath) {
                NSWorkspace.shared.open(targetURL)
            }
        case .ai:
            let activeAI = aiQuery
            let tag = item.tag
            let clipText = (tag == 1 || activeAI?.prompt.range(of: "@clip", options: .caseInsensitive) != nil)
                ? clipboard.latestText : nil
            hide()
            if tag == 2 {
                onOpenSettings?("AI")
            } else if let activeAI {
                let prompt = activeAI.resolvedPrompt(clipboardText: clipText, attachClipboard: tag == 1)
                ChatWindow.start(prompt: prompt)
            }
        case .folder:
            enterOrComplete(row: row)
        case .app:
            Recents.record(item.bundlePath)
            hide()
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { NSLog("Beacon: could not open %@: %@", item.bundlePath, error.localizedDescription) }
            }
        case .file:
            Recents.record(item.bundlePath)
            hide()
            NSWorkspace.shared.open(url)
        }
    }

    private func refreshRunningApps() {
        var paths: Set<String> = []
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let url = app.bundleURL else { continue }
            paths.insert(url.path)
            let resolved = url.resolvingSymlinksInPath().path
            if resolved != url.path { paths.insert(resolved) }
        }
        runningAppPaths = paths
    }

    /// An app has launched or exited: refresh running dots and any live quit list.
    @objc private func applicationsChanged() {
        refreshRunningApps()
        guard panel.isVisible else { return }
        if commandQuery?.verb.listsApplications == true {
            commands.invalidate()
            updateResults()
        } else if results.contains(where: { $0.kind == .app }) {
            tableView.enumerateAvailableRowViews { rowView, row in
                guard results.indices.contains(row), results[row].kind == .app,
                      let cell = rowView.view(atColumn: 0) as? ResultCellView else { return }
                cell.setRunning(runningAppPaths.contains(results[row].bundlePath))
            }
        }
    }

    /// The row's item if it is something on disk (not a command or a sum).
    private func diskItem(_ row: Int) -> AppItem? {
        guard results.indices.contains(row) else { return nil }
        switch results[row].kind {
        case .app, .file, .folder: return results[row]
        case .command, .calculation, .setting, .web, .ai: return nil
        }
    }

    /// Command-Return on a row: show it in Finder instead of opening it.
    private func revealInFinder(row: Int) {
        guard let item = diskItem(row) else { return }
        let url = URL(fileURLWithPath: item.bundlePath)
        hide()
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func rowClicked() {
        activate(row: tableView.clickedRow)
    }

    // MARK: Actions

    /// Shift-Command-C: put the item's full path on the clipboard.
    private func copyPath(row: Int) {
        guard let item = diskItem(row) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.bundlePath, forType: .string)
        hide()
    }

    /// Option-Command-C: put the file itself on the clipboard, as Finder's
    /// Copy does, ready to paste into a folder, a mail or a chat.
    private func copyFile(row: Int) {
        guard let item = diskItem(row) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([NSURL(fileURLWithPath: item.bundlePath)])
        hide()
    }

    /// Moves a file or folder to the Trash (from where it can be put back)
    /// and stays open on the same folder.
    private func moveToTrash(row: Int) {
        guard let item = diskItem(row), item.kind != .app else { return }
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: item.bundlePath), resultingItemURL: nil)
        } catch {
            NSSound.beep()
            NSLog("Beacon: could not move %@ to the Trash: %@", item.bundlePath, error.localizedDescription)
            return
        }
        closePreview()
        browser.invalidate()
        updateResults()
        if !results.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: min(row, results.count - 1)), byExtendingSelection: false)
        }
    }

    /// Command-Delete normally clears the search field, so it only trashes
    /// when that cannot be what was meant: while browsing a folder, with
    /// either nothing typed after the slash or a row picked with the arrows.
    private func trashFromKeyboard(row: Int) -> Bool {
        guard let browseQuery, browseQuery.namesFolder,
              browseQuery.filter.isEmpty || selectionMovedByUser,
              let item = diskItem(row), item.kind != .app else { return false }
        moveToTrash(row: row)
        return true
    }

    /// Command-T: open the folder, or the folder that contains the file or
    /// app, in the terminal app chosen in Settings.
    private func openInTerminal(row: Int) {
        guard let item = diskItem(row) else { return }
        let folder = item.kind == .folder ? item.bundlePath : (item.bundlePath as NSString).deletingLastPathComponent
        hide()
        guard let terminal = Preferences.terminal else { return }
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: folder, isDirectory: true)],
            withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    /// Returns an `AIFileAttachment` when `row` is a file, folder, app bundle,
    /// or clipboard history entry that can be handed to Ask AI.
    private func aiAttachment(for row: Int) -> AIFileAttachment? {
        guard results.indices.contains(row) else { return nil }
        if let item = diskItem(row) {
            return AIFileAttachment.fromPath(item.bundlePath)
        }
        if results[row].kind == .command {
            return commands.target(for: results[row])?.aiAttachment?()
        }
        return nil
    }

    /// Command-I: open a floating Ask AI window with the selected file, folder,
    /// or clipboard item attached (or open Settings → AI if not configured yet).
    @discardableResult
    private func askAIAbout(row: Int) -> Bool {
        guard let attachment = aiAttachment(for: row) else { return false }
        hide()
        if LLMClient.normalizeEndpoint(Preferences.llmEndpoint).isEmpty {
            onOpenSettings?("AI")
        } else {
            ChatWindow.start(attachment: attachment)
        }
        return true
    }

    private func open(row: Int, withApplicationAt application: URL) {
        guard results.indices.contains(row) else { return }
        let item = results[row]
        Recents.record(item.bundlePath)
        hide()
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: item.bundlePath)],
            withApplicationAt: application,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    /// Fills `menu` with everything that can be done to `row`. Used for both
    /// the right-click menu and Command-O. The shortcuts shown are the same
    /// ones `handleShortcut` answers to when no menu is open.
    private func populateActions(_ menu: NSMenu, row: Int) {
        menu.removeAllItems()
        guard results.indices.contains(row) else { return }
        menuRow = row
        let item = results[row]

        func add(_ title: String, _ action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = []) {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
            menuItem.keyEquivalentModifierMask = modifiers
            menuItem.target = self
            menu.addItem(menuItem)
        }
        let openTitle = switch item.kind {
        case .command: commands.target(for: item)?.actionTitle ?? "Run"
        case .calculation: "Copy Result"
        case .setting: "Open Settings"
        case .web: "Open in Browser"
        case .ai: item.tag == 2 ? "Configure AI…" : "Ask AI"
        case .folder: "Enter Folder"
        case .app, .file: "Open"
        }
        add(openTitle, #selector(menuOpen), key: "\r")
        guard diskItem(row) != nil else {
            if previewTargetURL(for: row) != nil {
                add("Quick Look", #selector(menuQuickLook), key: "y", modifiers: .command)
            }
            if commands.target(for: item)?.aiAttachment != nil {
                add("Ask AI about Clip…", #selector(menuAskAI), key: "i", modifiers: .command)
            }
            return
        }
        let askTitle = switch item.kind {
        case .folder: "Ask AI about Folder…"
        case .app: "Ask AI about App…"
        default: "Ask AI about File…"
        }
        add(askTitle, #selector(menuAskAI), key: "i", modifiers: .command)
        add("Reveal in Finder", #selector(menuReveal), key: "\r", modifiers: .command)
        add("Quick Look", #selector(menuQuickLook), key: "y", modifiers: .command)
        add("Copy Path", #selector(menuCopyPath), key: "c", modifiers: [.command, .shift])
        add("Copy File", #selector(menuCopyFile), key: "c", modifiers: [.command, .option])
        add("Open in \(Preferences.terminalName)", #selector(menuOpenInTerminal), key: "t", modifiers: .command)

        if item.kind != .app {
            menu.addItem(.separator())
            add("Move to Trash", #selector(menuTrash), key: "\u{8}", modifiers: .command)
        }

        guard item.kind == .file else { return }
        let applications = NSWorkspace.shared.urlsForApplications(toOpen: URL(fileURLWithPath: item.bundlePath))
        guard !applications.isEmpty else { return }
        let submenu = NSMenu()
        for application in applications.prefix(15) {
            let entry = NSMenuItem(
                title: application.deletingPathExtension().lastPathComponent,
                action: #selector(menuOpenWith(_:)), keyEquivalent: ""
            )
            entry.target = self
            entry.representedObject = application
            submenu.addItem(entry)
        }
        let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        openWith.submenu = submenu
        menu.addItem(.separator())
        menu.addItem(openWith)
    }

    /// Command-O: the actions menu for the selected row, shown at that row.
    private func showActionsMenu() {
        let row = tableView.selectedRow
        guard results.indices.contains(row) else { return }
        let menu = NSMenu()
        populateActions(menu, row: row)
        let rowRect = tableView.rect(ofRow: row)
        menu.popUp(positioning: nil, at: NSPoint(x: rowRect.minX + 60, y: rowRect.maxY - 4), in: tableView)
    }

    @objc private func menuOpen() { activate(row: menuRow) }
    @objc private func menuReveal() { revealInFinder(row: menuRow) }
    @objc private func menuCopyPath() { copyPath(row: menuRow) }
    @objc private func menuCopyFile() { copyFile(row: menuRow) }
    @objc private func menuTrash() { moveToTrash(row: menuRow) }
    @objc private func menuOpenInTerminal() { openInTerminal(row: menuRow) }
    @objc private func menuAskAI() { askAIAbout(row: menuRow) }

    @objc private func menuQuickLook() {
        tableView.selectRowIndexes(IndexSet(integer: menuRow), byExtendingSelection: false)
        if !isPreviewing { togglePreview() }
    }

    @objc private func menuOpenWith(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? URL else { return }
        open(row: menuRow, withApplicationAt: application)
    }

    // MARK: Quick Look

    /// `previewURL` is the launcher's own record of having opened the preview;
    /// the visibility check covers the user closing it with its close button.
    /// Visibility alone is not enough: the panel animates shut and still
    /// reports itself visible for a moment after being told to close.
    private var isPreviewing: Bool {
        previewURL != nil && QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    /// Returns the file URL Quick Look can preview for a row, or nil if not previewable.
    private func previewTargetURL(for row: Int) -> URL? {
        guard results.indices.contains(row) else { return nil }
        let item = results[row]
        switch item.kind {
        case .app, .file, .folder:
            return URL(fileURLWithPath: item.bundlePath)
        case .command:
            return commands.target(for: item)?.previewURL?()
        case .calculation, .setting, .web, .ai:
            return nil
        }
    }

    /// Space or Command-Y: preview the selected item, or close the preview.
    /// The preview is shown without giving it keyboard focus, so typing and
    /// the arrow keys keep driving the launcher and the preview follows the
    /// selection, as in Finder.
    private func togglePreview() {
        if isPreviewing {
            closePreview()
            return
        }
        guard let url = previewTargetURL(for: tableView.selectedRow),
              let preview = QLPreviewPanel.shared() else { return }
        previewURL = url as NSURL
        // Beacon is never the active app, and panels normally hide (or sit
        // behind other apps) in that state.
        preview.hidesOnDeactivate = false
        preview.level = panel.level
        preview.orderFront(nil)
        preview.reloadData()
        installPreviewClickMonitor()
    }

    private func closePreview() {
        if let monitor = previewClickMonitor {
            NSEvent.removeMonitor(monitor)
            previewClickMonitor = nil
        }
        if isPreviewing { QLPreviewPanel.shared().orderOut(nil) }
        previewURL = nil
        clipboard.cleanupPreviewFile()
        // Order matters: the panel asks for its item count while closing.
        if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().reloadData() }
    }

    private func installPreviewClickMonitor() {
        if let monitor = previewClickMonitor {
            NSEvent.removeMonitor(monitor)
            previewClickMonitor = nil
        }
        previewClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.isPreviewing else {
                    self.closePreview()
                    return
                }
                let point = NSEvent.mouseLocation
                if !self.panel.frame.contains(point), !QLPreviewPanel.shared().frame.contains(point) {
                    self.hide()
                }
            }
        }
    }

    /// The selection moved while the preview is up: show the new item.
    private func refreshPreview() {
        guard isPreviewing else { return }
        guard let url = previewTargetURL(for: tableView.selectedRow) else {
            closePreview()
            return
        }
        previewURL = url as NSURL
        QLPreviewPanel.shared().reloadData()
    }

    // MARK: Browsing

    /// Tab / Right arrow: put the selected entry into the search field, like
    /// shell completion. A folder gets a trailing slash, which lists it.
    @discardableResult
    private func enterOrComplete(row: Int) -> Bool {
        guard let browseQuery, let item = diskItem(row), item.kind != .app else { return false }
        // An entry of the listed folder extends what was typed. A search match
        // from somewhere else replaces it with that item's own path.
        let path = isElsewhere(item)
            ? (item.bundlePath as NSString).abbreviatingWithTildeInPath
            : browseQuery.typedDirectory + item.name
        setQuery(path + (item.kind == .folder ? "/" : ""))
        return true
    }

    /// Left arrow / Backspace with nothing typed after the last slash: go up
    /// to the enclosing folder.
    private func goUp() -> Bool {
        guard let browseQuery, browseQuery.filter.isEmpty, caretIsAtEnd,
              let parent = browseQuery.parent else { return false }
        setQuery(parent)
        return true
    }

    private var caretIsAtEnd: Bool {
        guard let range = searchField.currentEditor()?.selectedRange else { return false }
        return range.length == 0 && range.location == (searchField.stringValue as NSString).length
    }

    // MARK: Shortcut hints

    /// (Re)starts the idle countdown to the hint line. Every key press calls
    /// this, so someone who knows the keys and keeps typing never sees it.
    /// Once shown it stays, following the selection, until the launcher closes.
    private func scheduleHint() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showHint), object: nil)
        guard Preferences.showHints, !hintVisible else { return }
        perform(#selector(showHint), with: nil, afterDelay: Layout.hintDelay)
    }

    @objc private func showHint() {
        guard panel.isVisible, Preferences.showHints, !hintVisible else { return }
        hintVisible = true
        updateHintText()
        resizeToFitResults()
    }

    /// The Settings checkbox changed.
    func hintsPreferenceChanged() {
        if !Preferences.showHints, hintVisible {
            hintVisible = false
            resizeToFitResults()
        }
    }

    /// The few keys that apply to whatever is selected right now.
    private func updateHintText() {
        guard hintVisible else { return }
        let hints: [String]
        if results.indices.contains(tableView.selectedRow) {
            switch results[tableView.selectedRow].kind {
            case .app:
                hints = ["↩ Open", "⌘↩ Reveal in Finder", "⇧⌘C Copy Path", "⌘O Actions"]
            case .folder:
                hints = ["↩ or ⇥ Enter", "← Up", "Space Preview", "⌘I Ask AI", "⌘T \(Preferences.terminalName)", "⌘⌫ Trash", "⌘O Actions"]
            case .file:
                hints = ["↩ Open", "Space Preview", "⌘I Ask AI", "⌘↩ Reveal", "⇧⌘C Copy Path", "⌘O Actions"]
            case .calculation:
                hints = ["↩ Copy Result", "+ - * / % ^ ( )", "0x… and 0b… numbers", "units: 72f to c, 4gb"]
            case .setting:
                hints = ["↩ Open Settings", "⎋ Cancel"]
            case .web:
                hints = ["↩ Open in Browser", "⎋ Cancel"]
            case .ai:
                let action = results[tableView.selectedRow].tag == 2 ? "↩ Open AI Settings" : "↩ Ask AI"
                hints = [action, "@clip attaches clipboard", "⎋ Cancel"]
            case .command:
                let target = commands.target(for: results[tableView.selectedRow])
                if target?.previewURL != nil, target?.aiAttachment != nil {
                    hints = ["↩ \(target?.actionTitle ?? "Run")", "⌘Y Preview", "⌘I Ask AI", "⎋ Cancel"]
                } else if target?.previewURL != nil {
                    hints = ["↩ \(target?.actionTitle ?? "Run")", "⌘Y Preview", "⎋ Cancel"]
                } else {
                    hints = target?.keepsOpen == false
                        ? ["↩ \(target?.actionTitle ?? "Run")", "⎋ Cancel"]
                        : ["↩ \(target?.actionTitle ?? "Run")", "the list stays open for the next one", "⎋ Done"]
                }
            }
        } else {
            hints = ["Type to find apps and files", "/ or ~ to browse folders", "quit or close to list what is open"]
        }
        hintLabel.stringValue = hints.joined(separator: "     ")
    }

    /// Hovering the keyboard icon shows every shortcut in a small sheet under
    /// it. The sheet is a child window that ignores the mouse and never takes
    /// keyboard focus, so it cannot dismiss the launcher.
    private func showShortcutSheet() {
        if shortcutSheet == nil { shortcutSheet = makeShortcutSheet() }
        guard let sheet = shortcutSheet, panel.isVisible else { return }
        let size = sheet.frame.size
        sheet.setFrameOrigin(NSPoint(
            x: panel.frame.maxX - size.width - 12,
            y: panel.frame.maxY - Layout.searchAreaHeight + 6 - size.height
        ))
        if sheet.parent == nil { panel.addChildWindow(sheet, ordered: .above) }
        sheet.orderFront(nil)
    }

    private func hideShortcutSheet() {
        guard let sheet = shortcutSheet, sheet.isVisible else { return }
        panel.removeChildWindow(sheet)
        sheet.orderOut(nil)
    }

    private func makeShortcutSheet() -> NSPanel {
        let grid = KeyBindings.grid(fontSize: 12, keyColor: colors.text, actionColor: colors.secondaryText)
        grid.translatesAutoresizingMaskIntoConstraints = false
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 1
        box.borderColor = colors.separator
        box.fillColor = colors.background ?? .windowBackgroundColor
        box.contentViewMargins = .zero
        box.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            grid.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
        ])

        let sheet = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
        )
        sheet.isOpaque = false
        sheet.backgroundColor = .clear
        sheet.hasShadow = true
        sheet.ignoresMouseEvents = true
        sheet.appearance = panel.appearance
        sheet.contentView = box
        sheet.setContentSize(box.fittingSize)
        return sheet
    }

    // MARK: Shortcuts

    /// Terminal-style editing keys and Command-Return. Called for every key
    /// press before the search field sees it; returns true if it was handled.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        scheduleHint()
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let row = tableView.selectedRow

        if modifiers == .command {
            if event.keyCode == 36 {   // Return
                revealInFinder(row: row)
                return true
            }
            if event.keyCode == 51 {   // Delete
                return trashFromKeyboard(row: row)
            }
            // Command-1 to Command-8: open the row carrying that number.
            if let digit = Int(character), (1...Layout.maxRows).contains(digit) {
                activate(row: firstVisibleRow + digit - 1)
                return true
            }
            switch character {
            case "y": togglePreview()
            case "t": openInTerminal(row: row)
            case "i": return askAIAbout(row: row)
            case "o": showActionsMenu()
            default: return false
            }
            return true
        }
        if modifiers == [.command, .shift], character == "c" {
            copyPath(row: row)
            return true
        }
        if modifiers == [.command, .option], event.keyCode == 8 {   // C
            copyFile(row: row)
            return true
        }
        if modifiers == .option {
            if event.keyCode == 126 {   // Up arrow
                navigateHistory(older: true)
                return true
            }
            if event.keyCode == 125 {   // Down arrow
                navigateHistory(older: false)
                return true
            }
        }
        // Space previews, but only where it cannot be part of what is being
        // typed: with an empty field, right after a folder's slash, or right
        // after `clip ` when no filter has been typed yet.
        let allowsSpacePreview = isPreviewing
            || searchField.stringValue.isEmpty
            || searchField.stringValue.hasSuffix("/")
            || (commandQuery?.verb == .clip && searchField.stringValue.lowercased() == "clip ")
        if modifiers.isEmpty, character == " ", !results.isEmpty, allowsSpacePreview,
           isPreviewing || previewTargetURL(for: row) != nil {
            togglePreview()
            return true
        }
        guard modifiers == .control,
              let key = event.charactersIgnoringModifiers?.lowercased(),
              let editor = searchField.currentEditor() as? NSTextView
        else { return false }

        // The field editor is a full text view, so each of these is one of its
        // standard editing commands; they keep undo and change notifications working.
        switch key {
        case "w": editor.deleteWordBackward(nil)
        case "u": editor.deleteToBeginningOfLine(nil)
        case "k": editor.deleteToEndOfLine(nil)
        case "a": editor.selectAll(nil)
        case "e": editor.moveToEndOfLine(nil)
        case "b": editor.moveBackward(nil)
        case "f": editor.moveForward(nil)
        case "d": editor.deleteForward(nil)
        case "h": editor.deleteBackward(nil)
        case "n": moveSelection(by: 1)
        case "p": moveSelection(by: -1)
        case "c": hide()
        default: return false
        }
        return true
    }

    private func iconPath(for item: AppItem) -> String {
        switch item.kind {
        case .setting: SystemPanes.iconPath
        case .web: WebQuery.defaultBrowserPath
        case .app, .file, .folder, .command, .calculation, .ai: item.bundlePath
        }
    }

    private func showIcon(_ image: NSImage, forPath path: String) {
        // Rows may have been reused for other results since the load started, so
        // look the path up again instead of holding on to a cell.
        for (row, item) in results.enumerated() where iconPath(for: item) == path {
            let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ResultCellView
            cell?.iconView.image = image
        }
    }

    /// The first row on screen; the Command-number badges count from it.
    private var firstVisibleRow: Int {
        max(0, tableView.rows(in: tableView.visibleRect).location)
    }

    private func badge(forRow row: Int) -> String {
        let position = row - firstVisibleRow
        return (0..<Layout.maxRows).contains(position) ? "⌘\(position + 1)" : ""
    }

    /// The list moved: renumber the rows on screen.
    @objc private func listScrolled() {
        tableView.enumerateAvailableRowViews { rowView, row in
            (rowView.view(atColumn: 0) as? ResultCellView)?.badgeLabel.stringValue = badge(forRow: row)
        }
    }

    /// Whether `path` belongs to a row on screen or within a screenful of
    /// it. Icons for rows that have scrolled far away are not worth loading.
    private func isNearVisible(_ path: String) -> Bool {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return true }   // not laid out yet
        let lower = max(0, visible.location - Layout.maxRows)
        let upper = min(results.count, NSMaxRange(visible) + Layout.maxRows)
        return lower < upper && results[lower..<upper].contains { iconPath(for: $0) == path }
    }

    // MARK: View construction

    private func buildViews() {
        let background = backgroundView
        // Nearly opaque, and follows light/dark appearance. More see-through
        // materials let a dark window behind the panel drag text contrast down.
        background.material = .windowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        panel.contentView = background
        panel.delegate = self

        themeBackground.wantsLayer = true
        themeBackground.frame = background.bounds
        themeBackground.autoresizingMask = [.width, .height]
        background.addSubview(themeBackground)

        let glass = searchIcon
        glass.identifier = NSUserInterfaceItemIdentifier("searchIcon")
        glass.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        glass.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)

        searchField.font = .systemFont(ofSize: 24, weight: .light)
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.delegate = self

        // A plain filled line rather than the system separator, so themes can colour it.
        separator.boxType = .custom
        separator.borderWidth = 0

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain   // no built-in insets; row height is exactly rowHeight
        tableView.rowHeight = Layout.rowHeight
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.refusesFirstResponder = true   // typing focus never leaves the search field
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        tableView.menu = contextMenu

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        // A thin scroller that shows itself only while the list moves (and
        // when matches arrive below the last row), whatever the system-wide
        // scroll bar setting is.
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .none
        // Rows can be dragged out into other apps, like files from Finder.
        tableView.setDraggingSourceOperationMask([.copy, .link, .generic], forLocal: false)

        // Names the self-test finds these two labels by.
        statusLabel.identifier = NSUserInterfaceItemIdentifier("status")
        hintLabel.identifier = NSUserInterfaceItemIdentifier("hint")
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        scrollView.automaticallyAdjustsContentInsets = false

        shortcutsIcon.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Keyboard shortcuts")
        shortcutsIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        shortcutsIcon.onHover = { [weak self] inside in
            if inside { self?.showShortcutSheet() } else { self?.hideShortcutSheet() }
        }

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintSeparator.boxType = .custom
        hintSeparator.borderWidth = 0

        for view in [glass, searchField, statusLabel, shortcutsIcon, separator, scrollView, hintSeparator, hintLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
        }
        listHeight = scrollView.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            glass.centerYAnchor.constraint(equalTo: background.topAnchor, constant: Layout.searchAreaHeight / 2),
            glass.widthAnchor.constraint(equalToConstant: 24),

            searchField.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: statusLabel.leadingAnchor, constant: -8),
            statusLabel.trailingAnchor.constraint(equalTo: shortcutsIcon.leadingAnchor, constant: -10),
            statusLabel.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            searchField.centerYAnchor.constraint(equalTo: glass.centerYAnchor),

            shortcutsIcon.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18),
            shortcutsIcon.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            shortcutsIcon.widthAnchor.constraint(equalToConstant: 26),
            shortcutsIcon.heightAnchor.constraint(equalToConstant: 26),

            hintSeparator.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -Layout.hintHeight),
            hintSeparator.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            hintSeparator.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            hintSeparator.heightAnchor.constraint(equalToConstant: 1),
            hintLabel.centerYAnchor.constraint(equalTo: background.bottomAnchor, constant: -Layout.hintHeight / 2),
            hintLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: background.trailingAnchor, constant: -20),

            separator.topAnchor.constraint(equalTo: background.topAnchor, constant: Layout.searchAreaHeight),
            separator.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: Layout.listPadding),
            scrollView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            listHeight,
        ])
    }
}

// MARK: - Search field

extension LauncherPanelController: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        historyIndex = nil
        updateResults()
    }

    /// The field editor offers every key command here before acting on it.
    /// Claiming the navigation keys keeps first responder in the search field
    /// while still driving the table.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
        case #selector(NSResponder.insertNewline(_:)):
            activate(row: tableView.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)):
            // Escape closes the preview first, then the launcher.
            if isPreviewing { closePreview() } else { hide() }
        case #selector(NSResponder.insertTab(_:)):
            // Never let Tab move focus out of the search field.
            enterOrComplete(row: tableView.selectedRow)
        case #selector(NSResponder.moveRight(_:)):
            // Only at the end of the text; elsewhere it moves the caret as usual.
            return caretIsAtEnd && enterOrComplete(row: tableView.selectedRow)
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.deleteBackward(_:)):
            return goUp()
        default:
            return false
        }
        return true
    }
}

// MARK: - Window

extension LauncherPanelController: NSWindowDelegate {
    /// Clicking anywhere else dismisses the launcher, unless focus was only
    /// lost to a permission prompt (see `listEntries`).
    func windowDidResignKey(_ notification: Notification) {
        // Quick Look renders in a separate system process, and showing it pulls
        // keyboard focus away from the launcher a moment later. That is not the
        // user clicking elsewhere: stay open and take the keyboard back, so the
        // arrow keys keep working under the preview.
        if isPreviewing, !isHiding {
            if let key = NSApp.keyWindow, key !== panel, key !== QLPreviewPanel.shared() {
                hide()
                return
            }
            panel.makeKey()
            return
        }
        if browser.isLoading, !isHiding {
            refocusWhenListed = true
            return
        }
        hide()
    }
}

// MARK: - Quick Look and menus

// `@preconcurrency`: the protocol predates Swift concurrency and is not marked
// main-thread-only, though Quick Look only ever calls it there.
extension LauncherPanelController: @preconcurrency QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewURL
    }
}

extension LauncherPanelController: NSMenuDelegate {
    /// Right-click: build the menu for whichever row was clicked.
    func menuNeedsUpdate(_ menu: NSMenu) {
        populateActions(menu, row: tableView.clickedRow)
    }
}

// MARK: - Table

extension LauncherPanelController: NSTableViewDataSource, NSTableViewDelegate {
    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshPreview()
        updateHintText()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        results.count
    }

    /// AppKit only asks for views of rows that are on screen, so this is where
    /// icons get requested — never for the whole index.
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: ResultCellView.reuseID, owner: nil) as? ResultCellView
            ?? ResultCellView()
        let item = results[row]
        var title = item.name
        let subtitle: String
        var nameColor = colors.text
        switch item.kind {
        case .command:
            subtitle = commands.target(for: item)?.subtitle ?? ""
        case .calculation:
            subtitle = (calculation?.detail ?? "") + "  —  Return copies it"
        case .setting:
            subtitle = "System Settings"
        case .web:
            subtitle = webQuery?.subtitle ?? "Open URL in default browser"
        case .ai:
            subtitle = item.bundlePath
        case .app:
            subtitle = (item.bundlePath as NSString).abbreviatingWithTildeInPath
        case .file, .folder:
            let elsewhere = isElsewhere(item)
            let knownStat = browser.stat(forPath: item.bundlePath) ?? searchStats[item.bundlePath]
            let detail = FileDetail(
                path: item.bundlePath, stat: knownStat, currentYear: renderYear, includeSummary: !elsewhere
            )
            if item.kind == .folder { title += "/" }
            // A recent file or a search match can be anywhere, so say where;
            // inside a folder listing the location is already in the search field.
            // Direct ~/ items during bare-word search carry a "~/ · " prefix so
            // they are clearly distinct from apps and deeper file matches.
            if elsewhere {
                subtitle = ((item.bundlePath as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
            } else if let browseQuery, !browseQuery.namesFolder {
                subtitle = detail.summary.isEmpty ? "~/" : "~/ · " + detail.summary
            } else {
                subtitle = detail.summary
            }
            nameColor = colors.color(for: detail.category)
        }
        let query = highlightQuery
        let skipHighlight = query.isEmpty || item.kind == .calculation || item.kind == .web || item.kind == .ai
        cell.configure(
            title: title,
            // Worked out here, for the handful of rows on screen, so that
            // showing why a row matched adds nothing to the search itself.
            highlights: skipHighlight ? [] : highlighter.matchedRanges(query, in: item.name),
            subtitle: subtitle, badge: badge(forRow: row), name: nameColor, theme: colors,
            isRunning: item.kind == .app && runningAppPaths.contains(item.bundlePath)
        )
        // A stand-in of the right general kind until the real icon is read,
        // so rows never show an empty square.
        if item.kind == .ai {
            cell.iconView.image = Self.aiRowIcon(colors: colors)
        } else {
            let path = iconPath(for: item)
            if let icon = icons.cachedIcon(forPath: path) {
                cell.iconView.image = icon
            } else {
                cell.iconView.image = icons.placeholder(for: item.kind)
                icons.load(path: path)
            }
        }
        return cell
    }

    /// Lets a row be dragged out of the launcher as the file it stands for.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let item = diskItem(row) else { return nil }
        return NSURL(fileURLWithPath: item.bundlePath)
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = tableView.makeView(withIdentifier: KeyRowView.reuseID, owner: nil) as? KeyRowView ?? KeyRowView()
        rowView.selectionColor = colors.selection
        return rowView
    }
}

/// An image that reports the mouse entering and leaving it. `.activeAlways`
/// matters: Beacon is never the active app, and the default tracking options
/// only fire for the active one.
final class HoverImageView: NSImageView {
    var onHover: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

/// Draws a rounded selection in the theme's colour. The table is never first
/// responder (the search field is), so AppKit would otherwise draw the grey
/// "inactive" highlight; reporting `isEmphasized` also tells the cell it is on
/// the highlighted row.
private final class KeyRowView: NSTableRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("row")

    var selectionColor: NSColor = .selectedContentBackgroundColor {
        didSet { needsDisplay = true }
    }

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseID
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        selectionColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 1), xRadius: 8, yRadius: 8).fill()
    }
}

private final class ResultCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("cell")

    let iconView = NSImageView()
    /// Subtle dot shown under the icon when an `.app` row is currently running.
    let runningDot = NSBox()
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")
    /// "⌘3": the shortcut that opens this row.
    let badgeLabel = NSTextField(labelWithString: "")

    private var title = ""
    private var highlights: [NSRange] = []
    private var nameColor: NSColor = .labelColor
    private var secondaryColor: NSColor = .secondaryLabelColor
    private var selectedColor: NSColor = .alternateSelectedControlTextColor

    private static let titleFont = NSFont.systemFont(ofSize: 15, weight: .medium)
    private static let matchFont = NSFont.systemFont(ofSize: 15, weight: .heavy)
    private static let titleStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    /// `name` is the name's colour (by file type). On the highlighted row
    /// every line switches to the theme's selection text colour instead, or a
    /// blue folder name would vanish into a blue highlight. `highlights` are
    /// the parts of the title the query matched; they are drawn heavier.
    func configure(
        title: String, highlights: [NSRange], subtitle: String, badge: String, name: NSColor, theme: ThemeColors,
        isRunning: Bool = false
    ) {
        self.title = title
        self.highlights = highlights
        subtitleLabel.stringValue = subtitle
        badgeLabel.stringValue = badge
        nameColor = name
        secondaryColor = theme.secondaryText
        selectedColor = theme.selectionText
        runningDot.isHidden = !isRunning
        applyColors()
    }

    func setRunning(_ running: Bool) {
        runningDot.isHidden = !running
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let highlighted = backgroundStyle == .emphasized
        let text = NSMutableAttributedString(string: title, attributes: [
            .font: Self.titleFont,
            .foregroundColor: highlighted ? selectedColor : nameColor,
            .paragraphStyle: Self.titleStyle,
        ])
        for range in highlights where NSMaxRange(range) <= text.length {
            text.addAttribute(.font, value: Self.matchFont, range: range)
        }
        titleLabel.attributedStringValue = text
        subtitleLabel.textColor = highlighted ? selectedColor.withAlphaComponent(0.75) : secondaryColor
        badgeLabel.textColor = (highlighted ? selectedColor : secondaryColor).withAlphaComponent(0.6)
        runningDot.fillColor = highlighted ? selectedColor.withAlphaComponent(0.85) : secondaryColor.withAlphaComponent(0.75)
    }

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseID
        imageView = iconView
        textField = titleLabel

        iconView.imageScaling = .scaleProportionallyUpOrDown
        runningDot.identifier = NSUserInterfaceItemIdentifier("runningDot")
        runningDot.boxType = .custom
        runningDot.borderWidth = 0
        runningDot.cornerRadius = 2
        runningDot.isHidden = true
        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        badgeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        for view in [iconView, runningDot, titleLabel, subtitleLabel, badgeLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(view)
        }
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Layout.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: Layout.iconSize),

            runningDot.centerXAnchor.constraint(equalTo: iconView.centerXAnchor),
            runningDot.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 1.5),
            runningDot.widthAnchor.constraint(equalToConstant: 4),
            runningDot.heightAnchor.constraint(equalToConstant: 4),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -10),

            badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

// MARK: - Icons

/// Loads icons off the main thread and keeps a small cache.
/// `NSWorkspace.icon(forFile:)` can take several milliseconds for an item
/// whose icon has not been read yet; doing that inline for eight rows would
/// blow the keystroke budget, so rows appear at once and icons fill in a
/// moment later.
///
/// Requests are served newest first, four at a time, and a request whose row
/// has scrolled out of sight by the time its turn comes is dropped. Flicking
/// through a long folder therefore loads the icons where the list stops, not
/// every icon it passed on the way.
@MainActor
private final class IconLoader {
    /// Called on the main actor when a requested icon is ready.
    var onLoad: ((String, NSImage) -> Void)?
    /// Asked just before a load starts: is this path still worth loading?
    var isWanted: ((String) -> Bool)?

    private struct Request {
        let path: String
        let force: Bool
    }

    private let cache = NSCache<NSString, NSImage>()
    private var requested = Set<String>()
    /// Waiting requests; the last one is the most recent.
    private var waiting: [Request] = []
    private var running = 0
    private static let maxRunning = 4

    init() {
        cache.countLimit = 256   // plenty for what is visible; bounds memory
    }

    func cachedIcon(forPath path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    /// The generic icon for a kind of item, shown until its own icon is read.
    func placeholder(for kind: AppItem.Kind) -> NSImage {
        switch kind {
        case .folder: Self.folderIcon
        case .file: Self.fileIcon
        case .app, .command, .calculation, .setting, .web, .ai: Self.appIcon
        }
    }

    private static let folderIcon = generic(.folder)
    private static let fileIcon = generic(.data)
    private static let appIcon = generic(.application)

    private static func generic(_ type: UTType) -> NSImage {
        let image = NSWorkspace.shared.icon(for: type)
        image.size = NSSize(width: Layout.iconSize, height: Layout.iconSize)
        return image
    }

    func load(path: String, force: Bool = false) {
        guard cachedIcon(forPath: path) == nil, requested.insert(path).inserted else { return }
        waiting.append(Request(path: path, force: force))
        startNext()
    }

    /// Pre-loads icons in order so they are already cached when first shown.
    func prewarm(paths: [String]) {
        for path in paths.reversed() {
            load(path: path, force: true)
        }
    }

    /// Drops unstarted requests when the panel hides so stale rows do no work.
    func cancelPending() {
        for request in waiting { requested.remove(request.path) }
        waiting.removeAll()
    }

    private func startNext() {
        while running < Self.maxRunning, let request = waiting.popLast() {
            let path = request.path
            if !request.force, !(isWanted?(path) ?? true) {
                requested.remove(path)   // asked for again if the row comes back
                continue
            }
            running += 1
            DispatchQueue.global(qos: .userInitiated).async {
                let image = NSWorkspace.shared.icon(forFile: path)
                image.size = NSSize(width: Layout.iconSize, height: Layout.iconSize)
                let loaded = image
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        self.running -= 1
                        self.requested.remove(path)
                        self.cache.setObject(loaded, forKey: path as NSString)
                        self.onLoad?(path, loaded)
                        self.startNext()
                    }
                }
            }
        }
    }

    /// Forget the icons of these paths; they are read again when next shown.
    func remove(paths: [String]) {
        for path in paths { cache.removeObject(forKey: path as NSString) }
    }
}
