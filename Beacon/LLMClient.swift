import Foundation
import Security

// MARK: - Launcher Query

/// Recognises `ai` and `ai <prompt>` typed into the launcher search field.
/// Bare words starting with "ai" (such as "airdrop") stay ordinary searches.
struct AIQuery: Equatable, Sendable {
    /// Prompt text after `ai `, or empty when the user only typed `ai`.
    let prompt: String

    init?(_ query: String) {
        let trimmedLeading = query.drop(while: \.isWhitespace)
        let lowered = trimmedLeading.lowercased()
        if lowered == "ai" {
            self.prompt = ""
            return
        }
        guard lowered.hasPrefix("ai ") || lowered.hasPrefix("ai\t") else {
            return nil
        }
        self.prompt = trimmedLeading.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Replaces `@clip` tokens with `clipboardText`, or appends it as a fenced
    /// context block when `attachClipboard` is requested explicitly.
    func resolvedPrompt(clipboardText: String?, attachClipboard: Bool = false) -> String {
        let clip = clipboardText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !clip.isEmpty, prompt.range(of: "@clip", options: .caseInsensitive) != nil {
            return prompt.replacingOccurrences(
                of: "@clip",
                with: "\n```\n\(clip)\n```\n",
                options: .caseInsensitive
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if attachClipboard, !clip.isEmpty {
            if prompt.isEmpty {
                return clip
            }
            return "\(prompt)\n\n```\n\(clip)\n```"
        }
        return prompt
    }
}

// MARK: - Keychain

/// Stores the optional LLM API key in the macOS Keychain rather than
/// `UserDefaults` so bearer secrets never sit in plaintext plist files.
@MainActor
enum LLMKeychain {
    private static let service = (Bundle.main.bundleIdentifier ?? "dev.beacon.Beacon") + ".llm"
    private static let account = "api-key"
    /// Cached after the first read so the Keychain is queried at most once per launch.
    private static var cachedKey: String?
    private static var didReadKey = false

    #if SELFTEST
    static var useTestOverride = false
    static var testOverrideKey: String?
    #endif

    /// Checks whether a key exists without reading its secret payload (`kSecReturnData`),
    /// avoiding any Keychain authorization prompt when simply opening Settings.
    static func hasKey() -> Bool {
        #if SELFTEST
        if useTestOverride { return !(testOverrideKey ?? "").isEmpty }
        #endif
        if didReadKey { return !(cachedKey ?? "").isEmpty }
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// Reads the stored API key when sending a request, or nil if none is set.
    static func apiKey() -> String? {
        #if SELFTEST
        if useTestOverride {
            let key = testOverrideKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return key.isEmpty ? nil : key
        }
        #endif
        if didReadKey { return cachedKey }
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess,
           let data = item as? Data,
           let raw = String(data: data, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            cachedKey = trimmed.isEmpty ? nil : trimmed
            didReadKey = true
            return cachedKey
        }
        if status == errSecItemNotFound {
            cachedKey = nil
            didReadKey = true
        }
        return nil
    }

    /// Saves or clears the API key in place. Returns false only if Keychain rejected the write.
    @discardableResult
    static func setKey(_ rawKey: String) -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        #if SELFTEST
        if useTestOverride {
            testOverrideKey = key.isEmpty ? nil : key
            return true
        }
        #endif
        cachedKey = key.isEmpty ? nil : key
        didReadKey = true
        guard !key.isEmpty else {
            let status = SecItemDelete(baseQuery() as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(key.utf8)
        let update = [kSecValueData as String: data] as CFDictionary
        if SecItemUpdate(baseQuery() as CFDictionary, update) == errSecSuccess {
            return true
        }
        var attributes = baseQuery()
        attributes[kSecValueData as String] = data
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

// MARK: - File & Folder Context Loader

/// A file, folder, or clipboard snippet attached to a chat message.
/// Sized conservatively (~8 KB max) so 4,096-token local `llama-server` slots
/// still have plenty of room for system instructions, the question, and the reply.
struct AIFileAttachment: Equatable, Sendable {
    /// Short badge label shown in the attachment pill and user message bubble
    /// (e.g. `"Makefile · 1.6 KB"` or `"app.log · last 6.8 KB of 140 KB"`).
    let badge: String
    /// Short name for composer placeholder (e.g. `"Makefile"`).
    let displayName: String
    /// Whether this attachment represents a directory listing.
    let isDirectory: Bool
    /// Full Markdown context block sent to the LLM on the wire.
    let wireContext: String

    private static let maxChars = 8_000
    private static let logHeadChars = 1_200
    private static let logTailChars = 6_600
    private static let codeHeadChars = 6_200
    private static let codeTailChars = 1_600
    private static let maxReadBytes = 256 * 1024
    private static let maxFolderEntries = 60

    private static let logExtensions: Set<String> = ["log", "out", "err"]

    /// Builds an attachment from a path on disk (file, folder, or bundle).
    static func fromPath(_ rawPath: String) -> AIFileAttachment? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let abbrev = (expanded as NSString).abbreviatingWithTildeInPath
        let name = (expanded as NSString).lastPathComponent
        var info = Darwin.stat()
        guard stat(expanded, &info) == 0 else { return nil }

        let isDir = (info.st_mode & S_IFMT) == S_IFDIR
        let ext = (name as NSString).pathExtension.lowercased()
        // Treat `.app` bundles as metadata/bundle entries rather than dumping Contents/.
        if isDir, ext != "app" {
            return makeDirectoryAttachment(path: expanded, abbrev: abbrev, name: name)
        }
        if isDir, ext == "app" {
            let wire = """
            Attached macOS application bundle: `\(abbrev)` (`\(expanded)`)
            """
            return AIFileAttachment(badge: "\(name) · App", displayName: name, isDirectory: false, wireContext: wire)
        }
        return makeFileAttachment(path: expanded, abbrev: abbrev, name: name, ext: ext, size: Int64(info.st_size), mode: info.st_mode)
    }

    /// Builds an attachment from an in-memory clipboard snippet.
    static func fromClipboardText(_ rawText: String) -> AIFileAttachment? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lineCount = trimmed.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        let clipped = trimmed.count > maxChars
            ? String(trimmed.prefix(codeHeadChars)) + "\n… [truncated clipboard snippet] …\n" + String(trimmed.suffix(codeTailChars))
            : trimmed
        let badge = lineCount > 1 ? "Clipboard · \(lineCount) lines" : "Clipboard · \(trimmed.count) chars"
        let wire = "Attached clipboard text:\n```\n\(clipped)\n```"
        return AIFileAttachment(badge: badge, displayName: "clipboard text", isDirectory: false, wireContext: wire)
    }

    private static func makeDirectoryAttachment(path: String, abbrev: String, name: String) -> AIFileAttachment {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(atPath: path))?.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        } ?? []
        let visible = entries.filter { !$0.hasPrefix(".") }
        let chosen = (visible.isEmpty ? entries : visible).prefix(maxFolderEntries)

        var lines: [String] = []
        for item in chosen {
            let full = (path as NSString).appendingPathComponent(item)
            var st = Darwin.stat()
            if lstat(full, &st) == 0 {
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    lines.append("\(item)/")
                case S_IFLNK:
                    let dest = (try? fm.destinationOfSymbolicLink(atPath: full)) ?? "?"
                    lines.append("\(item) -> \(dest)")
                default:
                    lines.append("\(item)  (\(humanBytes(Int64(st.st_size))))")
                }
            } else {
                lines.append(item)
            }
        }
        if entries.count > chosen.count {
            lines.append("… and \(entries.count - chosen.count) more entries")
        }
        let listing = lines.isEmpty ? "(empty directory)" : lines.joined(separator: "\n")
        let wire = """
        Attached folder: `\(abbrev)/` (full path: `\(path)`)
        Entries (\(entries.count) total):
        ```text
        \(listing)
        ```
        """
        return AIFileAttachment(
            badge: "\(name)/ · \(entries.count) items",
            displayName: "\(name)/",
            isDirectory: true,
            wireContext: wire
        )
    }

    private static func makeFileAttachment(
        path: String, abbrev: String, name: String, ext: String, size: Int64, mode: mode_t
    ) -> AIFileAttachment {
        let sizeText = humanBytes(size)
        guard size > 0 else {
            let wire = "Attached file: `\(abbrev)` (full path: `\(path)`, 0 bytes — empty file)."
            return AIFileAttachment(badge: "\(name) · empty", displayName: name, isDirectory: false, wireContext: wire)
        }

        // Read head (and tail when large) without pulling multi-hundred-MB files into memory.
        guard let handle = FileHandle(forReadingAtPath: path) else {
            let wire = "Attached file: `\(abbrev)` (full path: `\(path)`, \(sizeText) — could not read contents)."
            return AIFileAttachment(badge: "\(name) · \(sizeText)", displayName: name, isDirectory: false, wireContext: wire)
        }
        defer { try? handle.close() }

        let headData = (try? handle.read(upToCount: min(Int(size), maxReadBytes))) ?? Data()
        if isLikelyBinary(headData) {
            let execNote = (mode & 0o111 != 0) ? ", executable" : ""
            let kindNote = ext.isEmpty ? "binary file" : ".\(ext) binary file"
            let wire = """
            Attached file metadata (binary contents not embedded):
            - Path: `\(abbrev)` (`\(path)`)
            - Kind: \(kindNote)\(execNote)
            - Size: \(sizeText) (\(size) bytes)
            """
            return AIFileAttachment(
                badge: "\(name) · \(sizeText) (metadata)",
                displayName: name,
                isDirectory: false,
                wireContext: wire
            )
        }

        let isLog = logExtensions.contains(ext) || name.lowercased().contains(".log")
        var tailData = Data()
        if size > Int64(headData.count) {
            let tailBytes = 32 * 1024
            let offset = UInt64(max(0, size - Int64(tailBytes)))
            try? handle.seek(toOffset: offset)
            tailData = (try? handle.readToEnd()) ?? Data()
        }

        let headText = decodeText(headData)
        let lang = ext.isEmpty ? "text" : ext

        if tailData.isEmpty, headText.count <= maxChars {
            let wire = """
            Attached file: `\(abbrev)` (`\(sizeText)`)
            ```\(lang)
            \(headText)
            ```
            """
            return AIFileAttachment(
                badge: "\(name) · \(sizeText)",
                displayName: name,
                isDirectory: false,
                wireContext: wire
            )
        }

        let fullTailSource = tailData.isEmpty ? headText : decodeText(tailData)
        let keepHead = isLog ? logHeadChars : codeHeadChars
        let keepTail = isLog ? logTailChars : codeTailChars
        let headSlice = String(headText.prefix(keepHead))
        let tailSlice = String(fullTailSource.suffix(keepTail))
        let excerptLabel = isLog ? "head + last \(humanBytes(Int64(tailSlice.utf8.count))) of \(sizeText)" : "excerpt of \(sizeText)"
        let wire = """
        Attached file: `\(abbrev)` (total size: \(sizeText); showing head + tail excerpt)
        ```\(lang)
        \(headSlice)
        … [truncated middle of \(name) (\(sizeText))] …
        \(tailSlice)
        ```
        """
        return AIFileAttachment(
            badge: "\(name) · \(excerptLabel)",
            displayName: name,
            isDirectory: false,
            wireContext: wire
        )
    }

    private static func isLikelyBinary(_ sample: Data) -> Bool {
        let checkCount = min(sample.count, 4096)
        guard checkCount > 0 else { return false }
        var suspicious = 0
        for byte in sample.prefix(checkCount) {
            if byte == 0 { return true }
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) {
                suspicious += 1
            }
        }
        return suspicious * 10 > checkCount
    }

    private static func decodeText(_ data: Data) -> String {
        String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    private static func humanBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 {
            return kb < 10 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
        }
        let mb = kb / 1024
        if mb < 1024 {
            return String(format: "%.1f MB", mb)
        }
        return String(format: "%.1f GB", mb / 1024)
    }
}

// MARK: - Conversation Model

struct ChatMessage: Sendable, Equatable {
    enum Role: String, Sendable {
        case user
        case assistant
    }

