import AppKit
import QuartzCore

// MARK: - Markdown Renderer

private extension NSAttributedString.Key {
    static let chatCodeBlock = NSAttributedString.Key("dev.beacon.chatCodeBlock")
}

/// Lightweight zero-dependency Markdown renderer for streamed assistant answers.
/// Parses block structure (fenced code blocks, headings, lists, blockquotes) and
/// uses Foundation's inline Markdown parser for bold, italic, inline code, and links.
@MainActor
enum ChatMarkdown {
    static let bodyFontSize: CGFloat = 13.5
    static let bodyFont = NSFont.systemFont(ofSize: bodyFontSize)
    static let codeFont = NSFont.monospacedSystemFont(ofSize: bodyFontSize - 1, weight: .regular)

    private static let listIndent: CGFloat = 16
    private static let codeIndent: CGFloat = 10
    private static let markupChars = CharacterSet(charactersIn: "*_`[~\\")

    private static let bodyStyle = paragraphStyle {
        $0.paragraphSpacing = 7
        $0.lineHeightMultiple = 1.12
    }
    private static let listStyle = paragraphStyle {
        $0.paragraphSpacing = 3
        $0.headIndent = listIndent
        $0.lineHeightMultiple = 1.12
    }
    private static let quoteStyle = paragraphStyle {
        $0.paragraphSpacing = 7
        $0.headIndent = listIndent
        $0.firstLineHeadIndent = listIndent
        $0.lineHeightMultiple = 1.12
    }
    private static let codeStyle = paragraphStyle {
        $0.paragraphSpacing = 0
        $0.headIndent = codeIndent
        $0.firstLineHeadIndent = codeIndent
        $0.tailIndent = -codeIndent
        $0.lineHeightMultiple = 1.14
    }

    static func codeBackgroundColor(for colors: ThemeColors) -> NSColor {
        if colors.background != nil {
            return colors.separator.withAlphaComponent(0.75)
        }
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
                : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.055)
        }
    }

    /// Plain unstyled body text used for user messages and live VSync token streaming.
    static func plain(_ text: String, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: bodyFont,
            .foregroundColor: color,
            .paragraphStyle: bodyStyle,
        ])
    }

    /// Full Markdown pass run once when an assistant reply completes or themes change.
    static func render(_ markdown: String, colors: ThemeColors) -> NSAttributedString {
        let output = NSMutableAttributedString()
        var codeLines: [String]?
        for line in markdown.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if let collected = codeLines {
                    output.append(codeBlock(collected, colors: colors))
                    codeLines = nil
                } else {
                    codeLines = []
                }
                continue
            }
            if codeLines != nil {
                codeLines?.append(line)
            } else {
                output.append(renderLine(line, colors: colors))
            }
        }
        // Handle answers stopped mid-code-fence cleanly.
        if let collected = codeLines {
            output.append(codeBlock(collected, colors: colors))
        }
        trimTrailingNewline(output)
        return output
    }

    private static func renderLine(_ line: String, colors: ThemeColors) -> NSAttributedString {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return NSAttributedString()
        }
        if let level = headingLevel(trimmed) {
            let scale = CGFloat(max(0, 4 - level)) * 1.2 + 0.5
            let font = NSFont.systemFont(ofSize: bodyFontSize + scale, weight: .semibold)
            let headingText = String(trimmed.dropFirst(level + 1))
            return styledInline(headingText, baseFont: font, style: bodyStyle, color: colors.text, colors: colors)
        }
        if let bullet = bulletBody(trimmed) {
            return styledInline("•  " + bullet, baseFont: bodyFont, style: listStyle, color: colors.text, colors: colors)
        }
        if isNumberedItem(trimmed) {
            return styledInline(trimmed, baseFont: bodyFont, style: listStyle, color: colors.text, colors: colors)
        }
        if trimmed.hasPrefix("> ") {
            let quote = String(trimmed.dropFirst(2))
            return styledInline(quote, baseFont: bodyFont, style: quoteStyle, color: colors.secondaryText, colors: colors)
        }
        return styledInline(line, baseFont: bodyFont, style: bodyStyle, color: colors.text, colors: colors)
    }

    private static func codeBlock(_ lines: [String], colors: ThemeColors) -> NSAttributedString {
        let content = lines.joined(separator: "\n") + "\n"
        return NSMutableAttributedString(string: content, attributes: [
            .font: codeFont,
            .foregroundColor: colors.text,
            .paragraphStyle: codeStyle,
            .chatCodeBlock: true,
        ])
    }

    private static func styledInline(
        _ line: String,
        baseFont: NSFont,
        style: NSParagraphStyle,
        color: NSColor,
        colors: ThemeColors
    ) -> NSAttributedString {
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        guard line.rangeOfCharacter(from: markupChars) != nil else {
            return NSAttributedString(string: line + "\n", attributes: baseAttributes)
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard let parsed = try? NSAttributedString(markdown: line, options: options) else {
            return NSAttributedString(string: line + "\n", attributes: baseAttributes)
        }
        let result = NSMutableAttributedString(attributedString: parsed)
        let fullRange = NSRange(location: 0, length: result.length)
        result.addAttributes([
            .foregroundColor: color,
            .paragraphStyle: style,
        ], range: fullRange)

        result.enumerateAttributes(in: fullRange) { attrs, range, _ in
            var font = baseFont
            if let intentValue = attrs[.inlinePresentationIntent] as? UInt {
                let intent = InlinePresentationIntent(rawValue: intentValue)
                if intent.contains(.code) {
                    result.addAttributes([
                        .font: codeFont,
                        .backgroundColor: codeBackgroundColor(for: colors),
                    ], range: range)
                    return
                }
                var traits: NSFontTraitMask = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
                if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
                if !traits.isEmpty {
                    font = NSFontManager.shared.convert(baseFont, toHaveTrait: traits)
                }
            }
            result.addAttribute(.font, value: font, range: range)
            if attrs[.link] != nil {
                result.addAttribute(.foregroundColor, value: colors.folder, range: range)
            }
        }
        result.append(NSAttributedString(string: "\n", attributes: baseAttributes))
        return result
    }

    private static func headingLevel(_ trimmed: String) -> Int? {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    private static func bulletBody(_ trimmed: String) -> String? {
        for prefix in ["- ", "* ", "+ "] where trimmed.hasPrefix(prefix) {
            return String(trimmed.dropFirst(2))
        }
        return nil
    }

    private static func isNumberedItem(_ trimmed: String) -> Bool {
        let digits = trimmed.prefix(while: \.isNumber)
        return !digits.isEmpty && trimmed.dropFirst(digits.count).hasPrefix(". ")
    }

    private static func trimTrailingNewline(_ text: NSMutableAttributedString) {
        while text.string.hasSuffix("\n") {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
        }
    }

    private static func paragraphStyle(_ configure: (NSMutableParagraphStyle) -> Void) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        configure(style)
        return style.copy() as! NSParagraphStyle
    }
}

