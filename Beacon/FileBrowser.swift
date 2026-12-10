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

    /// Entries of the query's folder: everything (folders first) when there is
    /// no filter, otherwise the best matches for it. Dot-files only appear once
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
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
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
                lastModified: .distantPast,
                kind: isFolder ? .folder : .file
            ))
        }
        entries.sort {
            if ($0.kind == .folder) != ($1.kind == .folder) { return $0.kind == .folder }
            return $0.loweredName < $1.loweredName
        }
        return entries
    }
}

/// The `ls -l` style facts about one entry, shown under its name the way exa
/// lays them out: permissions, size, modified date, and a symlink's target.
/// Read with a single `lstat`, and only for rows that are on screen.
struct FileDetail {
    enum Category { case folder, symlink, executable, plain }

    /// For example ".rw-r--r--  1.2k  9 Dec 14:02".
    let summary: String
    let category: Category

    init(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            summary = "unavailable"
            category = .plain
            return
        }
        let type = info.st_mode & S_IFMT
        let typeCharacter: Character
        switch type {
        case S_IFDIR:
            typeCharacter = "d"
            category = .folder
        case S_IFLNK:
            typeCharacter = "l"
            category = .symlink
        default:
            typeCharacter = "."
            category = info.st_mode & 0o111 != 0 ? .executable : .plain
        }

        var text = String(typeCharacter)
        for shift in [6, 3, 0] {
            let bits = (info.st_mode >> mode_t(shift)) & 0o7
            text += bits & 0o4 != 0 ? "r" : "-"
            text += bits & 0o2 != 0 ? "w" : "-"
            text += bits & 0o1 != 0 ? "x" : "-"
        }
        // Folder sizes are meaningless without walking them, so, like exa, show a dash.
        let size = type == S_IFREG ? Self.humanSize(Int64(info.st_size)) : "-"
        text += "  " + String(repeating: " ", count: max(0, 5 - size.count)) + size
        text += "  " + Self.dateString(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
        if type == S_IFLNK, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            text += "  -> " + target
        }
        summary = text
    }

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
        formatter.dateFormat = sameYear ? "d MMM HH:mm" : "d MMM  yyyy"
        return formatter.string(from: date)
    }
}
