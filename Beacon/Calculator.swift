import Foundation

/// Works out sums and unit conversions typed into the search field:
/// `1920*1080`, `1_000_000`, `0xFF_00 << 4`, `4096 / 64`, `2^10`,
/// `1.5gb / 4kb`, `512mb - 128mb`, `100 + 20%`, `50%`, `72f to c`,
/// `10km to mi`, `150lb to kg`.
///
/// Numbers may be decimal (with optional `_` digit separators), hex (`0x`) or
/// binary (`0b`), and may carry a size suffix (k, m, g, t, optionally followed
/// by b or ib), each step being 1024.
/// Operators, loosest first:  |   &   << >>   + -   * / %   unary - ~   ^   postfix %
/// where `^` is "to the power of" (as on a calculator, not XOR as in C).
enum Calculator {
    struct Result: Equatable {
        /// What Return copies: "2073600", "0.75", "100 °C".
        let text: String
        /// Extra forms of the same number: "2,073,600 · 0x1FA400" or "402,653,184 · 0x18000000 · 384 MiB".
        let detail: String
    }

    /// Nil unless the whole text is a sum or supported unit conversion. A bare
    /// decimal number is not one ("42" is a search), but a hex or binary
    /// literal, underscore-grouped number, percentage, or size is.
    static func evaluate(_ input: String) -> Result? {
        if let converted = evaluateUnitConversion(input) {
            return converted
        }

        var parser = Parser(Array(input.lowercased().utf8))
        guard let term = parser.expression(), parser.atEnd, parser.isSum, term.value.isFinite else { return nil }
        let value = term.value

        let byteSummary = term.byteDimension == 1 && abs(value) >= 1024 ? humanBytes(value) : nil
        if value == value.rounded(), abs(value) < 9.0e15 {
            let integer = Int64(value)
            var forms = [grouped(integer)]
            if integer >= 0 { forms.append("0x" + String(integer, radix: 16, uppercase: true)) }
            if let byteSummary { forms.append(byteSummary) }
            return Result(text: String(integer), detail: forms.joined(separator: " · "))
        }
        let text = String(format: "%.10g", value)
        let detail: String
        if let byteSummary {
            detail = "\(byteSummary) · \(input.trimmingCharacters(in: .whitespaces))"
        } else {
            detail = input.trimmingCharacters(in: .whitespaces)
        }
        return Result(text: text, detail: detail)
    }

    /// 2073600 -> "2,073,600".
    private static func grouped(_ value: Int64) -> String {
        let digits = Array(String(value.magnitude))
        var text = ""
        for (offset, digit) in digits.enumerated() {
            if offset > 0, (digits.count - offset) % 3 == 0 { text.append(",") }
            text.append(digit)
        }
        return (value < 0 ? "-" : "") + text
    }

    /// 402653184 -> "384 MiB", 1610612736 -> "1.5 GiB".
    private static func humanBytes(_ value: Double) -> String {
        let units: [(Double, String)] = [
            (pow(1024, 5), "PiB"),
            (pow(1024, 4), "TiB"),
            (pow(1024, 3), "GiB"),
            (pow(1024, 2), "MiB"),
            (1024, "KiB"),
        ]
        let magnitude = abs(value)
        for (scale, label) in units where magnitude >= scale {
            return "\(formatDecimal(value / scale)) \(label)"
        }
        return "\(formatDecimal(value)) B"
    }

    /// Formats a value cleanly: exact integers drop decimals, values >= 1 keep
    /// up to 2 trimmed decimal places, smaller values keep 4 significant digits.
    private static func formatDecimal(_ value: Double) -> String {
        let normalized = abs(value) < 1e-12 ? 0.0 : value
        if abs(normalized - normalized.rounded()) < 1e-9, abs(normalized) < 9.0e15 {
            return String(Int64(normalized.rounded()))
        }
        if abs(normalized) >= 1 {
            var formatted = String(format: "%.2f", normalized)
            while formatted.hasSuffix("0") { formatted.removeLast() }
            if formatted.hasSuffix(".") { formatted.removeLast() }
            return formatted
        }
        return String(format: "%.4g", normalized)
    }

    // MARK: Unit conversions

    private enum Unit: Equatable {
        case fahrenheit, celsius
        case miles, kilometers
        case pounds, kilograms

        var label: String {
            switch self {
            case .fahrenheit: "°F"
            case .celsius: "°C"
            case .miles: "mi"
            case .kilometers: "km"
            case .pounds: "lb"
            case .kilograms: "kg"
            }
        }

