import AVCore
import SwiftUI

struct TimestampChip: View {
    enum State { case upcoming, active, played }

    let seconds: TimeInterval
    let state: State
    let seek: () -> Void

    var body: some View {
        Button(action: seek) {
            HStack(spacing: AvaTheme.small) {
                if state == .active { Image(systemName: "speaker.wave.2.fill") }
                if state == .played { Image(systemName: "checkmark") }
                DurationText(seconds: seconds)
            }
            .font(AvaTheme.timestamp)
            .foregroundStyle(state == .active ? AvaTheme.background : AvaTheme.timestampInk)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(state == .active ? AvaTheme.accent : AvaTheme.timestampFill, in: .capsule)
            .overlay { if state != .active { Capsule().strokeBorder(AvaTheme.timestampEdge) } }
            .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to \(DurationText.spoken(seconds))")
        .accessibilityValue(state == .active ? "Current line" : state == .played ? "Played" : "Upcoming")
        .accessibilityAddTraits(state == .active ? .isSelected : [])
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

struct TranscriptLine: View {
    let segment: TranscriptSegment
    /// `segment.text.isRightToLeft`, found once and not each time the line is drawn.
    let isRightToLeft: Bool?
    let state: TimestampChip.State
    var speakerColor: Color = AvaTheme.companion
    let seek: () -> Void
    @ScaledMetric(relativeTo: .body) private var spacing = 5

    @Environment(\.layoutDirection) private var layout

    // SwiftUI aligns wrapped lines inside Text. A short line also needs
    // its entire intrinsic frame placed against the first strong edge.
    private var edge: Alignment {
        guard let isRightToLeft else { return .leading }
        return isRightToLeft == (layout == .rightToLeft) ? .leading : .trailing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            ViewThatFits(in: .horizontal) {
                HStack { metadata }
                VStack(alignment: .leading) { metadata }
            }
            Text(verbatim: segment.text)
                .font(AvaTheme.transcript)
                .lineSpacing(spacing)
                .writingDirection(strategy: .contentBased)
                .multilineTextAlignment(strategy: .writingDirectionBased)
                .foregroundStyle(AvaTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: edge)
                .accessibilityAddTraits(state == .active ? .isSelected : [])
        }
        .padding(AvaTheme.gap)
        .frame(maxWidth: AvaTheme.readingWidth, alignment: .leading)
        .background(state == .active ? AvaTheme.surface : Color.clear, in: .rect(cornerRadius: AvaTheme.contentRadius))
    }

    @ViewBuilder private var metadata: some View {
        TimestampChip(seconds: segment.start, state: state, seek: seek)
        if let speaker = segment.speaker {
            Text(speaker).font(.subheadline.weight(.semibold)).foregroundStyle(speakerColor)
                .accessibilityLabel("Speaker, \(speaker)")
        }
    }
}

struct EngineBadge: View {
    let name: String
    var body: some View {
        Label(name, systemImage: "text.bubble")
            .labelStyle(RowLabelStyle())
            .font(.subheadline).foregroundStyle(AvaTheme.companion)
            .accessibilityLabel("Transcribed by \(name)")
    }
}

struct GapMarker: View {
    let gap: CaptureGap

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Hairline()
            StatusLine(text: gap.text, tone: .warning, symbol: "waveform.slash")
                .font(AvaTheme.metadata)
                .accessibilityLabel(gap.spokenText)
            Hairline()
        }
        .padding(.horizontal, AvaTheme.gap)
    }
}

extension CaptureGap {
    private var name: String {
        switch reason {
        case .userPause: String(localized: "Paused")
        case .interruption: String(localized: "Interrupted")
        case .routeChange: String(localized: "Microphone changed")
        case .appRelaunch: String(localized: "App reopened")
        case .storageStall: String(localized: "Storage too slow, audio lost")
        case .unknown: String(localized: "Audio gap")
        }
    }

    /// A gap of zero length is one whose length is not known.
    @MainActor var text: String {
        if duration <= 0 {
            return String(localized: "\(name) at \(formatTranscriptTimestamp(position)) · length unknown")
        }
        return String(localized: "\(name) at \(formatTranscriptTimestamp(position)) · \(DurationText.spoken(duration))")
    }

    @MainActor var spokenText: String {
        if duration <= 0 {
            return String(localized: "\(name) at \(DurationText.spoken(position)), length unknown")
        }
        return String(localized: "\(name) at \(DurationText.spoken(position)), gap of \(DurationText.spoken(duration))")
    }
}