    let role: Role
    /// Compact text shown in the UI transcript and copied with Copy Transcript.
    var text: String
    /// Full payload sent to the LLM API (includes attached file contents when present).
    var wireText: String

    init(role: Role, text: String, wireText: String? = nil) {
        self.role = role
        self.text = text
        self.wireText = wireText ?? text
    }
}

struct LLMConfiguration: Sendable {
    let endpoint: String
    let model: String
    let systemPrompt: String
    let apiKey: String?

    static let defaultSystemPrompt =
        "Answer concisely in Markdown. When asked for a command or code, lead with the exact code block first, followed by a brief explanation."
}

enum LLMEvent: Sendable {
    /// A line of reasoning / thinking progress shown before or during generation.
    case status(String)
    /// An answer delta delivered directly on the parsing queue so UI can batch per frame.
    case text(String)
    /// Full completed answer delivered on the main actor (including early user stop).
    case finished(String)
    /// Human-readable error delivered on the main actor.
    case failed(String)
}

/// Owns one conversation's message history and active streaming request.
/// Captures endpoint, model, and system prompt when the window opens so mid-chat
/// edits in Settings do not swap servers mid-conversation.
@MainActor
final class ChatSession {
    private(set) var endpoint: String
    private(set) var model: String
    private(set) var systemPrompt: String
    private(set) var messages: [ChatMessage] = []
    private var client: LLMClient?