        static func parse(_ token: String) -> Unit? {
            switch token {
            case "f", "°f", "degf", "fahrenheit": .fahrenheit
            case "c", "°c", "degc", "celsius": .celsius
            case "mi", "mile", "miles": .miles
            case "km", "kilometer", "kilometers", "kilometre", "kilometres": .kilometers
            case "lb", "lbs", "pound", "pounds": .pounds
            case "kg", "kgs", "kilogram", "kilograms": .kilograms
            default: nil
            }
        }

        func convert(_ value: Double, to target: Unit) -> Double? {
            switch (self, target) {
            case (.fahrenheit, .celsius): (value - 32) * 5 / 9
            case (.celsius, .fahrenheit): value * 9 / 5 + 32
            case (.miles, .kilometers): value * 1.609344
            case (.kilometers, .miles): value / 1.609344
            case (.pounds, .kilograms): value * 0.45359237
            case (.kilograms, .pounds): value / 0.45359237
            default: nil
            }
        }
    }

    /// Parses `<number><from> (to|in|->) <to>` (spaces optional around `<from>`).
    private static func evaluateUnitConversion(_ input: String) -> Result? {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        // Split leading number token (optional '-', digits, '.', '_' separators).
        var index = lowered.startIndex
        if lowered[index] == "-" || lowered[index] == "+" {
            index = lowered.index(after: index)
        }
        let numEnd = scanDecimalNumber(in: lowered, from: index)
        guard numEnd > index else { return nil }
        let numRaw = String(lowered[lowered.startIndex..<numEnd])
        guard let value = parseDecimalWithSeparators(numRaw) else { return nil }

        let remainder = lowered[numEnd...].trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }

        // Support "f to c", "f in c", "f -> c", "f->c".
        let fromToken: String
        let toToken: String
        if let arrow = remainder.range(of: "->") {
            fromToken = remainder[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            toToken = remainder[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        } else {
            let parts = remainder.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 3, parts[1] == "to" || parts[1] == "in" else { return nil }
            fromToken = parts[0]
            toToken = parts[2]
        }

        guard let fromUnit = Unit.parse(fromToken),
              let toUnit = Unit.parse(toToken),
              let converted = fromUnit.convert(value, to: toUnit),
              converted.isFinite
        else { return nil }

        let inputText = formatDecimal(value)
        let outputText = formatDecimal(converted)
        return Result(
            text: "\(outputText) \(toUnit.label)",
            detail: "\(inputText) \(fromUnit.label) → \(outputText) \(toUnit.label)"
        )
    }

    private static func scanDecimalNumber(in text: String, from start: String.Index) -> String.Index {
        var idx = start
        var seenDot = false
        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isNumber || ch == "_" {
                idx = text.index(after: idx)
            } else if ch == ".", !seenDot {
                seenDot = true
                idx = text.index(after: idx)
            } else {
                break
            }
        }
        return idx
    }

    private static func parseDecimalWithSeparators(_ raw: String) -> Double? {
        var cleaned = ""
        cleaned.reserveCapacity(raw.count)
        let chars = Array(raw)
        var start = 0
        if chars.first == "-" || chars.first == "+" {
            cleaned.append(chars[0])
            start = 1
        }
        var seenDigit = false
        for i in start..<chars.count {
            let ch = chars[i]
            if ch == "_" {
                guard i > start, i + 1 < chars.count,
                      chars[i - 1].isNumber, chars[i + 1].isNumber else { return nil }
                continue
            }
            if ch.isNumber { seenDigit = true }
            cleaned.append(ch)
        }
        guard seenDigit else { return nil }
        return Double(cleaned)
    }
}

/// Recursive descent: one method per precedence level, each calling the next
/// tighter one. Every method returns nil on anything it cannot read.
private struct Parser {
    struct Term {
        var value: Double
        var isPercent: Bool = false
        /// Tracks byte dimension (1 for size literals like `512mb`, 0 for counts/ratios).
        var byteDimension: Int = 0
    }

    private let bytes: [UInt8]
    private var position = 0
    /// Set by anything that makes the text a calculation rather than a number.
    private(set) var isSum = false

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var atEnd: Bool {
        mutating get {
            skipSpaces()
            return position == bytes.count
        }
    }

    private mutating func skipSpaces() {
        while position < bytes.count, bytes[position] == UInt8(ascii: " ") { position += 1 }
    }

    /// Consumes `text` if it comes next.
    private mutating func take(_ text: String) -> Bool {
        skipSpaces()
        let wanted = Array(text.utf8)
        guard position + wanted.count <= bytes.count,
              Array(bytes[position..<position + wanted.count]) == wanted else { return false }
        position += wanted.count
        isSum = true
        return true
    }

    private func peek(_ offset: Int = 0) -> UInt8? {
        position + offset < bytes.count ? bytes[position + offset] : nil
    }

