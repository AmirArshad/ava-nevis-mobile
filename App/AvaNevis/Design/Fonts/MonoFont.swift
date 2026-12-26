import SwiftUI
import UIKit

/// The bundled monospaced face, for clocks, timestamps and small category labels. Compiled into the app and the
/// widget extension, which each bring the font along.
enum MonoFont {
    /// A place on the font's weight axis.
    enum Weight: Int, CaseIterable {
        case regular = 400, medium = 500, semibold = 600

        fileprivate var system: Font.Weight {
            switch self {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            }
        }
    }

    /// Without the file the system's monospaced face stands in, never a proportional one.
    static let isAvailable = Weight.allCases.allSatisfy { UIFont(name: name($0), size: 17) != nil }

    /// Grows with the text size like `style` does.
    static func font(_ style: Font.TextStyle, scale: CGFloat = 1, weight: Weight = .regular) -> Font {
        guard isAvailable else { return Font.system(style, design: .monospaced).scaled(by: scale).weight(weight.system) }
        return .custom(name(weight), size: defaultSize(of: style) * scale, relativeTo: style)
    }

    /// For what UIKit draws. At the text size of the moment.
    static func uiFont(_ style: Font.TextStyle, scale: CGFloat = 1, weight: Weight = .regular) -> UIFont {
        let size = defaultSize(of: style) * scale
        let font = UIFont(name: name(weight), size: size) ?? .monospacedSystemFont(ofSize: size, weight: .semibold)
        return UIFontMetrics(forTextStyle: style == .largeTitle ? .largeTitle : .body).scaledFont(for: font)
    }

    /// The font names no medium, and asking for one with `Font.weight` gives its semibold.
    /// This is the system's own name for any other place on the axis: the value in 16.16.
    static func name(_ weight: Weight) -> String {
        weight == .regular ? "CascadiaMono-Regular" : "CascadiaMono-Regular_wght" + String(weight.rawValue << 16, radix: 16, uppercase: true)
    }

    static func defaultSize(of style: Font.TextStyle) -> CGFloat {
        let style: UIFont.TextStyle = switch style {
        case .largeTitle: .largeTitle
        case .title2: .title2
        case .subheadline: .subheadline
        case .caption: .caption1
        default: .body
        }
        let standard = UITraitCollection(preferredContentSizeCategory: .large)
        return UIFontDescriptor.preferredFontDescriptor(withTextStyle: style, compatibleWith: standard).pointSize
    }
}