// MARK: - Code Block Background Layout Manager

private final class ChatLayoutManager: NSLayoutManager {
    var codeBlockColor: NSColor = .quaternaryLabelColor

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first else { return }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateAttribute(.chatCodeBlock, in: charRange) { value, attrRange, _ in
            guard value as? Bool == true else { return }
            // Expand to the entire contiguous `.chatCodeBlock` run so scrolling partial
            // lines still paints one seamless rounded box.
            var fullRange = NSRange(location: 0, length: 0)
            _ = storage.attribute(.chatCodeBlock, at: attrRange.location, longestEffectiveRange: &fullRange,
                                  in: NSRange(location: 0, length: storage.length))
            let glyphSpan = glyphRange(forCharacterRange: fullRange, actualCharacterRange: nil)
            var box = boundingRect(forGlyphRange: glyphSpan, in: container)
            box.origin.x = origin.x
            box.origin.y += origin.y - 4
            box.size.width = container.size.width
            box.size.height += 8
            codeBlockColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
        }
    }
}

// MARK: - Lock-Protected Stream Buffer

/// Bridges background network SSE deltas to the main-actor `CADisplayLink` without
/// hopping threads per token.
private final class StreamBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private var active = false

    /// Appends `delta` on any thread. Returns true when the display link was asleep and needs waking.
    func append(_ delta: String) -> Bool {
        lock.lock()
        pending += delta
        let shouldWake = !active
        active = true
        lock.unlock()
        return shouldWake
    }

    /// Drains accumulated deltas on the main thread. When empty, marks the buffer idle.
    func drain() -> String? {
        lock.lock()
        if pending.isEmpty {
            active = false
            lock.unlock()
            return nil
        }
        let batch = pending
        pending = ""
        lock.unlock()
        return batch
    }

    func reset() {
        lock.lock()
        pending = ""
        active = false
        lock.unlock()
    }
}

// MARK: - Message View

@MainActor
private final class ChatMessageView: NSView {
    private static let userPadding = NSSize(width: 12, height: 8)
    private static let assistantPadding = NSSize(width: 2, height: 6)
    private static let maxUserWidthRatio: CGFloat = 0.85

    let role: ChatMessage.Role
    private let textStorage = NSTextStorage()
    private let layoutManager = ChatLayoutManager()
    private let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    private let textView: ChatTextView
    private let streamBuffer = StreamBuffer()
    private var renderLink: CADisplayLink?
    private var colors = ThemeColors.system
    private var isStreamingActive = false

    private(set) var text = ""
    var onContentChanged: (() -> Void)?
    var onTypedInto: ((NSEvent) -> Void)?

    private var padding: NSSize {
        role == .user ? Self.userPadding : Self.assistantPadding
    }

