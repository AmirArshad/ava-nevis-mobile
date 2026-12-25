import SwiftUI

struct RecordButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Record", systemImage: "record.circle").tracking(em: -0.01, of: .body)
        }
        .contentButton(.record, minSize: CGSize(width: 160, height: RecordControls.height))
        // Longer words or larger text widen it up to here, and then wrap.
        .frame(maxWidth: 480)
        .accessibilityLabel("Start recording")
        .keyboardShortcut("r", modifiers: .command)
    }
}

/// Present a confirmation dialog from requestDiscard. Never pass discard itself.
struct RecordControls: View {
    let state: LiveWaveform.State
    let togglePause: () -> Void
    let stop: () -> Void
    let mark: () -> Void
    let requestDiscard: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width

    static let height: CGFloat = 48
    private static let side = CGSize(width: height, height: height)
    private static let spacing: CGFloat = 12

    var body: some View {
        if typeSize.isAccessibilitySize, width == .compact {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AvaTheme.gap) {
                    // Balances the menu, so that Stop stays in the centre.
                    more(minSize: Self.side).labelStyle(.iconOnly).hidden().accessibilityHidden(true)
                    transport
                    more(minSize: Self.side).labelStyle(.iconOnly)
                }
                // Symbols alone. Larger ones would not fit in one row, and a second row
                // would cover the words above.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                rows
            }
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(spacing: AvaTheme.gap) {
            HStack(spacing: Self.spacing) { transport }
            more(minSize: ContentButtonStyle.leastSize)
        }
    }

    @ViewBuilder private var transport: some View {
        Group {
            if state != .interrupted {
                Button(action: togglePause) {
                    Label(state == .paused ? "Resume" : "Pause", systemImage: state == .paused ? "play.fill" : "pause.fill")
                }
                .contentButton(.secondary, minSize: Self.side)
                .keyboardShortcut("p", modifiers: .command)
            }
            Button(action: stop) { Label("Stop and save", systemImage: "stop.fill") }
                .contentButton(.recordingStop, minSize: CGSize(width: 80, height: Self.height))
                .keyboardShortcut(".", modifiers: .command)
            if state == .live {
                markButton.keyboardShortcut("m", modifiers: [.command, .shift])
            } else if state != .interrupted {
                // Keeps the place of a button that has nothing to mark.
                markButton.disabled(true).hidden().accessibilityHidden(true)
            }
        }
        .labelStyle(.iconOnly)
    }

    private var markButton: some View {
        Button(action: mark) { Label("Mark this moment", systemImage: "bookmark.fill") }
            .contentButton(.secondary, minSize: Self.side)
    }

    private func more(minSize: CGSize) -> some View {
        Menu {
            Button("Discard recording…", systemImage: "trash", role: .destructive, action: requestDiscard)
        } label: {
            Label("More", systemImage: "ellipsis.circle").contentLinkLabel(minSize: minSize)
        }
        .contentLink()
        .accessibilityLabel("More recording actions")
    }
}
