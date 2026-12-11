import AppKit

/// Recognises direct URLs (`https://...`, `http://...`, `localhost:<port>`)
/// and web search bangs (`g <query>`, `ddg <query>`, `gh <query>`) typed into
/// the search field.
struct WebQuery: Equatable, Sendable {
    let title: String
    let subtitle: String
    let url: URL

    /// Nil unless the query is a direct URL or a bang with a non-empty search term.
    init?(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        // Direct HTTP(S) URL: must have a host and contain no whitespace.
        if lowered.hasPrefix("https://") || lowered.hasPrefix("http://") {
            guard !trimmed.contains(where: \.isWhitespace),
                  let url = URL(string: trimmed),
                  let host = url.host, !host.isEmpty
            else { return nil }
            self.title = trimmed
            self.subtitle = "Open URL in default browser"
            self.url = url
            return
        }

        // Local dev server shorthand: `localhost:3000` or `localhost:8080/api`.
        if lowered.hasPrefix("localhost:"), !trimmed.contains(where: \.isWhitespace) {
            let afterPrefix = trimmed.dropFirst("localhost:".count)
            let portDigits = afterPrefix.prefix(while: \.isNumber)
            guard !portDigits.isEmpty,
                  let port = Int(portDigits), (1...65535).contains(port)
            else { return nil }
            let rest = afterPrefix.dropFirst(portDigits.count)
            guard rest.isEmpty || rest.hasPrefix("/") || rest.hasPrefix("?") || rest.hasPrefix("#"),
                  let url = URL(string: "http://" + trimmed)
            else { return nil }
            self.title = trimmed
            self.subtitle = "Open http://\(trimmed) in default browser"
            self.url = url
            return
        }

        // Web search bangs: `g <query>`, `ddg <query>`, `gh <query>`.
        let bangs: [(prefix: String, name: String, host: String, template: String)] = [
            ("g ", "Google", "google.com", "https://www.google.com/search?q="),
            ("ddg ", "DuckDuckGo", "duckduckgo.com", "https://duckduckgo.com/?q="),
            ("gh ", "GitHub", "github.com", "https://github.com/search?q="),
        ]
        for bang in bangs where lowered.hasPrefix(bang.prefix) {
            let term = trimmed.dropFirst(bang.prefix.count).trimmingCharacters(in: .whitespaces)
            guard !term.isEmpty,
                  let encoded = term.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed),
                  let url = URL(string: bang.template + encoded)
            else { return nil }
            self.title = "Search \(bang.name) for \"\(term)\""
            self.subtitle = "\(bang.host) — Open in default browser"
            self.url = url
            return
        }

        return nil
    }

    /// Strict RFC 3986 unreserved set so `&`, `+`, `#`, `=` inside search terms
    /// are percent-encoded properly in the query parameter.
    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    /// Bundle path of the system default web browser, for row icons.
    @MainActor
    static let defaultBrowserPath: String = {
        if let url = URL(string: "https://example.com"),
           let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) {
            return appURL.path
        }
        return "/System/Applications/Safari.app"
    }()
}
