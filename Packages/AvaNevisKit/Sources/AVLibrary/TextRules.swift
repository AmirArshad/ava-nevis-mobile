import CryptoKit
import Foundation

/// A compiled pattern. `NSRegularExpression` is used because the desktop's
/// parsers are defined by patterns, and its matching works on code units, so a
/// combining mark next to a marker never hides the marker.
struct TextPattern: @unchecked Sendable {
    private let expression: NSRegularExpression

    init(_ pattern: String, options: NSRegularExpression.Options = []) {
        // Patterns are constants in this module; a bad one is a programming error.
        expression = try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// The groups of the first match (index 0 is the whole match), or `nil`.
    func firstMatch(in text: String) -> [String?]? {
        let source = text as NSString
        guard let match = expression.firstMatch(in: text, range: NSRange(location: 0, length: source.length)) else { return nil }
        return Self.groups(of: match, in: source)
    }

    /// The groups, when the pattern covers all of `text`.
    func wholeMatch(in text: String) -> [String?]? {
        let source = text as NSString
        guard let match = expression.firstMatch(in: text, options: .anchored, range: NSRange(location: 0, length: source.length)),
              match.range.length == source.length
        else { return nil }
        return Self.groups(of: match, in: source)
    }

    func matches(_ text: String) -> Bool { firstMatch(in: text) != nil }

    /// Replaces each match with what `body` returns for its groups.
    func replacing(in text: String, with body: ([String?]) -> String) -> String {
        let source = text as NSString
        var result = ""
        var end = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: end, length: match.range.location - end))
            result += body(Self.groups(of: match, in: source))
            end = match.range.location + match.range.length
        }
        return result + source.substring(from: end)
    }

    private static func groups(of match: NSTextCheckingResult, in source: NSString) -> [String?] {
        (0..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            return range.location == NSNotFound ? nil : source.substring(with: range)
        }
    }
}

enum TextRules {
    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
    }

    /// Runs of white space become one space; none is left at the ends.
    static func collapsed(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if isSpace(scalar) {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace { out.append(" ") }
                pendingSpace = false
                out.append(scalar)
            }
        }
        return String(out)
    }

    static func trimmed(_ text: String) -> String {
        var view = Substring(text).unicodeScalars
        while let first = view.first, isSpace(first) { view.removeFirst() }
        while let last = view.last, isSpace(last) { view.removeLast() }
        return String(view)
    }

    static func prefix(_ text: String, scalars count: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(count)))
    }

    /// `\r\n` and `\r` become `\n`.
    static func normalizedNewlines(_ text: String) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(text.utf8.count)
        var previousWasReturn = false
        for byte in text.utf8 {
            if byte == 0x0D {
                out.append(0x0A)
            } else if !(byte == 0x0A && previousWasReturn) {
                out.append(byte)
            }
            previousWasReturn = byte == 0x0D
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func lines(_ text: String) -> [String] {
        text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    static func sha256Hex(_ data: some DataProtocol) -> String {
        SHA256.hash(data: data).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// The desktop's transcript hash: `sha256:` over the text with `\n` line ends.
    static func transcriptHash(_ text: String) -> String {
        "sha256:" + sha256Hex(Data(normalizedNewlines(text).utf8))
    }

    /// Counted in `Double`: a text from elsewhere can hold more seconds than an `Int`.
    static func timestampSeconds(_ text: String) -> Double? {
        let parts = text.split(separator: ":").map { Int($0) }
        guard parts.count == 2 || parts.count == 3, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }.reduce(0.0) { $0 * 60 + Double($1) }
    }

    /// A length or position that is safe to count with, here and on the screens:
    /// finite, not negative, and at most about 30 years.
    static func seconds(_ value: TimeInterval) -> TimeInterval {
        value.isFinite ? min(max(0, value), 1e9) : 0
    }
}
