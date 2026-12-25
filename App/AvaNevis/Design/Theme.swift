import AVCore
import SwiftUI

enum AvaTheme {
    static let background = Color(.background)
    static let surface = Color(.surface1)
    static let raised = Color(.surface2)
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

    static let timer = Font.largeTitle.scaled(by: 1.5).weight(.medium).monospacedDigit()
    static let expandedTimer = Font.largeTitle.scaled(by: 2).weight(.medium).monospacedDigit()
    static let timestamp = Font.subheadline.monospaced().weight(.medium)
    static let transcript = Font.body
    static let metadata = Font.subheadline.monospacedDigit()

    static let small: CGFloat = 4
    static let gap: CGFloat = 8
    static let inset: CGFloat = 16
    static let section: CGFloat = 24
    static let radius: CGFloat = 16
    static let target: CGFloat = 44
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
            case .warning: "exclamationmark.triangle.fill"
            case .success: "checkmark.circle.fill"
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
            Image(systemName: symbol ?? tone.symbol).accessibilityHidden(true)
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
