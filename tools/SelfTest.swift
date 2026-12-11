// Drives the real launcher panel with synthetic key presses and checks what
// ends up in the search field and the results list. Compiled in only by
// `make test` (-D SELFTEST); it is not part of the shipped app.
import AppKit

@MainActor
enum SelfTest {
    private static var failures = 0
    private static var panel: NSWindow!
    private static var field: NSTextField!
    private static var table: NSTableView!

    static func run(_ launcher: LauncherPanelController) {
        // Give the first app scan a moment to land before searching.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            MainActor.assumeIsolated {
                launcher.show()
                guard let panel = NSApp.windows.first(where: { $0 is LauncherPanel }),
                      let content = panel.contentView,
                      let field = find(NSTextField.self, in: content, where: { $0.isEditable }),
                      let table = find(NSTableView.self, in: content, where: { _ in true })
                else {
                    print("FAIL  could not find the launcher's views")
                    exit(1)
                }
                self.panel = panel
                self.field = field
                self.table = table
                runChecks(launcher)
                print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
                exit(failures == 0 ? 0 : 1)
            }
        }
    }

    private static func runChecks(_ launcher: LauncherPanelController) {
        Recents.clear()
        Frecency.clear()
        defer {
            Recents.clear()
            Frecency.clear()
        }
        clear()
        check(rows().isEmpty, "with no history, an empty field shows nothing")

        // --- app search and selection
        type("term")
        check(rows().first == "Terminal", "typing 'term' finds Terminal: \(rows())")
        check(highlighted(row: 0) == "Term", "the matched letters are highlighted: '\(highlighted(row: 0))'")
        clear()
        type("finder")
        check(rows().first == "Finder", "apps outside the Applications folders are found: \(rows().prefix(2))")
        clear()
        type("keychain")
        check(rows().first == "Keychain Access", "including the CoreServices utilities: \(rows().prefix(2))")
        clear()
        type("vsc")
        if rows().first == "Visual Studio Code" {
            check(highlighted(row: 0) == "VSC", "initials are highlighted for an acronym match: '\(highlighted(row: 0))'")
        }
        clear()

        // --- apps opened often come first among equal matches
        type("t")
        let unboosted = rows()
        if let terminal = unboosted.firstIndex(of: "Terminal"), terminal > 0 {
            for _ in 0..<3 { Frecency.record("/System/Applications/Utilities/Terminal.app") }
            launcher.hide()
            launcher.show()
            type("t")
            check(rows().first == "Terminal", "after opening Terminal a few times, 't' puts it first (was row \(terminal)): \(rows().prefix(3))")
            Frecency.clear()
            launcher.hide()
            launcher.show()
        } else {
            print("skip  usage ranking (Terminal is not a lower-ranked match for 't': \(unboosted.prefix(3)))")
        }
        clear()
        type("s")
        check(rows().count == 8, "'s' fills all 8 rows (\(rows().count))")
        check(badges() == (1...8).map { "⌘\($0)" }, "rows are numbered ⌘1 to ⌘8: \(badges())")
        key(.down); key(.down)
        check(table.selectedRow == 2, "Down twice selects row 2 (\(table.selectedRow))")
        key(.up)
        check(table.selectedRow == 1, "Up selects row 1 (\(table.selectedRow))")
        control("n")
        check(table.selectedRow == 2, "Ctrl-N selects row 2 (\(table.selectedRow))")
        control("p")
        check(table.selectedRow == 1, "Ctrl-P selects row 1 (\(table.selectedRow))")
        clear()

        // --- terminal editing keys
        type("visual studio")
        control("w")
        check(text == "visual ", "Ctrl-W deletes a word: '\(text)'")
        control("u")
        check(text == "" && rows().isEmpty, "Ctrl-U clears the line: '\(text)'")
        type("hello")
        control("b"); control("b")
        control("k")
        check(text == "hel", "Ctrl-B Ctrl-B Ctrl-K kills to end: '\(text)'")
        control("a")
        type("x")
        check(text == "x", "Ctrl-A selects all, typing replaces: '\(text)'")
        type("yz")
        control("h")
        check(text == "xy", "Ctrl-H deletes backward: '\(text)'")
        clear()

        // --- file browser, in a scratch folder
        let root = NSTemporaryDirectory() + "beacon-selftest-\(ProcessInfo.processInfo.processIdentifier)"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: root + "/Alpha", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/Alpha/inner.txt", contents: nil)
        fm.createFile(atPath: root + "/beta.txt", contents: nil)
        fm.createFile(atPath: root + "/.hidden", contents: nil)
        fm.createFile(atPath: root + "/aaa-old.txt", contents: nil)
        // Alpha was just written to; make the others clearly older.
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: root + "/beta.txt")
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86400 * 400)], ofItemAtPath: root + "/aaa-old.txt")
        defer { try? fm.removeItem(atPath: root) }

        type(root + "/")
        check(rows() == ["Alpha/", "beta.txt", "aaa-old.txt"], "folder lists newest first, no dot-files: \(rows())")
        check(subtitles()[1].hasSuffix(" · 0") && !subtitles()[1].contains("rw"),
              "file row shows date and size, no permissions: \(subtitles()[1])")
        check(subtitles()[2].range(of: #"^\d+ \w+ \d{4} · 0$"#, options: .regularExpression) != nil,
              "an old file shows its year: \(subtitles()[2])")
        key(.tab)
        check(text == root + "/Alpha/", "Tab enters the selected folder")
        check(rows() == ["inner.txt"], "and lists it: \(rows())")
        key(.left)
        check(text == root + "/", "Left arrow goes up")
        key(.return)
        check(text == root + "/Alpha/", "Return on a folder enters it")
        key(.delete)
        check(text == root + "/", "Backspace after a slash goes up")
        type("be")
        check(rows() == ["beta.txt"], "typing filters the folder: \(rows())")
        key(.right)
        check(text == root + "/beta.txt", "Right arrow completes a file name")
        control("w")
        check(text == root + "/", "Ctrl-W in a path deletes the last segment: '\(text.dropFirst(root.count))'")
        control("u")
        type(root + "/be")
        check(highlighted(row: 0) == "be", "the filter is highlighted in a folder listing: '\(highlighted(row: 0))'")
        send("\u{7F}", plain: "\u{7F}", code: 51, flags: .command)
        check(fm.fileExists(atPath: root + "/beta.txt"),
              "Command-Delete while typing a name does not trash the first match")
        control("u")
        type(root + "/")
        command("1")
        check(text == root + "/Alpha/", "Command-1 opens the first row (here: enters the folder)")
        control("u")
        type(root + "/.")
        check(rows().first == ".hidden", "a leading dot shows dot-files: \(rows())")
        clear()

        // --- Quick Look (shown without taking keyboard focus)
        type(root + "/")
        key(.space)
        check(previewVisible, "Space after a slash opens Quick Look")
        check(panel.isKeyWindow && text == root + "/", "the launcher keeps focus and the space is not typed")
        key(.escape)
        check(!previewVisible && launcher.isVisible, "Escape closes the preview but not the launcher")
        command("y")
        check(previewVisible, "Command-Y opens Quick Look")
        key(.down)
        check(previewVisible && table.selectedRow == 1, "arrow keys still move the selection under the preview")
        command("y")
        check(!previewVisible, "Command-Y closes it again")
        type("be")
        key(.space)
        check(text == root + "/be " && !previewVisible, "Space while typing a name is just a space")
        clear()

        // --- recent items
        Recents.record(root + "/beta.txt")
        Recents.record("/System/Applications/Calculator.app")
        type("x"); clear()
        check(rows() == ["Calculator", "beta.txt"], "an empty field lists recent items, newest first: \(rows())")
        check(subtitles().last?.hasSuffix((root as NSString).lastPathComponent) == true, "a recent file shows which folder it is in: \(subtitles().last ?? "nil")")
        try? fm.removeItem(atPath: root + "/beta.txt")
        type("x"); clear()
        check(rows() == ["Calculator"], "a deleted file drops out of recents: \(rows())")
        Recents.clear()
        Recents.record(root + "/Alpha")
        type("x"); clear()
        check(rows() == ["Alpha/"], "a recent folder keeps folder kind: \(rows())")
        Recents.record("/System/Applications/Calculator.app")
        let localizedApps = ContiguousArray([
            AppItem(name: "Rechner", bundlePath: "/System/Applications/Calculator.app", lastModified: .distantPast)
        ])
        check(Recents.items(apps: localizedApps).first?.name == "Rechner",
              "recent apps preserve their indexed localized title")
        Recents.clear()
        type("x"); clear()

        // --- acronym transitions, diacritics and symlinked folders
        var testMatcher = FuzzyMatcher()
        let acronymApps = ContiguousArray([
            AppItem(name: "PDFKit", bundlePath: "/tmp/PDFKit.app", lastModified: .distantPast)
        ])
        check(testMatcher.search("pk", in: acronymApps).first?.name == "PDFKit",
              "'pk' matches acronym transition in PDFKit")
        check(testMatcher.search("kit", in: acronymApps).first?.name == "PDFKit",
              "'kit' matches word start after uppercase acronym in PDFKit")
        fm.createFile(atPath: root + "/PDFKit.swift", contents: nil)
        fm.createFile(atPath: root + "/Café.txt", contents: nil)
        try? fm.createSymbolicLink(atPath: root + "/LinkDir", withDestinationPath: "Alpha")
        launcher.hide(); launcher.show()
        type(root + "/pk")
        check(rows().first == "PDFKit.swift" && highlighted(row: 0) == "PK",
              "acronym transition highlights 'PK' in PDFKit.swift: \(rows()) '\(highlighted(row: 0))'")
        clear()
        type(root + "/kit")
        check(rows().first == "PDFKit.swift" && highlighted(row: 0) == "Kit",
              "'kit' matches and highlights 'Kit' in PDFKit.swift: \(rows()) '\(highlighted(row: 0))'")
        clear()
        type(root + "/cafe")
        check(rows().first == "Café.txt" && highlighted(row: 0) == "Café",
              "'cafe' matches diacritic filename 'Café.txt' and highlights 'Café': \(rows()) '\(highlighted(row: 0))'")
        clear()
        type(root + "/LinkDir")
        check(rows() == ["LinkDir/"] && subtitles().first?.contains("→ Alpha") == true,
              "symlink to folder lists as folder while still showing its target: \(rows()) \(subtitles())")
        key(.tab)
        check(text == root + "/LinkDir/" && rows() == ["inner.txt"],
              "Tab steps into a symlinked folder and lists its contents: '\(text)' \(rows())")
        key(.left)
        type("LinkDir")
        key(.return)
        check(text == root + "/LinkDir/" && rows() == ["inner.txt"],
              "Return steps into a symlinked folder: '\(text)' \(rows())")
        clear()

        type("~")
        check(!rows().isEmpty, "'~' lists the home folder (\(rows().count) rows shown)")
        check(subtitles().first?.hasPrefix("~/ · ") == false,
              "explicit folder browse does not prefix '~/ · ': \(subtitles().first ?? "")")
        clear()

        // --- no prefix means relative to home
        type("Docu")
        check(rows().contains("Documents/"), "a bare word also finds home entries: \(rows())")
        if let docRow = rows().firstIndex(of: "Documents/") {
            check(subtitles()[docRow].hasPrefix("~/ · "),
                  "direct ~/ item in bare-word search prefixes subtitle with '~/ · ': \(subtitles()[docRow])")
        }
        clear()
        let relative = BrowseQuery("Projects/be")
        check(relative?.directoryPath == NSHomeDirectory() + "/Projects/" && relative?.filter == "be",
              "'Projects/be' is read as ~/Projects/ filtered by 'be'")
        check(relative?.parent == "" && BrowseQuery("/")?.parent == nil && BrowseQuery("~/a/")?.parent == "~/",
              "going up from a relative folder returns to an empty query")

        // --- file search (the index is still being built when this starts, and
        // the new file is picked up through FSEvents once that finishes)
        let needleFolder = NSHomeDirectory() + "/beacon-selftest-\(ProcessInfo.processInfo.processIdentifier)"
        let needle = "beaconneedle\(ProcessInfo.processInfo.processIdentifier).txt"
        try? fm.createDirectory(atPath: needleFolder + "/deeper", withIntermediateDirectories: true)
        fm.createFile(atPath: needleFolder + "/deeper/" + needle, contents: Data("x".utf8))
        defer { try? fm.removeItem(atPath: needleFolder) }
        var found = false
        for _ in 0..<40 where !found {
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            clear(); type("beaconneedle")
            RunLoop.current.run(until: Date().addingTimeInterval(0.7))
            found = rows().contains(needle)
        }
        check(found, "a bare word finds a file two folders down in the home folder")
        if let row = rows().firstIndex(of: needle) {
            check(subtitles()[row].hasSuffix("/deeper"), "and says which folder it is in: \(subtitles()[row].suffix(30))")
            for _ in 0..<row { key(.down) }
            key(.tab)
            check(text.hasSuffix("/deeper/" + needle) && text.hasPrefix("~/"), "Tab on a search match fills in its full path")
        }
        clear()

        // --- package fast-path & hidden dot-directories in FileBrowser
        try? fm.createDirectory(atPath: root + "/.git", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/Sample.app", withIntermediateDirectories: true)
        launcher.hide(); launcher.show()
        type(root + "/.g")
        check(rows() == [".git/"], "hidden dot-directory with no extension stays browsable as a folder: \(rows())")
        clear()
        type(root + "/Sample")
        check(rows() == ["Sample.app"], "bundle extension fast-path treats .app directory as a single item: \(rows())")
        clear()
        try? fm.removeItem(atPath: root + "/.git")
        try? fm.removeItem(atPath: root + "/Sample.app")

        // --- FileIndex v4 relative-path cache round-trip, ranking & parallel Top-20
        func searchIndex(
            _ index: FileIndex, _ query: String, boosts: [String: Int] = [:]
        ) -> (items: [AppItem], stats: [String: FileStat]) {
            nonisolated(unsafe) var captured: ([AppItem], [String: FileStat]) = ([], [:])
            let done = DispatchSemaphore(value: 0)
            index.search(query, boosts: boosts) { items, stats in
                captured = (items, stats)
                done.signal()
            }
            _ = done.wait(timeout: .now() + 5)
            return captured
        }

        let indexRoot = root + "/fileindex"
        let cacheURL = URL(fileURLWithPath: root + "/fileindex.cache")
        try? fm.createDirectory(atPath: indexRoot + "/sub/deep", withIntermediateDirectories: true)
        fm.createFile(atPath: indexRoot + "/report.txt", contents: Data("abc".utf8))
        fm.createFile(atPath: indexRoot + "/report.txt.bak", contents: Data("abc".utf8))
        fm.createFile(atPath: indexRoot + "/report-draft.txt", contents: Data("abc".utf8))
        fm.createFile(atPath: indexRoot + "/report-summary.txt", contents: Data("abc".utf8))
        fm.createFile(atPath: indexRoot + "/sub/meeting-notes.txt", contents: Data("abc".utf8))
        fm.createFile(atPath: indexRoot + "/sub/deep/report-draft.txt", contents: Data("abc".utf8))

        let firstIndex = FileIndex(root: indexRoot, excluded: [], cacheURL: cacheURL)
        let firstReady = DispatchSemaphore(value: 0)
        firstIndex.start { firstReady.signal() }
        check(firstReady.wait(timeout: .now() + 5) == .success, "temporary FileIndex finishes initial scan")
        firstIndex.stop()

        let cacheData = (try? Data(contentsOf: cacheURL)) ?? Data()
        check(
            cacheData.range(of: Data("4|".utf8)) != nil
                && cacheData.range(of: Data((indexRoot + "/sub").utf8)) == nil,
            "saved FileIndex uses v4 signature and stores folder paths relative to root (\(cacheData.count) bytes)"
        )

        let secondIndex = FileIndex(root: indexRoot, excluded: [], cacheURL: cacheURL)
        let secondReady = DispatchSemaphore(value: 0)
        secondIndex.start { secondReady.signal() }
        check(
            secondReady.wait(timeout: .now() + 5) == .success && secondIndex.loadedFromCache,
            "second FileIndex round-trips from the v4 relative-path cache"
        )

        let multiWord = searchIndex(secondIndex, "notes meeting")
        check(
            multiWord.items.map(\.name) == ["meeting-notes.txt"]
                && multiWord.stats[indexRoot + "/sub/meeting-notes.txt"] != nil,
            "multi-word search finds out-of-order words and pre-computes FileStat: \(multiWord.items.map(\.name))"
        )

        let unboostedReport = searchIndex(secondIndex, "report")
        check(
            unboostedReport.items.map(\.bundlePath) == [
                indexRoot + "/report.txt",
                indexRoot + "/report.txt.bak",
                indexRoot + "/report-draft.txt",
                indexRoot + "/sub/deep/report-draft.txt",
                indexRoot + "/report-summary.txt",
            ],
            "unboosted ranking orders by length and breaks ties by folder depth: \(unboostedReport.items.map(\.bundlePath))"
        )

        let boostedReport = searchIndex(
            secondIndex, "report", boosts: [indexRoot + "/report-summary.txt": 400]
        )
        check(
            boostedReport.items.first?.bundlePath == indexRoot + "/report-summary.txt",
            "frecency boost reorders equal-tier FileSearch matches: \(boostedReport.items.map(\.name))"
        )

        let exactVsBoost = searchIndex(
            secondIndex, "report.txt", boosts: [indexRoot + "/report.txt.bak": 900]
        )
        check(
            exactVsBoost.items.first?.bundlePath == indexRoot + "/report.txt",
            "exact filename match still outranks a maximally boosted prefix match: \(exactVsBoost.items.map(\.name))"
        )
        secondIndex.stop()
        try? fm.removeItem(atPath: indexRoot)
        try? fm.removeItem(at: cacheURL)

        // Parallel (> 4,000 folders) Top-20 + >= 7,000 tier cutoff check
        var syntheticFolders: [(relativePath: String, entries: [(name: String, isFolder: Bool)])] = []
        syntheticFolders.reserveCapacity(4_500)
        for i in 0..<4_500 {
            var entries: [(name: String, isFolder: Bool)] = [
                ("zz_target_substring_\(i).txt", false),
                ("t_r_g_t_\(i).txt", false),
            ]
            if i % 180 == 0 {
                let rank = i / 180   // 25 prefix hits (0...24) spread across chunks
                entries.append((String(format: "target-%02d-extra-%02d.txt", rank, rank), false))
            }
            syntheticFolders.append(("dir\(i)", entries))
        }
        let parallelIndex = FileIndex.makeForTesting(root: "/tmp/beacon-synthetic", folders: syntheticFolders)
        let parallelHits = searchIndex(
            parallelIndex, "target",
            boosts: ["/tmp/beacon-synthetic/dir4320/target-24-extra-24.txt": 300]
        )
        check(
            parallelHits.items.count == 20
                && parallelHits.items.first?.name == "target-24-extra-24.txt"
                && parallelHits.items.allSatisfy({ $0.name.hasPrefix("target-") }),
            "parallel >4,000-folder Top-20 search merges boosted prefix hits and cuts off low-tier decoys: \(parallelHits.items.prefix(3).map(\.name))"
        )

        // --- sums
        let sums: [(String, String?)] = [
            ("1920*1080", "2073600"), ("0xff << 4", "4080"), ("4096 / 64", "64"), ("2^10", "1024"),
            ("1.5gb / 4kb", "393216"), ("7/2", "3.5"), ("(1+2)*3", "9"), ("-2^2", "-4"), ("10 % 3", "1"),
            ("0b101 | 0b010", "7"), ("4gb", "4294967296"), ("42", nil), ("term", nil), ("1/0", nil),
            ("3 +", nil), ("2024", nil),
        ]
        for (sum, expected) in sums {
            let answer = Calculator.evaluate(sum)?.text
            check(answer == expected, "'\(sum)' gives \(expected ?? "no answer") (\(answer ?? "no answer"))")
        }
        type("1920*1080")
        check(rows().first == "= 2073600", "a sum shows its answer as the first row: \(rows())")
        check(subtitles().first?.hasPrefix("2,073,600 · 0x1FA400") == true, "with grouped and hex forms: \(subtitles().first ?? "")")
        clear()

        // --- commands (nothing is actually quit, closed, locked or put to sleep here)
        type("forcequit")
        check(!rows().isEmpty && subtitles().allSatisfy { $0.hasPrefix("Force quit") },
              "'forcequit' lists running apps and warns about unsaved changes")
        clear()
        for (verb, row) in [("lock", "Lock Screen"), ("sleep", "Sleep"), ("emptytrash", "Empty Trash"), ("dark", "Toggle Dark Mode")] {
            type(verb)
            check(rows() == [row], "'\(verb)' offers a single row: \(rows())")
            clear()
        }
        type("eject")
        check(subtitles().allSatisfy { $0.hasPrefix("Eject /Volumes/") }, "'eject' lists only mounted volumes (\(rows().count) found)")
        clear()
        type("quit")
        let running = rows()
        check(!running.isEmpty && !running.contains("Finder"), "'quit' lists running apps, without Finder (\(running.count) found)")
        check(subtitles().first == "Quit application", "each row says what Return will do")
        if let first = running.first {
            type(" " + first.prefix(3).lowercased())
            check(rows().contains(first) && rows().count <= running.count, "typing after 'quit' narrows the list")
        }
        clear()
        type("quitter")
        check(!subtitles().contains("Quit application"), "'quitter' is an ordinary search, not a command")
        clear()
        type("close")
        wait(1.5)   // windows are gathered in the background
        // Which of the two it shows depends on whether this process has been
        // granted Accessibility access (it inherits the terminal's).
        if AXIsProcessTrusted() {
            check(!rows().isEmpty && subtitles().allSatisfy { $0.hasSuffix("close window") },
                  "'close' lists open windows (\(rows().count) found), each labelled with its app")
        } else {
            check(rows() == ["Allow Accessibility access to list windows"],
                  "without Accessibility access, 'close' explains what is needed")
        }
        clear()

        // --- shortcut hints
        Preferences.showHints = true
        defer { UserDefaults.standard.removeObject(forKey: "showHints") }
        launcher.hide(); launcher.show()
        type("term")
        check(hint == nil, "no hint line while typing")
        RunLoop.current.run(until: Date().addingTimeInterval(3.3))
        check(hint?.contains("↩ Open") == true && hint?.contains("⌘O Actions") == true,
              "after 3 idle seconds the hint line lists keys for the selected app: \(hint ?? "none")")
        clear(); type(root + "/")
        check(hint?.contains("Enter") == true, "the hint follows the selection (folder): \(hint ?? "none")")
        launcher.hide(); launcher.show()
        check(hint == nil, "reopening starts without the hint")
        Preferences.showHints = false
        RunLoop.current.run(until: Date().addingTimeInterval(3.3))
        check(hint == nil, "with hints switched off it never appears")
        Preferences.showHints = true

        let icon = find(HoverImageView.self, in: panel.contentView!, where: { _ in true })
        icon?.onHover?(true)
        check(panel.childWindows?.contains { $0.isVisible } == true, "hovering the keyboard icon shows the shortcut sheet")
        check(panel.isKeyWindow, "the sheet does not take keyboard focus")
        icon?.onHover?(false)
        check(panel.childWindows?.contains { $0.isVisible } != true, "leaving the icon hides it")
        clear()

        // --- status messages, mode icon, running dot, query history & screen setting
        let emptyDir = root + "/EmptyDir"
        try? fm.createDirectory(atPath: emptyDir, withIntermediateDirectories: true)
        type(emptyDir + "/")
        check(rows().isEmpty && status == "Empty folder",
              "empty existing folder reports 'Empty folder' status: '\(status)'")
        let searchIconView = find(NSImageView.self, in: panel.contentView!) { $0.identifier?.rawValue == "searchIcon" }
        check(searchIconView?.contentTintColor == Preferences.theme.colors.folder,
              "folder browse mode tints the search icon with folder colour")
        type("zzz")
        check(rows().isEmpty && status == "No matches",
              "unmatched filter inside folder reports 'No matches': '\(status)'")
        clear()
        type(root + "/DoesNotExist/")
        check(rows().isEmpty && status == "No matches",
              "missing folder reports 'No matches': '\(status)'")
        clear()
        type("zzzzbeaconnomatch99999")
        check(rows().isEmpty && status.hasSuffix("No matches"),
              "bare-word query with 0 rows reports 'No matches': '\(status)'")
        check(searchIconView?.contentTintColor == Preferences.theme.colors.secondaryText,
              "default search mode restores secondaryText tint on the search icon")
        clear()

        type("finder")
        check(hasRunningDot(row: 0), "running app (Finder) displays the running indicator dot")
        clear()
        type("1920*1080")
        check(!hasRunningDot(row: 0), "non-app rows hide the running indicator dot")
        clear()

        type("history-first")
        key(.escape)
        launcher.show()
        type("history-second")
        key(.escape)
        launcher.show()
        type("draft")
        option(.up)
        check(text == "history-second", "Option-Up recalls the most recent query: '\(text)'")
        option(.up)
        check(text == "history-first", "second Option-Up steps further back in history: '\(text)'")
        option(.down)
        check(text == "history-second", "Option-Down steps forward in history: '\(text)'")
        option(.down)
        check(text == "draft", "Option-Down past newest history restores the draft: '\(text)'")
        clear()

        let savedScreen = UserDefaults.standard.string(forKey: "launcherScreen")
        defer {
            if let savedScreen {
                UserDefaults.standard.set(savedScreen, forKey: "launcherScreen")
            } else {
                UserDefaults.standard.removeObject(forKey: "launcherScreen")
            }
        }
        for mode in LauncherScreen.allCases {
            Preferences.launcherScreen = mode
            launcher.hide(); launcher.show()
            check(Preferences.launcherScreen == mode && launcher.isVisible,
                  "launcher opens cleanly under '\(mode.title)' placement")
        }

        // --- Phase 4: calculator upgrades, URLs/bangs, system panes, new commands & clipboard history
        let phase4Sums: [(String, String?)] = [
            ("1_000_000", "1000000"), ("0xFF_00", "65280"), ("1_000_000 + 250_000", "1250000"),
            ("1__000", nil), ("100_", nil),
            ("50%", "0.5"), ("200 * 15%", "30"), ("15% of 200", "30"),
            ("100 + 20%", "120"), ("100 - 20%", "80"), ("50% + 25%", "0.75"), ("10%3", "1"),
            ("212f to c", "100 °C"), ("0c to f", "32 °F"), ("-40 f to c", "-40 °C"),
            ("10km to mi", "6.21 mi"), ("10 mi in km", "16.09 km"),
            ("100lb to kg", "45.36 kg"), ("70 kg -> lb", "154.32 lb"),
        ]
        for (expr, expected) in phase4Sums {
            let answer = Calculator.evaluate(expr)?.text
            check(answer == expected, "calculator '\(expr)' gives \(expected ?? "nil") (\(answer ?? "nil"))")
        }
        let byteCalc = Calculator.evaluate("512mb - 128mb")
        check(byteCalc?.text == "402653184" && byteCalc?.detail.contains("384 MiB") == true,
              "size-unit expression includes human MiB formatting: '\(byteCalc?.detail ?? "nil")'")
        let ratioCalc = Calculator.evaluate("1.5gb / 4kb")
        check(ratioCalc?.text == "393216" && ratioCalc?.detail.contains("KiB") != true,
              "dimensionless size ratio omits byte unit suffix: '\(ratioCalc?.detail ?? "nil")'")

        // System Settings deep links
        for (query, expectedPane) in [
            ("wifi", "Wi-Fi"), ("bluetooth", "Bluetooth"), ("login items", "Login Items"), ("privacy", "Privacy & Security"),
        ] {
            type(query)
            let names = rows()
            let subs = subtitles()
            let idx = names.firstIndex(of: expectedPane)
            check(idx != nil && idx.map({ subs[$0] == "System Settings" }) == true,
                  "System Settings pane '\(expectedPane)' matches '\(query)': \(names)")
            clear()
        }

        // URLs and web search bangs
        check(WebQuery("g") == nil && WebQuery("g ") == nil, "bare 'g' is not treated as a web bang")
        check(WebQuery("https://example.com")?.url.absoluteString == "https://example.com",
              "WebQuery parses https URL")
        check(WebQuery("localhost:3000/api")?.url.absoluteString == "http://localhost:3000/api",
              "WebQuery parses localhost:<port> shorthand")
        check(WebQuery("g swift concurrency")?.url.absoluteString == "https://www.google.com/search?q=swift%20concurrency",
              "WebQuery builds Google bang URL")
        check(WebQuery("ddg macos")?.url.absoluteString == "https://duckduckgo.com/?q=macos",
              "WebQuery builds DuckDuckGo bang URL")
        check(WebQuery("gh beacon")?.url.absoluteString == "https://github.com/search?q=beacon",
              "WebQuery builds GitHub bang URL")

        type("https://example.com")
        check(rows() == ["https://example.com"] && subtitles().first == "Open URL in default browser",
              "typing an https URL shows a browser row instead of browsing folders: \(rows())")
        clear()
        type("localhost:3000")
        check(rows() == ["localhost:3000"] && subtitles().first?.contains("http://localhost:3000") == true,
              "typing localhost:3000 shows a browser row: \(rows())")
        clear()
        type("gh swift")
        check(rows() == ["Search GitHub for \"swift\""] && subtitles().first?.hasPrefix("github.com") == true,
              "typing 'gh swift' shows a GitHub search row: \(rows())")
        clear()

        // Extra commands: focus/win, screensaver, caffeinate, trash, uuid, ip
        for verb in ["focus", "win"] {
            type(verb)
            wait(1.0)
            if AXIsProcessTrusted() {
                check(!rows().isEmpty && subtitles().allSatisfy { $0.hasSuffix("switch to window") },
                      "'\(verb)' lists open windows to switch to (\(rows().count) found)")
            } else {
                check(rows() == ["Allow Accessibility access to list windows"],
                      "without Accessibility access, '\(verb)' explains what is needed")
            }
            clear()
        }

        type("screensaver")
        check(rows() == ["Start Screen Saver"], "'screensaver' offers Start Screen Saver row: \(rows())")
        clear()

        type("caffeinate")
        check(rows() == ["Keep Mac Awake"], "'caffeinate' starts ready to enable: \(rows())")
        key(.return)
        launcher.show()
        type("caffeinate")
        check(rows() == ["Allow Mac to Sleep"], "after enabling, 'caffeinate' offers to disable: \(rows())")
        key(.return)   // release assertion cleanly
        launcher.show()

        type("trash")
        check(rows() == ["Trash"], "'trash' offers Trash row: \(rows())")
        key(.return)
        check(launcher.isVisible && text == "~/.Trash/", "'trash' switches the query to '~/.Trash/': '\(text)'")
        clear()

        type("uuid")
        let generatedUUID = rows().first ?? ""
        check(UUID(uuidString: generatedUUID) != nil, "'uuid' displays a valid UUIDv4: '\(generatedUUID)'")
        key(.return)
        check(NSPasteboard.general.string(forType: .string) == generatedUUID,
              "'uuid' Return copies the generated UUID to the clipboard")
        launcher.show()

        type("ip")
        check(!rows().isEmpty && subtitles().first?.contains("Return copies it") == true,
              "'ip' lists local IP address(es): \(rows())")
        clear()

        // In-memory clipboard history (`clip` / `clip <filter>`, confidential ignore, Quick Look)
        let clipboard = launcher.clipboardHistory
        clipboard.clear()
        let pb = NSPasteboard.general
        func putText(_ value: String, extraType: NSPasteboard.PasteboardType? = nil) {
            pb.clearContents()
            pb.setString(value, forType: .string)
            if let extraType { pb.setData(Data(), forType: extraType) }
            clipboard.pollNow()
        }
        putText("beacon-clip-alpha")
        putText("beacon-clip-secret", extraType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        putText("beacon-clip-transient", extraType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        putText("beacon-clip-beta")
        pb.clearContents()
        pb.writeObjects([URL(fileURLWithPath: root + "/doc.txt") as NSURL])
        clipboard.pollNow()

        type("clip")
        let clipRows = rows()
        check(clipRows.contains("doc.txt") && clipRows.contains("beacon-clip-beta") && clipRows.contains("beacon-clip-alpha"),
              "'clip' lists recent file and text entries: \(clipRows)")
        check(!clipRows.contains("beacon-clip-secret") && !clipRows.contains("beacon-clip-transient"),
              "'clip' ignores concealed and transient pasteboard items")

        type(" alpha")
        check(rows() == ["beacon-clip-alpha"], "'clip alpha' filters clipboard history: \(rows())")
        command("y")
        check(previewVisible, "Command-Y opens Quick Look preview for text clipboard entries")
        command("y")
        check(!previewVisible, "Command-Y again closes the clipboard Quick Look preview")
        key(.return)
        check(!launcher.isVisible && pb.string(forType: .string) == "beacon-clip-alpha",
              "Return on a 'clip' row copies it back to the clipboard and hides Beacon")
        launcher.show()

        // Settings theme switching (regression check for NSTableView reload recursion)
        let savedTheme = Preferences.theme
        defer {
            Preferences.theme = savedTheme
            launcher.applyTheme()
        }
        let settingsController = SettingsWindowController()
        settingsController.onThemeChange = { launcher.applyTheme() }
        settingsController.show(doubleTapActive: false, pane: "Appearance")
        if let settingsWindow = NSApp.windows.first(where: { $0.title == "Beacon Settings" }),
           let content = settingsWindow.contentView,
           let themeTable = find(NSTableView.self, in: content, where: { $0.numberOfRows == Theme.allCases.count }),
           let nordIndex = Theme.allCases.firstIndex(of: .nord) {
            themeTable.selectRowIndexes(IndexSet(integer: nordIndex), byExtendingSelection: false)
            check(Preferences.theme == .nord && themeTable.selectedRow == nordIndex,
                  "selecting Nord in Settings applies and retains Nord without recursion")
            let freshSettings = SettingsWindowController()
            _ = freshSettings
            check(Preferences.theme == .nord,
                  "constructing SettingsWindowController preserves saved non-system theme")
            settingsWindow.close()
        } else {
            check(false, "located Appearance theme table in Beacon Settings")
        }
        launcher.show()

        // --- AI query, endpoint normalization, markdown & settings pane
        let savedEndpoint = Preferences.llmEndpoint
        let savedModel = Preferences.llmModel
        LLMKeychain.useTestOverride = true
        LLMKeychain.testOverrideKey = "test-secret"
        defer {
            Preferences.llmEndpoint = savedEndpoint
            Preferences.llmModel = savedModel
            LLMKeychain.testOverrideKey = nil
            LLMKeychain.useTestOverride = false
        }

        check(AIQuery("airdrop") == nil, "'airdrop' is not treated as an 'ai' command")
        check(AIQuery("ai")?.prompt == "", "bare 'ai' parses with an empty prompt")
        check(AIQuery("ai check disk space")?.prompt == "check disk space", "'ai <prompt>' extracts the prompt")
        check(
            LLMClient.normalizeEndpoint("wallfacer.local:9931/v1/") == "http://wallfacer.local:9931",
            "normalizeEndpoint adds http:// and strips trailing /v1/"
        )
        check(
            LLMClient.normalizeEndpoint("http://wallfacer.local:9931/v1/chat/completions") == "http://wallfacer.local:9931",
            "normalizeEndpoint strips /v1/chat/completions"
        )
        let resolvedClip = AIQuery("ai explain @clip")?.resolvedPrompt(clipboardText: "systemctl --failed") ?? ""
        check(resolvedClip.contains("systemctl --failed") && !resolvedClip.contains("@clip"),
              "@clip expands clipboard text into a fenced block: '\(resolvedClip)'")
        check(
            ChatSession.lastFencedCodeBlock(in: "```bash\ndf -h\n```\n\nHuman-readable sizes.") == "df -h",
            "lastFencedCodeBlock extracts the command without fence markers"
        )
        let renderedMD = ChatMarkdown.render("Run `df -h`:\n```bash\ndf -h\n```", colors: Theme.nord.colors)
        check(renderedMD.string.contains("df -h"), "ChatMarkdown renders inline and fenced code blocks")

        Preferences.llmEndpoint = ""
        Preferences.llmModel = ""
        clear()
        type("ai")
        check(rows() == ["Configure Local LLM…"], "unconfigured 'ai' offers AI Settings setup: \(rows())")

        Preferences.llmEndpoint = "wallfacer.local:9931"
        clear()
        type("ai how do I check disk space?")
        check(rows().first == "Ask AI: \"how do I check disk space?\"",
              "configured 'ai <question>' shows Ask AI row first: \(rows())")
        check(subtitles().first?.contains("wallfacer.local:9931") == true,
              "Ask AI subtitle shows normalized server host: \(subtitles())")
        clear()

        // File, log, binary, and folder attachments + Command-I shortcut
        let aiDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("beacon-ai-attach-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: aiDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: aiDir) }

        let scriptFile = aiDir.appendingPathComponent("deploy.sh")
        try? "#!/bin/sh\necho hello\n".write(to: scriptFile, atomically: true, encoding: .utf8)
        let scriptAttach = AIFileAttachment.fromPath(scriptFile.path)
        check(scriptAttach?.displayName == "deploy.sh" && scriptAttach?.wireContext.contains("echo hello") == true,
              "AIFileAttachment embeds small script contents in a fenced block")

        let bigLogFile = aiDir.appendingPathComponent("crash.log")
        let logBody = "BOOT_START\n" + String(repeating: "info: normal tick\n", count: 900) + "FATAL_TAIL_MARKER\n"
        try? logBody.write(to: bigLogFile, atomically: true, encoding: .utf8)
        let logAttach = AIFileAttachment.fromPath(bigLogFile.path)
        check(
            logAttach?.wireContext.contains("BOOT_START") == true
                && logAttach?.wireContext.contains("FATAL_TAIL_MARKER") == true
                && (logAttach?.wireContext.count ?? 99_999) < 9_500,
            "AIFileAttachment keeps head + tail of large .log files within 4K-context budget"
        )

        let binFile = aiDir.appendingPathComponent("blob.bin")
        try? Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: binFile)
        let binAttach = AIFileAttachment.fromPath(binFile.path)
        check(binAttach?.badge.contains("(metadata)") == true && binAttach?.wireContext.contains("binary contents not embedded") == true,
              "AIFileAttachment detects binary files and sends metadata only")

        let dirAttach = AIFileAttachment.fromPath(aiDir.path)
        check(dirAttach?.isDirectory == true && dirAttach?.wireContext.contains("deploy.sh") == true,
              "AIFileAttachment summarizes directory entries")

        type(aiDir.path + "/deploy.sh")
        check(rows().first == "deploy.sh", "browsing to deploy.sh selects it: \(rows())")
        command("i")
        let openedChat = ChatWindow.openWindows.last
        check(!launcher.isVisible && openedChat?.pendingAttachment?.displayName == "deploy.sh",
              "Command-I on a file hides Beacon and opens ChatWindow with that file attached")
        openedChat?.close()
        launcher.show()
        clear()

        settingsController.show(doubleTapActive: false, pane: "AI")
        if let settingsWindow = NSApp.windows.first(where: { $0.title == "Beacon Settings" }),
           let content = settingsWindow.contentView {
            let endpointField = find(NSTextField.self, in: content) {
                $0.placeholderString == "http://wallfacer.local:9931" && !$0.isHiddenOrHasHiddenAncestor
            }
            check(endpointField != nil, "Settings --settings AI opens the AI pane with Server URL field visible")
            settingsWindow.close()
        } else {
            check(false, "opened Beacon Settings on the AI pane")
        }
        launcher.show()

        // --- dismissing
        type("abc")
        key(.escape)
        check(!launcher.isVisible, "Escape hides the panel")
        check(text == "", "and clears the query")
        launcher.show()
        control("c")
        check(!launcher.isVisible, "Ctrl-C hides the panel")
    }

    // MARK: Helpers

    private enum Key {
        case up, down, left, right, tab, `return`, delete, escape, space

        var code: UInt16 {
            switch self {
            case .up: 126
            case .down: 125
            case .left: 123
            case .right: 124
            case .tab: 48
            case .return: 36
            case .delete: 51
            case .escape: 53
            case .space: 49
            }
        }

        var characters: String {
            switch self {
            case .up: "\u{F700}"
            case .down: "\u{F701}"
            case .left: "\u{F702}"
            case .right: "\u{F703}"
            case .tab: "\t"
            case .return: "\r"
            case .delete: "\u{7F}"
            case .escape: "\u{1B}"
            case .space: " "
            }
        }

        var isArrow: Bool { code >= 123 && code <= 126 }
    }

    private static var text: String { field.stringValue }

    /// The hint line's text, or nil when it is not showing.
    private static var hint: String? {
        let labels = panel.contentView?.subviews.compactMap { $0 as? NSTextField } ?? []
        return labels.first { $0.identifier?.rawValue == "hint" && !$0.isHidden && !$0.stringValue.isEmpty }?.stringValue
    }

    /// The note beside the search field ("23 items", "Indexing files…").
    private static var status: String {
        let labels = panel.contentView?.subviews.compactMap { $0 as? NSTextField } ?? []
        return labels.first { $0.identifier?.rawValue == "status" }?.stringValue ?? ""
    }

    /// The Command-number badge on each row.
    private static func badges() -> [String] {
        (0..<table.numberOfRows).compactMap { row in
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
            let labels = cell?.subviews.compactMap { $0 as? NSTextField } ?? []
            return labels.count > 2 ? labels[2].stringValue : nil
        }
    }

    /// The part of a row's name drawn in the heavier "this matched" weight.
    private static func highlighted(row: Int) -> String {
        guard let title = (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?
            .textField?.attributedStringValue else { return "" }
        var matched = ""
        title.enumerateAttribute(.font, in: NSRange(location: 0, length: title.length)) { value, range, _ in
            if let font = value as? NSFont, font == NSFont.systemFont(ofSize: 15, weight: .heavy) {
                matched += title.attributedSubstring(from: range).string
            }
        }
        return matched
    }

    private static func wait(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func rows() -> [String] {
        (0..<table.numberOfRows).compactMap { row in
            (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
        }
    }

    private static func subtitles() -> [String] {
        (0..<table.numberOfRows).compactMap { row in
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
            let labels = cell?.subviews.compactMap { $0 as? NSTextField } ?? []
            return labels.count > 1 ? labels[1].stringValue : nil
        }
    }

    private static func send(_ characters: String, plain: String, code: UInt16, flags: NSEvent.ModifierFlags) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: plain,
            isARepeat: false, keyCode: code
        ) else { return }
        panel.sendEvent(event)
    }

    private static func type(_ string: String) {
        for character in string { send(String(character), plain: String(character), code: 0, flags: []) }
    }

    private static func key(_ key: Key) {
        send(key.characters, plain: key.characters, code: key.code,
             flags: key.isArrow ? [.function, .numericPad] : [])
    }

    private static func hasRunningDot(row: Int) -> Bool {
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let dot = find(NSBox.self, in: cell, where: { $0.identifier?.rawValue == "runningDot" })
        else { return false }
        return !dot.isHidden
    }

    private static func option(_ key: Key) {
        send(key.characters, plain: key.characters, code: key.code,
             flags: key.isArrow ? [.option, .function, .numericPad] : .option)
    }

    private static func control(_ letter: Character) {
        // With Control held, `characters` is the control code (Ctrl-A = 0x01).
        let code = UnicodeScalar(letter.asciiValue! - 96)
        send(String(Character(code)), plain: String(letter), code: 0, flags: .control)
    }

    private static func command(_ letter: Character) {
        send(String(letter), plain: String(letter), code: 0, flags: .command)
    }

    /// The preview animates open and shut, so give it a moment to settle.
    private static var previewVisible: Bool {
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        return NSApp.windows.contains { $0.className.contains("QLPreviewPanel") && $0.isVisible }
    }

    private static func clear() {
        control("u")
        control("k")
    }

    private static func check(_ passed: Bool, _ what: String) {
        print(passed ? "ok   " : "FAIL ", what)
        if !passed { failures += 1 }
    }

    private static func find<V: NSView>(_ type: V.Type, in view: NSView, where matches: (V) -> Bool) -> V? {
        if let view = view as? V, matches(view) { return view }
        for subview in view.subviews {
            if let found = find(type, in: subview, where: matches) { return found }
        }
        return nil
    }
}
