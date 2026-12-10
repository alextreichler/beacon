import AppKit
import Quartz   // QLPreviewPanel (Quick Look)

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
    private let separator = NSBox()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private var listHeight: NSLayoutConstraint!

    private var matcher = FuzzyMatcher()
    private let browser = FileBrowser()
    /// The current query read as a location on disk; nil when the field is empty.
    private var browseQuery: BrowseQuery?
    private var results: [AppItem] = []
    /// True while the field is empty and the rows are recently opened items.
    private var showingRecents = false
    /// The file Quick Look is showing, if its panel is up.
    private var previewURL: NSURL?
    /// Row the actions menu was opened for.
    private var menuRow = -1
    private let icons = IconLoader()

    /// Top-left corner the panel hangs from; it grows downward as results appear.
    private var anchor = NSPoint.zero
    private var isHiding = false
    /// Until this uptime, losing key focus re-focuses the panel instead of
    /// dismissing it. See `listEntries`.
    private var keepOpenUntil: TimeInterval = 0

    init(indexer: AppIndexer) {
        self.indexer = indexer
        super.init()
        buildViews()
        icons.onLoad = { [weak self] path, image in self?.showIcon(image, forPath: path) }
        panel.onKeyDown = { [weak self] event in self?.handleShortcut(event) ?? false }
        panel.previewDataSource = self
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() {
        if panel.isVisible { hide() } else { show() }
    }

    func show(query: String = "") {
        // Prefer the screen under the mouse; that is where the user is looking.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        let width = min(Layout.width, visible.width - 40)
        anchor = NSPoint(x: visible.midX - width / 2, y: visible.maxY - visible.height * 0.25)
        browser.invalidate()   // folders may have changed since the last time
        setQuery(query)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        moveCaretToEnd()
    }

    func hide() {
        // orderOut makes the panel resign key, which calls back into hide().
        guard panel.isVisible, !isHiding else { return }
        isHiding = true
        closePreview()
        panel.orderOut(nil)
        setQuery("")
        isHiding = false
    }

    /// The index was swapped; refresh what is on screen.
    func indexDidChange() {
        icons.removeAll()   // a reinstalled app may have a new icon at the same path
        if panel.isVisible { updateResults() }
    }

    // MARK: Search

    private func setQuery(_ query: String) {
        searchField.stringValue = query
        moveCaretToEnd()
        updateResults()
    }

    /// Setting the field's text (or focusing it) selects everything; typing
    /// should continue after the text instead.
    private func moveCaretToEnd() {
        let length = (searchField.stringValue as NSString).length
        searchField.currentEditor()?.selectedRange = NSRange(location: length, length: 0)
    }

    private func updateResults() {
        let query = searchField.stringValue
        browseQuery = BrowseQuery(query)
        showingRecents = browseQuery == nil
        if showingRecents {
            // Nothing typed: offer what was opened last.
            results = Recents.items()
        } else if let browseQuery, browseQuery.namesFolder {
            // A path: list that folder.
            results = listEntries(browseQuery, limit: Layout.browseLimit)
        } else {
            // A bare word: apps first, then matching entries of the home folder
            // in whatever rows are left.
            results = matcher.search(query, in: indexer.apps, limit: Layout.maxRows)
            if let browseQuery, results.count < Layout.maxRows {
                results += listEntries(browseQuery, limit: Layout.maxRows - results.count)
            }
        }
        tableView.reloadData()
        if !results.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
        resizeToFitResults()
    }

    /// Lists a folder, watching for macOS's "Beacon would like to access..."
    /// prompt. The prompt blocks the listing until the user answers and takes
    /// key focus away, which would normally dismiss the launcher the moment the
    /// user clicks Allow. A listing that took human time rather than
    /// milliseconds means that prompt was up, so the focus loss that follows
    /// is forgiven.
    private func listEntries(_ query: BrowseQuery, limit: Int) -> [AppItem] {
        let started = ProcessInfo.processInfo.systemUptime
        let entries = browser.entries(for: query, limit: limit)
        let finished = ProcessInfo.processInfo.systemUptime
        if finished - started > 0.3 { keepOpenUntil = finished + 1 }
        return entries
    }

    private func resizeToFitResults() {
        // Longer lists (browsing) scroll inside the same eight-row window.
        let rowsHeight = CGFloat(min(results.count, Layout.maxRows)) * Layout.rowHeight
        listHeight.constant = rowsHeight
        separator.isHidden = results.isEmpty
        let height = Layout.searchAreaHeight
            + (results.isEmpty ? 0 : 1 + rowsHeight + Layout.listPadding * 2)
        let width = panel.frame.width > 0 ? min(Layout.width, panel.screen?.visibleFrame.width ?? Layout.width) : Layout.width
        panel.setFrame(NSRect(x: anchor.x, y: anchor.y - height, width: width, height: height), display: true)
        panel.invalidateShadow()   // the shadow follows the rounded, resized shape
    }

    private func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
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

    /// Command-Return on a row: show it in Finder instead of opening it.
    private func revealInFinder(row: Int) {
        guard results.indices.contains(row) else { return }
        let url = URL(fileURLWithPath: results[row].bundlePath)
        hide()
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func rowClicked() {
        activate(row: tableView.clickedRow)
    }

    // MARK: Actions

    /// Shift-Command-C: put the item's full path on the clipboard.
    private func copyPath(row: Int) {
        guard results.indices.contains(row) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(results[row].bundlePath, forType: .string)
        hide()
    }

    /// Command-T: open a Terminal window in the folder, or in the folder that
    /// contains the file or app.
    private func openInTerminal(row: Int) {
        guard results.indices.contains(row) else { return }
        let item = results[row]
        let folder = item.kind == .folder ? item.bundlePath : (item.bundlePath as NSString).deletingLastPathComponent
        hide()
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: folder, isDirectory: true)],
            withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration()
        )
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
        add(item.kind == .folder ? "Enter Folder" : "Open", #selector(menuOpen), key: "\r")
        add("Reveal in Finder", #selector(menuReveal), key: "\r", modifiers: .command)
        add("Quick Look", #selector(menuQuickLook), key: "y", modifiers: .command)
        add("Copy Path", #selector(menuCopyPath), key: "c", modifiers: [.command, .shift])
        add("Open in Terminal", #selector(menuOpenInTerminal), key: "t", modifiers: .command)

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
    @objc private func menuOpenInTerminal() { openInTerminal(row: menuRow) }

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

    /// Space or Command-Y: preview the selected item, or close the preview.
    /// The preview is shown without giving it keyboard focus, so typing and
    /// the arrow keys keep driving the launcher and the preview follows the
    /// selection, as in Finder.
    private func togglePreview() {
        if isPreviewing {
            closePreview()
            return
        }
        guard results.indices.contains(tableView.selectedRow), let preview = QLPreviewPanel.shared() else { return }
        previewURL = NSURL(fileURLWithPath: results[tableView.selectedRow].bundlePath)
        // Beacon is never the active app, and panels normally hide (or sit
        // behind other apps) in that state.
        preview.hidesOnDeactivate = false
        preview.level = panel.level
        preview.orderFront(nil)
        preview.reloadData()
    }

    private func closePreview() {
        if isPreviewing { QLPreviewPanel.shared().orderOut(nil) }
        previewURL = nil
        // Order matters: the panel asks for its item count while closing.
        if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().reloadData() }
    }

    /// The selection moved while the preview is up: show the new item.
    private func refreshPreview() {
        guard isPreviewing else { return }
        guard results.indices.contains(tableView.selectedRow) else {
            closePreview()
            return
        }
        previewURL = NSURL(fileURLWithPath: results[tableView.selectedRow].bundlePath)
        QLPreviewPanel.shared().reloadData()
    }

    // MARK: Browsing

    /// Tab / Right arrow: put the selected entry into the search field, like
    /// shell completion. A folder gets a trailing slash, which lists it.
    @discardableResult
    private func enterOrComplete(row: Int) -> Bool {
        guard let browseQuery, results.indices.contains(row), results[row].kind != .app else { return false }
        let item = results[row]
        setQuery(browseQuery.typedDirectory + item.name + (item.kind == .folder ? "/" : ""))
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

    // MARK: Shortcuts

    /// Terminal-style editing keys and Command-Return. Called for every key
    /// press before the search field sees it; returns true if it was handled.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let row = tableView.selectedRow

        if modifiers == .command {
            if event.keyCode == 36 {   // Return
                revealInFinder(row: row)
                return true
            }
            switch character {
            case "y": togglePreview()
            case "t": openInTerminal(row: row)
            case "o": showActionsMenu()
            default: return false
            }
            return true
        }
        if modifiers == [.command, .shift], character == "c" {
            copyPath(row: row)
            return true
        }
        // Space previews, but only where it cannot be part of what is being
        // typed: with an empty field, or right after a folder's slash.
        if modifiers.isEmpty, character == " ", !results.isEmpty,
           isPreviewing || searchField.stringValue.isEmpty || searchField.stringValue.hasSuffix("/") {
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

    private func showIcon(_ image: NSImage, forPath path: String) {
        // Rows may have been reused for other results since the load started, so
        // look the path up again instead of holding on to a cell.
        for (row, item) in results.enumerated() where item.bundlePath == path {
            let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ResultCellView
            cell?.iconView.image = image
        }
    }

    // MARK: View construction

    private func buildViews() {
        let background = NSVisualEffectView()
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

        let glass = NSImageView()
        glass.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        glass.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        glass.contentTintColor = .secondaryLabelColor

        searchField.font = .systemFont(ofSize: 24, weight: .light)
        searchField.placeholderString = "Search Beacon"
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.delegate = self

        separator.boxType = .separator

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
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false

        for view in [glass, searchField, separator, scrollView] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(view)
        }
        listHeight = scrollView.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            glass.centerYAnchor.constraint(equalTo: background.topAnchor, constant: Layout.searchAreaHeight / 2),
            glass.widthAnchor.constraint(equalToConstant: 24),

            searchField.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -20),
            searchField.centerYAnchor.constraint(equalTo: glass.centerYAnchor),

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
            panel.makeKey()
            return
        }
        if ProcessInfo.processInfo.systemUptime < keepOpenUntil, !isHiding {
            keepOpenUntil = 0
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(searchField)
            moveCaretToEnd()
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
        if item.kind == .app {
            cell.titleLabel.stringValue = item.name
            cell.subtitleLabel.stringValue = (item.bundlePath as NSString).abbreviatingWithTildeInPath
            cell.tint = .labelColor
        } else {
            let detail = FileDetail(path: item.bundlePath)
            cell.titleLabel.stringValue = item.kind == .folder ? item.name + "/" : item.name
            // A recent file can be anywhere, so say where; inside a folder
            // listing the location is already in the search field.
            cell.subtitleLabel.stringValue = showingRecents
                ? (item.bundlePath as NSString).abbreviatingWithTildeInPath
                : detail.summary
            cell.tint = FileColor.color(for: detail.category)
        }
        cell.iconView.image = icons.cachedIcon(forPath: item.bundlePath)
        if cell.iconView.image == nil { icons.load(path: item.bundlePath) }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: KeyRowView.reuseID, owner: nil) as? KeyRowView ?? KeyRowView()
    }
}

/// Draws a rounded accent-colour selection. The table is never first responder
/// (the search field is), so AppKit would otherwise draw the grey "inactive"
/// highlight; reporting `isEmphasized` also turns the selected row's text white.
private final class KeyRowView: NSTableRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("row")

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
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 1), xRadius: 8, yRadius: 8).fill()
    }
}