    var isStreaming: Bool { client != nil }

    /// Short label for the connected host (e.g. `wallfacer.local:9931`).
    var hostLabel: String {
        LLMClient.hostSummary(for: endpoint, model: model)
    }

    init() {
        self.endpoint = Preferences.llmEndpoint
        self.model = Preferences.llmModel
        self.systemPrompt = Preferences.llmSystemPrompt
    }

    /// Re-reads endpoint/model/systemPrompt from Preferences if no messages have
    /// succeeded yet (so fixing a typo in Settings → AI lets you retry in the same window).
    private func refreshConfigIfEmpty() {
        if messages.isEmpty {
            endpoint = Preferences.llmEndpoint
            model = Preferences.llmModel
            systemPrompt = Preferences.llmSystemPrompt
        }
    }

    /// Sends `prompt` (with optional `wirePrompt` carrying attached file contents)
    /// and delivers `.text` on the background SSE queue and all other events on `@MainActor`.
    func send(_ prompt: String, wirePrompt: String? = nil, onEvent: @escaping @Sendable (LLMEvent) -> Void) {
        refreshConfigIfEmpty()
        let normalized = LLMClient.normalizeEndpoint(endpoint)
        guard !normalized.isEmpty else {
            onEvent(.failed("No LLM server URL set. Add one in Settings → AI (for example http://wallfacer.local:9931)."))
            return
        }
        let config = LLMConfiguration(
            endpoint: normalized,
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            systemPrompt: systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: LLMKeychain.apiKey()
        )
        messages.append(ChatMessage(role: .user, text: prompt, wireText: wirePrompt))
        let snapshot = messages
        let activeClient = LLMClient()
        self.client = activeClient

        activeClient.send(messages: snapshot, configuration: config) { [weak self] event in
            switch event {
            case .text:
                onEvent(event)
            case .status, .finished, .failed:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.record(event)
                        onEvent(event)
                    }
                }
            }
        }
    }

    func cancel() {
        client?.cancel()
    }

    /// Formats the conversation as Markdown for copying to the clipboard.
    func transcript() -> String {
        messages.map { "**\($0.role == .user ? "You" : "AI")**\n\n\($0.text)" }
            .joined(separator: "\n\n")
    }

    /// Extracts the last fenced code block from the latest assistant reply, if any.
    func latestCodeBlock() -> String? {
        for message in messages.reversed() where message.role == .assistant {
            if let block = Self.lastFencedCodeBlock(in: message.text) {
                return block
            }
        }
        return nil
    }

    static func lastFencedCodeBlock(in markdown: String) -> String? {
        var lastBlock: String?
        var current: [String]?
        for line in markdown.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if let collected = current {
                    let joined = collected.joined(separator: "\n").trimmingCharacters(in: .newlines)
                    if !joined.isEmpty { lastBlock = joined }
                    current = nil
                } else {
                    current = []
                }
            } else if current != nil {
                current?.append(line)
            }
        }
        if let collected = current {
            let joined = collected.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { lastBlock = joined }
        }
        return lastBlock
    }

    private func record(_ event: LLMEvent) {
        switch event {
        case .finished(let answer):
            client = nil
            let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                messages.append(ChatMessage(role: .assistant, text: answer))
            } else if messages.last?.role == .user {
                messages.removeLast()
            }
        case .failed:
            client = nil
            // Drop the unanswered user message so retrying doesn't duplicate it.
            if messages.last?.role == .user {
                messages.removeLast()
            }
        case .status, .text:
            break
        }
    }
}

