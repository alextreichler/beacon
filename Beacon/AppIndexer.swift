import CoreServices
import Foundation

/// One row the launcher can show: an installed application, or a file or
/// folder while browsing. A plain value type so the whole index can be handed
/// between threads and swapped in one assignment.
struct AppItem: Sendable, Equatable {
    /// `.command` rows act on something that is running (quit an app, close a
    /// window) instead of opening something on disk; `.calculation` is the
    /// answer to a sum typed into the search field; `.setting` opens a macOS
    /// System Settings pane; `.web` opens a URL or web search in the browser;
    /// `.ai` sends a question to the configured LLM in a floating chat window.
    enum Kind: Sendable { case app, folder, file, command, calculation, setting, web, ai }

    let name: String
    let loweredName: String
    let bundlePath: String
    let lastModified: Date
    let kind: Kind
    /// For `.command` rows: which command target the row stands for.
    let tag: Int
    /// Other names the item answers to, lowercased: an app's file name when
    /// it is shown under a localized title, and the names in its Info.plist.
    let alternates: [String]

    init(
        name: String, bundlePath: String, lastModified: Date, kind: Kind = .app, tag: Int = 0,
        alternates: [String] = []
    ) {
        // Names come from Foundation and may be bridged NSStrings. Forcing native
        // UTF-8 storage here lets the matcher borrow the bytes without copying.
        var name = name
        name.makeContiguousUTF8()
        self.name = name
        self.loweredName = FuzzyMatcher.normalize(name)
        self.bundlePath = bundlePath
        self.lastModified = lastModified
        self.kind = kind
        self.tag = tag
        self.alternates = alternates.map { FuzzyMatcher.normalize($0) }
    }
}

/// Owns the in-memory app index. `apps` is only ever read and replaced on the
/// main actor; all scanning happens on a background queue.
@MainActor
final class AppIndexer {
    nonisolated static let defaultRoots: [String] = [
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        // Safari lives here. Its /Applications/Safari.app entry is a hidden
        // symlink, which the scanner (rightly) skips along with other hidden files.
        "/System/Cryptexes/App/System/Applications",
        NSHomeDirectory() + "/Applications",
        // Apps macOS keeps out of the Applications folders: Finder itself, and
        // the utilities Spotlight also finds (Keychain Access, Archive Utility,
        // Wireless Diagnostics, ...). The rest of CoreServices is system
        // plumbing, so only these two entries are taken from it.
        "/System/Library/CoreServices/Finder.app",
        "/System/Library/CoreServices/Applications",
    ]

    /// Sorted by lowercased name.
    private(set) var apps = ContiguousArray<AppItem>()
    /// Called on the main actor after `apps` has been replaced.
    var onChange: (() -> Void)?

    private let roots: [String]
    private let includeSystemPanes: Bool
    private var worker: IndexWorker?

    init(roots: [String] = AppIndexer.defaultRoots, includeSystemPanes: Bool = true) {
        self.roots = roots
        self.includeSystemPanes = includeSystemPanes
    }

    /// Starts the FSEvents watcher and the initial scan. Returns immediately.
    func start() {
        guard worker == nil else { return }
        let worker = IndexWorker(roots: roots, includeSystemPanes: includeSystemPanes) { [weak self] items in
            // Hop to the main queue (ordered, unlike unstructured Tasks) and swap
            // the whole array in one step.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.apps = items
                    self.onChange?()
                }
            }
        }
        self.worker = worker
        worker.start()
    }

    /// Stops and releases the FSEvents stream. Call before the app exits.
    func stop() {
        worker?.stop()
        worker = nil
    }
}

// MARK: - Background worker

/// Everything that runs off the main thread. All mutable state is confined to
/// `queue`, which is what makes the `@unchecked Sendable` sound.
private final class IndexWorker: @unchecked Sendable {
    private let roots: [String]
    private let rootSet: Set<String>
    private let includeSystemPanes: Bool
    /// `roots[i]` with symlinks resolved, for matching FSEvents paths.
    private let resolvedRoots: [String]
    private let queue = DispatchQueue(label: "beacon.indexer", qos: .userInitiated)
    private let publish: @Sendable (ContiguousArray<AppItem>) -> Void

    // Confined to `queue`.
    private var itemsByRoot: [String: ContiguousArray<AppItem>] = [:]
    private var stream: FSEventStreamRef?

