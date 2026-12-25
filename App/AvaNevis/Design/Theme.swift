import AVCore
import SwiftUI

enum AvaTheme {
    static let background = Color(.background)
    static let surface = Color(.surface1)
    static let elevated = Color(.surface3)
    static let hairline = Color(.hairline)
    static let softHairline = Color(.hairlineSoft)
    static let ink = Color(.textPrimary)
    static let secondary = Color(.textSecondary)
    // Only on background and surface. On raised surfaces use secondary.
    static let tertiary = Color(.textTertiary)
    static let accent = Color(.accent)
    static let strong = Color(.accentStrong)
    static let deep = Color(.accentDeep)
    static let recording = Color(.recording)
    static let success = Color(.success)
    static let warning = Color(.warning)
    static let companion = Color(.companion)

    /// Starting is the accent; red is only for a recording that runs. The light accent is
    /// too faint under the button's label.
    static let recordStart = adaptive { $0.userInterfaceStyle == .dark || $0.accessibilityContrast == .high ? .accent : .accentStrong }
    /// A timestamp that is not playing. Only on the background, where its contrast is measured.
    static let timestampFill = accent.opacity(0.14)
    static let timestampEdge = accent.opacity(0.18)
    static let timestampInk = adaptive { $0.userInterfaceStyle == .dark && $0.accessibilityContrast != .high ? .accentStrong : .textPrimary }

    /// The live trace. Decoration: words beside it always say the state. With Increase
    /// Contrast its bars are drawn without these opacities.
    enum Trace {
        static let axis = 0.16
        static let head = 0.98
        static let rail = 0.12
        static let railFill = 0.85
        static let past = Gradient(stops: [
            .init(color: accent.opacity(0.38), location: 0),
            .init(color: accent.opacity(0.70), location: 0.2),
            .init(color: accent.opacity(0.78), location: 0.8),
            .init(color: accent.opacity(0.90), location: 1),
        ])
        static let frameRadius: CGFloat = 4
    }

    static let timer = Font.largeTitle.scaled(by: timerScale).weight(.medium).monospaced()
    static let expandedTimer = Font.largeTitle.scaled(by: expandedTimerScale).weight(.medium).monospaced()
    static let timerScale: CGFloat = 1.5
    static let expandedTimerScale: CGFloat = 2
    static let timestamp = Font.subheadline.monospaced().weight(.semibold)
    static let playerTime = Font.subheadline.monospaced()
    /// Headings the app draws in its content. Navigation, lists and sheets keep the system's.
    static let coverHeading = Font.title2.weight(.semibold)
    static let heading = Font.title3.weight(.semibold)
    static let recordButton = Font.title3.weight(.semibold)
    static let transcript = Font.body
    static let metadata = Font.subheadline.monospacedDigit()

    static let small: CGFloat = 4
    static let gap: CGFloat = 8
    static let inset: CGFloat = 16
    static let section: CGFloat = 24
    static let radius: CGFloat = 16
    /// Cards the app draws in its content. Buttons keep `radius`.
    static let contentRadius: CGFloat = 8
    static let target: CGFloat = 44

    private static func adaptive(_ choose: @escaping @Sendable (UITraitCollection) -> ColorResource) -> Color {
        Color(uiColor: UIColor { UIColor(resource: choose($0)).resolvedColor(with: $0) })
    }
}

extension View {
    /// Letter spacing in parts of the type size, for a few short words or digits of the
    /// app's own. Never for what a user typed. None at accessibility sizes, and none where
    /// the interface runs right to left: spacing breaks joined letters.
    func tracking(em: Double, of style: Font.TextStyle, scale: CGFloat = 1) -> some View {
        modifier(EmTracking(em: em, style: style, scale: scale))
    }

    /// The words on a main button. Its fill is the accent, or red for Stop.
    func prominentLabel() -> some View {
        fontWeight(.semibold).foregroundStyle(AvaTheme.background)
    }
}

