import AppKit

/// Lightweight in-memory clipboard history that polls `NSPasteboard.general.changeCount`
/// every 0.5s and retains up to 50 recent text, URL, and file entries.
/// Confidential (`org.nspasteboard.ConcealedType`) and transient
/// (`org.nspasteboard.TransientType`) items are ignored, and nothing is written to disk.
@MainActor
final class ClipboardHistory {
    struct Entry: Equatable {
        enum Content: Equatable {
            case file(URL)
            case url(URL)
            case text(String)
        }

        let id: UUID
        let content: Content
        let capturedAt: Date
        let sourceApp: String?

        /// Collapsed single-line title shown in the launcher row.
        var title: String {
            switch content {
            case .file(let url):
                return url.lastPathComponent
            case .url(let url):
                return url.absoluteString
            case .text(let text):
                return Self.singleLinePreview(text, limit: 120)
            }
        }

        /// Icon path fed into `IconLoader`.
        @MainActor
        var iconPath: String {
            switch content {
            case .file(let url): url.path
            case .url: WebQuery.defaultBrowserPath
            case .text: "/System/Applications/TextEdit.app"
            }
        }

        /// Extra searchable strings for `clip <filter>`.
        var searchAlternates: [String] {
            var alts: [String] = []
            if let sourceApp, !sourceApp.isEmpty { alts.append(sourceApp) }
            switch content {
            case .file(let url):
                alts.append(url.path)
            case .url:
                break
            case .text(let text):
                if text.count > 120 {
                    alts.append(String(text.prefix(4096)))
                }
            }
            return alts
        }

        func subtitle(relativeTo now: Date) -> String {
            var parts: [String] = []
            switch content {
            case .file(let url):
                let parent = ((url.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
                parts.append("File · \(parent)")
            case .url:
                parts.append("URL")
            case .text(let text):
                let lineCount = text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                if lineCount > 1 {
                    parts.append("Text · \(lineCount) lines")
                } else {
                    parts.append("Text · \(text.count) chars")
                }
            }
            if let sourceApp, !sourceApp.isEmpty {
                parts.append("from \(sourceApp)")
            }
            parts.append(Self.relativeTime(from: capturedAt, to: now))
            return parts.joined(separator: " · ")
        }

        private static func singleLinePreview(_ text: String, limit: Int) -> String {
            var collapsed = ""
            collapsed.reserveCapacity(min(text.count, limit + 4))
            var lastWasSpace = true
            for ch in text {
                if ch.isWhitespace || ch.isNewline {
                    if !lastWasSpace {
                        collapsed.append(" ")
                        lastWasSpace = true
                    }
                } else {
                    collapsed.append(ch)
                    lastWasSpace = false
                }
                if collapsed.count >= limit { break }
            }
            if collapsed.hasSuffix(" ") { collapsed.removeLast() }
            if text.count > limit { collapsed.append("…") }
            return collapsed
        }

        private static func relativeTime(from then: Date, to now: Date) -> String {
            let seconds = max(0, Int(now.timeIntervalSince(then)))
            if seconds < 5 { return "just now" }
            if seconds < 60 { return "\(seconds)s ago" }
            let minutes = seconds / 60
            if minutes < 60 { return "\(minutes)m ago" }
            let hours = minutes / 60
            if hours < 24 { return "\(hours)h ago" }
            return "\(hours / 24)d ago"
        }
    }

    private static let maxEntries = 50
    private static let maxTextBytes = 1_000_000
    private static let pollInterval: TimeInterval = 0.5
    private static let ignoredTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
    ]

    /// Called when a new clipboard entry is captured.
    var onChange: (() -> Void)?

    private(set) var entries: [Entry] = []
    private var timer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isRunning = false
    private var lastChangeCount: Int
    private var tempPreviewURL: URL?

    init() {
        lastChangeCount = NSPasteboard.general.changeCount
    }

    /// Starts the coalesced pasteboard polling timer and sleep/wake observers.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        lastChangeCount = NSPasteboard.general.changeCount
        scheduleTimer()