    init(role: ChatMessage.Role, colors: ThemeColors) {
        self.role = role
        self.colors = colors
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        textView = ChatTextView(frame: .zero, textContainer: textContainer)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        configureTextView()
        applyTheme(colors)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func applyTheme(_ newColors: ThemeColors) {
        colors = newColors
        layoutManager.codeBlockColor = ChatMarkdown.codeBackgroundColor(for: newColors)
        if role == .user {
            layer?.backgroundColor = newColors.selection.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        textView.selectedTextAttributes = [
            .backgroundColor: newColors.selection.withAlphaComponent(0.45),
            .foregroundColor: newColors.text,
        ]
        if !text.isEmpty {
            rerenderText()
        }
    }

    func setText(_ value: String) {
        isStreamingActive = false
        text = value
        rerenderText()
        onContentChanged?()
    }

    /// Returns a `@Sendable` closure safe to invoke from `LLMClient`'s network queue.
    func makeDeltaSink() -> @Sendable (String) -> Void {
        let buffer = streamBuffer
        return { [weak self] delta in
            guard buffer.append(delta) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.isStreamingActive = true
                    self?.renderLink?.isPaused = false
                }
            }
        }
    }

    func finishStreaming(_ finalText: String) {
        streamBuffer.reset()
        renderLink?.isPaused = true
        setText(finalText)
    }

    func teardown() {
        streamBuffer.reset()
        renderLink?.invalidate()
        renderLink = nil
    }

    func layoutContent(maxWidth: CGFloat) -> NSSize {
        let limit = role == .user ? (maxWidth * Self.maxUserWidthRatio).rounded() : maxWidth
        let availableWidth = max(1, limit - padding.width * 2)
        textContainer.size = NSSize(width: availableWidth, height: CGFloat.greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let textWidth = role == .user ? min(ceil(measuredLineWidth()), availableWidth) : availableWidth
        let textHeight = max(18, ceil(used.height))
        let size = NSSize(width: textWidth + padding.width * 2, height: textHeight + padding.height * 2)
        textView.frame = NSRect(origin: .zero, size: size)
        return size
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            teardown()
            return
        }
        if renderLink == nil {
            let link = displayLink(target: self, selector: #selector(flushStreamFrame))
            link.add(to: .main, forMode: .common)
            link.isPaused = !isStreamingActive
            renderLink = link
        }
    }

    @objc private func flushStreamFrame() {
        guard let batch = streamBuffer.drain() else {
            renderLink?.isPaused = true
            return
        }
        text += batch
        textStorage.append(ChatMarkdown.plain(batch, color: colors.text))
        onContentChanged?()
    }

    private func rerenderText() {
        if role == .user {
            textStorage.setAttributedString(ChatMarkdown.plain(text, color: colors.selectionText))
        } else if isStreamingActive {
            textStorage.setAttributedString(ChatMarkdown.plain(text, color: colors.text))
        } else {
            textStorage.setAttributedString(ChatMarkdown.render(text, colors: colors))
        }
    }

    private func measuredLineWidth() -> CGFloat {
        var widest: CGFloat = 0
        let range = layoutManager.glyphRange(for: textContainer)
        layoutManager.enumerateLineFragments(forGlyphRange: range) { _, usedRect, _, _, _ in
            widest = max(widest, usedRect.maxX)
        }
        return widest
    }

    private func configureTextView() {
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = padding
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.onTypingKey = { [weak self] event in self?.onTypedInto?(event) }
        textView.onCopyMessage = { [weak self] in
            guard let self, !self.text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(self.text, forType: .string)
        }
        textView.latestCodeProvider = { [weak self] in
            guard let self else { return nil }
            return ChatSession.lastFencedCodeBlock(in: self.text)
        }
        addSubview(textView)
    }
}

private final class ChatTextView: NSTextView {
    var onTypingKey: ((NSEvent) -> Void)?
    var onCopyMessage: (() -> Void)?
    var latestCodeProvider: (() -> String?)?

