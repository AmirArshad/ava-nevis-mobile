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
    /// In the order in which they first speak, as on the desktop.
    static let speakers = [Color(.speaker1), Color(.speaker2), Color(.speaker3), Color(.speaker4), Color(.speaker5), Color(.speaker6)]

    /// Starting is the accent; red is only for a recording that runs. The light accent is
    /// too faint under the button's label.
    static let recordStart = adaptive { $0.userInterfaceStyle == .dark || $0.accessibilityContrast == .high ? .accent : .accentStrong }
    /// Under the red words of a button that deletes. At full strength the system's wash takes
    /// too much of their contrast.
    static let destructiveWash = recording.opacity(0.5)
    /// A timestamp that is not playing. Only on the background, where its contrast is measured.
    static let timestampFill = accent.opacity(0.14)
    static let timestampEdge = accent.opacity(0.18)
    static let timestampInk = adaptive { $0.userInterfaceStyle == .dark && $0.accessibilityContrast != .high ? .accentStrong : .textPrimary }
    /// Under a warning in the page. Flat, and only on the background. Its words are ink,
    /// secondary or strong; the status colour is only for the symbol.
    /// In light its wash turns muddy on the cool background: there it is a card with a stronger edge.
    static let warningBannerFill = Color(uiColor: UIColor {
        let isLight = $0.userInterfaceStyle != .dark && $0.accessibilityContrast != .high
        let color = UIColor(resource: isLight ? .surface1 : .warning).resolvedColor(with: $0)
        return isLight ? color : color.withAlphaComponent(0.2)
    })
    static let warningBannerEdge = Color(uiColor: UIColor {
        let isLight = $0.userInterfaceStyle != .dark && $0.accessibilityContrast != .high
        return UIColor(resource: .warning).resolvedColor(with: $0).withAlphaComponent(isLight ? 0.6 : 0.45)
    })

    /// The live trace. Decoration: words beside it always say the state. With Increase
    /// Contrast its bars are drawn without these opacities.
    enum Trace {
        static let axis = 0.16
        /// The line before a recording: brightest in the middle, gone at both ends.
        static let rest = Gradient(colors: [accent.opacity(0), accent.opacity(0.8), accent.opacity(0)])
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

    static let timer = MonoFont.font(.largeTitle, scale: timerScale, weight: .medium)
    static let expandedTimer = MonoFont.font(.largeTitle, scale: expandedTimerScale, weight: .medium)
    static let timerScale: CGFloat = 1.5
    static let expandedTimerScale: CGFloat = 2
    static let timestamp = MonoFont.font(.subheadline, weight: .semibold)
    static let playerTime = MonoFont.font(.subheadline)
    /// The name of a category above its value. Not for states, model names or prose.
    static let instrumentLabel = MonoFont.font(.caption, weight: .medium)
    /// The titles of pages. The face is wide, so a large one is a step smaller than the system's.
    static let pageTitle = MonoFont.font(.largeTitle, scale: pageTitleScale, weight: .semibold)
    static let smallPageTitle = MonoFont.font(.body, weight: .semibold)
    private static let pageTitleScale: CGFloat = 28 / 34

    /// Gives the titles the system draws in its bars the same face. Before the first bar exists.
    @MainActor static func setUpBarTitles() {
        guard MonoFont.isAvailable else { return }
        let bar = UINavigationBar.appearance()
        bar.largeTitleTextAttributes = [.font: MonoFont.uiFont(.largeTitle, scale: pageTitleScale, weight: .semibold)]
        bar.titleTextAttributes = [.font: MonoFont.uiFont(.body, weight: .semibold)]
    }

    /// Headings the app draws in its content. Lists keep the system's.
    static let coverHeading = Font.title2.weight(.semibold)
    static let heading = Font.title3.weight(.semibold)
    /// What was said, drawn by `SpokenText`. The scale evens out the face's tall letters.
    static let transcript = MonoFont.font(.body, scale: 0.92)
    static let arabicTranscript = ArabicFont.font(.body)

    /// The name of a recording, in the face of its transcript.
    static func recordingName(_ name: String, isPageTitle: Bool = false) -> Font {
        if name.isInArabicScript {
            return isPageTitle ? ArabicFont.font(.largeTitle, scale: pageTitleScale, bold: true) : ArabicFont.font(.body, bold: true)
        }
        return isPageTitle ? pageTitle : smallPageTitle
    }

    static let metadata = Font.subheadline.monospacedDigit()

    // Space between things, from the closest to the most apart.
    /// A title and what explains it.
    static let small: CGFloat = 4
    /// Rows of one group, and a symbol and its words.
    static let gap: CGFloat = 8
    /// Buttons beside or below each other.
    static let groupGap: CGFloat = 12
    /// Inside a card, and at the edges of the screen.
    static let inset: CGFloat = 16
    /// Groups that have nothing to do with each other.
    static let section: CGFloat = 24
    static let radius: CGFloat = 16
    /// Cards the app draws in its content.
    static let contentRadius: CGFloat = 8
    /// Buttons in the content. See `ContentButtonStyle`.
    static let buttonRadius: CGFloat = 6
    static let target: CGFloat = 44
    /// The buttons a recording is started and run with.
    static let controlHeight: CGFloat = 48
    /// The room of a symbol before words, so that the words of several rows start together.
    static let iconColumn: CGFloat = 22
    /// The one column of a page, and the most a transcript takes for easy reading.
    static let columnWidth: CGFloat = 560
    static let readingWidth: CGFloat = 640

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
        case .caption: .caption1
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
            RowSymbol(name: symbol ?? tone.symbol)
            Text(text).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(tone == .recording || tone == .error ? AvaTheme.ink : tone.color)
        }
        // Its lines start beside the symbol, also where the page is centred.
        .multilineTextAlignment(.leading)
        .foregroundStyle(tone.color)
        .accessibilityElement(children: .combine)
    }
}

/// A symbol before words, in a column as wide for every symbol.
struct RowSymbol: View {
    let name: String
    @ScaledMetric(relativeTo: .subheadline) private var column = AvaTheme.iconColumn

    var body: some View {
        Image(systemName: name).fontWeight(.regular).frame(minWidth: column).accessibilityHidden(true)
    }
}

/// A label whose words start where those of a `StatusLine` do.
struct RowLabelStyle: LabelStyle {
    @ScaledMetric(relativeTo: .subheadline) private var column = AvaTheme.iconColumn

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
            configuration.icon.frame(minWidth: column)
            configuration.title
        }
    }
}

extension View {
    /// Starts where the words beside a `RowSymbol` start.
    /// - Parameter always: `false` for long text, which needs the width at the largest sizes.
    func besideRowSymbol(always: Bool = true) -> some View { modifier(BesideRowSymbol(always: always)) }
}

private struct BesideRowSymbol: ViewModifier {
    let always: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var column = AvaTheme.iconColumn
    func body(content: Content) -> some View { 
        content.padding(.leading, always || !typeSize.isAccessibilitySize ? column + AvaTheme.gap : 0)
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