// MARK: - Streaming SSE Client

/// Single-use OpenAI-compatible `/v1/chat/completions` streaming client.
/// All mutable parsing state lives exclusively on `delegateQueue` (max concurrency 1).
final class LLMClient: NSObject, @unchecked Sendable {
    private static let dataPrefix = Data("data:".utf8)
    private static let doneSentinel = Data("[DONE]".utf8)
    private static let openThinkTag = "<think>"
    private static let closeThinkTag = "</think>"

    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "dev.beacon.Beacon.llm-stream"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private var task: URLSessionDataTask?
    private var handler: (@Sendable (LLMEvent) -> Void)?
    private var pendingBytes = Data()
    private var answer = ""
    private var partialStatusLine = ""
    private var hasEmittedStatus = false
    private var errorStatus: Int?
    private var errorBody = Data()
    private var isFinished = false

    // Inline `<think>...</think>` state for local reasoning models (llama.cpp, Ollama).
    private var insideThinkTag = false
    private var thinkTagBuffer = ""
    private var hasStartedVisibleContent = false

    /// Normalizes user-entered server URLs:
    /// - Adds `http://` when no scheme was typed (`wallfacer.local:9931` -> `http://wallfacer.local:9931`)
    /// - Strips trailing slashes and accidental `/v1` or `/v1/chat/completions` suffixes
    static func normalizeEndpoint(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if !text.lowercased().hasPrefix("http://"), !text.lowercased().hasPrefix("https://") {
            text = "http://" + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        let suffixes = ["/v1/chat/completions", "/v1/models", "/v1"]
        for suffix in suffixes where text.lowercased().hasSuffix(suffix) {
            text.removeLast(suffix.count)
            while text.hasSuffix("/") { text.removeLast() }
            break
        }
        return text
    }

    /// Short `host:port · model` summary for subtitles and window headers.
    static func hostSummary(for rawEndpoint: String, model: String) -> String {
        let normalized = normalizeEndpoint(rawEndpoint)
        guard !normalized.isEmpty, let url = URL(string: normalized), let host = url.host, !host.isEmpty else {
            return "Not configured — Settings → AI"
        }
        let hostPort: String
        if let port = url.port {
            hostPort = "\(host):\(port)"
        } else {
            hostPort = host
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedModel.isEmpty ? hostPort : "\(hostPort) · \(trimmedModel)"
    }

    func send(
        messages: [ChatMessage],
        configuration: LLMConfiguration,
        handler: @escaping @Sendable (LLMEvent) -> Void
    ) {
        self.handler = handler
        guard let url = URL(string: configuration.endpoint + "/v1/chat/completions"),
              let host = url.host, !host.isEmpty
        else {
            handler(.failed("Invalid server URL \"\(configuration.endpoint)\". Check Settings → AI."))
            return
        }

        var wireMessages: [[String: String]] = []
        if !configuration.systemPrompt.isEmpty {
            wireMessages.append(["role": "system", "content": configuration.systemPrompt])
        }
        for message in messages {
            wireMessages.append(["role": message.role.rawValue, "content": message.wireText])
        }

        var body: [String: Any] = [
            "stream": true,
            "messages": wireMessages,
        ]
        // `llama-server` serves its loaded model when `model` is omitted; multi-model
        // servers (Ollama, LM Studio, OpenAI) receive it whenever configured.
        if !configuration.model.isEmpty {
            body["model"] = configuration.model
        }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            handler(.failed("Could not encode chat request."))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let key = configuration.apiKey, !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = bodyData

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 120
        sessionConfig.timeoutIntervalForResource = 900
        sessionConfig.urlCache = nil

        let session = URLSession(configuration: sessionConfig, delegate: self, delegateQueue: queue)
        let dataTask = session.dataTask(with: request)
        self.task = dataTask
        dataTask.resume()
    }

    func cancel() {
        task?.cancel()
    }

    // MARK: Model Discovery / Connection Test

    struct ConnectionReport: Sendable {
        let models: [String]
        let summary: String
    }

    enum ConnectionError: LocalizedError, Sendable {
        case invalidURL
        case badStatus(Int, String)

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                "Enter a valid server URL (for example http://wallfacer.local:9931)."
            case .badStatus(let code, let detail):
                if !detail.isEmpty {
                    "HTTP \(code): \(detail)"
                } else if code == 401 || code == 403 {
                    "Authentication failed (HTTP \(code)). Check the API key."
                } else {
                    "Server returned HTTP \(code)."
                }
            }
        }
    }

