import AppKit

/// A query read as a place on disk: the folder to list and the text to filter
/// its contents by. Like a shell that starts in the home folder, anything not
/// starting with "/" or "~/" is taken relative to "~".
///
///     "Doc"              -> list ~/            filter "Doc"
///     "Documents/inv"    -> list ~/Documents/  filter "inv"
///     "~/Documents/"     -> list ~/Documents/  filter ""
///     "/usr/lo"          -> list /usr/         filter "lo"
struct BrowseQuery: Equatable {
    /// The folder exactly as typed: empty, or ending in "/". Completions are
    /// built on this so the search field keeps the user's own spelling.
    let typedDirectory: String
    /// The same folder as a real path.
    let directoryPath: String
    let filter: String
    /// True when the query starts at "/" or "~/" rather than relative to home.
    let isAbsolute: Bool

    /// True once the query contains a slash. Before that it could just as well
    /// be an app name, so the launcher shows apps first and home entries after.
    var namesFolder: Bool { !typedDirectory.isEmpty }

    /// Nil for an empty query.
    init?(_ query: String) {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let typed = query == "~" ? "~/" : query
        isAbsolute = typed.hasPrefix("/") || typed.hasPrefix("~/")
        if let lastSlash = typed.lastIndex(of: "/") {
            typedDirectory = String(typed[...lastSlash])
            filter = String(typed[typed.index(after: lastSlash)...])
        } else {
            typedDirectory = ""
            filter = typed
        }
        directoryPath = isAbsolute
            ? (typedDirectory as NSString).expandingTildeInPath
            : NSHomeDirectory() + "/" + typedDirectory
    }

    /// The query for the enclosing folder. Nil at "/" and "~/", and when no
    /// folder has been typed; a relative folder one level deep goes back to "".
    var parent: String? {
        let trimmed = typedDirectory.dropLast()
        if let slash = trimmed.lastIndex(of: "/") { return String(trimmed[...slash]) }
        return isAbsolute || typedDirectory.isEmpty ? nil : ""
    }
}

/// What `lstat` says about one entry, kept from the folder listing so the
/// rows on screen do not have to ask the disk a second time.
struct FileStat: Sendable {
    let mode: mode_t
    let size: Int64
    /// Seconds since 1970.
    let modified: Int
}

/// Lists one folder at a time for the launcher's browse mode. The listing is
/// read once per folder and kept while the user types a filter, so only the
/// first keystroke in a folder touches the disk.
///
/// The disk is read on a background thread. A normal folder answers within a
/// few milliseconds and its entries are returned straight away; a huge folder
/// or a network volume that has gone away would otherwise freeze typing, so
/// after a short wait the launcher gets an empty list and `onListingReady` is
/// called when the real one arrives.
@MainActor
final class FileBrowser {
    /// A listing that was too slow to return directly has arrived; ask again.
    var onListingReady: (() -> Void)?

    private var listedKey: String?
    private var pending: PendingListing?
    private var listing = ContiguousArray<AppItem>()
    private var stats: [String: FileStat] = [:]
    /// True when the last adopted folder opened cleanly via `opendir`.
    private(set) var directoryExists = false
    private var matcher = FuzzyMatcher()

    /// How long the main thread waits for a listing before carrying on without it.
    private static let patience: DispatchTimeInterval = .milliseconds(6)

