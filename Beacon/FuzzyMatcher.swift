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
    ///
    /// `boost` adds points per path (see `Frecency`). It is capped below the
    /// gap between tiers, so it reorders matches of the same kind (among
    /// names starting with "s", the one opened most wins) without letting a
    /// weak match overtake a strong one.
    /// Lowercases and folds Latin diacritics so unaccented queries ("cafe")
    /// match accented names ("Café.pdf"), returning native contiguous UTF-8.
    static func normalize(_ string: String) -> String {
        var isASCII = true
        var hasUppercase = false
        for byte in string.utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if byte >= 0x41 && byte <= 0x5A {
                hasUppercase = true
            }
        }
        if isASCII {
            if !hasUppercase {
                // Already lowercase ASCII: share the underlying String storage buffer.
                var result = string
                result.makeContiguousUTF8()
                return result
            }
            var result = string.lowercased()
            result.makeContiguousUTF8()
            return result
        }
        var result = string.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        result.makeContiguousUTF8()
        return result
    }

    mutating func search(
        _ rawQuery: String, in apps: ContiguousArray<AppItem>, limit: Int = 8, boost: [String: Int] = [:]
    ) -> [AppItem] {
        let query = Array(Self.normalize(rawQuery.trimmingCharacters(in: .whitespaces)).utf8)
        // Spaces only separate words in the query; the boundary matcher ignores them.
        let compact = query.filter { $0 != UInt8(ascii: " ") }
        guard !compact.isEmpty else { return [] }

        hits.removeAll(keepingCapacity: true)
        for index in apps.indices {
            var score = self.score(query: query, compact: compact, item: apps[index])
            guard score > 0 else { continue }
            if !boost.isEmpty, score < 10_000, let extra = boost[apps[index].bundlePath] { score += extra }
            hits.append((score, index))
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        return hits.prefix(limit).map { apps[$0.index] }
    }

    /// 0 means no match. `query` is lowercased UTF-8; `compact` is `query` without spaces.
    /// An item scores as its best name.
    mutating func score(query: [UInt8], compact: [UInt8], item: AppItem) -> Int {
        var best = score(query: query, compact: compact, name: item.name, lowered: item.loweredName)
        for alternate in item.alternates {
            best = max(best, score(query: query, compact: compact, name: alternate, lowered: alternate))
        }
        return best
    }

    mutating func score(
        query: [UInt8], compact: [UInt8], name: String, lowered: String, minTier: Int = 0
    ) -> Int {
        Self.withBytes(lowered) { lowered in
            Self.withBytes(name) { original in
                // Case transitions ("QuickTime", "GitHub") are word starts too, but
                // they can only be read off the original name when lowercasing kept
                // every byte in place (true for everything but a few exotic letters).
                let cased = original.count == lowered.count ? original : nil
                return Self.score(query, compact, lowered, cased, &wordStarts, minTier: minTier)
            }
        }
    }

    /// The parts of `name` that `rawQuery` matched, for highlighting. Follows
    /// the same order of preference as scoring. Only called for rows on
    /// screen, so it costs nothing during the search itself.
    mutating func matchedRanges(_ rawQuery: String, in name: String) -> [NSRange] {
        let query = Array(Self.normalize(rawQuery.trimmingCharacters(in: .whitespaces)).utf8)
        let compact = query.filter { $0 != UInt8(ascii: " ") }
        guard !compact.isEmpty else { return [] }

        if name.utf8.allSatisfy({ $0 < 0x80 }) {
            let lowered = Self.normalize(name)
            let byteRanges: [Range<Int>] = Self.withBytes(lowered) { lowered in
                Self.withBytes(name) { original in
                    Self.locate(query, compact, lowered, original, &wordStarts)
                }
            }
            let utf8 = name.utf8
            return byteRanges.compactMap { range in
                guard let start = utf8.index(utf8.startIndex, offsetBy: range.lowerBound, limitedBy: utf8.endIndex),
                      let end = utf8.index(utf8.startIndex, offsetBy: range.upperBound, limitedBy: utf8.endIndex),
                      start.samePosition(in: name) != nil, end.samePosition(in: name) != nil
                else { return nil }
                return NSRange(start..<end, in: name)
            }
        }

        // Non-ASCII names may change UTF-8 byte length under diacritic folding
        // ("Café.pdf" -> "cafe.pdf"). Fold character by character so matched
        // byte offsets map back onto valid character boundaries in `name`.
        var loweredBytes: [UInt8] = []
        var casedBytes: [UInt8] = []
        var charStarts: [String.Index] = []
        var charEnds: [String.Index] = []
        var index = name.startIndex
        while index < name.endIndex {
            let next = name.index(after: index)
            let folded = Self.normalize(String(name[index..<next]))
            let originalUTF8 = name[index..<next].utf8
            let foldedUTF8 = folded.utf8
            let sameByteCount = originalUTF8.count == foldedUTF8.count
            var originalIter = originalUTF8.makeIterator()
            for byte in foldedUTF8 {
                loweredBytes.append(byte)
                casedBytes.append(sameByteCount ? (originalIter.next() ?? byte) : byte)
                charStarts.append(index)
                charEnds.append(next)
            }
            index = next
        }
        let byteRanges: [Range<Int>] = loweredBytes.withUnsafeBufferPointer { lowered in
            casedBytes.withUnsafeBufferPointer { cased in
                Self.locate(query, compact, lowered, cased, &wordStarts)
            }
        }
        return byteRanges.compactMap { range in
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= charEnds.count else { return nil }
            let start = charStarts[range.lowerBound]
            let end = charEnds[range.upperBound - 1]
            return start <= end ? NSRange(start..<end, in: name) : nil
        }
    }

    // MARK: - Scoring

    private static func score(
        _ query: [UInt8], _ compact: [UInt8],
        _ name: UnsafeBufferPointer<UInt8>, _ cased: UnsafeBufferPointer<UInt8>?,
        _ wordStarts: inout [Int],
        minTier: Int = 0
    ) -> Int {
        let n = name.count, m = query.count
        let lengthPenalty = min(n, 99)          // shorter names win within a tier
        var substringAt = -1

        if m <= n, let base = name.baseAddress {
            let first = Int32(query[0])
            let lastStart = n - m
            var searchFrom = 0
            while searchFrom <= lastStart,
                  let found = memchr(base + searchFrom, first, lastStart - searchFrom + 1) {
                let i = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                if m == 1 || occurs(query, in: name, at: i) {
                    if i == 0 {
                        return m == n ? 10_000 : 9_000 - min(n - m, 900)
                    }
                    if isWordStart(name, cased, i) {
                        return 7_000 - min(i, 400) - lengthPenalty
                    }
                    if substringAt < 0 { substringAt = i }
                }
                searchFrom = i + 1
            }
        }

        // Once the caller already has a full top-K of prefix / word-start hits
        // (even maximal frecency boost cannot lift a <= 5,000 boundary match to
        // 7,000), skip word-boundary backtracking and plain-substring fallback.
        if minTier > 5_000 { return 0 }

        // Word-boundary match: every query character either starts a word or
        // continues the word the previous character matched in. Pre-filter with
        // SIMD `memchr` so non-matching files skip `wordStarts` construction.
        if compact.count <= n, let base = name.baseAddress, containsInOrder(compact, base: base, count: n) {
            wordStarts.removeAll(keepingCapacity: true)
            for i in 0..<n where isWordStart(name, cased, i) { wordStarts.append(i) }
            for firstWord in wordStarts.indices
            where boundaryMatch(compact, 0, name, wordStarts, firstWord) {
                return 5_000 - min(firstWord * 20, 400) - lengthPenalty
            }
        }

        if minTier > 3_000 { return 0 }

        if substringAt >= 0 {
            return 3_000 - min(substringAt, 400) - lengthPenalty
        }
        return 0
    }

    /// Where the match is, as byte ranges; the counterpart of `score`.
    private static func locate(
        _ query: [UInt8], _ compact: [UInt8],
        _ name: UnsafeBufferPointer<UInt8>, _ cased: UnsafeBufferPointer<UInt8>?,
        _ wordStarts: inout [Int]
    ) -> [Range<Int>] {
        let n = name.count, m = query.count
        var substringAt = -1
        if m <= n {
            var i = 0
            while i <= n - m {
                if name[i] == query[0], occurs(query, in: name, at: i) {
                    if i == 0 || isWordStart(name, cased, i) { return [i..<i + m] }
                    if substringAt < 0 { substringAt = i }
                }
                i += 1
            }
        }
        wordStarts.removeAll(keepingCapacity: true)
        for i in 0..<n where isWordStart(name, cased, i) { wordStarts.append(i) }
        for firstWord in wordStarts.indices {
            if let ranges = boundaryRanges(compact, 0, name, wordStarts, firstWord) { return ranges }
        }
        return substringAt >= 0 ? [substringAt..<substringAt + m] : []
    }

    /// `boundaryMatch`, but reporting which bytes of which words were used.
    private static func boundaryRanges(
        _ query: [UInt8], _ qi: Int,
        _ name: UnsafeBufferPointer<UInt8>, _ starts: [Int], _ word: Int
    ) -> [Range<Int>]? {
        if qi == query.count { return [] }
        if word >= starts.count { return nil }
        let start = starts[word]
        let end = word + 1 < starts.count ? starts[word + 1] : name.count
        var longest = 0
        while qi + longest < query.count, start + longest < end,
              name[start + longest] == query[qi + longest] {
            longest += 1
        }
        var take = longest
        while take >= 1 {
            if let rest = boundaryRanges(query, qi + take, name, starts, word + 1) {
                return [start..<start + take] + rest
            }
            take -= 1
        }
        return qi > 0 ? boundaryRanges(query, qi, name, starts, word + 1) : nil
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
    private static func containsInOrder(_ bytes: [UInt8], base: UnsafePointer<UInt8>, count: Int) -> Bool {
        var offset = 0
        for byte in bytes {
            guard offset < count,
                  let found = memchr(base + offset, Int32(byte), count - offset) else { return false }
            offset = base.distance(to: found.assumingMemoryBound(to: UInt8.self)) + 1
        }
        return true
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
            if isUpper && afterLowerOrDigit { return true }
            let afterUpper = previous >= 0x41 && previous <= 0x5A
            let beforeLower = i + 1 < cased.count && cased[i + 1] >= 0x61 && cased[i + 1] <= 0x7A
            return isUpper && afterUpper && beforeLower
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