    /// Bit operations only make sense on whole numbers.
    private static func whole(_ value: Double) -> Int64? {
        value == value.rounded() && abs(value) < 9.0e15 ? Int64(value) : nil
    }

    mutating func expression() -> Term? {
        guard var left = bitAnd() else { return nil }
        while take("|") {
            guard let right = bitAnd(), let a = Self.whole(left.value), let b = Self.whole(right.value) else { return nil }
            left = Term(value: Double(a | b), byteDimension: max(left.byteDimension, right.byteDimension))
        }
        return left
    }

    private mutating func bitAnd() -> Term? {
        guard var left = shift() else { return nil }
        while take("&") {
            guard let right = shift(), let a = Self.whole(left.value), let b = Self.whole(right.value) else { return nil }
            left = Term(value: Double(a & b), byteDimension: max(left.byteDimension, right.byteDimension))
        }
        return left
    }

    private mutating func shift() -> Term? {
        guard var left = sum() else { return nil }
        while true {
            let leftward: Bool
            if take("<<") { leftward = true } else if take(">>") { leftward = false } else { return left }
            guard let right = sum(), let a = Self.whole(left.value), let b = Self.whole(right.value),
                  b >= 0, b < 63 else { return nil }
            left = Term(value: Double(leftward ? a << b : a >> b), byteDimension: left.byteDimension)
        }
    }

    private mutating func sum() -> Term? {
        guard var left = product() else { return nil }
        while true {
            if take("+") {
                guard let right = product() else { return nil }
                if !left.isPercent, right.isPercent {
                    left.value += left.value * right.value
                } else {
                    left.value += right.value
                    left.isPercent = left.isPercent && right.isPercent
                }
                left.byteDimension = max(left.byteDimension, right.byteDimension)
            } else if take("-") {
                guard let right = product() else { return nil }
                if !left.isPercent, right.isPercent {
                    left.value -= left.value * right.value
                } else {
                    left.value -= right.value
                    left.isPercent = left.isPercent && right.isPercent
                }
                left.byteDimension = max(left.byteDimension, right.byteDimension)
            } else {
                return left
            }
        }
    }

    private mutating func product() -> Term? {
        guard var left = unary() else { return nil }
        while true {
            skipSpaces()
            // "**" is a power, handled a level down; do not read it as two multiplications.
            if peek() == UInt8(ascii: "*"), peek(1) != UInt8(ascii: "*"), take("*") {
                guard let right = unary() else { return nil }
                left = Term(value: left.value * right.value, byteDimension: left.byteDimension + right.byteDimension)
            } else if take("/") {
                guard let right = unary(), right.value != 0 else { return nil }
                left = Term(value: left.value / right.value, byteDimension: left.byteDimension - right.byteDimension)
            } else if take("%") {
                guard let right = unary(), right.value != 0 else { return nil }
                left = Term(
                    value: left.value.truncatingRemainder(dividingBy: right.value),
                    byteDimension: left.byteDimension
                )
            } else {
                return left
            }
        }
    }

    private mutating func unary() -> Term? {
        skipSpaces()
        if peek() == UInt8(ascii: "-") {
            position += 1   // a leading minus alone does not make "-5" a sum
            return unary().map { Term(value: -$0.value, isPercent: $0.isPercent, byteDimension: $0.byteDimension) }
        }
        if take("~") {
            guard let term = unary(), let whole = Self.whole(term.value) else { return nil }
            return Term(value: Double(~whole))
        }
        return power()
    }

    private mutating func power() -> Term? {
        guard let base = postfix() else { return nil }
        if take("^") || take("**") {
            guard let exponent = unary() else { return nil }   // right-associative: 2^3^2 = 2^9
            return Term(value: pow(base.value, exponent.value))
        }
        return base
    }

    /// Handles postfix `%` (percent, e.g. `50%`, `200 * 15%`, `100 + 20%`, `20% of 150`)
    /// while leaving infix `%` (modulo, e.g. `10 % 3`, `10%3`) to `product()`.
    private mutating func postfix() -> Term? {
        guard var term = primary() else { return nil }
        if peek() == UInt8(ascii: "%"), isPostfixPercentAhead() {
            position += 1
            isSum = true
            term.value /= 100.0
            term.isPercent = true
            if takeWord("of") {
                guard let target = unary() else { return nil }
                term = Term(
                    value: term.value * target.value,
                    isPercent: false,
                    byteDimension: target.byteDimension
                )
            }
        }
        return term
    }