    /// Queries `GET <endpoint>/v1/models` to verify connectivity/auth and discover
    /// available model IDs on `llama-server`, Ollama, LM Studio, vLLM, or OpenAI.
    static func testConnection(
        endpoint rawEndpoint: String,
        apiKey: String?,
        completion: @escaping @MainActor @Sendable (Result<ConnectionReport, Error>) -> Void
    ) {
        let base = normalizeEndpoint(rawEndpoint)
        guard !base.isEmpty, let url = URL(string: base + "/v1/models"), let host = url.host, !host.isEmpty else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(.failure(ConnectionError.invalidURL)) }
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            let result: Result<ConnectionReport, Error>
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let detail = Self.extractErrorMessage(from: data ?? Data()) ?? ""
                result = .failure(ConnectionError.badStatus(http.statusCode, detail))
            } else {
                let models = Self.parseModelIDs(from: data ?? Data())
                let hostText = url.port.map { "\(host):\($0)" } ?? host
                let summary: String
                if let first = models.first {
                    let cleanName = (first as NSString).lastPathComponent
                    summary = models.count == 1
                        ? "Connected to \(hostText) (\(cleanName))"
                        : "Connected to \(hostText) (\(models.count) models available)"
                } else {
                    summary = "Connected to \(hostText)"
                }
                result = .success(ConnectionReport(models: models, summary: summary))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(result) }
            }
        }.resume()
    }

    private static func parseModelIDs(from data: Data) -> [String] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var ids: [String] = []
        if let list = json["data"] as? [[String: Any]] {
            for entry in list {
                if let id = entry["id"] as? String, !id.isEmpty, !ids.contains(id) {
                    ids.append(id)
                }
            }
        } else if let list = json["models"] as? [[String: Any]] {
            for entry in list {
                let id = (entry["id"] as? String) ?? (entry["name"] as? String) ?? ""
                if !id.isEmpty, !ids.contains(id) {
                    ids.append(id)
                }
            }
        }
        return ids
    }

    fileprivate static func extractErrorMessage(from data: Data) -> String? {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let err = payload["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let err = payload["error"] as? String, !err.isEmpty {
            return err
        }
        if let msg = payload["message"] as? String, !msg.isEmpty {
            return msg
        }
        return nil
    }

    // MARK: SSE Parsing (runs on `queue`)

    private func consumeLine(_ line: Data.SubSequence) {
        guard line.starts(with: Self.dataPrefix) else { return }
        let payload = line.dropFirst(Self.dataPrefix.count).drop { $0 == 0x20 }
        if payload.elementsEqual(Self.doneSentinel) {
            flushThinkBufferAtEnd()
            finish(nil)
            return
        }
        guard let event = (try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any] else {
            return
        }
        if let errMsg = Self.extractErrorMessage(from: Data(payload)), event["choices"] == nil {
            finish(errMsg)
            return
        }
        guard let choices = event["choices"] as? [[String: Any]],
              let first = choices.first
        else { return }

        if let delta = first["delta"] as? [String: Any] {
            if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
               !reasoning.isEmpty {
                appendStatus(reasoning)
            }
            if let content = delta["content"] as? String, !content.isEmpty {
                consumeContentDelta(content)
            }
        } else if let message = first["message"] as? [String: Any],
                  let content = message["content"] as? String, !content.isEmpty, answer.isEmpty {
            // Fallback in case a server ignores `"stream": true` and returns a single JSON body.
            consumeContentDelta(content)
        }
    }

    /// Separates inline `<think>...</think>` blocks emitted by local reasoning GGUFs
    /// from visible answer tokens, handling tags split across chunk boundaries.
    private func consumeContentDelta(_ chunk: String) {
        thinkTagBuffer += chunk
        while !thinkTagBuffer.isEmpty {
            if insideThinkTag {
                if let endRange = thinkTagBuffer.range(of: Self.closeThinkTag) {
                    let thought = String(thinkTagBuffer[..<endRange.lowerBound])
                    if !thought.isEmpty { appendStatus(thought) }
                    thinkTagBuffer = String(thinkTagBuffer[endRange.upperBound...])
                    insideThinkTag = false
                } else if let partialIndex = Self.trailingPartialPrefix(of: Self.closeThinkTag, in: thinkTagBuffer) {
                    let safe = String(thinkTagBuffer[..<partialIndex])
                    if !safe.isEmpty { appendStatus(safe) }
                    thinkTagBuffer = String(thinkTagBuffer[partialIndex...])
                    return
                } else {
                    appendStatus(thinkTagBuffer)
                    thinkTagBuffer = ""
                }
            } else if !hasStartedVisibleContent {
                let leadingTrimmed = thinkTagBuffer.drop(while: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" })
                if leadingTrimmed.isEmpty {
                    // Wait until first non-whitespace character before deciding whether `<think>` opens.
                    return
                }
                if leadingTrimmed.hasPrefix(Self.openThinkTag) {
                    thinkTagBuffer = String(leadingTrimmed.dropFirst(Self.openThinkTag.count))
                    insideThinkTag = true
                    continue
                }
                if Self.openThinkTag.hasPrefix(leadingTrimmed) {
                    // Could still become `<think>` on the next chunk.
                    thinkTagBuffer = String(leadingTrimmed)
                    return
                }
                hasStartedVisibleContent = true
                emitAnswer(String(leadingTrimmed))
                thinkTagBuffer = ""
            } else {
                emitAnswer(thinkTagBuffer)
                thinkTagBuffer = ""
            }
        }
    }

    private func flushThinkBufferAtEnd() {
        guard !thinkTagBuffer.isEmpty else { return }
        if insideThinkTag {
            appendStatus(thinkTagBuffer)
        } else {
            let text = hasStartedVisibleContent ? thinkTagBuffer : thinkTagBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { emitAnswer(text) }
        }
        thinkTagBuffer = ""
    }

    private static func trailingPartialPrefix(of tag: String, in text: String) -> String.Index? {
        let maxLen = min(tag.count - 1, text.count)
        guard maxLen >= 1 else { return nil }
        for length in stride(from: maxLen, through: 1, by: -1) {
            let suffixStart = text.index(text.endIndex, offsetBy: -length)
            if tag.hasPrefix(text[suffixStart...]) {
                return suffixStart
            }
        }
        return nil
    }

    private func emitAnswer(_ delta: String) {
        guard !delta.isEmpty else { return }
        answer += delta
        handler?(.text(delta))
    }

    private func appendStatus(_ thinking: String) {
        partialStatusLine += thinking
        if thinking.contains("\n") {
            let lines = partialStatusLine.components(separatedBy: "\n")
            partialStatusLine = lines.last ?? ""
            if let completed = lines.dropLast().last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                emitStatus(completed)
                return
            }
        }
        if !hasEmittedStatus {
            emitStatus(partialStatusLine)
        }
    }

    private func emitStatus(_ line: String) {
        let cleaned = line.replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        hasEmittedStatus = true
        handler?(.status(cleaned))
    }

    private func finish(_ error: String?) {
        guard !isFinished else { return }
        isFinished = true
        if let error {
            handler?(.failed(error))
        } else {
            handler?(.finished(answer))
        }
        handler = nil
    }

    private func errorMessage(for status: Int) -> String {
        if let extracted = Self.extractErrorMessage(from: errorBody) {
            return extracted
        }
        switch status {
        case 401, 403:
            return "Authentication rejected (HTTP \(status)). Check the API key in Settings → AI."
        case 404:
            return "Endpoint returned HTTP 404 (/v1/chat/completions not found). Check the server URL in Settings → AI."
        default:
            return "Request failed (HTTP \(status))."
        }
    }
}

