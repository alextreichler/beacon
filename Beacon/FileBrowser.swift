import Foundation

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

/// Lists one folder at a time for the launcher's browse mode. The listing is
/// read once per folder and kept while the user types a filter, so only the
/// first keystroke in a folder touches the disk.
@MainActor
final class FileBrowser {
    private var listedKey: String?
    private var listing = ContiguousArray<AppItem>()
    private var matcher = FuzzyMatcher()

    /// Forget the cached folder, so the next query reads it fresh.
    func invalidate() {
        listedKey = nil
        listing.removeAll()
    }

    /// Entries of the query's folder: everything, most recently modified first,
    /// when there is no filter; otherwise the best matches for it (equally good
    /// matches keep the newest-first order). Dot-files only appear once
    /// the filter itself starts with a dot, as in a shell.
    func entries(for query: BrowseQuery, limit: Int) -> [AppItem] {
        let showHidden = query.filter.hasPrefix(".")
        let key = query.directoryPath + (showHidden ? "\u{0}hidden" : "")
        if key != listedKey {
            listing = Self.list(query.directoryPath, includingHidden: showHidden)
            listedKey = key
        }
        if query.filter.isEmpty { return Array(listing.prefix(limit)) }
        return matcher.search(query.filter, in: listing, limit: limit)
    }

    private static func list(_ directory: String, includingHidden: Bool) -> ContiguousArray<AppItem> {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .contentModificationDateKey]
        let base = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        // An unreadable or missing folder simply lists as empty. Browsing into
        // Desktop, Documents or Downloads makes macOS ask for permission once.
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: directory, isDirectory: true),
            includingPropertiesForKeys: keys,
            options: includingHidden ? [] : [.skipsHiddenFiles]
        ) else { return [] }

        var entries = ContiguousArray<AppItem>()
        entries.reserveCapacity(urls.count)
        let keySet = Set(keys)
        for url in urls {
            let values = try? url.resourceValues(forKeys: keySet)
            // Packages (apps, bundles) look like folders on disk but behave like
            // files: Return opens them rather than stepping inside.
            let isFolder = values?.isDirectory == true && values?.isPackage != true
            let name = url.lastPathComponent
            entries.append(AppItem(
                name: name,
                bundlePath: base + "/" + name,
                lastModified: values?.contentModificationDate ?? .distantPast,
                kind: isFolder ? .folder : .file
            ))
        }
        entries.sort {
            $0.lastModified != $1.lastModified
                ? $0.lastModified > $1.lastModified
                : $0.loweredName < $1.loweredName
        }
        return entries
    }
}

/// What the launcher shows about one file or folder besides its name: when it
/// was last modified, its size, a symlink's target, and a category that picks
/// the name's colour. Read with a single `lstat`, and only for rows on screen.
struct FileDetail {
    enum Category { case folder, symlink, executable, image, media, archive, plain }

    /// For example "9 Dec 14:02 · 1.2k" or "4 Feb 21:13 → ../private/var/select/X11".
    let summary: String
    let category: Category

    init(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            summary = ""
            category = .plain
            return
        }
        var text = Self.dateString(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            category = .folder
        case S_IFLNK:
            category = .symlink
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                text += " → " + target
            }
        default:
            text += " · " + Self.humanSize(Int64(info.st_size))
            let fileExtension = (path as NSString).pathExtension.lowercased()
            if Self.imageExtensions.contains(fileExtension) {
                category = .image
            } else if Self.mediaExtensions.contains(fileExtension) {
                category = .media
            } else if Self.archiveExtensions.contains(fileExtension) {
                category = .archive
            } else {
                category = info.st_mode & 0o111 != 0 ? .executable : .plain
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

    /// Time of day for this year's files, the year for older ones.
    private static func dateString(_ date: Date) -> String {
        let calendar = Calendar.current
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = sameYear ? "d MMM HH:mm" : "d MMM yyyy"
        return formatter.string(from: date)
    }
}