    /// Checks whether a `%` immediately following a primary is a percent suffix
    /// rather than binary modulo (which is followed by another operand).
    private func isPostfixPercentAhead() -> Bool {
        var next = position + 1
        while next < bytes.count, bytes[next] == UInt8(ascii: " ") { next += 1 }
        if next == bytes.count { return true }
        let byte = bytes[next]
        switch byte {
        case UInt8(ascii: ")"), UInt8(ascii: "+"), UInt8(ascii: "*"), UInt8(ascii: "/"),
             UInt8(ascii: "^"), UInt8(ascii: "&"), UInt8(ascii: "|"), UInt8(ascii: "<"),
             UInt8(ascii: ">"):
            return true
        case UInt8(ascii: "-"):
            // `50% - 10%` has a space after `-` (binary subtraction), whereas `10% -3` is modulo.
            return next + 1 < bytes.count && bytes[next + 1] == UInt8(ascii: " ")
        case UInt8(ascii: "o"):
            return next + 2 < bytes.count
                && bytes[next + 1] == UInt8(ascii: "f")
                && bytes[next + 2] == UInt8(ascii: " ")
        default:
            return false
        }
    }

    private mutating func takeWord(_ word: String) -> Bool {
        skipSpaces()
        let wanted = Array(word.utf8)
        guard position + wanted.count < bytes.count,
              Array(bytes[position..<position + wanted.count]) == wanted,
              bytes[position + wanted.count] == UInt8(ascii: " ")
        else { return false }
        position += wanted.count
        isSum = true
        return true
    }

    private mutating func primary() -> Term? {
        skipSpaces()
        if peek() == UInt8(ascii: "(") {
            position += 1
            guard let term = expression() else { return nil }
            skipSpaces()
            guard peek() == UInt8(ascii: ")") else { return nil }
            position += 1
            return term
        }
        return number()
    }

    private mutating func number() -> Term? {
        guard let first = peek(), Self.isDigit(first) || first == UInt8(ascii: ".") else { return nil }

        if first == UInt8(ascii: "0"), let marker = peek(1),
           marker == UInt8(ascii: "x") || marker == UInt8(ascii: "b") {
            let radix = marker == UInt8(ascii: "x") ? 16 : 2
            let start = position + 2
            var end = start
            var digits: [UInt8] = []
            var prevWasUnderscore = false
            while end < bytes.count {
                let b = bytes[end]
                if b == UInt8(ascii: "_") {
                    if digits.isEmpty || prevWasUnderscore { break }
                    prevWasUnderscore = true
                    end += 1
                } else if let d = Self.digitValue(b), d < radix {
                    digits.append(b)
                    prevWasUnderscore = false
                    end += 1
                } else {
                    break
                }
            }
            if prevWasUnderscore { return nil }
            // "0b" followed by nothing binary is a size: zero bytes. Fall through.
            if !digits.isEmpty,
               let value = UInt64(String(decoding: digits, as: UTF8.self), radix: radix),
               value < 1 << 53 {
                position = end
                isSum = true
                return Term(value: Double(value))
            }
            if radix == 16 { return nil }
        }

        let start = position
        var cleaned: [UInt8] = []
        var usedUnderscore = false
        var seenDot = false
        while let byte = peek() {
            if Self.isDigit(byte) {
                cleaned.append(byte)
                position += 1
            } else if byte == UInt8(ascii: "."), !seenDot {
                seenDot = true
                cleaned.append(byte)
                position += 1
            } else if byte == UInt8(ascii: "_") {
                // Underscores must sit strictly between two digits (`1_000_000`).
                guard position > start, Self.isDigit(bytes[position - 1]),
                      let next = peek(1), Self.isDigit(next) else { return nil }
                usedUnderscore = true
                position += 1
            } else {
                break
            }
        }
        guard var value = Double(String(decoding: cleaned, as: UTF8.self)) else { return nil }
        if usedUnderscore { isSum = true }

        // Size suffix: k, m, g or t, optionally followed by "b" or "ib".
        var byteDimension = 0
        if let unit = peek(), let steps = [UInt8(ascii: "k"): 1, UInt8(ascii: "m"): 2, UInt8(ascii: "g"): 3,
                                          UInt8(ascii: "t"): 4][unit] {
            var length = 1
            if peek(1) == UInt8(ascii: "i"), peek(2) == UInt8(ascii: "b") { length = 3 }
            else if peek(1) == UInt8(ascii: "b") { length = 2 }
            if let next = peek(length), Self.isLetter(next) { return nil }   // "4gallons" is not a size
            position += length
            isSum = true
            byteDimension = 1
            value *= pow(1024, Double(steps))
        }
        return Term(value: value, byteDimension: byteDimension)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    private static func isLetter(_ byte: UInt8) -> Bool { byte >= 0x61 && byte <= 0x7A }

    private static func digitValue(_ byte: UInt8) -> Int? {
        if isDigit(byte) { return Int(byte - 0x30) }
        if byte >= 0x61, byte <= 0x66 { return Int(byte - 0x61) + 10 }
        return nil
    }
}
