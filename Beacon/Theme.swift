import AppKit

/// The launcher's look. The first three use macOS's own colours; the rest are
/// fixed palettes.
enum Theme: String, CaseIterable {
    case system, light, dark
    case catppuccinMocha, catppuccinLatte, dracula, nord, gruvboxDark, gruvboxLight

    var title: String {
        switch self {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        case .catppuccinMocha: "Catppuccin Mocha"
        case .catppuccinLatte: "Catppuccin Latte"
        case .dracula: "Dracula"
        case .nord: "Nord"
        case .gruvboxDark: "Gruvbox Dark"
        case .gruvboxLight: "Gruvbox Light"
        }
    }

    /// The macOS appearance to run under. It styles what the palette does not
    /// reach: the text caret, menus, scroll bars. Nil follows the system,
    /// including its automatic light/dark switching.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light, .catppuccinLatte, .gruvboxLight: NSAppearance(named: .aqua)
        case .dark, .catppuccinMocha, .dracula, .nord, .gruvboxDark: NSAppearance(named: .darkAqua)
        }
    }

    var colors: ThemeColors {
        switch self {
        case .system, .light, .dark:
            .system
        case .catppuccinMocha:
            ThemeColors(
                background: 0x1E1E2E, text: 0xCDD6F4, secondaryText: 0xA6ADC8,
                selection: 0xCBA6F7, selectionText: 0x1E1E2E, separator: 0x313244,
                folder: 0x89B4FA, symlink: 0x94E2D5, executable: 0xA6E3A1,
                image: 0xF5C2E7, media: 0xEBA0AC, archive: 0xFAB387
            )
        case .catppuccinLatte:
            ThemeColors(
                background: 0xEFF1F5, text: 0x4C4F69, secondaryText: 0x6C6F85,
                selection: 0x8839EF, selectionText: 0xEFF1F5, separator: 0xCCD0DA,
                folder: 0x1E66F5, symlink: 0x179299, executable: 0x40A02B,
                image: 0xEA76CB, media: 0xE64553, archive: 0xFE640B
            )
        case .dracula:
            ThemeColors(
                background: 0x282A36, text: 0xF8F8F2, secondaryText: 0x9AA3C7,
                selection: 0x44475A, selectionText: 0xF8F8F2, separator: 0x3A3C4E,
                folder: 0xBD93F9, symlink: 0x8BE9FD, executable: 0x50FA7B,
                image: 0xF1FA8C, media: 0xFF79C6, archive: 0xFFB86C
            )
        case .nord:
            ThemeColors(
                background: 0x2E3440, text: 0xECEFF4, secondaryText: 0xAEB7C8,
                selection: 0x5E81AC, selectionText: 0xECEFF4, separator: 0x3B4252,
                folder: 0x88C0D0, symlink: 0x8FBCBB, executable: 0xA3BE8C,
                image: 0xB48EAD, media: 0xD08770, archive: 0xEBCB8B
            )
        case .gruvboxDark:
            ThemeColors(
                background: 0x282828, text: 0xEBDBB2, secondaryText: 0xA89984,
                selection: 0xFABD2F, selectionText: 0x282828, separator: 0x3C3836,
                folder: 0x83A598, symlink: 0x8EC07C, executable: 0xB8BB26,
                image: 0xD3869B, media: 0xFB4934, archive: 0xFE8019
            )
        case .gruvboxLight:
            ThemeColors(
                background: 0xFBF1C7, text: 0x3C3836, secondaryText: 0x7C6F64,
                selection: 0xB57614, selectionText: 0xFBF1C7, separator: 0xD5C4A1,
                folder: 0x076678, symlink: 0x427B58, executable: 0x79740E,
                image: 0x8F3F71, media: 0x9D0006, archive: 0xAF3A03
            )
        }
    }

    /// A small preview for the settings list: the background with dots in the
    /// text, selection and a few file-type colours.
    var swatch: NSImage {
        let colors = self.colors
        let appearance = self.appearance
        return NSImage(size: NSSize(width: 64, height: 22), flipped: false) { rect in
            // Resolve system colours as this theme would show them, not as the
            // settings window happens to look right now.
            let draw = {
                (colors.background ?? .windowBackgroundColor).setFill()
                let frame = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
                frame.fill()
                NSColor.gray.withAlphaComponent(0.4).setStroke()
                frame.stroke()
                let dots = [colors.text, colors.selection, colors.folder, colors.executable, colors.archive]
                for (index, color) in dots.enumerated() {
                    color.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 7 + CGFloat(index) * 10.5, y: 7, width: 8, height: 8)).fill()
                }
            }
            if let appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return true
        }
    }
}

