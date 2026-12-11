import AppKit
import ApplicationServices
import Darwin
import IOKit.pwr_mgt

/// A query that is a command rather than a search:
///
///     "quit"  / "quit saf"      -> running apps, Return quits one
///     "forcequit"               -> the same list, Return force-quits
///     "close" / "close inbox"   -> open windows, Return closes one
///     "focus" / "win"           -> open windows, Return raises and activates one
///     "eject"                   -> external disks and disk images
///     "clip"  / "clip foo"      -> in-memory clipboard history
///     "lock", "sleep", "emptytrash", "dark", "caffeinate", "trash",
///     "screensaver", "uuid", "ip" -> built-in system actions
struct CommandQuery: Equatable {
    enum Verb: String, CaseIterable {
        case quit, forcequit, close, focus, eject, lock, sleep, emptytrash, dark
        case caffeinate, trash, screensaver, uuid, ip, clip

        /// Strings that invoke this verb in the search field.
        var aliases: [String] {
            switch self {
            case .focus: ["focus", "win"]
            default: [rawValue]
            }
        }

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
            for alias in verb.aliases {
                if lowered == alias {
                    self.verb = verb
                    self.filter = ""
                    return
                }
                if lowered.hasPrefix(alias + " ") {
                    self.verb = verb
                    self.filter = String(query.dropFirst(alias.count + 1))
                    return
                }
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
    /// Optional Quick Look preview URL (e.g. clipboard history files/text).
    var previewURL: (() -> URL?)? = nil
    /// Optional Ask AI attachment builder (e.g. clipboard history entry).
    var aiAttachment: (() -> AIFileAttachment?)? = nil
    let perform: () -> Void
}

/// Builds the rows for command queries.
@MainActor
final class CommandProvider {
    /// A list that is gathered in the background (open windows) has arrived,
    /// or changed; ask for the results again.
    var onUpdate: (() -> Void)?
    /// Replaces the launcher search query (e.g. `trash` jumps to `~/.Trash/`).
    var onSetQuery: ((String) -> Void)?
    /// Shared in-memory clipboard history, surfaced by the `clip` command.
    var clipboard: ClipboardHistory?

    private(set) var targets: [CommandTarget] = []
    private var listedVerb: CommandQuery.Verb?
    private var listing = ContiguousArray<AppItem>()
    private var matcher = FuzzyMatcher()
    /// Counts list rebuilds, so a background answer for an old list is dropped.
    private var generation = 0
    /// Active IOKit sleep-prevention assertion, or 0 when caffeinate is off.
    private var caffeinateAssertion: IOPMAssertionID = 0

    var isCaffeinateActive: Bool { caffeinateAssertion != 0 }

    /// Forget the cached list, so the next query reads the current state.
    func invalidate() {
        listedVerb = nil
    }