    /// How many plain folders below a root are searched for bundles
    /// (e.g. /Applications/Vendor/Tool.app is depth 1).
    private static let maxFolderDepth = 2

    init(
        roots: [String],
        includeSystemPanes: Bool,
        publish: @escaping @Sendable (ContiguousArray<AppItem>) -> Void
    ) {
        // FSEvents reports real paths (/private/tmp/x, never /tmp/x), so the prefix
        // test in `handleEvents` needs each root with symlinks resolved. Scanning
        // keeps the path as given, which is the one worth showing to the user.
        // realpath fails for a root that does not exist yet; that root is matched
        // as given and is still watched.
        self.roots = roots
        self.includeSystemPanes = includeSystemPanes
        self.resolvedRoots = roots.map { root in
            guard let resolved = realpath(root, nil) else { return root }
            defer { free(resolved) }   // realpath(_, nil) mallocs its result
            return String(cString: resolved)
        }
        self.rootSet = Set(self.roots)
        self.publish = publish
    }

    func start() {
        queue.async {
            // Watch first, scan second: both run on this serial queue, so a change
            // made while the first scan is running is delivered right after it.
            self.startStream()
            self.rescan(self.roots)
        }
    }

    func stop() {
        // Callbacks run on `queue`, so after this block none is in flight and
        // none can start.
        queue.sync {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)   // also releases the stream's +1 on self
            self.stream = nil
        }
    }

    // MARK: FSEvents

    private func startStream() {
        // FSEvents is a C API: it can only call a context-free function pointer and
        // hands back the untyped `info` pointer given here. `info` is this object;
        // the retain/release callbacks let the stream hold a strong reference for as
        // long as it exists, so the pointer cannot dangle inside a callback.
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<IndexWorker>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<IndexWorker>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            fsEventsCallback,
            &context,
            roots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05,
            flags
        ) else {
            NSLog("Beacon: could not create the FSEvents stream; the app list will not update live")
            return
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            self.stream = stream
        } else {
            NSLog("Beacon: could not start the FSEvents stream; the app list will not update live")
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// Runs on `queue`. Works out which roots need a rescan and does it.
    fileprivate func handleEvents(paths: [String], flags: UnsafeBufferPointer<FSEventStreamEventFlags>) {
        // Flags that mean "events were coalesced or lost, your picture is stale".
        let rescanEverything = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
                | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        )
        var dirty = Set<String>()
        for (index, rawPath) in paths.enumerated() {
            if index < flags.count, flags[index] & rescanEverything != 0 {
                dirty = rootSet
                break
            }
            let path = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
            // Installing or updating an app writes thousands of files inside the
            // bundle. None of them change the index; only the bundle itself does.
            if path.contains(".app/") { continue }
            for (root, resolved) in zip(roots, resolvedRoots)
            where path == resolved || path.hasPrefix(resolved + "/") {
                // Ignore churn deeper than the scanner ever looks.
                let depth = path.utf8.dropFirst(resolved.utf8.count).reduce(0) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 }
                if depth <= Self.maxFolderDepth + 1 { dirty.insert(root) }
            }
        }
        if !dirty.isEmpty { rescan(roots.filter(dirty.contains)) }
    }

    // MARK: Scanning

    /// Runs on `queue`. Rescans the given roots and publishes a fresh merged
    /// array if anything actually changed.
    private func rescan(_ dirtyRoots: [String]) {
        var changed = false
        for root in dirtyRoots {
            let items = Self.scan(root: root, skipping: rootSet)
            if itemsByRoot[root] != items {
                itemsByRoot[root] = items
                changed = true
            }
        }
        guard changed else { return }

        var merged = ContiguousArray<AppItem>()
        let extraCount = includeSystemPanes ? SystemPanes.items.count : 0
        merged.reserveCapacity(itemsByRoot.values.reduce(extraCount) { $0 + $1.count })
        var seenPaths = Set<String>()
        for root in roots {
            for item in itemsByRoot[root] ?? [] where seenPaths.insert(item.bundlePath).inserted {
                merged.append(item)
            }
        }
        if includeSystemPanes {
            for pane in SystemPanes.items where seenPaths.insert(pane.bundlePath).inserted {
                merged.append(pane)
            }
        }
        merged.sort {
            $0.loweredName != $1.loweredName ? $0.loweredName < $1.loweredName : $0.bundlePath < $1.bundlePath
        }
        publish(merged)
    }

    /// The name to show for an app and the other names it should be found by.
    /// The title is what Finder shows (localized for system apps); the file
    /// name and the names in the bundle's Info.plist are kept as alternates,
    /// so "Rechner" and "Calculator" both find the same app.
    private static func appNames(bundlePath: String, fileName: String) -> (title: String, alternates: [String]) {
        var title = FileManager.default.displayName(atPath: bundlePath)
        if title.lowercased().hasSuffix(".app") { title = String(title.dropLast(4)) }
        if title.isEmpty { title = fileName }

        var candidates = [fileName]
        if let info = NSDictionary(contentsOfFile: bundlePath + "/Contents/Info.plist") {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let value = info[key] as? String { candidates.append(value) }
            }
        }
        var seen: Set<String> = [title.lowercased()]
        let alternates = candidates.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return (title, alternates)
    }

    /// Lists the `.app` bundles under `root`. Bundles are recorded and never
    /// entered; plain folders are followed a couple of levels. Other roots are
    /// skipped so nested roots (/System/Applications/Utilities) are not scanned twice.
    private static func scan(root: String, skipping otherRoots: Set<String>) -> ContiguousArray<AppItem> {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let keySet = Set(keys)
        var found = ContiguousArray<AppItem>()

        // `path` is tracked by hand instead of read back from the URLs: Foundation
        // hands back canonicalised URLs for symlinked roots (the Safari root turns
        // into /System/Volumes/Preboot/...), and the path as given reads better.
        func walk(_ directory: URL, path: String, depth: Int) {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
            ) else { return }   // missing or unreadable (e.g. no ~/Applications): nothing to index
            for url in entries {
                // The keys were prefetched by the listing, so this does no extra I/O.
                let values = try? url.resourceValues(forKeys: keySet)
                let entryPath = path + "/" + url.lastPathComponent
                if url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                    let names = appNames(bundlePath: entryPath, fileName: url.deletingPathExtension().lastPathComponent)
                    found.append(AppItem(
                        name: names.title,
                        bundlePath: entryPath,
                        lastModified: values?.contentModificationDate ?? .distantPast,
                        alternates: names.alternates
                    ))
                    continue
                }
                guard depth < maxFolderDepth, !otherRoots.contains(entryPath) else { continue }
                if values?.isDirectory == true, values?.isPackage != true {
                    walk(url, path: entryPath, depth: depth + 1)
                } else if values?.isSymbolicLink == true {
                    // A folder linked in from elsewhere (Nix and dotfile setups
                    // do this in ~/Applications). The listing reports the link
                    // itself, so look at what it points to.
                    let target = url.resolvingSymlinksInPath()
                    let targetValues = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    if targetValues?.isDirectory == true, targetValues?.isPackage != true {
                        walk(target, path: entryPath, depth: depth + 1)
                    }
                }
            }
        }
        // A root may also name a single app rather than a folder of them.
        if root.lowercased().hasSuffix(".app") {
            guard fileManager.fileExists(atPath: root) else { return found }
            let url = URL(fileURLWithPath: root, isDirectory: true)
            let names = appNames(bundlePath: root, fileName: url.deletingPathExtension().lastPathComponent)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            found.append(AppItem(
                name: names.title, bundlePath: root, lastModified: modified ?? .distantPast,
                alternates: names.alternates
            ))
            return found
        }
        walk(URL(fileURLWithPath: root, isDirectory: true), path: root, depth: 0)
        return found
    }
}

/// The C entry point FSEvents calls on the worker's queue. It captures nothing
/// (a requirement for `@convention(c)`), so the worker comes back through `info`.
/// Because the stream was created with `UseCFTypes`, `eventPaths` is a
/// `CFArray` of `CFString`, owned by FSEvents and valid only during this call —
/// bridging to `[String]` copies what we need out of it.
private let fsEventsCallback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, _ in
    guard let info else { return }
    let worker = Unmanaged<IndexWorker>.fromOpaque(info).takeUnretainedValue()
    let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    guard let paths = cfPaths as NSArray as? [String] else { return }
    worker.handleEvents(paths: paths, flags: UnsafeBufferPointer(start: eventFlags, count: eventCount))
}