    override func keyDown(with event: NSEvent) {
        let isShortcut = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control)
        if !isShortcut, !(event.charactersIgnoringModifiers ?? "").isEmpty, let onTypingKey {
            onTypingKey(event)
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        var index = 0
        if latestCodeProvider?() != nil {
            let copyCode = NSMenuItem(title: "Copy Code Block", action: #selector(copyCodeBlockAction), keyEquivalent: "")
            copyCode.target = self
            menu.insertItem(copyCode, at: index)
            index += 1
        }
        let copyAll = NSMenuItem(title: "Copy Message", action: #selector(copyMessageAction), keyEquivalent: "")
        copyAll.target = self
        menu.insertItem(copyAll, at: index)
        index += 1
        menu.insertItem(.separator(), at: index)
        return menu
    }

    @objc private func copyMessageAction() {
        onCopyMessage?()
    }

    @objc private func copyCodeBlockAction() {
        guard let code = latestCodeProvider?() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }
}

// MARK: - Transcript Scroll Container

private final class ChatClipView: NSClipView {
    override var isFlipped: Bool { true }
}

private final class ChatTranscriptView: NSView {
    private static let spacing: CGFloat = 12
    override var isFlipped: Bool { true }

    private var messageViews: [ChatMessageView] = []
    var onLaidOut: (() -> Void)?

    func append(_ view: ChatMessageView) {
        messageViews.append(view)
        addSubview(view)
        needsLayout = true
    }

    func remove(_ view: ChatMessageView) {
        guard let index = messageViews.firstIndex(of: view) else { return }
        view.teardown()
        messageViews.remove(at: index)
        view.removeFromSuperview()
        needsLayout = true
    }

    func applyTheme(_ colors: ThemeColors) {
        messageViews.forEach { $0.applyTheme(colors) }
        needsLayout = true
    }

    func teardown() {
        messageViews.forEach { $0.teardown() }
    }

    override func layout() {
        super.layout()
        let width = max(1, superview?.bounds.width ?? bounds.width)
        var y: CGFloat = 4
        for view in messageViews {
            let size = view.layoutContent(maxWidth: width)
            let x = view.role == .user ? max(0, width - size.width) : 0
            view.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            y += size.height + Self.spacing
        }
        let height = max(0, y - Self.spacing + 4)
        if abs(frame.height - height) > 0.5 || abs(frame.width - width) > 0.5 {
            frame = NSRect(x: 0, y: 0, width: width, height: height)
        }
        onLaidOut?()
    }
}

// MARK: - Follow-up Composer

private final class ChatComposerView: NSTextView {
    private static let composerFont = NSFont.systemFont(ofSize: 13.5)
    private static let maxLines: CGFloat = 6

    var placeholder = "Ask a follow-up…"
    var placeholderColor: NSColor = .secondaryLabelColor {
        didSet { needsDisplay = true }
    }
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Void)?
    var onTextChanged: (() -> Void)?

    private lazy var lineHeight: CGFloat = layoutManager?.defaultLineHeight(for: Self.composerFont) ?? 17

    convenience init() {
        self.init(frame: .zero)
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        font = Self.composerFont
        drawsBackground = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
    }

    func heightThatFits(width: CGFloat) -> CGFloat {
        guard let container = textContainer, let manager = layoutManager else { return lineHeight }
        container.containerSize = NSSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let used = ceil(manager.usedRect(for: container).height)
        return min(max(used, lineHeight), ceil(lineHeight * Self.maxLines))
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChanged?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.composerFont,
            .foregroundColor: placeholderColor,
        ]
        (placeholder as NSString).draw(at: .zero, withAttributes: attrs)
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                super.insertNewlineIgnoringFieldEditor(nil)
            } else {
                onSubmit?()
            }
            return
        }
        if selector == #selector(cancelOperation(_:)) {
            onEscape?()
            return
        }
        super.doCommand(by: selector)
    }
}

private final class ChatContentView: NSView {
    var onLayout: (() -> Void)?
    var onDropFileURL: ((URL) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        return (urls?.isEmpty == false) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], let first = urls.first else { return false }
        onDropFileURL?(first)
        return true
    }
}

// MARK: - Floating Chat Window

/// A themed floating conversation window opened by `ai <prompt>`.
/// Stays above other apps by default so you can read commands beside your terminal;
/// unpinning (`⌃⌘T`) turns it into a normal window and gives Beacon a Dock icon.
@MainActor
final class ChatWindow: NSWindow, NSWindowDelegate {
    private(set) static var openWindows: [ChatWindow] = []
    /// Wired by `AppDelegate` so the titlebar gear icon opens Settings directly on the AI pane.
    static var onOpenAISettings: (() -> Void)?