    /// Releases any held system assertion before the app exits.
    func shutdown() {
        if caffeinateAssertion != 0 {
            IOPMAssertionRelease(caffeinateAssertion)
            caffeinateAssertion = 0
        }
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
            case .close: loadOpenWindows(mode: .close)
            case .focus: loadOpenWindows(mode: .focus)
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
            case .caffeinate:
                listCaffeinateToggle()
            case .trash:
                add("Trash", iconPath: NSHomeDirectory() + "/.Trash", CommandTarget(
                    subtitle: "Browse ~/.Trash/", actionTitle: "Open Trash", keepsOpen: true
                ) { [weak self] in
                    self?.onSetQuery?("~/.Trash/")
                })
            case .screensaver:
                single("Start Screen Saver", "Starts the macOS screen saver", "Start") {
                    Self.run("/usr/bin/open", ["-a", "ScreenSaverEngine"])
                }
            case .uuid:
                let value = UUID().uuidString.lowercased()
                add(value, iconPath: "/System/Applications/Utilities/Terminal.app", CommandTarget(
                    subtitle: "UUIDv4 — Return copies it", actionTitle: "Copy UUID", keepsOpen: false
                ) { [weak self] in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                    self?.invalidate()
                })
            case .ip:
                listLocalIPAddresses()
            case .clip:
                listClipboardEntries()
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

    private func add(_ name: String, iconPath: String, alternates: [String] = [], _ target: CommandTarget) {
        listing.append(AppItem(
            name: name, bundlePath: iconPath, lastModified: .distantPast,
            kind: .command, tag: targets.count, alternates: alternates
        ))
        targets.append(target)
    }

    /// A command that is one action rather than a list.
    private func single(_ name: String, _ subtitle: String, _ actionTitle: String, _ perform: @escaping () -> Void) {
        add(name, iconPath: SystemPanes.iconPath,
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

    // MARK: Caffeinate

    private func listCaffeinateToggle() {
        if isCaffeinateActive {
            single(
                "Allow Mac to Sleep",
                "Caffeinate is active — Return stops preventing display and idle sleep",
                "Disable"
            ) { [weak self] in
                self?.toggleCaffeinate()
            }
        } else {
            single(
                "Keep Mac Awake",
                "Prevents display and idle sleep until toggled off",
                "Enable"
            ) { [weak self] in
                self?.toggleCaffeinate()
            }
        }
    }

    private func toggleCaffeinate() {
        if caffeinateAssertion != 0 {
            IOPMAssertionRelease(caffeinateAssertion)
            caffeinateAssertion = 0
        } else {
            var id: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                "PreventUserIdleDisplaySleep" as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Beacon caffeinate" as CFString,
                &id
            )
            if status == kIOReturnSuccess {
                caffeinateAssertion = id
            } else {
                NSLog("Beacon: IOPMAssertionCreateWithName failed with status %d", status)
            }
        }
        invalidate()
    }

    // MARK: IP Addresses

    private struct LocalAddress {
        let address: String
        let interface: String
        let isIPv6: Bool
        let priority: Int
    }

    private func listLocalIPAddresses() {
        let addresses = Self.localIPAddresses()
        let icon = "/System/Applications/Utilities/Terminal.app"
        if addresses.isEmpty {
            add("127.0.0.1", iconPath: icon, CommandTarget(
                subtitle: "Loopback (no active network interface) — Return copies it",
                actionTitle: "Copy IP", keepsOpen: false
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("127.0.0.1", forType: .string)
            })
            return
        }
        for entry in addresses {
            let family = entry.isIPv6 ? "IPv6" : "IPv4"
            add(entry.address, iconPath: icon, alternates: [entry.interface, family], CommandTarget(
                subtitle: "Local \(family) (\(entry.interface)) — Return copies it",
                actionTitle: "Copy IP", keepsOpen: false
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.address, forType: .string)
            })
        }
    }

    private static func localIPAddresses() -> [LocalAddress] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }

        var found: [LocalAddress] = []
        var seen = Set<String>()
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = current {
            defer { current = iface.pointee.ifa_next }
            let flags = Int32(iface.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = iface.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: iface.pointee.ifa_name)
            // Skip Apple peer-to-peer / internal virtual links.
            if name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("anpi") { continue }

            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let formatted: String?
            if family == AF_INET {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                formatted = inet_ntop(AF_INET, &sin, &buffer, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) }
            } else {
                var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                formatted = inet_ntop(AF_INET6, &sin6, &buffer, socklen_t(INET6_ADDRSTRLEN)).map { String(cString: $0) }
            }
            guard let ip = formatted, !ip.isEmpty else { continue }
            let isIPv6 = family == AF_INET6
            let isLinkLocal = isIPv6 ? ip.lowercased().hasPrefix("fe80:") : ip.hasPrefix("169.254.")
            if isLinkLocal { continue }
            guard seen.insert("\(name)|\(ip)").inserted else { continue }