    /// Common bundle / package extensions checked in O(1) before consulting LaunchServices.
    nonisolated private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary",
        "tvlibrary", "xcodeproj", "xcworkspace", "xcassets", "playground", "rtfd", "pages",
        "numbers", "key", "sparsebundle", "download", "logicx", "band", "fcpbundle",
        "imovielibrary", "scptd", "prefpane", "qlgenerator", "saver", "component", "pkg", "mpkg",
        "appex", "xpc", "mdimporter", "spotlightimporter", "safariextz", "action", "workflow",
    ]

    /// True while a slow folder is still being read.
    var isLoading: Bool { pending?.timedOut == true }

    /// Forget the cached folder, so the next query reads it fresh.
    func invalidate() {
        listedKey = nil
        pending = nil
        listing.removeAll()
        stats.removeAll()
        directoryExists = false
    }

    /// Asynchronously pre-lists `~/` so the first bare-word keystroke needs no disk wait.
    func prewarmHome() {
        let directory = NSHomeDirectory() + "/"
        guard listedKey != directory, pending?.key != directory else { return }
        _ = startListing(directory: directory, includingHidden: false, key: directory)
    }

    /// What the listing learned about `path`, if it is in the listed folder.
    func stat(forPath path: String) -> FileStat? {
        stats[path]
    }

    /// Entries of the query's folder: everything, most recently modified first,
    /// when there is no filter; otherwise the best matches for it (equally good
    /// matches keep the newest-first order). Dot-files only appear once
    /// the filter itself starts with a dot, as in a shell.
    func entries(for query: BrowseQuery, limit: Int) -> [AppItem] {
        let showHidden = query.filter.hasPrefix(".")
        let key = query.directoryPath + (showHidden ? "\u{0}hidden" : "")
        if key != listedKey {
            if let current = pending, current.key == key, current.timedOut {
                return []   // already timed out and still being read
            }
            let active = startListing(directory: query.directoryPath, includingHidden: showHidden, key: key)
            guard active.group.wait(timeout: .now() + Self.patience) == .success,
                  let result = active.box.value else {
                active.timedOut = true
                return []
            }
            adopt(result, key: key)
        }
        if query.filter.isEmpty { return Array(listing.prefix(limit)) }
        return matcher.search(query.filter, in: listing, limit: limit)
    }

    private func startListing(directory: String, includingHidden: Bool, key: String) -> PendingListing {
        if let current = pending, current.key == key {
            return current
        }
        let box = ListingBox()
        let group = DispatchGroup()
        group.enter()
        let active = PendingListing(key: key, box: box, group: group)
        pending = active
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(Self.list(directory, includingHidden: includingHidden))
            group.leave()
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { self.finish(active) }
            }
        }
        return active
    }

    private func adopt(_ result: Listing, key: String) {
        listing = result.items
        stats = result.stats
        directoryExists = result.exists
        listedKey = key
        pending = nil
    }

    /// The background read has finished. Nothing to do if `entries` already
    /// took the result, or the user has moved on to another folder.
    private func finish(_ completed: PendingListing) {
        guard pending === completed, let result = completed.box.value else { return }
        let shouldNotify = completed.timedOut
        adopt(result, key: completed.key)
        if shouldNotify { onListingReady?() }
    }

    @MainActor
    private final class PendingListing {
        let key: String
        let box: ListingBox
        let group: DispatchGroup
        var timedOut = false

        init(key: String, box: ListingBox, group: DispatchGroup) {
            self.key = key
            self.box = box
            self.group = group
        }
    }

    private struct Listing: Sendable {
        var items = ContiguousArray<AppItem>()
        var stats: [String: FileStat] = [:]
        var exists = false
    }

    /// Carries a listing from the background thread to the main one.
    private final class ListingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Listing?

        func set(_ listing: Listing) {
            lock.lock()
            stored = listing
            lock.unlock()
        }

        var value: Listing? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    /// Reads the folder with readdir and one `lstat` per entry, which gives
    /// the kind, size and date in a single call each.
    nonisolated private static func list(_ directory: String, includingHidden: Bool) -> Listing {
        let base = directory.count > 1 && directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        var result = Listing()
        // An unreadable or missing folder simply lists as empty. Browsing into
        // Desktop, Documents or Downloads makes macOS ask for permission once.
        guard let dir = opendir(directory) else { return result }
        defer { closedir(dir) }
        result.exists = true
        let descriptor = dirfd(dir)

        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }
            var info = Darwin.stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if !includingHidden, name.hasPrefix(".") || info.st_flags & UInt32(UF_HIDDEN) != 0 { continue }

            let path = base == "/" ? "/" + name : base + "/" + name
            // Packages (apps, bundles) look like folders on disk but behave like
            // files: Return opens them rather than stepping inside. Only names
            // with an extension can be packages, which keeps this check rare.
            var isFolder = info.st_mode & S_IFMT == S_IFDIR
            if info.st_mode & S_IFMT == S_IFLNK {
                var target = Darwin.stat()
                if fstatat(descriptor, name, &target, 0) == 0, target.st_mode & S_IFMT == S_IFDIR {
                    let resolved = (path as NSString).resolvingSymlinksInPath
                    isFolder = !isPackageDirectory(name: (resolved as NSString).lastPathComponent, path: resolved)
                }
            } else if isFolder, isPackageDirectory(name: name, path: path) {
                isFolder = false
            }

            let seconds = Int(info.st_mtimespec.tv_sec)
            result.stats[path] = FileStat(mode: info.st_mode, size: Int64(info.st_size), modified: seconds)
            result.items.append(AppItem(
                name: name,
                bundlePath: path,
                lastModified: Date(timeIntervalSince1970: Double(seconds) + Double(info.st_mtimespec.tv_nsec) / 1e9),
                kind: isFolder ? .folder : .file
            ))
        }
        result.items.sort {
            $0.lastModified != $1.lastModified
                ? $0.lastModified > $1.lastModified
                : $0.loweredName < $1.loweredName
        }
        return result
    }

    /// Checks a static set of common bundle extensions first and skips hidden
    /// dot-directories with no extension (`.git`, `.config`), falling back to
    /// `NSWorkspace` only for uncommon extensions.
    nonisolated private static func isPackageDirectory(name: String, path: String) -> Bool {
        guard let dot = name.lastIndex(of: "."),
              dot > name.startIndex,
              name.index(after: dot) < name.endIndex
        else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        if packageExtensions.contains(ext) { return true }
        return NSWorkspace.shared.isFilePackage(atPath: path)
    }
}

