import AVCore
import Foundation

// Pure text and time logic: engine tokens to words, words across window edges,
// words to transcript segments. The segment rules are the desktop's.

/// A piece of text as a model emits it. A leading space starts a new word.
struct TimedToken: Hashable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
}

enum PieceAssembly {
    // MARK: Tokens to words

    /// Joins sub-word tokens into words. As on desktop, a token that is only a
    /// space starts the next word, and trailing punctuation joins the word before.
    static func words(from tokens: [TimedToken]) -> [TimedPiece] {
        var result: [TimedPiece] = []
        var boundary = true
        for token in tokens {
            let text = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                if !token.text.isEmpty { boundary = true }
                continue
            }
            let spaced = boundary || token.text.first!.isWhitespace
            // Scripts without spaces keep each token as its own timed piece.
            let unspacedScript = startsWithUnspacedScript(text) || (result.last.map { endsWithUnspacedScript($0.text) } ?? false)
            if !result.isEmpty, !spaced, !unspacedScript || key(text).isEmpty {
                result[result.count - 1].text += text
                result[result.count - 1].end = max(result[result.count - 1].end, token.end)
            } else {
                result.append(TimedPiece(start: token.start, end: token.end, text: text, spaceBefore: spaced && !unspacedScript))
            }
            boundary = token.text.last!.isWhitespace
        }
        return result
    }

    static func startsWithUnspacedScript(_ text: String) -> Bool { text.unicodeScalars.first.map(isUnspaced) ?? false }
    static func endsWithUnspacedScript(_ text: String) -> Bool { text.unicodeScalars.last.map(isUnspaced) ?? false }

    private static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x3FFFF: true
        default: false
        }
    }

    // MARK: Across a window edge

    /// How many pieces on each side of the edge are compared.
    static let seamPieces = 8
    /// How far from the edge the two windows are compared, and how far apart the
    /// same word may be timed in both.
    static let seamReach: TimeInterval = 0.75
    static let sameWordTolerance: TimeInterval = 0.5
    /// A single repeated word is only a duplicate when it is timed almost the
    /// same: people do say "very very".
    static let singleWordTolerance: TimeInterval = 0.16

    /// The pieces the new window adds after an edge at `seam`.
    ///
    /// Both windows heard the audio around the edge. A word belongs to the window
    /// that owns its start, so a word cut by the edge comes whole from the earlier
    /// window, which heard a second beyond it. The two windows may time a word
    /// slightly differently, which leaves two cases to repair: a word both windows
    /// claim (dropped here) and a word neither claims (put back here).
    ///
    /// - Parameters:
    ///   - previous: what the transcript holds so far. Its last `seamPieces` pieces
    ///     are enough.
    ///   - lookahead: what the earlier window heard after the edge and did not keep.
    ///   - following: everything the new window heard, in recording time.
    static func join(previous: [TimedPiece], lookahead: [TimedPiece], following: [TimedPiece], seam: TimeInterval) -> [TimedPiece] {
        let tail = previous.suffix(seamPieces).filter { abs($0.start - seam) <= seamReach }

        // Claimed by neither: the earlier window put it after the edge, the new
        // one puts it before.
        let lost = following.filter { piece in
            piece.start < seam && seam - piece.start <= sameWordTolerance
                && lookahead.contains { isSame($0, piece, within: sameWordTolerance) }
                && !tail.contains { isSame($0, piece, within: sameWordTolerance) }
        }
        let owned = following.filter { $0.start >= seam }

        // Claimed by both: the longest run that ends the transcript and starts
        // the new window.
        let head = owned.prefix(seamPieces).filter { $0.start - seam <= seamReach }
        var duplicates = 0
        if lost.isEmpty {
            for length in stride(from: min(tail.count, head.count), through: 1, by: -1) {
                let tolerance = length == 1 ? singleWordTolerance : sameWordTolerance
                if zip(tail.suffix(length), head.prefix(length)).allSatisfy({ isSame($0, $1, within: tolerance) }) {
                    duplicates = length
                    break
                }
            }
        }

        var added = lost + owned.dropFirst(duplicates)
        // Time never runs backwards in a transcript.
        var floor = previous.last?.start ?? 0
        for index in added.indices {
            added[index].start = max(added[index].start, floor)
            added[index].end = max(added[index].end, added[index].start)
            floor = added[index].start
        }
        return added
    }

    private static func isSame(_ a: TimedPiece, _ b: TimedPiece, within tolerance: TimeInterval) -> Bool {
        let left = key(a.text)
        return !left.isEmpty && left == key(b.text) && abs(a.start - b.start) <= tolerance
    }

    /// Letters and digits only, without case.
    static func key(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    // MARK: Words to segments

    /// The desktop's rules: a segment ends after `.`, `!` or `?` (and their
    /// Chinese and Japanese forms), before a pause of a second, and before it
    /// would last longer than 20 seconds. The desktop does not know the question mark
    /// of Persian and Arabic (`؟`) and the full stop of Urdu (`۔`).
    static func segments(from pieces: [TimedPiece], withWords: Bool) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        var current: TranscriptSegment?
        for piece in pieces {
            if let open = current, piece.start - open.end >= 1 || piece.end - open.start > 20 {
                result.append(open)
                current = nil
            }
            let word = WordTiming(start: piece.start, end: piece.end, text: piece.text)
            if var open = current {
                open.end = max(open.end, piece.end)
                open.text += (piece.spaceBefore ? " " : "") + piece.text
                open.words?.append(word)
                current = open
            } else {
                current = TranscriptSegment(start: piece.start, end: piece.end, text: piece.text, words: withWords ? [word] : nil)
            }
            if let last = piece.text.last, ".!?。！？؟۔".contains(last), let open = current {
                result.append(open)
                current = nil
            }
        }
        if let current { result.append(current) }
        return result
    }
}