            let ifaceRank: Int
            if name == "en0" { ifaceRank = 0 }
            else if name.hasPrefix("en") { ifaceRank = 1 }
            else if name.hasPrefix("bridge") { ifaceRank = 3 }
            else { ifaceRank = 2 }
            let priority = (isIPv6 ? 10 : 0) + ifaceRank
            found.append(LocalAddress(address: ip, interface: name, isIPv6: isIPv6, priority: priority))
        }
        return found.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.interface < $1.interface
        }
    }

    // MARK: Clipboard

    private func listClipboardEntries() {
        guard let clipboard else { return }
        clipboard.pollNow()
        let entries = clipboard.entries
        let now = Date()
        for entry in entries {
            let previewURL: () -> URL? = { [weak clipboard] in
                clipboard?.previewURL(for: entry)
            }
            let aiAttachment: () -> AIFileAttachment? = {
                switch entry.content {
                case .file(let url):
                    AIFileAttachment.fromPath(url.path)
                case .url(let url):
                    AIFileAttachment.fromClipboardText(url.absoluteString)
                case .text(let text):
                    AIFileAttachment.fromClipboardText(text)
                }
            }
            add(
                entry.title,
                iconPath: entry.iconPath,
                alternates: entry.searchAlternates,
                CommandTarget(
                    subtitle: entry.subtitle(relativeTo: now),
                    actionTitle: "Copy",
                    keepsOpen: false,
                    previewURL: previewURL,
                    aiAttachment: aiAttachment
                ) { [weak clipboard] in
                    clipboard?.copy(entry)
                }
            )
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

    // MARK: Windows (close & focus)

    private enum WindowMode {
        case close
        case focus

        var verb: CommandQuery.Verb {
            switch self {
            case .close: .close
            case .focus: .focus
            }
        }
    }

    /// One window gathered on a background thread.
    private struct WindowInfo: @unchecked Sendable {
        let title: String
        let window: AXUIElement
        let closeButton: AXUIElement?
    }

    /// Reading, focusing and closing other apps' windows goes through the
    /// Accessibility API, which needs the user's permission (the same one
    /// double-tap uses). Without it, the list is a single row that opens the
    /// right settings page.
    ///
    /// Each app is asked for its windows by a message that the app has to
    /// answer, and one that is busy can take a while. So the apps are asked
    /// all at once on background threads, and the rows appear when the
    /// answers are in (`onUpdate`), leaving typing unaffected.
    private func loadOpenWindows(mode: WindowMode) {
        guard AXIsProcessTrusted() else {
            let reason = mode == .close
                ? "Beacon needs it to see and close other apps' windows. Press Return to open the setting."
                : "Beacon needs it to see and switch to other apps' windows. Press Return to open the setting."
            add("Allow Accessibility access to list windows", iconPath: Bundle.main.bundlePath, CommandTarget(
                subtitle: reason,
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
        guard !applications.isEmpty else { return }
        let expected = generation
        let requireCloseButton = (mode == .close)
        let gathered = WindowLists(count: applications.count)

        let publishSnapshot: @Sendable ([[WindowInfo]]) -> Void = { [weak self] lists in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    guard let self, self.generation == expected, self.listedVerb == mode.verb else { return }
                    self.rebuildWindowRows(applications: applications, lists: lists, mode: mode)
                    self.onUpdate?()
                }
            }
        }

        for (index, app) in applications.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async {
                let windows = Self.openWindows(of: app.pid, requireCloseButton: requireCloseButton)
                if let snapshot = gathered.record(windows, at: index) {
                    publishSnapshot(snapshot)
                }
            }
        }

        // Publish responsive apps after 15ms so one slow/hung app (up to 250ms
        // AX timeout) never holds up the rest of the window switcher.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(15)) {
            if let snapshot = gathered.enableStreamingSnapshot() {
                publishSnapshot(snapshot)
            }
        }
    }

    private func rebuildWindowRows(
        applications: [(pid: pid_t, name: String, path: String)],
        lists: [[WindowInfo]],
        mode: WindowMode
    ) {
        listing.removeAll(keepingCapacity: true)
        targets.removeAll(keepingCapacity: true)
        for (application, windows) in zip(applications, lists) {
            for window in windows {
                let title = window.title.isEmpty ? "\(application.name) window" : window.title
                switch mode {
                case .close:
                    guard let closeButton = window.closeButton else { continue }
                    // Pressing the red button, exactly as a click would: the app
                    // can still ask about unsaved changes.
                    add(
                        title,
                        iconPath: application.path,
                        alternates: [application.name],
                        CommandTarget(subtitle: "\(application.name) — close window", actionTitle: "Close Window") {
                            AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
                        }
                    )
                case .focus:
                    let pid = application.pid
                    let targetWindow = window.window
                    add(
                        title,
                        iconPath: application.path,
                        alternates: [application.name],
                        CommandTarget(
                            subtitle: "\(application.name) — switch to window",
                            actionTitle: "Switch to Window",
                            keepsOpen: false
                        ) {
                            if (Self.attribute(targetWindow, kAXMinimizedAttribute) as? Bool) == true {
                                AXUIElementSetAttributeValue(targetWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                            }
                            AXUIElementSetAttributeValue(targetWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
                            AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
                            NSRunningApplication(processIdentifier: pid)?.activate()
                        }
                    )
                }
            }
        }
    }

    /// Collects each app's windows concurrently. If all apps answer within 15ms,
    /// publishes once; otherwise streams responsive apps at 15ms and updates as
    /// slower apps arrive.
    private final class WindowLists: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[WindowInfo]]
        private var remaining: Int
        private var streaming = false
        private var hasAnyWindows = false

        init(count: Int) {
            stored = Array(repeating: [], count: count)
            remaining = count
        }

        func record(_ windows: [WindowInfo], at index: Int) -> [[WindowInfo]]? {
            lock.lock()
            defer { lock.unlock() }
            stored[index] = windows
            if !windows.isEmpty { hasAnyWindows = true }
            remaining -= 1
            if remaining == 0 {
                return stored
            }
            if streaming && !windows.isEmpty {
                return stored
            }
            return nil
        }

        func enableStreamingSnapshot() -> [[WindowInfo]]? {
            lock.lock()
            defer { lock.unlock() }
            guard remaining > 0 else { return nil }
            streaming = true
            return hasAnyWindows ? stored : nil
        }
    }

    nonisolated private static func openWindows(of processID: pid_t, requireCloseButton: Bool) -> [WindowInfo] {
        let element = AXUIElementCreateApplication(processID)
        // An app that is hung gets this long, not the default six seconds.
        AXUIElementSetMessagingTimeout(element, 0.25)
        guard let windows = attribute(element, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        let keys: [CFString] = requireCloseButton
            ? [kAXCloseButtonAttribute as CFString, kAXTitleAttribute as CFString]
            : [kAXCloseButtonAttribute as CFString, kAXSubroleAttribute as CFString, kAXTitleAttribute as CFString]
        let cfKeys = keys as CFArray
        return windows.compactMap { window in
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(
                window, cfKeys, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef
            ) == .success, let values = valuesRef as? [AnyObject], values.count == keys.count else {
                return nil
            }
            let closeButton: AXUIElement? = CFGetTypeID(values[0]) == AXUIElementGetTypeID()
                ? unsafeDowncast(values[0], to: AXUIElement.self) : nil
            if requireCloseButton {
                // No close button means it is not a closable window (a sheet, a palette).
                guard closeButton != nil else { return nil }
            } else {
                let subrole: String? = CFGetTypeID(values[1]) == CFStringGetTypeID() ? (values[1] as? String) : nil
                guard closeButton != nil || subrole == (kAXStandardWindowSubrole as String) else { return nil }
            }
            let titleObj = values[requireCloseButton ? 1 : 2]
            let title = CFGetTypeID(titleObj) == CFStringGetTypeID() ? ((titleObj as? String) ?? "") : ""
            return WindowInfo(title: title, window: window, closeButton: closeButton)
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
