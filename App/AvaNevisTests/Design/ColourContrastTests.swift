import Testing
import UIKit
@testable import AvaNevis

/// The light palette keeps every foreground at least as readable as the light values before it.
@MainActor @Suite struct ColourContrastTests {
    /// Lowest ratio against Background, Surface1, Surface2 and Surface3, from `Assets.xcassets/README.md`
    /// as it was before the palette "Cool mist".
    static let floor: [(String, [Double])] = [
        ("TextPrimary", [16.29, 17.63, 15.30, 14.19]), ("TextSecondary", [8.18, 8.85, 7.68, 7.13]),
        ("TextTertiary", [6.01, 6.51, 5.65, 5.24]), ("Accent", [5.61, 6.07, 5.27, 4.89]),
        ("AccentStrong", [7.89, 8.53, 7.41, 6.87]), ("AccentDeep", [3.37, 3.65, 3.16, 2.93]),
        ("Companion", [5.77, 6.24, 5.42, 5.02]), ("Recording", [6.07, 6.57, 5.70, 5.29]),
        ("Success", [5.94, 6.43, 5.58, 5.17]), ("Warning", [6.31, 6.83, 5.93, 5.50]),
        ("Speaker1", [5.82, 6.30, 5.47, 5.07]), ("Speaker2", [5.81, 6.29, 5.46, 5.06]),
        ("Speaker3", [5.82, 6.30, 5.47, 5.07]), ("Speaker4", [5.87, 6.35, 5.51, 5.11]),
        ("Speaker5", [5.81, 6.29, 5.46, 5.06]), ("Speaker6", [5.81, 6.29, 5.46, 5.06]),
    ]

    @Test func noLightColourIsFainterThanBefore() throws {
        let surfaces = try ["Background", "Surface1", "Surface2", "Surface3"].map(luminance)
        for (name, lowest) in Self.floor {
            let ink = try luminance(name)
            for (surface, least) in zip(surfaces, lowest) {
                let ratio = (max(ink, surface) + 0.05) / (min(ink, surface) + 0.05)
                // The floor is written to two places.
                #expect(ratio >= least - 0.005, "\(name): \(ratio) < \(least)")
            }
        }
    }

    /// The WCAG relative luminance of the light value without increased contrast.
    private func luminance(_ name: String) throws -> Double {
        let traits = UITraitCollection { $0.userInterfaceStyle = .light; $0.accessibilityContrast = .normal }
        let colour = try #require(UIColor(named: name, in: .main, compatibleWith: traits)).resolvedColor(with: traits)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        #expect(colour.getRed(&red, green: &green, blue: &blue, alpha: nil))
        let linear = [red, green, blue].map { Double($0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