/// What the launcher shows about one file or folder besides its name: when it
/// was last modified, its size, a symlink's target, and a category that picks
/// the name's colour. Built only for rows on screen, from the listing's
/// `FileStat` when there is one and a single `lstat` otherwise.
struct FileDetail {
    enum Category { case folder, symlink, executable, image, media, archive, plain }

    /// For example "9 Dec 14:02 · 1.2k" or "4 Feb 21:13 → ../private/var/select/X11".
    let summary: String
    let category: Category

    init(path: String, stat known: FileStat? = nil, currentYear: Int32? = nil, includeSummary: Bool = true) {
        var fileStat = known
        if fileStat == nil {
            var info = Darwin.stat()
            if lstat(path, &info) == 0 {
                fileStat = FileStat(mode: info.st_mode, size: Int64(info.st_size), modified: Int(info.st_mtimespec.tv_sec))
            }
        }
        guard let fileStat else {
            summary = ""
            category = .plain
            return
        }
        var text = includeSummary ? Self.dateString(fileStat.modified, currentYear: currentYear ?? Self.currentYear()) : ""
        switch fileStat.mode & S_IFMT {
        case S_IFDIR:
            category = .folder
        case S_IFLNK:
            category = .symlink
            if includeSummary, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                text += " → " + target
            }
        default:
            if includeSummary {
                text += " · " + Self.humanSize(fileStat.size)
            }
            let fileExtension = (path as NSString).pathExtension.lowercased()
            if Self.imageExtensions.contains(fileExtension) {
                category = .image
            } else if Self.mediaExtensions.contains(fileExtension) {
                category = .media
            } else if Self.archiveExtensions.contains(fileExtension) {
                category = .archive
            } else {
                category = fileStat.mode & 0o111 != 0 ? .executable : .plain
            }
        }
        summary = text
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "svg", "ico", "icns", "psd", "raw",
    ]
    private static let mediaExtensions: Set<String> = [
        "mp4", "mov", "mkv", "avi", "webm", "m4v", "mp3", "m4a", "wav", "flac", "aac", "ogg", "aiff",
    ]
    private static let archiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "dmg", "pkg", "iso", "jar",
    ]

    /// 0, 512, 1.2k, 34k, 5.1M, 2.0G: one decimal below ten, none above.
    private static func humanSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return String(bytes) }
        var value = Double(bytes) / 1024
        var unit = 0
        let units = ["k", "M", "G", "T", "P"]
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return (value < 10 ? String(format: "%.1f", value) : String(format: "%.0f", value)) + units[unit]
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// Current `tm_year` (years since 1900), cached once per listing/render turn.
    static func currentYear() -> Int32 {
        var now = time(nil)
        var today = tm()
        localtime_r(&now, &today)
        return today.tm_year
    }

    /// Time of day for this year's files, the year for older ones. Done with
    /// the C calendar functions: a DateFormatter is far too heavy to set up
    /// for every row that scrolls past.
    private static func dateString(_ seconds: Int, currentYear: Int32) -> String {
        var moment = time_t(seconds)
        var parts = tm()
        localtime_r(&moment, &parts)
        let day = "\(parts.tm_mday) \(months[Int(parts.tm_mon) % 12])"
        if parts.tm_year != currentYear { return "\(day) \(Int(parts.tm_year) + 1900)" }
        let minute = parts.tm_min < 10 ? "0\(parts.tm_min)" : "\(parts.tm_min)"
        let hour = parts.tm_hour < 10 ? "0\(parts.tm_hour)" : "\(parts.tm_hour)"
        return "\(day) \(hour):\(minute)"
    }
}
