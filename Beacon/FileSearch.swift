import CoreServices
import Foundation

/// Finds files by name anywhere in the home folder.
///
/// Beacon keeps its own index of file names rather than asking Spotlight:
/// Spotlight's index is often switched off, excluded or broken for the home
/// folder, and then finds nothing at all. The index holds names only (no file
/// contents) and is kept current by FSEvents, which reports each folder whose
/// contents change.
///
/// The index is saved to the caches folder together with the FSEvents event
/// number it is current up to. The next launch loads that file in a fraction
/// of a second and asks FSEvents to replay only what changed in between, so
/// the home folder is walked in full just once.
///
/// Searching happens off the main thread and results arrive a moment later,
/// so they are delivered through `onResults` rather than returned.
@MainActor
final class FileSearch {
    /// Called with the text that was searched for and the matches, best first.
    var onResults: ((String, [AppItem]) -> Void)?
    /// `isIndexing` changed.
    var onIndexingChange: (() -> Void)?
    /// True until the first complete index is available (a saved one, or the
    /// first walk of the home folder). Searches before then see part of it.
    private(set) var isIndexing = true

    private let index: FileIndex

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        index = FileIndex(
            root: NSHomeDirectory(),
            excluded: Set(Preferences.excludedFolders),
            cacheURL: caches?.appendingPathComponent("dev.beacon.Beacon/file-index", isDirectory: false)
        )
    }

    /// Loads or builds the index. Returns immediately.
    func start() {
        index.start { [weak self] in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    self?.isIndexing = false
                    self?.onIndexingChange?()
                }
            }
        }
    }

    /// Saves the index and stops watching.
    func stop() {
        index.stop()
    }

    /// The list of excluded folders in Settings changed.
    func setExcluded(_ folders: [String]) {
        index.setExcluded(Set(folders))
    }

    /// Starts a search, superseding any search still running.
    func search(_ text: String, boosts: [String: Int] = [:]) {
        // One letter matches a large part of the disk; wait for something more specific.
        guard text.count >= 2 else { return cancel() }
        index.search(text, boosts: boosts) { [weak self] items in
            // Through the run loop rather than the main dispatch queue, so that
            // results also arrive while the main queue is busy running a
            // nested run loop (a menu, or the self-test).
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { self?.onResults?(text, items) }
            }
        }
    }

    /// Drops whatever search is in flight; its results are never delivered.
    func cancel() {
        index.cancelSearches()
    }
}

// MARK: - Index

/// The index itself. Folder contents are kept per folder, so that when
/// FSEvents says "something changed in this folder" only that one folder has
/// to be listed again.
///
/// Threading: all changes happen on `queue` (a serial queue). Searches run on
/// a separate queue against `snapshot`, an immutable copy that is swapped in
/// under a lock, so a search never waits for a scan and never sees a
/// half-updated index.
private final class FileIndex: @unchecked Sendable {
    struct Entry {
        let name: String
        /// Lowercased once at index time so searching does no allocation.
        let lowered: String
        let isFolder: Bool
        let isSymlink: Bool
    }

    struct Folder {
        let path: String
        /// How many folders below the home folder this one is.
        let depth: UInt8
        let entries: [Entry]
    }

    private let root: String
    private let cloudDocsPath: String
    private let cacheURL: URL?
    private let queue = DispatchQueue(label: "beacon.fileindex", qos: .utility)
    private let searchQueue = DispatchQueue(label: "beacon.filesearch", qos: .userInitiated)

    // Confined to `queue`.
    private var folders: [String: Folder] = [:]
    private var excluded: Set<String>
    private var stream: FSEventStreamRef?
    /// The index reflects every change up to this FSEvents event.
    private var lastEventId: FSEventStreamEventId = 0
    private var unsaved = false
    private var saveScheduled = false

    private let lock = NSLock()
    private var snapshot = ContiguousArray<Folder>()   // guarded by `lock`
    /// Number of the most recent search; older ones abandon themselves. Guarded by `lock`.
    private var latestSearch = 0