private struct EmTracking: ViewModifier {
    let em: Double
    let style: Font.TextStyle
    let scale: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction

    func body(content: Content) -> some View {
        content.tracking(typeSize.isAccessibilitySize || direction == .rightToLeft ? 0 : em * size)
    }

    private var size: CGFloat {
        let style: UIFont.TextStyle = switch style {
        case .largeTitle: .largeTitle
        case .title2: .title2
        case .title3: .title3
        default: .body
        }
        let category = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        return UIFont.preferredFont(forTextStyle: style, compatibleWith: category).pointSize * scale
    }
}

struct Hairline: View {
    @Environment(\.displayScale) private var scale
    var body: some View {
        AvaTheme.hairline.frame(height: 1 / scale).accessibilityHidden(true)
    }
}

/// Durations in words, each made once. While something plays, the same few are asked for
/// ten times a second, and only a new whole second has new words.
@MainActor
final class SpokenDurations {
    private static let limit = 256

    private let locale: () -> Locale
    private let format: (TimeInterval, Locale) -> String
    private var texts: [TimeInterval: String] = [:]
    private var textsLocale: Locale?

    init(
        locale: @escaping () -> Locale = { .current },
        format: @escaping (TimeInterval, Locale) -> String = { seconds, locale in
            Duration.seconds(seconds)
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
        }
    ) {
        self.locale = locale
        self.format = format
    }

    func text(for seconds: TimeInterval) -> String {
        let whole = max(0, seconds.isFinite ? seconds.rounded(.down) : 0)
        let locale = locale()
        if locale != textsLocale || texts.count >= Self.limit { texts = [:] }
        textsLocale = locale
        if let text = texts[whole] { return text }
        let text = format(whole, locale)
        texts[whole] = text
        return text
    }
}

struct DurationText: View {
    let seconds: TimeInterval

    private static let words = SpokenDurations()

    static func spoken(_ seconds: TimeInterval) -> String { words.text(for: seconds) }

    var body: some View {
        Text(verbatim: formatTranscriptTimestamp(seconds))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .accessibilityLabel(Self.spoken(seconds))
    }
}

struct RecordingTimer: View {
    let seconds: TimeInterval
    var expanded = false

    var body: some View {
        DurationText(seconds: seconds)
            .font(expanded ? AvaTheme.expandedTimer : AvaTheme.timer)
            .tracking(em: -0.01, of: .largeTitle, scale: expanded ? AvaTheme.expandedTimerScale : AvaTheme.timerScale)
            .foregroundStyle(AvaTheme.ink)
            .accessibilityLabel("Elapsed time")
            .accessibilityValue(DurationText.spoken(seconds))
    }
}

struct StatusLine: View {
    enum Tone {
        case neutral, recording, warning, success, error

        var symbol: String {
            switch self {
            case .neutral: "info.circle"
            case .recording: "record.circle.fill"
            case .warning: "exclamationmark.triangle"
            case .success: "checkmark.circle"
            case .error: "xmark.octagon.fill"
            }
        }

        var color: Color {
            switch self {
            case .neutral: AvaTheme.secondary
            case .recording, .error: AvaTheme.recording
            case .warning: AvaTheme.warning
            case .success: AvaTheme.success
            }
        }
    }

    let text: String
    var tone: Tone = .neutral
    var symbol: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
            Image(systemName: symbol ?? tone.symbol).fontWeight(.regular).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(tone == .recording || tone == .error ? AvaTheme.ink : tone.color)
        }
        .foregroundStyle(tone.color)
        .accessibilityElement(children: .combine)
    }
}

enum RecordingHaptic {
    case start, stop, mark, warning

    var feedback: SensoryFeedback {
        switch self {
        case .start: .impact(weight: .medium)
        case .stop: .impact(weight: .light)
        case .mark: .selection
        case .warning: .warning
        }
    }
}
