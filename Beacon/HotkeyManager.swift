import AppKit
import Carbon.HIToolbox

/// Identifies our hotkey among all hotkey events delivered to this process.
/// File-scope constants so the nonisolated C callback can read them.
private let hotKeySignature: OSType = 0x4245_434E   // 'BECN'
private let hotKeyIdentifier: UInt32 = 1

/// A system-wide hotkey registered through Carbon's `RegisterEventHotKey`.
/// Unlike an `NSEvent` global monitor this needs no Accessibility permission
/// and the key press is consumed instead of also reaching the frontmost app.
///
/// The owner must keep this object alive while registered and call
/// `unregister()` before letting go of it: Carbon holds a raw, unretained
/// pointer to it.
@MainActor
final class HotkeyManager {
    private let keyCode: UInt32
    private let modifiers: UInt32
    fileprivate let action: () -> Void

    /// Both refs are owned by us and must outlive the registration; dropping
    /// them does not unregister anything, so they are only cleared in `unregister()`.
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    /// Defaults to Option + Space. `modifiers` uses Carbon masks
    /// (`cmdKey`, `optionKey`, `controlKey`, `shiftKey`), not `NSEvent.ModifierFlags`.
    init(keyCode: Int = kVK_Space, modifiers: Int = optionKey, action: @escaping () -> Void) {
        self.keyCode = UInt32(keyCode)
        self.modifiers = UInt32(modifiers)
        self.action = action
    }

    /// Returns `noErr` on success, otherwise the Carbon error (for example
    /// `eventHotKeyExistsErr` when this process already registered the combination).
    @discardableResult
    func register() -> OSStatus {
        guard hotKeyRef == nil else { return noErr }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        // Carbon passes this pointer back to the handler as `userData`. It is
        // unretained on purpose: retaining here would need a matching release
        // that Carbon gives no hook for. See the type's doc comment.
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var status = InstallEventHandler(
            GetEventDispatcherTarget(), hotKeyEventHandler, 1, &eventType, userData, &handlerRef
        )
        guard status == noErr else { return status }

        let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: hotKeyIdentifier)
        status = RegisterEventHotKey(
            keyCode, modifiers, hotKeyID, GetEventDispatcherTarget(), 0, &hotKeyRef
        )
        if status != noErr { unregister() }
        return status
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
    }
}

/// The C callback Carbon invokes for hotkey events. A global function captures
/// nothing, which is what lets Swift pass it as an `EventHandlerUPP`.
private func hotKeyEventHandler(
    _ nextHandler: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }

    // The event carries the EventHotKeyID we registered with; copy it out and
    // make sure it is ours before acting.
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == hotKeySignature,
          hotKeyID.id == hotKeyIdentifier
    else { return OSStatus(eventNotHandledErr) }

    // Carbon dispatches these events from the main run loop, so we are already
    // on the main thread; `assumeIsolated` states that to the compiler (and
    // traps if it were ever untrue) instead of hopping asynchronously.
    // Turn the raw pointer back into the object without touching its retain count.
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    MainActor.assumeIsolated { manager.action() }
    return noErr
}

// MARK: - Modifier double-tap

/// Fires when a modifier key (Command by default) is tapped twice in quick
/// succession with nothing else pressed.
///
/// Carbon hotkeys cannot express this: `RegisterEventHotKey` needs a real key,
/// not a bare modifier. The only way to see modifier taps system-wide is an
/// event monitor, and that needs the Accessibility permission — without it
/// macOS withholds other apps' key presses, and Cmd+C followed quickly by
/// Cmd+V would be indistinguishable from a double tap. So this refuses to
/// start until the permission is granted.
@MainActor
final class ModifierDoubleTap {
    private let modifier: NSEvent.ModifierFlags
    private let action: () -> Void
    private var flagMonitors: [Any] = []
    private var cancelMonitors: [Any] = []
    private var cancelExpiry: DispatchWorkItem?

    /// Longest a tap may be held, and longest pause between the two taps.
    private static let maxHold: TimeInterval = 0.25
    private static let maxGap: TimeInterval = 0.35
    /// Caps Lock is left out so it being on does not disable the gesture.
    private static let modifierKeys: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    private static let cancelMask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]

    private var held: NSEvent.ModifierFlags = []
    private var pressedAt: TimeInterval?    // when the modifier went down on its own
    private var lastTapAt: TimeInterval?    // when the previous clean tap ended

    init(modifier: NSEvent.ModifierFlags = .command, action: @escaping () -> Void) {
        self.modifier = modifier
        self.action = action
    }

    /// Returns false, after asking macOS to show its permission prompt, when
    /// Accessibility access has not been granted. Grant it in System Settings >
    /// Privacy & Security > Accessibility, then relaunch.
    @discardableResult
    func start() -> Bool {
        guard flagMonitors.isEmpty else { return true }
        // The key is the value of kAXTrustedCheckOptionPrompt, spelled out because
        // that C global is not concurrency-safe to reference from Swift 6.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else { return false }

        // At rest, only listen for modifier flag changes so normal typing and
        // mouse clicks across macOS never wake Beacon. Key/mouse cancellation
        // monitors are attached only during the brief double-tap window.
        let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.observe(event)
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.observe(event)
            return event
        }
        flagMonitors = [global, local].compactMap { $0 }
        return true
    }

    func stop() {
        reset()
        flagMonitors.forEach(NSEvent.removeMonitor)
        flagMonitors = []
    }

    private func armCancelMonitors(timeout: TimeInterval) {
        if cancelMonitors.isEmpty {
            let global = NSEvent.addGlobalMonitorForEvents(matching: Self.cancelMask) { [weak self] _ in
                self?.reset()
            }
            let local = NSEvent.addLocalMonitorForEvents(matching: Self.cancelMask) { [weak self] event in
                self?.reset()
                return event
            }
            cancelMonitors = [global, local].compactMap { $0 }
        }
        cancelExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.reset() }
        }
        cancelExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: expiry)
    }

    private func disarmCancelMonitors() {
        cancelExpiry?.cancel()
        cancelExpiry = nil
        if !cancelMonitors.isEmpty {
            cancelMonitors.forEach(NSEvent.removeMonitor)
            cancelMonitors = []
        }
    }

    private func observe(_ event: NSEvent) {
        guard event.type == .flagsChanged else {
            reset()
            return
        }
        let previous = held
        held = event.modifierFlags.intersection(Self.modifierKeys)

        if held == modifier, previous.isEmpty {
            pressedAt = event.timestamp
            armCancelMonitors(timeout: Self.maxHold + Self.maxGap + 0.05)
        } else if held.isEmpty, let pressed = pressedAt {
            pressedAt = nil
            guard event.timestamp - pressed <= Self.maxHold else {
                reset()   // held too long: that was a modifier, not a tap
                return
            }
            if let last = lastTapAt, pressed - last <= Self.maxGap {
                reset()
                action()
            } else {
                lastTapAt = event.timestamp
                armCancelMonitors(timeout: Self.maxGap + 0.05)
            }
        } else {
            reset()   // another modifier joined in
        }
    }

    private func reset() {
        pressedAt = nil
        lastTapAt = nil
        disarmCancelMonitors()
    }
}
