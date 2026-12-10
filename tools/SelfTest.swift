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
        defer { Recents.clear() }
        clear()
        check(rows().isEmpty, "with no history, an empty field shows nothing")

        // --- app search and selection
        type("term")
        check(rows().first == "Terminal", "typing 'term' finds Terminal: \(rows())")
        clear()
        type("s")
        check(rows().count == 8, "'s' fills all 8 rows (\(rows().count))")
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
        check(subtitles().last?.hasSuffix("/beta.txt") == true, "a recent file shows where it is")
        try? fm.removeItem(atPath: root + "/beta.txt")
        type("x"); clear()
        check(rows() == ["Calculator"], "a deleted file drops out of recents: \(rows())")
        Recents.clear()
        type("x"); clear()

        type("~")
        check(!rows().isEmpty, "'~' lists the home folder (\(rows().count) rows shown)")
        clear()

        // --- no prefix means relative to home
        type("Docu")
        check(rows().contains("Documents/"), "a bare word also finds home entries: \(rows())")
        clear()
        let relative = BrowseQuery("Projects/be")
        check(relative?.directoryPath == NSHomeDirectory() + "/Projects/" && relative?.filter == "be",
              "'Projects/be' is read as ~/Projects/ filtered by 'be'")
        check(relative?.parent == "" && BrowseQuery("/")?.parent == nil && BrowseQuery("~/a/")?.parent == "~/",
              "going up from a relative folder returns to an empty query")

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
