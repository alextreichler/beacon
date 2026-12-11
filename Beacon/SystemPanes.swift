import Foundation

/// Built-in deep links into macOS 14+ System Settings panes, indexed alongside
/// applications so typing "wifi", "bluetooth", "displays", or "login items"
/// jumps straight to that settings pane.
enum SystemPanes {
    struct Pane: Sendable {
        let name: String
        let urlString: String
        let alternates: [String]
    }

    static let iconPath = "/System/Applications/System Settings.app"

    static let all: [Pane] = [
        Pane(
            name: "Wi-Fi",
            urlString: "x-apple.systempreferences:com.apple.wifi-settings-extension",
            alternates: ["wifi", "wireless", "wlan", "settings"]
        ),
        Pane(
            name: "Bluetooth",
            urlString: "x-apple.systempreferences:com.apple.BluetoothSettings",
            alternates: ["bt", "settings"]
        ),
        Pane(
            name: "Network",
            urlString: "x-apple.systempreferences:com.apple.Network-Settings.extension",
            alternates: ["ethernet", "vpn", "dns", "proxy", "settings"]
        ),
        Pane(
            name: "Sound",
            urlString: "x-apple.systempreferences:com.apple.Sound-Settings.extension",
            alternates: ["audio", "volume", "microphone", "speakers", "output", "input", "settings"]
        ),
        Pane(
            name: "Displays",
            urlString: "x-apple.systempreferences:com.apple.Displays-Settings.extension",
            alternates: ["monitor", "screen", "resolution", "brightness", "night shift", "settings"]
        ),
        Pane(
            name: "Wallpaper",
            urlString: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension",
            alternates: ["desktop", "background", "settings"]
        ),
        Pane(
            name: "Battery",
            urlString: "x-apple.systempreferences:com.apple.Battery-Settings.extension",
            alternates: ["power", "energy", "low power", "settings"]
        ),
        Pane(
            name: "Keyboard",
            urlString: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
            alternates: ["shortcuts", "key repeat", "input sources", "settings"]
        ),
        Pane(
            name: "Trackpad",
            urlString: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
            alternates: ["gestures", "tap to click", "settings"]
        ),
        Pane(
            name: "Accessibility",
            urlString: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
            alternates: ["voiceover", "zoom", "settings"]
        ),
        Pane(
            name: "Privacy & Security",
            urlString: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
            alternates: ["privacy", "security", "permissions", "firewall", "filevault", "settings"]
        ),
        Pane(
            name: "Login Items",
            urlString: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            alternates: ["startup", "launch at login", "extensions", "background", "settings"]
        ),
    ]

    static let items: ContiguousArray<AppItem> = ContiguousArray(all.map { pane in
        AppItem(
            name: pane.name,
            bundlePath: pane.urlString,
            lastModified: .distantPast,
            kind: .setting,
            alternates: pane.alternates
        )
    })
}