/// Every colour the launcher draws with.
struct ThemeColors {
    /// Nil means the standard macOS window background.
    let background: NSColor?
    let text: NSColor
    let secondaryText: NSColor
    let selection: NSColor
    /// Text on the highlighted row.
    let selectionText: NSColor
    let separator: NSColor

    // Name colours by file type.
    let folder: NSColor
    let symlink: NSColor
    let executable: NSColor
    let image: NSColor
    let media: NSColor
    let archive: NSColor

    func color(for category: FileDetail.Category) -> NSColor {
        switch category {
        case .folder: folder
        case .symlink: symlink
        case .executable: executable
        case .image: image
        case .media: media
        case .archive: archive
        case .plain: text
        }
    }

    /// macOS's own colours, which adapt to light and dark by themselves. The
    /// file-type colours are a dark shade for light mode and a light shade for
    /// dark mode; the stock system colours (systemBlue and friends) are
    /// mid-tones that are hard to read as text.
    static let system = ThemeColors(
        background: nil,
        text: .labelColor,
        secondaryText: .secondaryLabelColor,
        selection: .selectedContentBackgroundColor,
        selectionText: .alternateSelectedControlTextColor,
        separator: .separatorColor,
        folder: adaptive(light: 0x0B3F91, dark: 0x9CCBFF),
        symlink: adaptive(light: 0x075E66, dark: 0x8FE3EA),
        executable: adaptive(light: 0x17602A, dark: 0x98E2A4),
        image: adaptive(light: 0x6B2A9E, dark: 0xD9B3FF),
        media: adaptive(light: 0x9A1F63, dark: 0xFFA8D5),
        archive: adaptive(light: 0x9A3412, dark: 0xFFB38A)
    )

    init(
        background: NSColor?, text: NSColor, secondaryText: NSColor,
        selection: NSColor, selectionText: NSColor, separator: NSColor,
        folder: NSColor, symlink: NSColor, executable: NSColor,
        image: NSColor, media: NSColor, archive: NSColor
    ) {
        self.background = background
        self.text = text
        self.secondaryText = secondaryText
        self.selection = selection
        self.selectionText = selectionText
        self.separator = separator
        self.folder = folder
        self.symlink = symlink
        self.executable = executable
        self.image = image
        self.media = media
        self.archive = archive
    }

    /// A fixed palette, written as 0xRRGGBB values.
    init(
        background: Int, text: Int, secondaryText: Int,
        selection: Int, selectionText: Int, separator: Int,
        folder: Int, symlink: Int, executable: Int,
        image: Int, media: Int, archive: Int
    ) {
        self.init(
            background: Self.rgb(background), text: Self.rgb(text), secondaryText: Self.rgb(secondaryText),
            selection: Self.rgb(selection), selectionText: Self.rgb(selectionText), separator: Self.rgb(separator),
            folder: Self.rgb(folder), symlink: Self.rgb(symlink), executable: Self.rgb(executable),
            image: Self.rgb(image), media: Self.rgb(media), archive: Self.rgb(archive)
        )
    }

    private static func rgb(_ hex: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }

    private static func adaptive(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light)
        }
    }
}