        let center = NSWorkspace.shared.notificationCenter
        let pauseNames: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in pauseNames {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidateTimer() }
            })
        }
        let resumeNames: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in resumeNames {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.pollNow()
                    self.scheduleTimer()
                }
            })
        }
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollNow() }
        })
    }

    /// Stops polling and removes any temporary Quick Look preview file.
    func stop() {
        isRunning = false
        invalidateTimer()
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
        cleanupPreviewFile()
    }

    private func scheduleTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollNow()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func invalidateTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Checks `NSPasteboard.general.changeCount` immediately and captures any new entry.
    func pollNow() {
        let pasteboard = NSPasteboard.general
        let current = pasteboard.changeCount
        guard current != lastChangeCount else { return }
        lastChangeCount = current

        guard !isConfidential(pasteboard), let content = readContent(from: pasteboard) else { return }
        let sourceApp = NSWorkspace.shared.frontmostApplication?.localizedName
        record(content, sourceApp: sourceApp)
    }

    /// Copies a previously captured entry back onto `NSPasteboard.general` and bumps it to the top.
    func copy(_ entry: Entry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch entry.content {
        case .file(let url):
            pasteboard.writeObjects([url as NSURL])
        case .url(let url):
            pasteboard.setString(url.absoluteString, forType: .string)
            pasteboard.setString(url.absoluteString, forType: .URL)
        case .text(let text):
            pasteboard.setString(text, forType: .string)
        }
        lastChangeCount = pasteboard.changeCount
        record(entry.content, sourceApp: entry.sourceApp, notify: false)
    }

    /// Returns a file URL Quick Look can display for this entry: the file itself
    /// for `.file`, or a temporary `.txt` file for `.text`/`.url`.
    func previewURL(for entry: Entry) -> URL? {
        switch entry.content {
        case .file(let url):
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .url(let url):
            return writeTempPreview(url.absoluteString)
        case .text(let text):
            return writeTempPreview(text)
        }
    }

    /// Removes the temporary text preview file created for Quick Look, if any.
    func cleanupPreviewFile() {
        guard let url = tempPreviewURL else { return }
        try? FileManager.default.removeItem(at: url)
        tempPreviewURL = nil
    }

    /// Clears all in-memory entries (used by tests or future reset actions).
    func clear() {
        entries.removeAll()
        cleanupPreviewFile()
    }

    /// Latest non-confidential text or URL string on the clipboard, polling once
    /// first so something copied right before opening Beacon is already available.
    var latestText: String? {
        pollNow()
        for entry in entries {
            switch entry.content {
            case .text(let text):
                return text
            case .url(let url):
                return url.absoluteString
            case .file:
                continue
            }
        }
        return nil
    }

    private func record(_ content: Entry.Content, sourceApp: String?, notify: Bool = true) {
        entries.removeAll { $0.content == content }
        entries.insert(Entry(id: UUID(), content: content, capturedAt: Date(), sourceApp: sourceApp), at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        if notify { onChange?() }
    }

    private func isConfidential(_ pasteboard: NSPasteboard) -> Bool {
        if let types = pasteboard.types, !Self.ignoredTypes.isDisjoint(with: types) {
            return true
        }
        if let items = pasteboard.pasteboardItems {
            for item in items where !Self.ignoredTypes.isDisjoint(with: item.types) {
                return true
            }
        }
        return false
    }

    private func readContent(from pasteboard: NSPasteboard) -> Entry.Content? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], let first = urls.first {
            return .file(first)
        }

        guard let raw = pasteboard.string(forType: .string) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, raw.utf8.count <= Self.maxTextBytes else { return nil }

        let lowered = trimmed.lowercased()
        if !trimmed.contains(where: \.isWhitespace),
           (lowered.hasPrefix("https://") || lowered.hasPrefix("http://")),
           let url = URL(string: trimmed),
           let host = url.host, !host.isEmpty {
            return .url(url)
        }
        return .text(raw)
    }

    private func writeTempPreview(_ text: String) -> URL? {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let file = dir.appendingPathComponent("beacon-clip-preview.txt")
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            tempPreviewURL = file
            return file
        } catch {
            NSLog("Beacon: could not write clipboard preview file: %@", error.localizedDescription)
            return nil
        }
    }
}
