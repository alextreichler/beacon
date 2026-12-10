import Foundation

/// Scores and ranks `AppItem`s against a typed query.
///
/// Matching works on raw UTF-8 bytes of the pre-lowercased name, so a keystroke
/// costs a few byte comparisons per app and no per-item String allocations.
///
/// Tiers, best first (a higher tier always outranks a lower one):
///   1. exact name                      "safari"  -> Safari
///   2. name prefix                     "saf"     -> Safari
///   3. prefix of a later word          "code"    -> Visual Studio Code
///   4. word-boundary / acronym         "vsc", "vscode", "vis co" -> Visual Studio Code
///   5. plain substring                 "ari"     -> Safari
///
/// There is deliberately no loose subsequence tier: "as" does not match
/// "Activity Monitor", but its word initials "am" do.
struct FuzzyMatcher {
    /// Scratch buffers reused across keystrokes to avoid reallocating.
    private var wordStarts: [Int] = []
    private var hits: [(score: Int, index: Int)] = []

    /// Returns up to `limit` best matches. `apps` must be sorted by name, which
    /// makes equal scores come out alphabetically.
    mutating func search(_ rawQuery: String, in apps: ContiguousArray<AppItem>, limit: Int = 8) -> [AppItem] {
        let query = Array(rawQuery.trimmingCharacters(in: .whitespaces).lowercased().utf8)
        // Spaces only separate words in the query; the boundary matcher ignores them.
        let compact = query.filter { $0 != UInt8(ascii: " ") }
        guard !compact.isEmpty else { return [] }

        hits.removeAll(keepingCapacity: true)
        for index in apps.indices {
            let score = self.score(query: query, compact: compact, item: apps[index])
            if score > 0 { hits.append((score, index)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        return hits.prefix(limit).map { apps[$0.index] }
    }

    /// 0 means no match. `query` is lowercased UTF-8; `compact` is `query` without spaces.
    mutating func score(query: [UInt8], compact: [UInt8], item: AppItem) -> Int {
        Self.withBytes(item.loweredName) { lowered in
            Self.withBytes(item.name) { original in
                // Case transitions ("QuickTime", "GitHub") are word starts too, but
                // they can only be read off the original name when lowercasing kept
                // every byte in place (true for everything but a few exotic letters).
                let cased = original.count == lowered.count ? original : nil
                return Self.score(query, compact, lowered, cased, &wordStarts)
            }
        }
    }

    // MARK: - Scoring

    private static func score(
        _ query: [UInt8], _ compact: [UInt8],
        _ name: UnsafeBufferPointer<UInt8>, _ cased: UnsafeBufferPointer<UInt8>?,
        _ wordStarts: inout [Int]
    ) -> Int {
        let n = name.count, m = query.count
        let lengthPenalty = min(n, 99)          // shorter names win within a tier
        var substringAt = -1

        if m <= n {
            let first = query[0]
            var i = 0
            while i <= n - m {
                if name[i] == first, occurs(query, in: name, at: i) {
                    if i == 0 {
                        return m == n ? 10_000 : 9_000 - min(n - m, 900)
                    }
                    if isWordStart(name, cased, i) {
                        return 7_000 - min(i, 400) - lengthPenalty
                    }
                    if substringAt < 0 { substringAt = i }
                }
                i += 1
            }
        }

        // Word-boundary match: every query character either starts a word or
        // continues the word the previous character matched in.
        wordStarts.removeAll(keepingCapacity: true)
        for i in 0..<n where isWordStart(name, cased, i) { wordStarts.append(i) }
        for firstWord in wordStarts.indices
        where boundaryMatch(compact, 0, name, wordStarts, firstWord) {
            return 5_000 - min(firstWord * 20, 400) - lengthPenalty
        }

        if substringAt >= 0 {
            return 3_000 - min(substringAt, 400) - lengthPenalty
        }
        return 0
    }

    /// Tries to consume `query[qi...]` using prefixes of words `word...`.
    /// Backtracks over how many characters to take from each word; inputs are a
    /// handful of bytes and words, so this stays in the nanosecond range.
    private static func boundaryMatch(
        _ query: [UInt8], _ qi: Int,
        _ name: UnsafeBufferPointer<UInt8>, _ starts: [Int], _ word: Int
    ) -> Bool {
        if qi == query.count { return true }
        if word >= starts.count { return false }

        let start = starts[word]
        let end = word + 1 < starts.count ? starts[word + 1] : name.count
        var longest = 0
        while qi + longest < query.count, start + longest < end,
              name[start + longest] == query[qi + longest] {
            longest += 1
        }
        var take = longest
        while take >= 1 {
            if boundaryMatch(query, qi + take, name, starts, word + 1) { return true }
            take -= 1
        }
        // A word may be skipped ("vc" -> Visual Studio Code), but only after the
        // match has started; the caller picks the starting word.
        return qi > 0 && boundaryMatch(query, qi, name, starts, word + 1)
    }

    @inline(__always)
    private static func occurs(_ query: [UInt8], in name: UnsafeBufferPointer<UInt8>, at offset: Int) -> Bool {
        for j in 1..<query.count where name[offset + j] != query[j] { return false }
        return true
    }

    @inline(__always)
    private static func isWordStart(
        _ name: UnsafeBufferPointer<UInt8>, _ cased: UnsafeBufferPointer<UInt8>?, _ i: Int
    ) -> Bool {
        guard isWordByte(name[i]) else { return false }
        if i == 0 || !isWordByte(name[i - 1]) { return true }
        if let cased {
            let current = cased[i], previous = cased[i - 1]
            let isUpper = current >= 0x41 && current <= 0x5A
            let afterLowerOrDigit = (previous >= 0x61 && previous <= 0x7A) || (previous >= 0x30 && previous <= 0x39)
            return isUpper && afterLowerOrDigit
        }
        return false
    }

    /// ASCII letters and digits, plus every byte of a non-ASCII character.
    @inline(__always)
    private static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39) || byte >= 0x80
    }

    /// Borrows the string's UTF-8 storage. Native Swift strings (which `AppItem`
    /// guarantees) take the zero-copy path; anything else is copied once.
    @inline(__always)
    private static func withBytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = string.utf8.withContiguousStorageIfAvailable(body) { return result }
        return Array(string.utf8).withUnsafeBufferPointer(body)
    }
}
