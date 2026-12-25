import AVCore
import SwiftUI

/// The Record tab.
///
/// The screen may switch off as usual: recording with a locked screen is the
/// normal case, and keeping it on would cost battery for nothing. So nothing here
/// touches `isIdleTimerDisabled`.
struct RecordScreen: View {
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width
    @State private var ownModel: RecordModel?
    /// Starts asked for from outside the app. Absent in previews.
    @Environment(RecordingStartRequests.self) private var startRequests: RecordingStartRequests?

    private let system: RecordEnvironment
    private let sharedModel: RecordModel?

    /// - Parameter model: pass one that lives longer when the layout destroys this
    ///   view while a recording runs, as a split view's detail does. A tab does not.
    init(model: RecordModel? = nil, system: RecordEnvironment = .live) {
        sharedModel = model
        self.system = system
    }

    var body: some View {
        NavigationStack {
            Group {
                if let model = sharedModel ?? ownModel {
                    if let startRequests {
                        RecordContent(model: model)
                            .onRecordingStartRequest(startRequests) { audioOnly in
                                await model.startFromOutside(audioOnly: audioOnly)
                            }
                    } else {
                        RecordContent(model: model)
                    }
                } else {
                    AvaTheme.background.ignoresSafeArea()
                }
            }
            .background(AvaTheme.background)
            .navigationTitle("Record")
            .navigationBarTitleDisplayMode(width == .regular || typeSize.isAccessibilitySize ? .inline : .automatic)
        }
        .onAppear {
            if sharedModel == nil, ownModel == nil {
                ownModel = RecordModel(services: services, preferences: preferences, system: system)
            }
        }
    }
}

private struct RecordContent: View {
    let model: RecordModel