extension LLMClient: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            errorStatus = http.statusCode
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard errorStatus == nil else {
            errorBody.append(data)
            return
        }
        pendingBytes.append(data)
        var scan = pendingBytes.startIndex
        while let newline = pendingBytes[scan...].firstIndex(of: 0x0A) {
            let end = newline > scan && pendingBytes[newline - 1] == 0x0D ? newline - 1 : newline
            consumeLine(pendingBytes[scan..<end])
            scan = pendingBytes.index(after: newline)
        }
        pendingBytes.removeSubrange(pendingBytes.startIndex..<scan)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if errorStatus == nil, !pendingBytes.isEmpty {
            // Handle non-SSE JSON responses or a final line without trailing newline.
            if pendingBytes.starts(with: Self.dataPrefix) {
                consumeLine(pendingBytes[...])
            } else if answer.isEmpty,
                      let json = (try? JSONSerialization.jsonObject(with: pendingBytes)) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let msg = choices.first?["message"] as? [String: Any],
                      let content = msg["content"] as? String, !content.isEmpty {
                consumeContentDelta(content)
            }
            pendingBytes.removeAll()
        }
        flushThinkBufferAtEnd()
        if let status = errorStatus {
            finish(errorMessage(for: status))
        } else if (error as? URLError)?.code == .cancelled {
            // Stopped by the user: keep whatever streamed so far.
            finish(nil)
        } else if let error {
            finish(error.localizedDescription)
        } else {
            finish(nil)
        }
    }
}
