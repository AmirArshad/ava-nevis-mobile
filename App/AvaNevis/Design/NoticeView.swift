import AVCore
import SwiftUI

extension View {
    /// The one surface of notices and cards: flat, small corners, one hairline.
    func noticeShell(_ fill: Color = AvaTheme.surface) -> some View {
        background(fill, in: .rect(cornerRadius: AvaTheme.contentRadius))
            .overlay { RoundedRectangle(cornerRadius: AvaTheme.contentRadius).strokeBorder(AvaTheme.hairline, lineWidth: 1) }
    }
}

/// A notice that is a button: its surface is raised while it is pressed.
struct NoticeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .noticeShell(configuration.isPressed ? AvaTheme.elevated : AvaTheme.surface)
            .contentShape(.rect)
    }
}

/// What happened, and in a second line what became of it, centred between two columns of equal
/// width: the cross goes into the first, and the chevron into the second.
private struct NoticeRow: View {
    let content: RecordNoticeContent
    let opens: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            // The largest text needs the whole width, below the cross and the chevron.
            if typeSize.isAccessibilitySize {
                VStack(spacing: 0) {
                    chevron.frame(maxWidth: .infinity, alignment: .trailing)
                    words.padding([.horizontal, .bottom], AvaTheme.groupGap)
                }
            } else {
                HStack(spacing: 0) {
                    Color.clear.frame(width: AvaTheme.target, height: 0)
                    words.padding(.vertical, AvaTheme.gap)
                    chevron
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .contentTransition(.opacity)
        .frame(minHeight: NoticeView.rowHeight)
    }

    private var words: some View {
        VStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.small) {
                if let symbol = content.symbol {
                    Image(systemName: symbol).foregroundStyle(content.tone.color)
                }
                Text(content.title).fontWeight(.semibold).foregroundStyle(AvaTheme.ink)
            }
            .font(.subheadline)
            if let line = content.line {
                Text(line).font(.footnote).foregroundStyle(AvaTheme.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    /// Its column stays when there is nothing to open, so that the words keep the axis.
    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold)).foregroundStyle(AvaTheme.strong)
            .frame(width: AvaTheme.target, height: AvaTheme.target)
            .opacity(opens ? 1 : 0)
            .accessibilityHidden(true)
    }
}

/// A result, in the place its content asks for. Record and Import share it, so that a saved
/// recording is said in the same way on both.
struct NoticeView: View {
    let content: RecordNoticeContent
    /// What the row opens.
    let recordingID: RecordingID?
    let dismiss: () -> Void
    var showRecovery: () -> Void = {}
    /// Where a row leads that waits for a set-up.
    var setUp: () -> Void = {}
    /// What VoiceOver says a tap does, where that is neither a recording nor a set-up of one.
    var hint: String?
    @Environment(\.openRecording) private var openRecording
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    /// `-DetailsOpen YES`, to look at them.
    @State private var showsDetails = UserDefaults.standard.bool(forKey: "DetailsOpen")
    #else
    @State private var showsDetails = false
    #endif

    /// With standard text. The page may leave less.
    static let rowWidth: CGFloat = 320
    static let rowHeight: CGFloat = 56

    var body: some View {
        Group {
            switch content.place {
            case .card: card
            case .row: row
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: content)
        .transition(reduceMotion ? .identity : .opacity.animation(.easeOut(duration: 0.15)))
    }

    private var cross: some View {
        Button("Dismiss", systemImage: "xmark", action: dismiss)
            .labelStyle(.iconOnly)
            .contentButton(.quietest)
            .font(.footnote)
    }

    // MARK: Row

    /// The whole block stands on the axis of the page, with nothing beside it.
    private var row: some View {
        opening
            .overlay(alignment: typeSize.isAccessibilitySize ? .topLeading : .leading) {
                // Read after the row, though it stands before its words.
                cross.accessibilitySortPriority(-1)
            }
            .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : Self.rowWidth)
            .accessibilityElement(children: .contain)
    }

    /// All of it but the cross opens the recording.
    @ViewBuilder private var opening: some View {
        let isSetUp = content.actions.contains(.setUp)
        if isSetUp || content.actions.contains(.openInHistory) {
            Button { if isSetUp { setUp() } else if let recordingID { openRecording?(recordingID) } } label: {
                NoticeRow(content: content, opens: true)
            }
            .buttonStyle(NoticeButtonStyle())
            .accessibilityLabel(content.spoken)
            .accessibilityHint(hint ?? (isSetUp ? RecordNoticeContent.setUpHint : RecordNoticeContent.openHint))
        } else {
            NoticeRow(content: content, opens: false)
                .noticeShell()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(content.spoken)
        }
    }

    // MARK: Card

    private var card: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    if let symbol = content.symbol { RowSymbol(name: symbol).foregroundStyle(content.tone.color) }
                    Text(content.title).accessibilityAddTraits(.isHeader)
                }
                .font(.headline)
                // Only the title makes room for the cross.
                .padding(.trailing, AvaTheme.target - AvaTheme.gap)
                if let line = content.line {
                    Text(line)
                        .font(.subheadline).foregroundStyle(AvaTheme.secondary)
                        .besideRowSymbol(always: false)
                }
            }
            if content.technical != nil || content.actions != [.dismiss] {
                actions
            }
            if showsDetails, let technical = content.technical {
                Text(verbatim: technical)
                    .font(.footnote.monospaced())
                    .foregroundStyle(AvaTheme.secondary)
                    .textSelection(.enabled)
                    .besideRowSymbol(always: false)
            }
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(AvaTheme.ink)
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.groupGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .noticeShell()
        // The large cross would touch the corner.
        .overlay(alignment: .topTrailing) { cross.padding(typeSize.isAccessibilitySize ? AvaTheme.small : 0) }
        .accessibilityElement(children: .contain)
    }

    /// The one thing to do, and the details beside it.
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: AvaTheme.groupGap) {
                    primary
                    Spacer(minLength: 0)
                    detailsToggle
                }
            }
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                primary
                detailsToggle
            }
        }
        .besideRowSymbol(always: false)
    }

    @ViewBuilder private var primary: some View {
        ForEach(content.actions, id: \.self) { action in
            switch action {
            // A card opens nothing, and its cross dismisses it.
            case .openInHistory, .setUp, .dismiss: EmptyView()
            case .recoverAudio: Button("Recover audio", action: showRecovery).contentButton(.primary)
            case .openSettings: SettingsButton(minSize: ContentButtonStyle.leastSize)
            }
        }
    }

    @ViewBuilder private var detailsToggle: some View {
        if content.technical != nil {
            Button { showsDetails.toggle() } label: {
                HStack(spacing: AvaTheme.small) {
                    Text("Details")
                    Image(systemName: showsDetails ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .contentButton(.quietest)
            .font(.subheadline)
            .accessibilityValue(showsDetails ? Text("Expanded") : Text("Collapsed"))
        }
    }
}