    @Environment(NeedsAttentionModel.self) private var attention
    @Environment(AppPreferences.self) private var preferences
    /// For the app lock, which covers this screen. Absent in previews.
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openRecording) private var openRecording
    @State private var isConfirmingDiscard = false
    @State private var isShowingRecovery = false
    @State private var scroll = ScrollPosition(edge: .top)

    /// What `refreshPlan()` depends on.
    private struct Choices: Equatable {
        var audioOnly: Bool
        var request: TranscriptionRequest?
    }

    var body: some View {
        let display = model.display
        ScrollView {
            VStack(spacing: typeSize.isAccessibilitySize ? AvaTheme.gap : AvaTheme.section) {
                let notice = noticeContent
                if let notice, notice.place == .card { noticeView(notice) }
                VStack(spacing: typeSize.isAccessibilitySize ? AvaTheme.gap : AvaTheme.inset) {
                    RecordStatusBlock(line: display.line)
                    if let notice, notice.place == .inline { noticeView(notice) }
                }
                if model.shownStatus.phase == .interrupted {
                    Button("Try to continue now", systemImage: "arrow.clockwise") {
                        Task { await model.continueAfterInterruption() }
                    }
                    .contentButton(.secondary)
                    .font(typeSize.isAccessibilitySize ? .subheadline : .body)
                    .disabled(model.isChangingPause)
                }
                // A result to read takes the place of the empty timer and waveform.
                if display.controls != .start || model.notice == nil {
                    RecordingTimer(seconds: model.shownStatus.capturedDuration, expanded: width == .regular && !typeSize.isAccessibilitySize)
                    RecordWaveform(model: model, state: display.waveform)
                        .frame(height: waveformHeight(display))
                }
                markConfirmation(display)
                facts(display)
                if display.controls == .start { idleChoices }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 720)
            .padding(.horizontal, typeSize.isAccessibilitySize ? AvaTheme.inset : AvaTheme.section)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($scroll)
        // A centred block can grow beyond the viewport when text is enlarged.
        // Keep the warning at its start in view after the change.
        .onChange(of: typeSize) { scroll.scrollTo(edge: .top) }
        .onChange(of: display.concern) { _, concern in
            if typeSize.isAccessibilitySize, concern != nil { scroll.scrollTo(edge: .top) }
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { controls(display) }
        .background(AvaTheme.background)
        .sensoryFeedback(trigger: model.haptic) { _, new in new.kind.feedback }
        .task { await model.activate() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.activate() } }
        }
        // Ends by itself on another tab.
        .task(id: canSeeWaveform) {
            if canSeeWaveform { await model.followLevels() }
        }
        .task(id: Choices(audioOnly: preferences.recordAudioOnly, request: preferences.transcriptionRequest)) {
            await model.refreshPlan()
        }
        // Not for the outcome of its transcription, which can change while the user reads.
        .onChange(of: noticeContent.map { [$0.title, $0.detail] }) { _, words in
            if words != nil { scroll.scrollTo(edge: .top) }
        }
        .onChange(of: display.controls) { _, controls in
            // The recording can end by itself while the question is open.
            if controls != .session { isConfirmingDiscard = false }
        }
        .sheet(isPresented: Binding(get: { model.startStep != nil }, set: { if !$0 { model.dismissStartSheet() } })) {
            RecordStartSheet(model: model)
        }
        .sheet(isPresented: $isShowingRecovery, onDismiss: { Task { await model.recoveryClosed() } }) {
            RecoverySheet(model: RecoveryModel(attention: attention))
        }
    }

    private var noticeContent: RecordNoticeContent? {
        model.notice.map { RecordNoticeContent($0, device: model.device, canOpenHistory: openRecording != nil) }
    }

    private func noticeView(_ content: RecordNoticeContent) -> some View {
        let id: RecordingID? = if case .saved(let saved) = model.notice { saved.id } else { nil }
        return RecordNoticeView(model: model, content: content, recordingID: id) { isShowingRecovery = true }
    }

    private var canSeeWaveform: Bool { scenePhase == .active && settings?.appLock.isLocked != true }

    private func waveformHeight(_ display: RecordDisplay) -> CGFloat {
        // Without sound there is only a line, and more words need the room.
        if typeSize.isAccessibilitySize {
            if width == .regular { return 144 }
            return display.waveform == .live ? 84 : 60
        }
        if display.waveform == .interrupted { return 100 }
        return width == .regular ? 260 : 180
    }

    /// Keeps its place, so that nothing moves when a moment is marked. The largest
    /// text sizes need the room more.
    @ViewBuilder private func markConfirmation(_ display: RecordDisplay) -> some View {
        if display.controls == .session, display.waveform != .interrupted {
            ZStack {
                if let position = model.markedPosition {
                    Label("Marked at \(formatTranscriptTimestamp(position))", systemImage: "bookmark.fill")
                        .foregroundStyle(AvaTheme.accent)
                        .transition(.opacity)
                } else if let gap = model.lastGap {
                    Label(
                        "Gap of \(RecordWording.length(gap.duration)) marked at \(formatTranscriptTimestamp(gap.position))",
                        systemImage: "scissors"
                    )
                    .foregroundStyle(AvaTheme.secondary)
                } else if !typeSize.isAccessibilitySize {
                    Text(verbatim: " ").accessibilityHidden(true)
                }
            }
            .font(AvaTheme.metadata)
            .animation(typeSize.isAccessibilitySize || reduceMotion ? nil : .easeOut(duration: 0.2),
                       value: model.markedPosition)
        }
    }

    private func facts(_ display: RecordDisplay) -> some View {
        VStack(spacing: AvaTheme.gap) {
            if let input = model.inputName {
                Label(input, systemImage: "mic")
                    .foregroundStyle(AvaTheme.ink)
                    .accessibilityLabel("Microphone: \(input)")
            } else {
                Label("The microphone is shown once recording starts", systemImage: "mic")
                    .foregroundStyle(AvaTheme.secondary)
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
        }
        .font(width == .regular ? .body.monospacedDigit() : AvaTheme.metadata)
    }

    @ViewBuilder private var idleChoices: some View {
        @Bindable var preferences = preferences
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Toggle("Record audio only", isOn: $preferences.recordAudioOnly)
                .frame(minHeight: AvaTheme.target)
                .foregroundStyle(AvaTheme.ink)
                .tint(AvaTheme.deep)
            Text(model.plan.text(device: model.device))
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: 480, alignment: .leading)
        if !attention.unsaved.isEmpty {
            Button("Recordings to recover: \(attention.unsaved.count)", systemImage: "arrow.counterclockwise") {
                isShowingRecovery = true
            }
            .contentButton(.secondary)
        }
    }

    private func controls(_ display: RecordDisplay) -> some View {
        Group {
            switch display.controls {
            case .start:
                if model.microphoneIsDenied {
                    SettingsButton()
                } else {
                    RecordButton { Task { await model.startTapped() } }
                }
            case .starting:
                Button("Cancel") { Task { await model.cancelStart() } }
                    .contentButton(.secondary, minSize: CGSize(width: AvaTheme.target, height: RecordControls.height))
            case .session:
                RecordControls(
                    state: display.waveform,
                    togglePause: { Task { await model.togglePause() } },
                    stop: { Task { await model.stop() } },
                    mark: { Task { await model.mark() } },
                    requestDiscard: { isConfirmingDiscard = true }
                )
                .disabled(model.isChangingPause)
                .background { spaceKey(display) }
            case .finishing:
                // The controls keep their place and cannot be pressed.
                RecordControls(state: .interrupted, togglePause: {}, stop: {}, mark: {}, requestDiscard: {})
                    .disabled(true)
                    .opacity(0.4)
                    .accessibilityHidden(true)
                    .overlay {
                        ProgressView().controlSize(.large).tint(AvaTheme.ink)
                            .accessibilityLabel(display.line.text)
                    }
            }
        }
        .padding(.vertical, typeSize.isAccessibilitySize ? 8 : AvaTheme.section)
        .frame(maxWidth: .infinity)
        .background(AvaTheme.background)
        .confirmationDialog("Discard this recording?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
            Button("Discard recording", role: .destructive) { Task { await model.discard() } }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("The audio will be deleted. It cannot be recovered.")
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

/// Reads the levels by itself, so that twenty readings per second redraw only the
/// waveform.
private struct RecordWaveform: View {
    let model: RecordModel
    let state: LiveWaveform.State

    var body: some View {
        LiveWaveform(buffer: model.waveform, state: state)
    }
}

/// The one status line, with a sentence below it when the state needs one.
private struct RecordStatusBlock: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let line: RecordDisplay.Line

    var body: some View {
        VStack(spacing: AvaTheme.small) {
            StatusLine(text: line.text, tone: line.tone, symbol: line.symbol)
                .font(.headline)
                .multilineTextAlignment(.leading)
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

struct SettingsButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            Label("Open Settings", systemImage: "gearshape")
        }
        .contentButton(.primary)
        .accessibilityHint("Opens the AvaNevis page in Settings")
    }
}

/// A result, in the place its content asks for.
private struct RecordNoticeView: View {
    let model: RecordModel
    let content: RecordNoticeContent
    let recordingID: RecordingID?
    let showRecovery: () -> Void
    @Environment(\.openRecording) private var openRecording
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch content.place {
            case .card:
                InfoCard(title: content.title, purpose: content.detail, tone: content.tone) {
                    outcome
                    actions
                    bell
                }
                .frame(maxWidth: 540)
            case .inline:
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    VStack(alignment: .leading, spacing: AvaTheme.small) {
                        VStack(alignment: .leading, spacing: AvaTheme.small) {
                            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                                Image(systemName: content.tone.symbol)
                                    .foregroundStyle(content.tone.color).accessibilityHidden(true)
                                Text(content.title).fontWeight(.semibold).foregroundStyle(AvaTheme.ink)
                            }
                            Text(content.detail).font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        outcome
                    }
                    actions
                    bell
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480, alignment: .leading)
                .transition(reduceMotion ? .identity : .opacity.animation(.easeOut(duration: 0.15)))
            }
        }
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder private var outcome: some View {
        if let outcome = content.outcome {
            StatusLine(text: outcome.text, tone: outcome.tone, symbol: outcome.symbol).font(.subheadline)
        }
    }

    /// Its own row. Only a tap on it asks for the permission.
    @ViewBuilder private var bell: some View {
        if recordingID != nil, model.canAskForNotifications {
            Button("Notify me if a recording is interrupted", systemImage: "bell") {
                Task { await model.allowNotifications() }
            }
            .contentButton(.quiet)
        }
    }

    private var actions: some View {
        let isInline = content.place == .inline
        return ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                // Without a fill, only the space tells two buttons apart.
                HStack(spacing: isInline ? AvaTheme.section : AvaTheme.gap) { buttons(isInline: isInline) }
            }
            VStack(alignment: .leading, spacing: AvaTheme.gap) { buttons(isInline: isInline) }
        }
    }

    private func buttons(isInline: Bool) -> some View {
        ForEach(content.actions, id: \.self) { action in
            switch action {
            case .openInHistory:
                Button("Open in History") { if let recordingID { openRecording?(recordingID) } }
                    .contentButton(isInline ? .quiet : .primary)
            case .recoverAudio: Button("Recover audio", action: showRecovery).contentButton(.primary)
            case .openSettings: SettingsButton()
            case .dismiss:
                Button("Dismiss") { model.dismissNotice() }.contentButton(isInline ? .quietest : .secondary)
            }
        }
    }
}
