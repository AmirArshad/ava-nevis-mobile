import SwiftUI

struct RecordButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Record", systemImage: "record.circle")
                .font(AvaTheme.recordButton)
                .tracking(em: -0.01, of: .title3)
                .frame(minWidth: 148, minHeight: AvaTheme.target)
                .foregroundStyle(AvaTheme.background)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(AvaTheme.recordStart)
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

    private var inlineMenu: Bool { typeSize.isAccessibilitySize && width == .compact }

    var body: some View {
        VStack(spacing: AvaTheme.inset) {
            HStack(spacing: inlineMenu ? AvaTheme.gap : AvaTheme.section) {
                // Balance the menu so Stop stays in the centre at every size.
                if inlineMenu { Color.clear.frame(width: AvaTheme.target, height: AvaTheme.target) }
                if state != .interrupted {
                    Button(action: togglePause) {
                        Label(state == .paused ? "Resume" : "Pause",
                              systemImage: state == .paused ? "play.fill" : "pause.fill")
                            .frame(width: 54, height: 54)
                            .contentShape(.circle)
                    }
                    .keyboardShortcut("p", modifiers: .command)
                }
                Button(action: stop) {
                    Label("Stop and save", systemImage: "stop.fill")
                        .frame(width: 68, height: 68)
                        .foregroundStyle(AvaTheme.background)
                        .background(AvaTheme.recording, in: .circle)
                }
                .keyboardShortcut(".", modifiers: .command)
                if state == .live {
                    Button(action: mark) {
                        Label("Mark this moment", systemImage: "bookmark.fill")
                            .frame(width: 54, height: 54)
                            .contentShape(.circle)
                    }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                } else if state != .interrupted {
                    Color.clear.frame(width: 54, height: 54)
                }
                if inlineMenu { more }
            }
            .font(.title2)
            // The circles have a fixed size; a larger symbol would cover them.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .labelStyle(.iconOnly)
            .foregroundStyle(AvaTheme.ink)
            .buttonStyle(.plain)

            if !inlineMenu { more }
        }
    }

    private var more: some View {
        Menu {
            Button("Discard recording…", systemImage: "trash", role: .destructive, action: requestDiscard)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
                .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
        }
        .foregroundStyle(AvaTheme.secondary)
        .accessibilityLabel("More recording actions")
    }
}
