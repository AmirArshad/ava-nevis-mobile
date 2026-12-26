import SwiftUI

struct RecordButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Record", systemImage: "record.circle").tracking(em: -0.01, of: .body)
        }
        .contentButton(.record, minSize: RecordControls.soleSize)
        // Longer words or larger text widen it up to here, and then wrap.
        .frame(maxWidth: 480)
        .accessibilityLabel("Start recording")
        .keyboardShortcut("r", modifiers: .command)
    }
}

/// One row around Stop, which stays in the centre in every state. What can be done with a
/// recording besides, discarding it, is in the navigation bar.
struct RecordControls: View {
    let state: LiveWaveform.State
    let togglePause: () -> Void
    let stop: () -> Void
    let mark: () -> Void

    /// A button that stands alone in the place of the row.
    static let soleSize = CGSize(width: 160, height: AvaTheme.controlHeight)
    private static let sideSize = CGSize(width: 56, height: AvaTheme.controlHeight)
    private static let stopSize = CGSize(width: 88, height: AvaTheme.controlHeight)

    var body: some View {
        HStack(spacing: AvaTheme.groupGap) {
            if state != .interrupted {
                Button(action: togglePause) {
                    Label(state == .paused ? "Resume" : "Pause", systemImage: state == .paused ? "play.fill" : "pause.fill")
                }
                .contentButton(.secondary, minSize: Self.sideSize)
                .keyboardShortcut("p", modifiers: .command)
            }
            Button(action: stop) { Label("Stop and save", systemImage: "stop.fill") }
                .contentButton(.recordingStop, minSize: Self.stopSize)
                .keyboardShortcut(".", modifiers: .command)
            if state != .interrupted {
                // Without audio there is nothing to mark. The button stays and is dimmed.
                Button(action: mark) { Label("Mark this moment", systemImage: state == .live ? "bookmark.fill" : "bookmark") }
                    .contentButton(.secondary, minSize: Self.sideSize)
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(state != .live)
            }
        }
        .labelStyle(.iconOnly)
        // Symbols alone, whose names are spoken. Larger ones would not fit in the row.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}
