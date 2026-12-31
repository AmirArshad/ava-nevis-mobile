import AVCore
import SwiftUI

// The instruments of a recording, for every page that records: the status line, the trace,
// the microphone and the time left, and the controls. `RecordingTimer` is the timer. Each
// is driven by a `RecordModel`; the page decides where they stand, and calls
// `recordSession(_:)` once.

/// The one status line, with a sentence below it when the state needs one.
struct RecordStatusBlock: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let line: RecordDisplay.Line

    var body: some View {
        VStack(spacing: AvaTheme.small) {
            if line.tone == .neutral, line.symbol == nil {
                Text(line.text).font(.headline).foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                StatusLine(text: line.text, tone: line.tone, symbol: line.symbol).font(.headline)
            }
            if let detail = line.detail {
                Text(detail)
                    .font(typeSize.isAccessibilitySize ? .footnote : .subheadline)
                    .foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// The live trace, which follows the levels only while it can be seen. It reads them by
/// itself, so that twenty readings per second redraw only the waveform.
struct RecordTrace: View {
    let model: RecordModel

    /// For the app lock, which covers the page. Absent in previews.
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(\.scenePhase) private var scenePhase

    private var isSeen: Bool { scenePhase == .active && settings?.appLock.isLocked != true }

    var body: some View {
        LiveWaveform(buffer: model.waveform, state: model.display.waveform, isSeen: isSeen)
            // Ends by itself on another tab.
            .task(id: isSeen) {
                if isSeen { await model.followLevels() }
            }
    }
}

/// The microphone, the storage and a marked moment or gap: each line is centred on the axis
/// of the timer, its symbol and its words as one.
struct RecordFacts: View {
    let model: RecordModel
    /// The page has no room for the chosen language anywhere else.
    var showsLanguage = false

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isLarge: Bool { typeSize.isAccessibilitySize }

    /// A marked moment has its place only while audio is being taken.
    private var marks: Bool {
        let display = model.display
        return display.controls == .session && display.waveform != .interrupted
    }

    var body: some View {
        VStack(spacing: AvaTheme.gap) {
            facts
            if marks { gapNote }
        }
    }

    private var facts: some View {
        VStack(spacing: AvaTheme.gap) {
            // The system says which it is once the microphone is open.
            if let input = model.inputName {
                Label(input, systemImage: "mic")
                    .foregroundStyle(AvaTheme.ink)
                    .accessibilityLabel("Microphone: \(input)")
            }
            if let storage = model.storage {
                let left = RecordWording.timeLeft(storage.remainingRecordingTime)
                Label(left, systemImage: "internaldrive")
                    .foregroundStyle(AvaTheme.secondary)
                    .accessibilityLabel("Storage on this \(model.device): \(left)")
            } else {
                Label("Storage left is unknown", systemImage: "internaldrive")
                    .foregroundStyle(AvaTheme.secondary)
            }
            // Without a choice the sentence on the page asks for one.
            if showsLanguage, model.languagePick != nil {
                // The menu in the bar says it to VoiceOver.
                Label("Language · \(LanguageNames.name(model.languagePick))", systemImage: "globe")
                    .foregroundStyle(AvaTheme.secondary)
                    .accessibilityHidden(true)
            }
            if marks { markConfirmation }
        }
        .multilineTextAlignment(.leading)
        .labelStyle(FactLabelStyle())
        .font(AvaTheme.metadata)
        // Of centred lines, which are hard to read when long.
        .frame(maxWidth: isLarge ? nil : 320)
    }

    /// Keeps its place, so that nothing moves when a moment is marked. The largest text sizes
    /// need the room more.
    @ViewBuilder private var markConfirmation: some View {
        if let position = model.markedPosition {
            Label("Marked at \(formatTranscriptTimestamp(position))", systemImage: "bookmark.fill")
                .foregroundStyle(AvaTheme.accent)
                .transition(isLarge || reduceMotion ? .identity : .opacity.animation(.easeOut(duration: 0.2)))
        } else if !isLarge, model.lastGap == nil {
            Text(verbatim: " ").accessibilityHidden(true)
        }
    }

    /// Under the facts, in the room of a marked moment. It can be long, so it has a line of its own.
    @ViewBuilder private var gapNote: some View {
        if model.markedPosition == nil, let gap = model.lastGap {
            Label(
                "Gap of \(RecordWording.length(gap.duration)) marked at \(formatTranscriptTimestamp(gap.position))",
                systemImage: "scissors"
            )
            .foregroundStyle(AvaTheme.secondary)
            .multilineTextAlignment(.leading)
            .labelStyle(FactLabelStyle())
            .font(AvaTheme.metadata)
        }
    }
}

/// The controls of each state: Record (or the way to allow the microphone), Cancel while
/// the microphone opens, Pause, Stop and Mark, and the wait while it is saved.
struct RecordActions: View {
    let model: RecordModel

    var body: some View {
        let display = model.display
        switch display.controls {
        case .start:
            if model.microphoneIsDenied {
                SettingsButton()
            } else {
                RecordButton { Task { await model.startTapped() } }
            }
        case .starting:
            Button("Cancel") { Task { await model.cancelStart() } }
                .contentButton(.secondary, minSize: RecordControls.soleSize)
        case .session:
            RecordControls(
                state: display.waveform,
                togglePause: { Task { await model.togglePause() } },
                stop: { Task { await model.stop() } },
                mark: { Task { await model.mark() } }
            )
            .disabled(model.isChangingPause)
            .background { spaceKey(display) }
        case .finishing:
            ProgressView().controlSize(.large).tint(AvaTheme.ink)
                .frame(height: AvaTheme.controlHeight)
                .accessibilityLabel(display.line.text)
        }
    }

    /// Space pauses and resumes. The visible button already has Command-P.
    private func spaceKey(_ display: RecordDisplay) -> some View {
        Button("Pause or resume") { Task { await model.togglePause() } }
            .keyboardShortcut(.space, modifiers: [])
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .disabled(display.waveform == .interrupted)
    }
}

/// The "…" menu of a running recording, with the question before it is discarded.
struct RecordMoreMenu: View {
    let model: RecordModel
    @State private var isConfirmingDiscard = false

    var body: some View {
        Menu("More recording actions", systemImage: "ellipsis") {
            Button("Discard recording…", systemImage: "trash", role: .destructive) { isConfirmingDiscard = true }
        }
        .disabled(model.isChangingPause)
        .confirmationDialog(
            "Discard this recording permanently?",
            // The recording can end by itself while the question is open.
            isPresented: Binding(
                get: { isConfirmingDiscard && model.display.controls == .session },
                set: { isConfirmingDiscard = $0 }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard recording", role: .destructive) { Task { await model.discard() } }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("It can’t be recovered.")
        }
    }
}

extension View {
    /// What a page that records needs besides its instruments: the model picks up the
    /// recorder's state, the haptics, and the sheet before the microphone opens.
    func recordSession(_ model: RecordModel) -> some View {
        modifier(RecordSession(model: model))
    }
}

private struct RecordSession: ViewModifier {
    let model: RecordModel

    @Environment(AppPreferences.self) private var preferences
    @Environment(\.scenePhase) private var scenePhase

    /// What `refreshPlan()` depends on.
    private struct Choices: Equatable {
        var audioOnly: Bool
        var request: TranscriptionRequest?
        var systemLanguages: [String]?
    }

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(trigger: model.haptic) { _, new in new.kind.feedback }
            .task { await model.activate() }
            .task { await model.followLiveActivities() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await model.activate() } }
            }
            .task(id: Choices(
                audioOnly: preferences.recordAudioOnly, request: preferences.transcriptionRequest,
                systemLanguages: preferences.systemLanguages
            )) {
                await model.refreshPlan()
            }
            .sheet(isPresented: Binding(get: { model.startStep != nil }, set: { if !$0 { model.dismissStartSheet() } })) {
                RecordStartSheet(model: model)
            }
    }
}

/// A symbol close before its words, and only as wide as it is, so that the two are centred as one.
private struct FactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.small) {
            configuration.icon
            configuration.title
        }
    }
}