private final class ResultCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("cell")

    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")

    /// The name's colour (by file type). On the highlighted row the name is
    /// always white, or a blue folder name would vanish into the blue selection.
    var tint: NSColor = .labelColor {
        didSet { applyTint() }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyTint() }
    }

    private func applyTint() {
        titleLabel.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : tint
    }

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseID
        // Hooking up the standard outlets makes the row's selection state flow
        // into the labels, so text turns white on the highlighted row.
        imageView = iconView
        textField = titleLabel

        iconView.imageScaling = .scaleProportionallyUpOrDown
        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle

        for view in [iconView, titleLabel, subtitleLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Layout.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: Layout.iconSize),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -18),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -18),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

// MARK: - Colours

/// Name colours by file type. Each has a dark shade for light mode and a light
/// shade for dark mode: the stock system colours (systemBlue and friends) are
/// mid-tones that wash out against the panel's translucent background.
private enum FileColor {
    static func color(for category: FileDetail.Category) -> NSColor {
        switch category {
        case .folder: folder
        case .symlink: symlink
        case .executable: executable
        case .image: image
        case .media: media
        case .archive: archive
        case .plain: .labelColor
        }
    }

    private static let folder = adaptive(light: 0x0B3F91, dark: 0x9CCBFF)
    private static let symlink = adaptive(light: 0x075E66, dark: 0x8FE3EA)
    private static let executable = adaptive(light: 0x17602A, dark: 0x98E2A4)
    private static let image = adaptive(light: 0x6B2A9E, dark: 0xD9B3FF)
    private static let media = adaptive(light: 0x9A1F63, dark: 0xFFA8D5)
    private static let archive = adaptive(light: 0x9A3412, dark: 0xFFB38A)

    private static func adaptive(light: Int, dark: Int) -> NSColor {
        func rgb(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light)
        }
    }
}

// MARK: - Icons

/// Loads app icons off the main thread and keeps a small cache.
/// `NSWorkspace.icon(forFile:)` can take several milliseconds for an app whose
/// icon has not been read yet; doing that inline for eight rows would blow the
/// keystroke budget, so rows appear at once and icons fill in a moment later.
@MainActor
private final class IconLoader {
    /// Called on the main actor when a requested icon is ready.
    var onLoad: ((String, NSImage) -> Void)?

    private let cache = NSCache<NSString, NSImage>()
    private var loading = Set<String>()
    private let queue = DispatchQueue(label: "beacon.icons", qos: .userInitiated)

    init() {
        cache.countLimit = 128   // plenty for what is visible; bounds memory
    }

    func cachedIcon(forPath path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func load(path: String) {
        guard loading.insert(path).inserted else { return }
        queue.async {
            let image = NSWorkspace.shared.icon(forFile: path)
            image.size = NSSize(width: Layout.iconSize, height: Layout.iconSize)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.loading.remove(path)
                    self.cache.setObject(image, forKey: path as NSString)
                    self.onLoad?(path, image)
                }
            }
        }
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}
