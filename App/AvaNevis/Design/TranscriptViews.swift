import AVCore
import SwiftUI

struct TimestampChip: View {
    enum State { case upcoming, active, played }

    let seconds: TimeInterval
    /// `nil` where the time belongs to no line that can be playing.
    let state: State?
    let seek: () -> Void

    private var spokenState: Text {
        switch state {
        case .active: Text("Current line")
        case .played: Text("Played")
        case .upcoming: Text("Upcoming")
        case nil: Text(verbatim: "")
        }
    }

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
        .accessibilityValue(spokenState)
        .accessibilityAddTraits(state == .active ? .isSelected : [])
    }
}

struct TranscriptLine: View {
    let segment: TranscriptSegment
    /// `segment.text.isRightToLeft`, found once and not each time the line is drawn.
    let isRightToLeft: Bool?
    let state: TimestampChip.State
    var speakerColor: Color = AvaTheme.speakers[0]
    /// Others have a speaker, and for this line nobody can be sure. Only said on screen: the
    /// transcript and its exports leave it out, as the desktop does.
    var isUncertain = false
    /// For a speaker who can be named.
    var rename: (() -> Void)?
    let seek: () -> Void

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
            SpokenText(text: segment.text)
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
            let name = HStack(alignment: .firstTextBaseline, spacing: 6) {
                SpeakerDot()
                Text(verbatim: speaker)
            }
            .font(.subheadline.weight(.semibold)).foregroundStyle(speakerColor)
            if let rename {
                Button(action: rename) {
                    name.multilineTextAlignment(.leading)
                        .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Speaker, \(speaker)")
                .accessibilityHint("Renames this speaker")
            } else {
                name.accessibilityElement(children: .ignore).accessibilityLabel("Speaker, \(speaker)")
            }
        } else if isUncertain {
            Text("Uncertain speaker").font(.subheadline).foregroundStyle(AvaTheme.secondary)
        }
    }
}

/// Before a speaker's name, in its colour, as on the desktop: it tells a name from a time.
struct SpeakerDot: View {
    @ScaledMetric(relativeTo: .subheadline) private var size = 6.0

    var body: some View {
        Circle().frame(width: size, height: size)
            // Centred on small letters, which stand on the baseline.
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + size / 3 }
            .accessibilityHidden(true)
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
        .padding(AvaTheme.gap)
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