    private static let defaultSize = NSSize(width: 490, height: 440)
    private static let padding: CGFloat = 12
    private static let rowSpacing: CGFloat = 6
    private static let sendButtonSize: CGFloat = 24
    private static let statusHeight: CGFloat = 16
    private static let attachmentBarHeight: CGFloat = 24
    private static let composerInset = NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 9)
    private static let cascadeStep: CGFloat = 26
    private static let cascadeCount: CGFloat = 6
    private static let titlebarButtonSize = NSSize(width: 24, height: 20)

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { !isFloating }

    private(set) var isFloating = true
    private let session = ChatSession()
    private var colors = ThemeColors.system

    private let effectView = NSVisualEffectView()
    private let content = ChatContentView()
    private let scrollView = NSScrollView()
    private let transcriptView = ChatTranscriptView()
    private let composerBox = NSView()
    private let composerScrollView = NSScrollView()
    private let composer = ChatComposerView()
    private let attachmentBar = NSView()
    private let attachmentIcon = NSImageView()
    private let attachmentLabel = NSTextField(labelWithString: "")
    private let attachmentClearButton = NSButton()
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let sendButton = NSButton()

    private let floatButton = NSButton()
    private let copyCodeButton = NSButton()
    private let copyTranscriptButton = NSButton()
    private let settingsButton = NSButton()

    private weak var activeAnswerView: ChatMessageView?
    private(set) var pendingAttachment: AIFileAttachment?
    private var lastSubmittedAttachment: AIFileAttachment?
    private var stickToBottom = true
    private var isStreaming = false
    private var statusResetWorkItem: DispatchWorkItem?

    /// Opens a new floating chat window with an optional pre-loaded file/folder
    /// attachment and immediately sends `prompt` if non-empty.
    @discardableResult
    static func start(prompt: String = "", attachment: AIFileAttachment? = nil) -> ChatWindow {
        let window = ChatWindow()
        openWindows.append(window)
        if let attachment {
            window.attach(attachment)
        }
        window.presentOnChosenScreen()
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            window.submit(trimmed)
        }
        return window
    }

    /// Re-applies the active Beacon theme across all open chat windows.
    static func applyThemeToAll() {
        for window in openWindows {
            window.applyTheme()
        }
    }

    convenience init() {
        self.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        delegate = self
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 340, height: 260)
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        title = "Ask AI — \(session.hostLabel)"

        configureTranscript()
        configureComposer()
        configureAttachmentBar()
        configureStatus()
        configureTitlebarAccessories()
        configureChrome()
        applyFloatingState()
        applyTheme()
    }

    func applyTheme() {
        let theme = Preferences.theme
        colors = theme.colors
        appearance = theme.appearance
        if let bg = colors.background {
            isOpaque = true
            backgroundColor = bg
            effectView.state = .inactive
            effectView.isHidden = true
        } else {
            isOpaque = false
            backgroundColor = .clear
            effectView.material = .windowBackground
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            effectView.isHidden = false
        }

        composer.textColor = colors.text
        composer.insertionPointColor = colors.text
        composer.placeholderColor = colors.secondaryText
        composerBox.layer?.backgroundColor = ChatMarkdown.codeBackgroundColor(for: colors).cgColor
        composerBox.layer?.borderColor = colors.separator.cgColor
        attachmentBar.layer?.backgroundColor = ChatMarkdown.codeBackgroundColor(for: colors).cgColor
        attachmentBar.layer?.borderColor = colors.separator.cgColor
        attachmentIcon.contentTintColor = colors.folder
        attachmentLabel.textColor = colors.text
        attachmentClearButton.contentTintColor = colors.secondaryText

        if statusLabel.textColor != .systemRed {
            statusLabel.textColor = colors.secondaryText
        }
        sendButton.contentTintColor = colors.text
        copyCodeButton.contentTintColor = colors.secondaryText
        copyTranscriptButton.contentTintColor = colors.secondaryText
        settingsButton.contentTintColor = colors.secondaryText
        updateFloatButtonAppearance()
        transcriptView.applyTheme(colors)
    }

    // MARK: Keyboard Equivalents (works without an active app menu bar)

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command, key == "w" {
            performClose(nil)
            return true
        }
        if mods == .command, key == "," {
            openSettingsPressed()
            return true
        }
        if mods == [.control, .command], key == "t" {
            toggleFloatOnTop(nil)
            return true
        }
        if mods == [.command, .shift], key == "c" {
            copyTranscriptPressed()
            return true
        }
        if mods == [.command, .shift], key == "k" {
            copyLatestCodePressed()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Floating vs. Regular Window Mode

    @objc func toggleFloatOnTop(_ sender: Any?) {
        isFloating.toggle()
        applyFloatingState()
        Self.refreshActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    private func applyFloatingState() {
        level = isFloating ? .floating : .normal
        collectionBehavior = isFloating ? [.fullScreenAuxiliary, .moveToActiveSpace] : [.fullScreenPrimary]
        isExcludedFromWindowsMenu = isFloating
        setAccessibilitySubrole(isFloating ? .floatingWindow : .standardWindow)
        styleMask = isFloating ? styleMask.subtracting(.miniaturizable) : styleMask.union(.miniaturizable)
        updateFloatButtonAppearance()
    }

    private func updateFloatButtonAppearance() {
        let symbol = isFloating ? "pin.fill" : "pin.slash"
        floatButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Float on Top")
        floatButton.contentTintColor = isFloating ? colors.text : colors.secondaryText
        floatButton.toolTip = isFloating ? "Unpin from top (⌃⌘T)" : "Float on top (⌃⌘T)"
    }

    private static func refreshActivationPolicy() {
        let wantsDockIcon = openWindows.contains { !$0.isFloating }
        let targetPolicy: NSApplication.ActivationPolicy = wantsDockIcon ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }
    }

    // MARK: Actions & Streaming Lifecycle

    func attach(_ attachment: AIFileAttachment) {
        pendingAttachment = attachment
        let symbol = attachment.isDirectory ? "folder.fill" : "doc.text.fill"
        attachmentIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        attachmentLabel.stringValue = attachment.badge
        attachmentBar.isHidden = false
        composer.placeholder = "Ask about \(attachment.displayName)… (or press ↩ to summarize)"
        composer.needsDisplay = true
        if session.messages.isEmpty {
            title = "Ask AI — \(attachment.displayName)"
        }
        refreshSendButtonEnabled()
        content.needsLayout = true
    }

    @objc private func clearAttachmentPressed() {
        pendingAttachment = nil
        attachmentBar.isHidden = true
        composer.placeholder = "Ask a follow-up…"
        composer.needsDisplay = true
        if session.messages.isEmpty {
            title = "Ask AI — \(session.hostLabel)"
        }
        refreshSendButtonEnabled()
        content.needsLayout = true
    }

    func submit(_ rawPrompt: String) {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isStreaming else { return }
        let attachment = pendingAttachment
        guard !trimmed.isEmpty || attachment != nil else { return }

        let question: String
        if !trimmed.isEmpty {
            question = trimmed
        } else if let attachment {
            question = attachment.isDirectory
                ? "Summarize what is inside this folder."
                : "Summarize and explain this file."
        } else {
            return
        }

        let displayPrompt: String
        let wirePrompt: String?
        if let attachment {
            displayPrompt = "📎 \(attachment.badge)\n\(question)"
            wirePrompt = "\(attachment.wireContext)\n\nQuestion: \(question)"
            lastSubmittedAttachment = attachment
            pendingAttachment = nil
            attachmentBar.isHidden = true
            composer.placeholder = "Ask a follow-up…"
        } else {
            displayPrompt = question
            wirePrompt = nil
            lastSubmittedAttachment = nil
        }

        let firstTurn = session.messages.isEmpty
        composer.string = ""
        content.needsLayout = true

        let userView = appendMessageView(role: .user)
        userView.setText(displayPrompt)

        let assistantView = appendMessageView(role: .assistant)
        activeAnswerView = assistantView

        setStreamingState(true)
        setStatus("Thinking…", isError: false)
        let deltaSink = assistantView.makeDeltaSink()

        session.send(displayPrompt, wirePrompt: wirePrompt) { [weak self, weak assistantView] event in
            switch event {
            case .text(let delta):
                deltaSink(delta)
            case .status(let line):
                MainActor.assumeIsolated {
                    self?.setStatus(line, isError: false)
                }
            case .finished(let fullAnswer):
                MainActor.assumeIsolated {
                    self?.lastSubmittedAttachment = nil
                    if firstTurn {
                        self?.updateWindowTitle(forFirstPrompt: attachment?.displayName ?? question)
                    }
                    self?.finishTurn(answer: fullAnswer, error: nil, view: assistantView)
                }
            case .failed(let errorMessage):
                MainActor.assumeIsolated {
                    if let saved = self?.lastSubmittedAttachment, self?.pendingAttachment == nil {
                        self?.attach(saved)
                    }
                    self?.lastSubmittedAttachment = nil
                    self?.finishTurn(answer: nil, error: errorMessage, view: assistantView)
                }
            }
        }
    }

    private func updateWindowTitle(forFirstPrompt prompt: String) {
        let singleLine = prompt.components(separatedBy: .newlines).first ?? prompt
        let prefix = singleLine.count > 44 ? String(singleLine.prefix(44)) + "…" : singleLine
        title = prefix
    }

    private func finishTurn(answer: String?, error: String?, view: ChatMessageView?) {
        setStreamingState(false)
        setStatus(error, isError: error != nil)
        makeFirstResponder(composer)
        activeAnswerView = nil

        if let view {
            let final = answer ?? view.text
            if final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcriptView.remove(view)
            } else {
                view.finishStreaming(final)
            }
        }
        refreshCopyButtons()
    }

    private func appendMessageView(role: ChatMessage.Role) -> ChatMessageView {
        let view = ChatMessageView(role: role, colors: colors)
        view.onContentChanged = { [weak self] in self?.transcriptContentChanged() }
        view.onTypedInto = { [weak self] event in self?.redirectTypingToComposer(event) }
        transcriptView.append(view)
        stickToBottom = true
        return view
    }

    private func transcriptContentChanged() {
        stickToBottom = stickToBottom || isScrolledNearBottom()
        transcriptView.needsLayout = true
    }

    private func isScrolledNearBottom() -> Bool {
        let visible = scrollView.contentView.documentVisibleRect
        return visible.maxY >= transcriptView.bounds.height - 12
    }

    private func scrollToBottomIfNeeded() {
        guard stickToBottom else { return }
        let targetY = max(0, transcriptView.bounds.height - scrollView.contentView.bounds.height)
        guard abs(scrollView.contentView.bounds.origin.y - targetY) > 0.5 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func setStreamingState(_ active: Bool) {
        isStreaming = active
        let symbol = active ? "stop.circle.fill" : "arrow.up.circle.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        sendButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: active ? "Stop" : "Send")?
            .withSymbolConfiguration(config)
        sendButton.toolTip = active ? "Stop streaming (⎋)" : "Send (↩)"
        if active {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        refreshSendButtonEnabled()
    }

    private func refreshSendButtonEnabled() {
        sendButton.isEnabled = isStreaming
            || pendingAttachment != nil
            || composer.string.contains(where: { !$0.isWhitespace })
    }

    private func refreshCopyButtons() {
        copyTranscriptButton.isEnabled = !session.messages.isEmpty
        copyCodeButton.isHidden = session.latestCodeBlock() == nil
    }

    private func setStatus(_ text: String?, isError: Bool, transientSeconds: TimeInterval? = nil) {
        statusResetWorkItem?.cancel()
        statusResetWorkItem = nil
        let wasHidden = statusLabel.isHidden
        let message = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        statusLabel.stringValue = message
        statusLabel.textColor = isError ? .systemRed : colors.secondaryText
        statusLabel.isHidden = message.isEmpty
        spinner.isHidden = message.isEmpty || isError || !isStreaming
        if wasHidden != statusLabel.isHidden {
            content.needsLayout = true
        }
        if let transientSeconds, !message.isEmpty {
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isStreaming else { return }
                    self.setStatus(nil, isError: false)
                }
            }
            statusResetWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + transientSeconds, execute: item)
        }
    }

    @objc private func sendButtonPressed() {
        if session.isStreaming {
            session.cancel()
        } else {
            submit(composer.string)
        }
    }

    private func handleComposerEscape() {
        if session.isStreaming {
            session.cancel()
        } else if pendingAttachment != nil, composer.string.isEmpty {
            clearAttachmentPressed()
        } else if composer.string.isEmpty {
            performClose(nil)
        }
    }

    @objc private func copyTranscriptPressed() {
        let markdown = session.transcript()
        guard !markdown.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        setStatus("Copied conversation transcript", isError: false, transientSeconds: 1.8)
    }

    @objc private func copyLatestCodePressed() {
        guard let code = session.latestCodeBlock() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        setStatus("Copied code block to clipboard", isError: false, transientSeconds: 1.8)
    }

    @objc private func openSettingsPressed() {
        Self.onOpenAISettings?()
    }

    private func redirectTypingToComposer(_ event: NSEvent) {
        makeFirstResponder(composer)
        composer.keyDown(with: event)
    }

    // MARK: Layout & Setup

    private func presentOnChosenScreen() {
        let screen = Self.preferredScreen()
        let visible = screen.visibleFrame
        let step = CGFloat(Self.openWindows.count - 1).truncatingRemainder(dividingBy: Self.cascadeCount) * Self.cascadeStep
        let x = (visible.midX - frame.width * 0.5 + step).rounded()
        let y = (visible.midY - frame.height * 0.5 - step).rounded()
        setFrameOrigin(NSPoint(
            x: min(max(visible.minX, x), visible.maxX - frame.width),
            y: max(visible.minY, min(y, visible.maxY - frame.height))
        ))
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(composer)
    }

    private static func preferredScreen() -> NSScreen {
        switch Preferences.launcherScreen {
        case .mouse:
            let mouse = NSEvent.mouseLocation
            if let hit = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
                return hit
            }
        case .activeWindow:
            if let keyScreen = NSApp.keyWindow?.screen {
                return keyScreen
            }
        case .primary:
            break
        }
        return NSScreen.screens.first ?? NSScreen.main!
    }

    private func configureChrome() {
        effectView.autoresizingMask = [.width, .height]
        content.autoresizingMask = [.width, .height]
        content.onLayout = { [weak self] in self?.layoutContents() }
        content.onDropFileURL = { [weak self] url in
            guard let attachment = AIFileAttachment.fromPath(url.path) else { return }
            self?.attach(attachment)
        }

        let root = NSView(frame: NSRect(origin: .zero, size: Self.defaultSize))
        effectView.frame = root.bounds
        content.frame = root.bounds
        content.subviews = [scrollView, spinner, statusLabel, attachmentBar, composerBox, sendButton]
        root.subviews = [effectView, content]
        contentView = root
    }

    private func configureTranscript() {
        scrollView.contentView = ChatClipView()
        scrollView.documentView = transcriptView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        transcriptView.onLaidOut = { [weak self] in self?.scrollToBottomIfNeeded() }

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(transcriptBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @objc private func transcriptBoundsDidChange() {
        stickToBottom = isScrolledNearBottom()
    }

    private func configureComposer() {
        composer.onSubmit = { [weak self] in
            guard let self else { return }
            self.submit(self.composer.string)
        }
        composer.onEscape = { [weak self] in self?.handleComposerEscape() }
        composer.onTextChanged = { [weak self] in
            guard let self else { return }
            self.refreshSendButtonEnabled()
            self.content.needsLayout = true
        }

        composerScrollView.documentView = composer
        composerScrollView.drawsBackground = false
        composerScrollView.hasVerticalScroller = true
        composerScrollView.autohidesScrollers = true
        composerScrollView.scrollerStyle = .overlay

        composerBox.wantsLayer = true
        composerBox.layer?.cornerRadius = 9
        composerBox.layer?.cornerCurve = .continuous
        composerBox.layer?.borderWidth = 1
        composerBox.addSubview(composerScrollView)

        sendButton.target = self
        sendButton.action = #selector(sendButtonPressed)
        sendButton.isBordered = false
        sendButton.imagePosition = .imageOnly
        setStreamingState(false)
    }

    private func configureAttachmentBar() {
        attachmentBar.wantsLayer = true
        attachmentBar.layer?.cornerRadius = 7
        attachmentBar.layer?.cornerCurve = .continuous
        attachmentBar.layer?.borderWidth = 1
        attachmentBar.isHidden = true

        attachmentIcon.imageScaling = .scaleProportionallyDown
        attachmentLabel.font = .systemFont(ofSize: 12, weight: .medium)
        attachmentLabel.lineBreakMode = .byTruncatingMiddle

        attachmentClearButton.target = self
        attachmentClearButton.action = #selector(clearAttachmentPressed)
        attachmentClearButton.isBordered = false
        attachmentClearButton.imagePosition = .imageOnly
        attachmentClearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove attachment")
        attachmentClearButton.toolTip = "Detach file (⎋)"

        attachmentBar.subviews = [attachmentIcon, attachmentLabel, attachmentClearButton]
    }

    private func configureStatus() {
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.isHidden = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
    }

    private func configureTitlebarAccessories() {
        configureTitlebarButton(copyCodeButton, symbol: "curlybraces", action: #selector(copyLatestCodePressed),
                                tooltip: "Copy latest code block (⇧⌘K)")
        copyCodeButton.isHidden = true

        configureTitlebarButton(copyTranscriptButton, symbol: "doc.on.doc", action: #selector(copyTranscriptPressed),
                                tooltip: "Copy conversation transcript (⇧⌘C)")
        copyTranscriptButton.isEnabled = false

        configureTitlebarButton(floatButton, symbol: "pin.fill", action: #selector(toggleFloatOnTop(_:)),
                                tooltip: "Unpin from top (⌃⌘T)")

        configureTitlebarButton(settingsButton, symbol: "gearshape", action: #selector(openSettingsPressed),
                                tooltip: "AI Settings (⌘,)")

        let stack = NSStackView(views: [copyCodeButton, copyTranscriptButton, floatButton, settingsButton])
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 8)

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = stack
        accessory.layoutAttribute = .right
        addTitlebarAccessoryViewController(accessory)
    }

    private func configureTitlebarButton(_ button: NSButton, symbol: String, action: Selector, tooltip: String) {
        button.target = self
        button.action = action
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.toolTip = tooltip
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Self.titlebarButtonSize.width),
            button.heightAnchor.constraint(equalToConstant: Self.titlebarButtonSize.height),
        ])
    }

    private func layoutContents() {
        let width = content.bounds.width
        let composerWidth = max(120, width - Self.padding * 2 - Self.sendButtonSize - Self.rowSpacing)
        let innerWidth = max(60, composerWidth - Self.composerInset.left - Self.composerInset.right)
        let textHeight = composer.heightThatFits(width: innerWidth)
        let boxHeight = textHeight + Self.composerInset.top + Self.composerInset.bottom
        let rowHeight = max(boxHeight, Self.sendButtonSize)

        composerBox.frame = NSRect(
            x: Self.padding,
            y: Self.padding + (rowHeight - boxHeight) * 0.5,
            width: composerWidth,
            height: boxHeight
        )
        composerScrollView.frame = NSRect(
            x: Self.composerInset.left,
            y: Self.composerInset.bottom,
            width: innerWidth,
            height: textHeight
        )
        sendButton.frame = NSRect(
            x: width - Self.padding - Self.sendButtonSize,
            y: Self.padding + (rowHeight - Self.sendButtonSize) * 0.5,
            width: Self.sendButtonSize,
            height: Self.sendButtonSize
        )

        var nextBottom = Self.padding + rowHeight + Self.rowSpacing
        if !attachmentBar.isHidden {
            attachmentBar.frame = NSRect(
                x: Self.padding,
                y: nextBottom,
                width: composerWidth,
                height: Self.attachmentBarHeight
            )
            attachmentIcon.frame = NSRect(x: 8, y: 4, width: 15, height: 16)
            attachmentClearButton.frame = NSRect(x: composerWidth - 22, y: 4, width: 16, height: 16)
            attachmentLabel.frame = NSRect(
                x: 27,
                y: 4,
                width: max(0, composerWidth - 53),
                height: 16
            )
            nextBottom += Self.attachmentBarHeight + Self.rowSpacing
        }
        if !statusLabel.isHidden {
            if !spinner.isHidden {
                spinner.frame = NSRect(x: Self.padding, y: nextBottom, width: Self.statusHeight, height: Self.statusHeight)
            }
            let labelX = spinner.isHidden ? Self.padding : Self.padding + Self.statusHeight + 6
            statusLabel.frame = NSRect(
                x: labelX,
                y: nextBottom,
                width: max(0, width - labelX - Self.padding),
                height: Self.statusHeight
            )
            nextBottom += Self.statusHeight + Self.rowSpacing
        }

        let topLimit = contentLayoutRect.maxY
        scrollView.frame = NSRect(
            x: Self.padding,
            y: nextBottom,
            width: max(1, width - Self.padding * 2),
            height: max(0, topLimit - nextBottom - 4)
        )
        transcriptView.needsLayout = true
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        statusResetWorkItem?.cancel()
        session.cancel()
        transcriptView.teardown()
        NotificationCenter.default.removeObserver(self)
        Self.openWindows.removeAll { $0 === self }
        Self.refreshActivationPolicy()
    }
}