    /// Folders that are never worth indexing: dependency and build output,
    /// which hold huge numbers of files nobody opens by name.
    private static let skippedNames: Set<String> = [
        "node_modules", "build", "target", "dist", "vendor", "DerivedData", "Pods",
        "__pycache__", "venv", "site-packages", "bazel-out", "bazel-bin",
    ]
    /// Folders that Finder shows as a single file.
    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary",
        "tvlibrary", "xcodeproj", "xcworkspace", "xcassets", "playground", "rtfd", "pages",
        "numbers", "key", "sparsebundle", "download", "logicx", "band", "fcpbundle",
        "imovielibrary", "scptd", "prefpane", "qlgenerator", "saver", "component", "pkg", "mpkg",
    ]
    private static let maxDepth = 8
    private static let resultLimit = 20
    /// A saved index older than this is rebuilt in the background, in case
    /// something slipped past FSEvents.
    private static let maxCacheAge: TimeInterval = 14 * 24 * 3600
    /// Changes are written to disk at most this often.
    private static let saveDelay: TimeInterval = 60

    init(root: String, excluded: Set<String>, cacheURL: URL?) {
        self.root = root
        self.cloudDocsPath = root + "/Library/Mobile Documents/com~apple~CloudDocs"
        self.excluded = excluded
        self.cacheURL = cacheURL
    }

    /// `onReady` is called (on a background queue) once a complete index is
    /// available to search.
    func start(onReady: @escaping @Sendable () -> Void) {
        queue.async {
            if let savedAt = self.load() {
                if self.folders[self.cloudDocsPath] == nil, self.isIndexed(self.cloudDocsPath) {
                    self.scanSubtree(self.cloudDocsPath, depth: self.depth(of: self.cloudDocsPath))
                }
                self.publish()
                onReady()
                // Replays everything that changed while Beacon was not running.
                self.startStream()
                if Date().timeIntervalSince(savedAt) > Self.maxCacheAge { self.rebuild() }
            } else {
                // Watch first, scan second: changes made during the scan are
                // delivered after it, on this same queue.
                self.lastEventId = FSEventsGetCurrentEventId()
                self.startStream()
                self.scanAll(publishEvery: 4000)
                self.publish()
                self.save()
                onReady()
            }
        }
    }

    func stop() {
        queue.sync {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                self.stream = nil
            }
            if unsaved { save() }
        }
    }

    func setExcluded(_ newValue: Set<String>) {
        queue.async {
            let added = newValue.subtracting(self.excluded)
            let removed = self.excluded.subtracting(newValue)
            self.excluded = newValue
            for path in added { self.removeSubtree(path) }
            for path in removed {
                if path == self.cloudDocsPath || self.cloudDocsPath.hasPrefix(path + "/") {
                    if self.isIndexed(self.cloudDocsPath), self.folders[self.cloudDocsPath] == nil {
                        self.scanSubtree(self.cloudDocsPath, depth: self.depth(of: self.cloudDocsPath))
                    }
                    continue
                }
                guard self.isIndexed(path) else { continue }
                // Only if the folder that contains it is in the index.
                let parent = (path as NSString).deletingLastPathComponent
                guard self.folders[parent] != nil else { continue }
                self.scanSubtree(path, depth: self.depth(of: path))
            }
            self.publish()
            self.save()
        }
    }

    // MARK: Searching

    func cancelSearches() {
        lock.lock()
        latestSearch += 1
        lock.unlock()
    }

    /// `completion` is called on a background queue, and only if no newer
    /// search or cancellation has happened in the meantime.
    func search(_ text: String, boosts: [String: Int] = [:], completion: @escaping @Sendable ([AppItem]) -> Void) {
        lock.lock()
        latestSearch += 1
        let number = latestSearch
        lock.unlock()
        let isCurrent: @Sendable () -> Bool = { [self] in
            lock.lock()
            defer { lock.unlock() }
            return latestSearch == number
        }

        searchQueue.async {
            self.lock.lock()
            let folders = self.snapshot
            self.lock.unlock()

            let query = Array(FuzzyMatcher.normalize(text.trimmingCharacters(in: .whitespaces)).utf8)
            let compact = query.filter { $0 != UInt8(ascii: " ") }
            let words = query.split(separator: UInt8(ascii: " ")).map { Array($0) }
            guard !compact.isEmpty else { return }

            // Every name is scored as it is met, the same way app names are
            // (exact, prefix, word start, initials, substring), so the best
            // match wins wherever it is; how deep it sits only breaks ties.
            struct Hit {
                let score: Int32
                let depth: UInt8
                let length: UInt16
                let folder: Int32
                let entry: Int32
            }
            let boostedFolders: Set<String> = boosts.isEmpty
                ? []
                : Set(boosts.keys.map { ($0 as NSString).deletingLastPathComponent })
            var hits: [Hit] = []
            var matcher = FuzzyMatcher()
            for (folderIndex, folder) in folders.enumerated() {
                if folderIndex & 255 == 0, !isCurrent() { return }   // the user has typed more; give up
                let folderHasBoost = !boostedFolders.isEmpty && boostedFolders.contains(folder.path)
                for (entryIndex, entry) in folder.entries.enumerated() {
                    var score = matcher.score(query: query, compact: compact, name: entry.name, lowered: entry.lowered)
                    if score == 0, words.count > 1 {
                        // Several words in an order the matcher has no tier for
                        // ("notes meeting" for "meeting-notes.txt").
                        let allPresent = entry.lowered.utf8.withContiguousStorageIfAvailable { name in
                            words.allSatisfy { memmem(name.baseAddress, name.count, $0, $0.count) != nil }
                        }
                        if allPresent == true { score = 1_000 }
                    }
                    guard score > 0 else { continue }
                    if folderHasBoost, score < 10_000, let extra = boosts[folder.path + "/" + entry.name], extra > 0 {
                        score += min(extra, 900)
                    }
                    hits.append(Hit(
                        score: Int32(score), depth: folder.depth,
                        length: UInt16(min(entry.name.utf8.count, Int(UInt16.max))),
                        folder: Int32(folderIndex), entry: Int32(entryIndex)
                    ))
                }
            }
            guard isCurrent() else { return }

            hits.sort {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.depth != $1.depth { return $0.depth < $1.depth }
                if $0.length != $1.length { return $0.length < $1.length }
                return ($0.folder, $0.entry) < ($1.folder, $1.entry)
            }
            let ranked = hits.prefix(Self.resultLimit).map { hit -> AppItem in
                let folder = folders[Int(hit.folder)]
                let entry = folder.entries[Int(hit.entry)]
                return AppItem(
                    name: entry.name, bundlePath: folder.path + "/" + entry.name,
                    lastModified: .distantPast, kind: entry.isFolder ? .folder : .file
                )
            }
            if isCurrent() { completion(ranked) }
        }
    }

    private func publish() {
        let list = ContiguousArray(folders.values)
        lock.lock()
        snapshot = list
        lock.unlock()
    }

    // MARK: Scanning (on `queue`)

    /// Lists one folder. Hidden files are skipped; packages (apps, photo
    /// libraries) are recorded as single items and not entered, and neither
    /// are symbolic links. Uses readdir, which already says what kind each
    /// entry is, so no extra call per file is needed.
    private func list(_ folder: String) -> [Entry]? {
        guard let dir = opendir(folder) else { return nil }   // gone, or access not allowed
        defer { closedir(dir) }
        var entries: [Entry] = []
        while let item = readdir(dir) {
            var name = withUnsafePointer(to: &item.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard !name.hasPrefix(".") else { continue }
            var isFolder = item.pointee.d_type == DT_DIR
            var isSymlink = item.pointee.d_type == DT_LNK
            if item.pointee.d_type == DT_UNKNOWN {
                var info = stat()
                if lstat(folder + "/" + name, &info) == 0 {
                    isFolder = info.st_mode & S_IFMT == S_IFDIR
                    isSymlink = info.st_mode & S_IFMT == S_IFLNK
                }
            }
            if isSymlink {
                var target = stat()
                let fullPath = folder + "/" + name
                if stat(fullPath, &target) == 0, target.st_mode & S_IFMT == S_IFDIR {
                    let resolved = (fullPath as NSString).resolvingSymlinksInPath
                    let targetName = (resolved as NSString).lastPathComponent
                    if let dot = targetName.lastIndex(of: "."),
                       Self.packageExtensions.contains(targetName[targetName.index(after: dot)...].lowercased()) {
                        isFolder = false
                    } else {
                        isFolder = true
                    }
                }
            }
            if isFolder, let dot = name.lastIndex(of: "."),
               Self.packageExtensions.contains(name[name.index(after: dot)...].lowercased()) {
                isFolder = false
            }
            name.makeContiguousUTF8()
            entries.append(Self.entry(name: name, isFolder: isFolder, isSymlink: isSymlink))
        }
        return entries
    }

    private static func entry(name: String, isFolder: Bool, isSymlink: Bool = false) -> Entry {
        Entry(name: name, lowered: FuzzyMatcher.normalize(name), isFolder: isFolder, isSymlink: isSymlink)
    }

    private func depth(of path: String) -> Int {
        if path == cloudDocsPath || path.hasPrefix(cloudDocsPath + "/") {
            return 1 + path.dropFirst(cloudDocsPath.count).split(separator: "/").count
        }
        return path.dropFirst(root.count).split(separator: "/").count
    }

    private func scanAll(publishEvery: Int = .max) {
        scanSubtree(root, depth: 0, publishEvery: publishEvery)
        if isIndexed(cloudDocsPath) {
            scanSubtree(cloudDocsPath, depth: depth(of: cloudDocsPath), publishEvery: publishEvery)
        }
    }

    /// Indexes `folder` and everything indexable beneath it.
    private func scanSubtree(_ folder: String, depth: Int, publishEvery: Int = .max) {
        guard let entries = list(folder) else { return }
        folders[folder] = Folder(path: folder, depth: UInt8(min(depth, 255)), entries: entries)
        unsaved = true
        if folders.count % publishEvery == 0 { publish() }   // early results during the first scan
        guard depth < Self.maxDepth else { return }
        for entry in entries where entry.isFolder && !entry.isSymlink && isIndexable(name: entry.name, in: folder) {
            scanSubtree(folder + "/" + entry.name, depth: depth + 1, publishEvery: publishEvery)
        }
    }

    private func removeSubtree(_ folder: String) {
        let prefix = folder + "/"
        for key in folders.keys where key == folder || key.hasPrefix(prefix) {
            folders[key] = nil
            unsaved = true
        }
    }

    /// Walks the whole home folder again and swaps the result in at the end;
    /// searches keep using the previous index meanwhile.
    private func rebuild() {
        folders.removeAll()
        scanAll()
        publish()
        save()
    }

    /// Whether a subfolder should be entered. `~/Library` is app data.
    private func isIndexable(name: String, in parent: String) -> Bool {
        if Self.skippedNames.contains(name) { return false }
        if parent == root, name == "Library" { return false }
        if parent == root + "/go", name == "pkg" { return false }   // Go's module cache
        return !excluded.contains(parent + "/" + name)
    }

    /// Whether a path reported by FSEvents lies inside the indexed tree.
    private func isIndexed(_ path: String) -> Bool {
        if path == cloudDocsPath || path.hasPrefix(cloudDocsPath + "/") {
            let components = path.dropFirst(cloudDocsPath.count).split(separator: "/")
            if 1 + components.count > Self.maxDepth { return false }
            if components.contains(where: { $0.hasPrefix(".") || Self.skippedNames.contains(String($0)) }) { return false }
            return !excluded.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        guard path == root || path.hasPrefix(root + "/") else { return false }
        let components = path.dropFirst(root.count).split(separator: "/")
        if components.count > Self.maxDepth { return false }
        if components.first == "Library" { return false }
        if components.count >= 2, components[0] == "go", components[1] == "pkg" { return false }
        if components.contains(where: { $0.hasPrefix(".") || Self.skippedNames.contains(String($0)) }) { return false }
        return !excluded.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    // MARK: FSEvents (on `queue`)

    private func startStream() {
        // Same bridging as the app indexer: `info` carries this object through
        // the C callback, and the retain/release callbacks keep it alive for
        // as long as the stream exists.
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<FileIndex>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<FileIndex>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        // No FileEvents flag here: one event per changed folder is exactly the
        // granularity the index is stored at, and far less traffic. Starting
        // from `lastEventId` rather than "now" makes FSEvents first replay
        // what changed since the index was saved.
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, fileIndexCallback, &context, [root] as CFArray,
            lastEventId, 1.0,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            self.stream = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    fileprivate func handleEvents(
        paths: [String],
        flags: UnsafeBufferPointer<FSEventStreamEventFlags>,
        ids: UnsafeBufferPointer<FSEventStreamEventId>
    ) {
        let mustRescan = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
        )
        var changed = false
        for (index, rawPath) in paths.enumerated() {
            let path = rawPath.count > 1 && rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
            let flag = index < flags.count ? flags[index] : 0
            if index < ids.count, flag & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) == 0 {
                lastEventId = max(lastEventId, ids[index])
            }
            // FSEvents lost track above the home folder (its history did not
            // reach back far enough, or its numbering started over): nothing
            // in the index can be trusted.
            if flag & FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped) != 0
                || (flag & mustRescan != 0 && (path == "/" || root.hasPrefix(path + "/"))) {
                rebuild()
                return
            }
            if flag & mustRescan != 0, cloudDocsPath.hasPrefix(path + "/") {
                if isIndexed(path) {
                    removeSubtree(path)
                    scanAll()
                } else {
                    removeSubtree(cloudDocsPath)
                    if isIndexed(cloudDocsPath) {
                        scanSubtree(cloudDocsPath, depth: depth(of: cloudDocsPath))
                    }
                }
                changed = true
                continue
            }
            guard isIndexed(path) else { continue }
            changed = true
            let depth = self.depth(of: path)

            if flag & mustRescan != 0 {
                // Events were coalesced or lost: everything below is suspect.
                removeSubtree(path)
                scanSubtree(path, depth: depth)
                continue
            }
            guard let entries = list(path) else {
                removeSubtree(path)   // the folder itself is gone
                continue
            }
            let before = Set((folders[path]?.entries ?? []).lazy.filter { $0.isFolder && !$0.isSymlink }.map(\.name))
            let after = Set(entries.lazy.filter { $0.isFolder && !$0.isSymlink }.map(\.name))
            folders[path] = Folder(path: path, depth: UInt8(min(depth, 255)), entries: entries)
            unsaved = true
            // A folder that appeared (created, moved in, unzipped) arrives with
            // contents FSEvents will not report one by one; one that vanished
            // takes its contents with it.
            for name in after.subtracting(before) where isIndexable(name: name, in: path) {
                scanSubtree(path + "/" + name, depth: depth + 1)
            }
            for name in before.subtracting(after) {
                removeSubtree(path + "/" + name)
            }
        }
        if changed {
            publish()
            scheduleSave()
        }
    }

    // MARK: Saving (on `queue`)

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        queue.asyncAfter(deadline: .now() + Self.saveDelay) {
            self.saveScheduled = false
            if self.unsaved { self.save() }
        }
    }

    /// Identifies what a saved index describes. A file written for a different
    /// home folder, exclusion list or format is ignored.
    private var signature: String {
        "3|\(Self.maxDepth)|\(root)|" + excluded.sorted().joined(separator: "\n")
    }

    /// FSEvents numbers its events per volume and restarts the numbering if
    /// its own database is ever thrown away; this identifier changes when
    /// that happens, which makes a saved event number meaningless.
    private var eventDatabaseID: String {
        var info = stat()
        guard stat(root, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return "" }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String
    }

    /// Layout: magic, signature, event database id, event number, save time,
    /// then each folder as path + entries. Strings are length-prefixed UTF-8.
    private func save() {
        guard let cacheURL else { return }
        var data = Data()
        data.reserveCapacity(folders.count * 256)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func put(_ string: String) {
            put(UInt32(string.utf8.count))
            data.append(contentsOf: string.utf8)
        }
        put(Self.magic)
        put(signature)
        put(eventDatabaseID)
        put(UInt64(lastEventId))
        put(UInt64(Date().timeIntervalSince1970))
        put(UInt32(folders.count))
        for folder in folders.values {
            put(folder.path)
            put(UInt32(folder.entries.count))
            for entry in folder.entries {
                put(entry.name)
                put(UInt8((entry.isFolder ? 1 : 0) | (entry.isSymlink ? 2 : 0)))
            }
        }
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: cacheURL, options: .atomic)
            unsaved = false
        } catch {
            NSLog("Beacon: could not save the file index: %@", error.localizedDescription)
        }
    }

    private static let magic: UInt64 = 0x4245_4143_4F4E_4958   // "BEACONIX"

    /// Reads a saved index into `folders`. Returns when it was saved, or nil
    /// if there is none that can be used.
    private func load() -> Date? {
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe) else { return nil }
        let loaded: (folders: [String: Folder], eventId: UInt64, savedAt: UInt64)? = data.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes)
            guard reader.integer(UInt64.self) == Self.magic,
                  reader.string() == signature,
                  reader.string() == eventDatabaseID,
                  let eventId = reader.integer(UInt64.self),
                  let savedAt = reader.integer(UInt64.self),
                  let folderCount = reader.integer(UInt32.self)
            else { return nil }
            var result: [String: Folder] = [:]
            result.reserveCapacity(Int(folderCount))
            for _ in 0..<folderCount {
                guard let path = reader.string(), let entryCount = reader.integer(UInt32.self) else { return nil }
                var entries: [Entry] = []
                entries.reserveCapacity(Int(entryCount))
                for _ in 0..<entryCount {
                    guard let name = reader.string(), let flags = reader.integer(UInt8.self) else { return nil }
                    entries.append(Self.entry(name: name, isFolder: flags & 1 != 0, isSymlink: flags & 2 != 0))
                }
                result[path] = Folder(path: path, depth: UInt8(min(depth(of: path), 255)), entries: entries)
            }
            return (result, eventId, savedAt)
        }
        guard let loaded, loaded.eventId > 0 else { return nil }
        folders = loaded.folders
        lastEventId = FSEventStreamEventId(loaded.eventId)
        unsaved = false
        return Date(timeIntervalSince1970: TimeInterval(loaded.savedAt))
    }

    /// Reads the saved file front to back; every method returns nil rather
    /// than run past the end, so a truncated file is simply rejected.
    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        mutating func integer<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard offset + size <= bytes.count else { return nil }
            defer { offset += size }
            return T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: T.self))
        }

        mutating func string() -> String? {
            guard let length = integer(UInt32.self), offset + Int(length) <= bytes.count else { return nil }
            defer { offset += Int(length) }
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + Int(length)]), as: UTF8.self)
        }
    }
}

/// C entry point for the file index's FSEvents stream; see the matching
/// callback in AppIndexer.swift for how the pointers are bridged.
private let fileIndexCallback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, eventIds in
    guard let info else { return }
    let index = Unmanaged<FileIndex>.fromOpaque(info).takeUnretainedValue()
    let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    guard let paths = cfPaths as NSArray as? [String] else { return }
    index.handleEvents(
        paths: paths,
        flags: UnsafeBufferPointer(start: eventFlags, count: eventCount),
        ids: UnsafeBufferPointer(start: eventIds, count: eventCount)
    )
}
