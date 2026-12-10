import AppKit
import ApplicationServices

/// A query that is a command rather than a search:
///
///     "quit"  / "quit saf"    -> running apps, Return quits one
///     "forcequit"             -> the same list, Return force-quits
///     "close" / "close inbox" -> open windows, Return closes one
///     "eject"                 -> external disks and disk images
///     "lock", "sleep", "emptytrash", "dark" -> a single row that does it
struct CommandQuery: Equatable {
    enum Verb: String, CaseIterable {
        case quit, forcequit, close, eject, lock, sleep, emptytrash, dark

        /// Whether the rows are apps, so the list should follow apps exiting.
        var listsApplications: Bool { self == .quit || self == .forcequit }
    }

    let verb: Verb
    /// Whatever follows the verb, used to narrow the list.
    let filter: String

    /// Nil unless the query is a verb on its own or a verb followed by a space.
    /// "quitter" stays an ordinary search.
    init?(_ query: String) {
        let lowered = query.lowercased()
        for verb in Verb.allCases {
            if lowered == verb.rawValue {
                self.verb = verb
                self.filter = ""
                return
            }
            if lowered.hasPrefix(verb.rawValue + " ") {
                self.verb = verb
                self.filter = String(query.dropFirst(verb.rawValue.count + 1))
                return
            }
        }
        return nil
    }
}

/// What a command row does. Rows themselves are plain `AppItem`s (so they
/// reuse the list, icons and matching); `AppItem.tag` indexes into the
/// provider's targets to find this.
struct CommandTarget {
    /// Second line of the row.
    let subtitle: String
    /// Name of the action, for the hint line and the actions menu.
    let actionTitle: String
    /// True for lists worked through one after another (quit, close); false
    /// for one-off actions, after which the launcher closes.
    var keepsOpen = true
    let perform: () -> Void
}

/// Builds the rows for command queries.
@MainActor
final class CommandProvider {
    /// A list that is gathered in the background (open windows) has arrived,
    /// or changed; ask for the results again.
    var onUpdate: (() -> Void)?

    private(set) var targets: [CommandTarget] = []
    private var listedVerb: CommandQuery.Verb?
    private var listing = ContiguousArray<AppItem>()
    private var matcher = FuzzyMatcher()
    /// Counts list rebuilds, so a background answer for an old list is dropped.
    private var generation = 0

    /// Forget the cached list, so the next query reads the current state.
    func invalidate() {
        listedVerb = nil
    }

    /// The list is built once per verb and then only filtered while typing:
    /// asking every app for its windows is too slow to repeat per keystroke.
    func results(for query: CommandQuery, limit: Int) -> [AppItem] {
        if query.verb != listedVerb {
            generation += 1
            targets = []
            listing = []
            switch query.verb {
            case .quit: listRunningApplications(force: false)
            case .forcequit: listRunningApplications(force: true)
            case .close: loadOpenWindows()
            case .eject: listEjectableVolumes()
            case .lock:
                single("Lock Screen", "Locks this Mac straight away", "Lock") { Self.lockScreen() }
            case .sleep:
                single("Sleep", "Puts this Mac to sleep", "Sleep") { Self.run("/usr/bin/pmset", ["sleepnow"]) }
            case .emptytrash:
                single("Empty Trash", "Finder permanently deletes what is in the Trash", "Empty Trash") {
                    Self.run("/usr/bin/osascript", ["-e", "tell application \"Finder\" to empty trash"])
                }
            case .dark:
                single("Toggle Dark Mode", "Switches macOS between its light and dark appearance", "Switch") {
                    Self.run("/usr/bin/osascript", [
                        "-e",
                        "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode",
                    ])
                }
            }
            listedVerb = query.verb
        }
        let filter = query.filter.trimmingCharacters(in: .whitespaces)
        if filter.isEmpty { return Array(listing.prefix(limit)) }
        return matcher.search(filter, in: listing, limit: limit)
    }

    func target(for item: AppItem) -> CommandTarget? {
        targets.indices.contains(item.tag) ? targets[item.tag] : nil
    }

    private func add(_ name: String, iconPath: String, _ target: CommandTarget) {
        listing.append(AppItem(
            name: name, bundlePath: iconPath, lastModified: .distantPast, kind: .command, tag: targets.count
        ))
        targets.append(target)
    }

    /// A command that is one action rather than a list.
    private func single(_ name: String, _ subtitle: String, _ actionTitle: String, _ perform: @escaping () -> Void) {
        add(name, iconPath: "/System/Applications/System Settings.app",
            CommandTarget(subtitle: subtitle, actionTitle: actionTitle, keepsOpen: false, perform: perform))
    }

    /// Starts a command-line tool and does not wait for it.
    private static func run(_ tool: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        do { try process.run() } catch {
            NSLog("Beacon: could not run %@: %@", tool, error.localizedDescription)
        }
    }

    /// macOS has no public call for "lock now". This is the function the
    /// menu bar's Lock Screen item uses, looked up by name so that Beacon
    /// still runs if a future macOS removes it; then the display is put to
    /// sleep instead, which locks when a password is required on wake.
    private static func lockScreen() {
        typealias LockFunction = @convention(c) () -> Int32
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let symbol = dlsym(handle, "SACLockScreenImmediate") {
            _ = unsafeBitCast(symbol, to: LockFunction.self)()
        } else {
            run("/usr/bin/pmset", ["displaysleepnow"])
        }
    }

    // MARK: Quit

