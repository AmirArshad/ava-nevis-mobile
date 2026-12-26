import SwiftUI
import UIKit

/// The bundled face for Persian, Arabic and the other languages in Arabic script, beside
/// Cascadia Mono for the rest. Cascadia has these letters too, but stretches them to one width.
enum ArabicFont {
    static let isAvailable = UIFont(name: name(bold: false), size: 17) != nil && UIFont(name: name(bold: true), size: 17) != nil

    static func font(_ style: Font.TextStyle, scale: CGFloat = 1, bold: Bool = false) -> Font {
        guard isAvailable else { return Font.system(style).scaled(by: scale).weight(bold ? .semibold : .regular) }
        return .custom(name(bold: bold), size: MonoFont.defaultSize(of: style) * scale, relativeTo: style)
    }

    static func name(bold: Bool) -> String { bold ? "Vazirmatn-Regular_SemiBold" : "Vazirmatn-Regular" }
}

extension String {
    /// Reads from the right and is in Arabic script, so not for Hebrew.
    var isInArabicScript: Bool { isRightToLeft == true && unicodeScalars.contains(where: \.isArabic) }

    /// Words in Arabic script, with the spaces and joiners between them.
    var arabicRanges: [Range<String.Index>] {
        // Most lines are plain Latin letters.
        guard unicodeScalars.contains(where: \.isArabic) else { return [] }
        var ranges: [Range<String.Index>] = []
        var search = startIndex..<endIndex
        while let found = range(
            of: #"[\p{Script=Arabic}\p{M}]+(?:[\s\u200C]+[\p{Script=Arabic}\p{M}]+)*"#, options: .regularExpression, range: search
        ) {
            ranges.append(found)
            search = found.upperBound..<endIndex
        }
        return ranges
    }
}

extension Unicode.Scalar {
    fileprivate var isArabic: Bool {
        switch value {
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFC: true
        default: false
        }
    }
}

/// What was said, each script in its own face.
struct SpokenText: View {
    let text: String
    @ScaledMetric(relativeTo: .body) private var spacing = 5

    var body: some View {
        if text.isInArabicScript {
            // This face brings its own room between lines.
            Text(verbatim: text).font(AvaTheme.arabicTranscript)
        } else {
            Text(styled).font(AvaTheme.transcript).lineSpacing(spacing)
        }
    }

    private var styled: AttributedString {
        var styled = AttributedString(text)
        for range in text.arabicRanges {
            if let range = Range(range, in: styled) { styled[range].font = AvaTheme.arabicTranscript }
        }
        return styled
    }
}

extension String {
    /// The direction of the first letter that has one. `nil` when none has.
    var isRightToLeft: Bool? {
        // Most lines begin with a plain Latin letter, and need no regular expression.
        for scalar in unicodeScalars {
            guard scalar.isASCII else { break }
            if scalar.properties.isAlphabetic { return false }
        }
        guard let first = range(of: #"[\p{bc=L}\p{bc=R}\p{bc=AL}]"#, options: .regularExpression) else { return nil }
        return self[first].range(of: #"[\p{bc=R}\p{bc=AL}]"#, options: .regularExpression) != nil
    }
}
