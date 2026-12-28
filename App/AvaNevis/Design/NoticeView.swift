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

/// What happened, and in a second line what became of it.
private struct NoticeRow: View {
    let content: RecordNoticeContent
    let opens: Bool

    var body: some View {
        HStack(spacing: AvaTheme.gap) {
            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                RowSymbol(name: content.symbol).foregroundStyle(content.tone.color).font(.subheadline)
                VStack(alignment: .leading, spacing: 2) {
                    Text(content.title).font(.subheadline.weight(.semibold)).foregroundStyle(AvaTheme.ink)
                    if let line = content.line {
                        Text(line).font(.footnote).foregroundStyle(AvaTheme.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if opens {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold)).foregroundStyle(AvaTheme.strong)
                    .accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .contentTransition(.opacity)
        .padding(.horizontal, AvaTheme.groupGap)
        .padding(.vertical, AvaTheme.gap)
        .frame(minHeight: NoticeView.rowHeight)
    }
}

/// A result, in the place its content asks for. Record and Import share it, so that a saved
/// recording is said in the same way on both.
struct NoticeView: View {
    let content: RecordNoticeContent
    /// What the row opens.
    let recordingID: RecordingID?
    /// Of the row, with standard text.
    var width = NoticeView.rowWidth
    let dismiss: () -> Void
    var showRecovery: () -> Void = {}
    @Environment(\.openRecording) private var openRecording
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    /// `-DetailsOpen YES`, to look at them.
    @State private var showsDetails = UserDefaults.standard.bool(forKey: "DetailsOpen")
    #else
    @State private var showsDetails = false
    #endif

    static let rowWidth: CGFloat = 276
    static let rowHeight: CGFloat = 56
    /// What the cross needs beside a row, less what the page leaves at its edge.
    private static let crossRoom = AvaTheme.target + AvaTheme.small - AvaTheme.inset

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

    /// The row stands on the axis of the page, and the cross beside it. Where there is no room
    /// beside it, and with the largest text, the cross stands above its end.
    @ViewBuilder private var row: some View {
        if typeSize.isAccessibilitySize {
            stackedRow
        } else {
            ViewThatFits(in: .horizontal) {
                opening
                    .frame(width: width)
                    .overlay(alignment: .trailing) {
                        cross.alignmentGuide(.trailing) { $0[.leading] - AvaTheme.small }
                    }
                    .padding(.horizontal, Self.crossRoom)
                stackedRow.frame(maxWidth: width)
            }
        }
    }

    private var stackedRow: some View {
        VStack(alignment: .trailing, spacing: 0) {
            // Read after the row, though it stands above.
            cross.accessibilitySortPriority(-1)
            opening
        }
        .accessibilityElement(children: .contain)
    }

    /// All of it opens the recording.
    @ViewBuilder private var opening: some View {
        if content.actions.contains(.openInHistory) {
            Button { if let recordingID { openRecording?(recordingID) } } label: {
                NoticeRow(content: content, opens: true)
            }
            .buttonStyle(NoticeButtonStyle())
            .accessibilityLabel(content.spoken)
            .accessibilityHint(RecordNoticeContent.openHint)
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
                    RowSymbol(name: content.symbol).foregroundStyle(content.tone.color)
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
            case .openInHistory, .dismiss: EmptyView()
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