    /// Apps with a Dock icon, which is what people mean by "open apps".
    private var regularApplications: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }

    private func listRunningApplications(force: Bool) {
        for application in regularApplications {
            // Finder is left out: quitting it takes the desktop with it, and it
            // is almost never what someone clearing out open apps wants.
            guard let name = application.localizedName,
                  application.bundleIdentifier != "com.apple.finder" else { continue }
            let path = application.bundleURL?.path ?? ""
            if force {
                // For an app that has stopped responding. Nothing is saved.
                add(name, iconPath: path, CommandTarget(
                    subtitle: "Force quit — unsaved changes are lost", actionTitle: "Force Quit"
                ) { application.forceTerminate() })
            } else {
                // `terminate` is the polite request, the same as choosing Quit from
                // the app's menu: the app can still ask about unsaved changes.
                add(name, iconPath: path, CommandTarget(subtitle: "Quit application", actionTitle: "Quit") {
                    application.terminate()
                })
            }
        }
    }

    // MARK: Eject

    /// External disks, memory cards and mounted disk images.
    private func listEjectableVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey]
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]
        ) ?? []
        for volume in volumes where volume.path != "/" {
            guard let values = try? volume.resourceValues(forKeys: Set(keys)),
                  values.volumeIsEjectable == true || values.volumeIsRemovable == true || values.volumeIsInternal == false
            else { continue }
            add(values.volumeName ?? volume.lastPathComponent, iconPath: volume.path, CommandTarget(
                subtitle: "Eject \(volume.path)", actionTitle: "Eject"
            ) { [weak self] in
                // Unmounting waits for the disk to finish writing, so not on the main thread.
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try NSWorkspace.shared.unmountAndEjectDevice(at: volume) } catch {
                        NSLog("Beacon: could not eject %@: %@", volume.path, error.localizedDescription)
                    }
                    RunLoop.main.perform(inModes: [.common]) {
                        MainActor.assumeIsolated {
                            self?.invalidate()
                            self?.onUpdate?()
                        }
                    }
                }
            })
        }
    }

    // MARK: Close

    /// One closable window, as gathered on a background thread.
    private struct WindowInfo: @unchecked Sendable {
        let title: String
        let closeButton: AXUIElement
    }

    /// Reading and closing other apps' windows goes through the Accessibility
    /// API, which needs the user's permission (the same one double-tap uses).
    /// Without it, the list is a single row that opens the right settings page.
    ///
    /// Each app is asked for its windows by a message that the app has to
    /// answer, and one that is busy can take a while. So the apps are asked
    /// all at once on background threads, and the rows appear when the
    /// answers are in (`onUpdate`), leaving typing unaffected.
    private func loadOpenWindows() {
        guard AXIsProcessTrusted() else {
            add("Allow Accessibility access to list windows", iconPath: Bundle.main.bundlePath, CommandTarget(
                subtitle: "Beacon needs it to see and close other apps' windows. Press Return to open the setting.",
                actionTitle: "Open Settings", keepsOpen: false
            ) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            })
            return
        }

        let applications = regularApplications.map {
            (pid: $0.processIdentifier, name: $0.localizedName ?? "App", path: $0.bundleURL?.path ?? "")
        }
        let processIDs = applications.map(\.pid)
        let expected = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let gathered = WindowLists(count: processIDs.count)
            DispatchQueue.concurrentPerform(iterations: processIDs.count) { index in
                gathered.set(Self.closableWindows(of: processIDs[index]), at: index)
            }
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    guard self.generation == expected, self.listedVerb == .close else { return }
                    for (application, windows) in zip(applications, gathered.lists) {
                        for window in windows {
                            // Pressing the red button, exactly as a click would: the app
                            // can still ask about unsaved changes.
                            self.add(
                                window.title.isEmpty ? "\(application.name) window" : window.title,
                                iconPath: application.path,
                                CommandTarget(subtitle: "\(application.name) — close window", actionTitle: "Close Window") {
                                    AXUIElementPerformAction(window.closeButton, kAXPressAction as CFString)
                                }
                            )
                        }
                    }
                    self.onUpdate?()
                }
            }
        }
    }

    /// Collects each app's windows from the threads that asked for them.
    private final class WindowLists: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[WindowInfo]]

        init(count: Int) {
            stored = Array(repeating: [], count: count)
        }

        func set(_ windows: [WindowInfo], at index: Int) {
            lock.lock()
            stored[index] = windows
            lock.unlock()
        }

        var lists: [[WindowInfo]] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    nonisolated private static func closableWindows(of processID: pid_t) -> [WindowInfo] {
        let element = AXUIElementCreateApplication(processID)
        // An app that is hung gets this long, not the default six seconds.
        AXUIElementSetMessagingTimeout(element, 0.25)
        guard let windows = attribute(element, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return windows.compactMap { window in
            // No close button means it is not a closable window (a sheet, a palette).
            guard let closeButton = self.element(window, kAXCloseButtonAttribute) else { return nil }
            return WindowInfo(title: (attribute(window, kAXTitleAttribute) as? String) ?? "", closeButton: closeButton)
        }
    }

    /// Reads one Accessibility attribute. The C API returns the value through
    /// an out-pointer as an untyped CoreFoundation object.
    nonisolated private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    /// Reads an attribute whose value is itself a UI element. The type has to
    /// be checked by its CoreFoundation type ID; Swift cannot conditionally
    /// cast to a CF type.
    nonisolated private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
