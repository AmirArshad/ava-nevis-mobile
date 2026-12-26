import AVCore
import SwiftUI

private struct BannerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A result, in the place its content asks for. Record and Import share it, so that a saved
/// recording is said in the same way on both.
struct NoticeView: View {
    let content: RecordNoticeContent
    /// What the banner opens.
    let recordingID: RecordingID?
    let dismiss: () -> Void
    var showRecovery: () -> Void = {}
    @Environment(\.openRecording) private var openRecording
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch content.place {
            case .card:
                InfoCard(title: content.title, purpose: content.detail ?? "", tone: content.tone) {
                    outcome.font(.subheadline)
                    actions
                    if let technical = content.technical { TechnicalDetails(text: technical) }
                }
            case .banner:
                banner.transition(reduceMotion ? .identity : .opacity.animation(.easeOut(duration: 0.15)))
            }
        }
        .multilineTextAlignment(.leading)
    }

    /// Flat and low: the audio is saved. Lilac, and yellow when it ended early.
    /// All of it opens the recording; only the cross does not.
    private var banner: some View {
        Group {
            if content.actions.contains(.openInHistory) {
                Button { if let recordingID { openRecording?(recordingID) } } label: { bannerContent }
                    .buttonStyle(BannerButtonStyle())
            } else {
                bannerContent.accessibilityElement(children: .combine)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .contentButton(.quietest)
                .font(.footnote)
        }
        .frame(maxWidth: typeSize.isAccessibilitySize ? nil : 400)
    }

    private var bannerContent: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    RowSymbol(name: content.tone.symbol).foregroundStyle(content.tone.color)
                    Text(content.title).fontWeight(.semibold).foregroundStyle(AvaTheme.ink)
                }
                .font(.subheadline)
                // Only the title makes room for the cross.
                .padding(.trailing, AvaTheme.target - AvaTheme.groupGap)
                if let detail = content.detail {
                    Text(detail).foregroundStyle(AvaTheme.secondary).besideRowSymbol()
                }
                outcome
            }
            if content.actions.contains(.openInHistory) {
                // The accent is too faint on the banner in light.
                Text("Open in History")
                    .font(.subheadline.weight(.medium)).foregroundStyle(AvaTheme.strong).besideRowSymbol()
            }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.groupGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isWarning ? AvaTheme.warningBannerFill : AvaTheme.bannerFill, in: .rect(cornerRadius: AvaTheme.contentRadius))
        .overlay {
            RoundedRectangle(cornerRadius: AvaTheme.contentRadius).strokeBorder(isWarning ? AvaTheme.warningBannerEdge : AvaTheme.bannerEdge, lineWidth: 1)
        }
        .contentShape(.rect)
    }

    private var isWarning: Bool { content.tone == .warning }

    @ViewBuilder private var outcome: some View {
        if let outcome = content.outcome {
            let words = Text(outcome.text).foregroundStyle(AvaTheme.secondary)
            if outcome.tone == .success {
                // The title has the tick already.
                words.besideRowSymbol()
            } else {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    RowSymbol(name: outcome.symbol ?? outcome.tone.symbol).foregroundStyle(outcome.tone.color)
                    words
                }
            }
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: AvaTheme.groupGap) { buttons }
            }
            VStack(alignment: .leading, spacing: AvaTheme.groupGap) { buttons }
        }
    }

    private var buttons: some View {
        ForEach(content.actions, id: \.self) { action in
            switch action {
            // Only what was saved can be opened, and that is said in the banner.
            case .openInHistory: EmptyView()
            case .recoverAudio: Button("Recover audio", action: showRecovery).contentButton(.primary)
            case .openSettings: SettingsButton()
            case .dismiss: Button("Dismiss", action: dismiss).contentButton(.secondary)
            }
        }
    }
}
