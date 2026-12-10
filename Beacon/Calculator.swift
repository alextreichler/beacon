import Foundation

/// Works out sums typed into the search field: `1920*1080`, `0xff << 4`,
/// `4096 / 64`, `2^10`, `1.5gb / 4kb`.
///
/// Numbers may be decimal, hex (`0x`) or binary (`0b`), and may carry a size
/// suffix (k, m, g, t, optionally followed by b or ib), each step being 1024.
/// Operators, loosest first:  |   &   << >>   + -   * / %   unary - ~   ^
/// where `^` is "to the power of" (as on a calculator, not XOR as in C).
enum Calculator {
    struct Result: Equatable {
        /// What Return copies: "2073600", "0.75".
        let text: String
        /// Extra forms of the same number: "2,073,600 · 0x1FA400".
        let detail: String
    }

    /// Nil unless the whole text is a sum. A bare number is not one ("42" is
    /// a search), but a hex or binary literal or a size is ("0xff", "4gb").
    static func evaluate(_ input: String) -> Result? {
        var parser = Parser(Array(input.lowercased().utf8))
        guard let value = parser.expression(), parser.atEnd, parser.isSum, value.isFinite else { return nil }

        if value == value.rounded(), abs(value) < 9.0e15 {
            let integer = Int64(value)
            var forms = [grouped(integer)]
            if integer >= 0 { forms.append("0x" + String(integer, radix: 16, uppercase: true)) }
            return Result(text: String(integer), detail: forms.joined(separator: " · "))
        }
        let text = String(format: "%.10g", value)
        return Result(text: text, detail: input.trimmingCharacters(in: .whitespaces))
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
}

/// Recursive descent: one method per precedence level, each calling the next
/// tighter one. Every method returns nil on anything it cannot read.
private struct Parser {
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

    mutating func expression() -> Double? {
        guard var left = bitAnd() else { return nil }
        while take("|") {
            guard let right = bitAnd(), let a = Self.whole(left), let b = Self.whole(right) else { return nil }
            left = Double(a | b)
        }
        return left
    }

    private mutating func bitAnd() -> Double? {
        guard var left = shift() else { return nil }
        while take("&") {
            guard let right = shift(), let a = Self.whole(left), let b = Self.whole(right) else { return nil }
            left = Double(a & b)
        }
        return left
    }

    private mutating func shift() -> Double? {
        guard var left = sum() else { return nil }
        while true {
            let leftward: Bool
            if take("<<") { leftward = true } else if take(">>") { leftward = false } else { return left }
            guard let right = sum(), let a = Self.whole(left), let b = Self.whole(right), (0..<63).contains(b)
            else { return nil }
            left = Double(leftward ? a << b : a >> b)
        }
    }

    private mutating func sum() -> Double? {
        guard var left = product() else { return nil }
        while true {
            if take("+") {
                guard let right = product() else { return nil }
                left += right
            } else if take("-") {
                guard let right = product() else { return nil }
                left -= right
            } else {
                return left
            }
        }
    }

    private mutating func product() -> Double? {
        guard var left = unary() else { return nil }
        while true {
            skipSpaces()
            // "**" is a power, handled a level down; do not read it as two multiplications.
            if peek() == UInt8(ascii: "*"), peek(1) != UInt8(ascii: "*"), take("*") {
                guard let right = unary() else { return nil }
                left *= right
            } else if take("/") {
                guard let right = unary(), right != 0 else { return nil }
                left /= right
            } else if take("%") {
                guard let right = unary(), right != 0 else { return nil }
                left = left.truncatingRemainder(dividingBy: right)
            } else {
                return left
            }
        }
    }

    private mutating func unary() -> Double? {
        skipSpaces()
        if peek() == UInt8(ascii: "-") {
            position += 1   // a leading minus alone does not make "-5" a sum
            return unary().map { -$0 }
        }
        if take("~") {
            guard let value = unary(), let whole = Self.whole(value) else { return nil }
            return Double(~whole)
        }
        return power()
    }

    private mutating func power() -> Double? {
        guard let base = primary() else { return nil }
        if take("^") || take("**") {
            guard let exponent = unary() else { return nil }   // right-associative: 2^3^2 = 2^9
            return pow(base, exponent)
        }
        return base
    }

    private mutating func primary() -> Double? {
        skipSpaces()
        if peek() == UInt8(ascii: "(") {
            position += 1
            guard let value = expression() else { return nil }
            skipSpaces()
            guard peek() == UInt8(ascii: ")") else { return nil }
            position += 1
            return value
        }
        return number()
    }

    private mutating func number() -> Double? {
        guard let first = peek(), Self.isDigit(first) || first == UInt8(ascii: ".") else { return nil }

        if first == UInt8(ascii: "0"), let marker = peek(1),
           marker == UInt8(ascii: "x") || marker == UInt8(ascii: "b") {
            let radix = marker == UInt8(ascii: "x") ? 16 : 2
            let start = position + 2
            var end = start
            while end < bytes.count, Self.digitValue(bytes[end]).map({ $0 < radix }) == true { end += 1 }
            // "0b" followed by nothing binary is a size: zero bytes. Fall through.
            if end > start, let value = UInt64(String(decoding: bytes[start..<end], as: UTF8.self), radix: radix),
               value < 1 << 53 {
                position = end
                isSum = true
                return Double(value)
            }
            if radix == 16 { return nil }
        }

        let start = position
        while let byte = peek(), Self.isDigit(byte) || byte == UInt8(ascii: ".") { position += 1 }
        guard var value = Double(String(decoding: bytes[start..<position], as: UTF8.self)) else { return nil }

        // Size suffix: k, m, g or t, optionally followed by "b" or "ib".
        if let unit = peek(), let steps = [UInt8(ascii: "k"): 1, UInt8(ascii: "m"): 2, UInt8(ascii: "g"): 3,
                                          UInt8(ascii: "t"): 4][unit] {
            var length = 1
            if peek(1) == UInt8(ascii: "i"), peek(2) == UInt8(ascii: "b") { length = 3 }
            else if peek(1) == UInt8(ascii: "b") { length = 2 }
            if let next = peek(length), Self.isLetter(next) { return nil }   // "4gallons" is not a size
            position += length
            isSum = true
            value *= pow(1024, Double(steps))
        }
        return value
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    private static func isLetter(_ byte: UInt8) -> Bool { byte >= 0x61 && byte <= 0x7A }

    private static func digitValue(_ byte: UInt8) -> Int? {
        if isDigit(byte) { return Int(byte - 0x30) }
        if byte >= 0x61, byte <= 0x66 { return Int(byte - 0x61) + 10 }
        return nil
    }
}
