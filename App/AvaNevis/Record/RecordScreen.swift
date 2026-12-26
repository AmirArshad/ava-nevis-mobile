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
    /// Of everything between the bars.
    @State private var height: CGFloat = 0

    /// What `refreshPlan()` depends on.
    private struct Choices: Equatable {
        var audioOnly: Bool
        var request: TranscriptionRequest?
    }

    var body: some View {
        let display = model.display
        let notice = noticeContent
        // A result to read takes the place of the empty timer and waveform. The page is then
        // text, and all of it starts at one edge.
        let isResult = display.controls == .start && notice != nil
        ScrollView {
            VStack(alignment: isResult ? .leading : .center, spacing: isLarge ? AvaTheme.gap : AvaTheme.section) {
                if let notice, notice.place == .card { noticeView(notice) }
                if isResult {
                    VStack(alignment: .leading, spacing: isLarge ? AvaTheme.gap : AvaTheme.inset) {
                        // At the largest sizes there is room for one of them.
                        if !isLarge { RecordStatusBlock(line: display.line, isCentred: false) }
                        if let notice, notice.place == .inline { noticeView(notice) }
                        if isLarge { RecordStatusBlock(line: display.line, isCentred: false) }
                    }
                } else {
                    instrument(display)
                }
                facts
                // In the free room, where it moves nothing. The largest text leaves none.
                if !isLarge { retry }
                if display.controls == .start { idleChoices }
            }
            .multilineTextAlignment(isResult ? .leading : .center)
            .frame(maxWidth: AvaTheme.columnWidth, alignment: isResult ? .leading : .center)
            .padding(.horizontal, AvaTheme.inset)
            .padding(.top, topSpace)
            .padding(.bottom, AvaTheme.inset)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($scroll)
        // A centred block can grow beyond the viewport when text is enlarged.
        // Keep the warning at its start in view after the change.
        .onChange(of: typeSize) { scroll.scrollTo(edge: .top) }
        .onChange(of: display.concern) { _, concern in
            if typeSize.isAccessibilitySize, concern != nil { scroll.scrollTo(edge: .top) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { controls(display) }
        // With the controls, whose place depends on it.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .toolbar {
            if display.controls == .session {
                ToolbarItem(placement: .primaryAction) { more }
            }
        }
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

    private var isLarge: Bool { typeSize.isAccessibilitySize }

    /// The room for the status and its sentence, the same in every state, so that the timer
    /// stays where it is when a recording is paused. A longer warning takes more.
    private static let statusHeight: CGFloat = 72

    /// What the window has more than the page and its controls need. It depends on nothing
    /// else, so that everything has the same place in every state.
    private var freeHeight: CGFloat {
        isLarge ? 0 : max(0, height - (width == .regular ? 680 : 600))
    }

    private var topSpace: CGFloat {
        isLarge ? AvaTheme.gap : max(AvaTheme.inset, freeHeight * (width == .regular ? 0.4 : 0.5))
    }

    /// In a tall wide window the controls stay near what they control. On a phone they are
    /// at the edge, near the thumb.
    private var bottomSpace: CGFloat {
        if isLarge { return AvaTheme.gap }
        return AvaTheme.inset + (width == .regular ? freeHeight * 0.4 : 0)
    }

    /// Status, time and level.
    private func instrument(_ display: RecordDisplay) -> some View {
        VStack(spacing: isLarge ? AvaTheme.gap : AvaTheme.inset) {
            RecordStatusBlock(line: display.line, isCentred: true)
                .frame(minHeight: isLarge ? nil : Self.statusHeight, alignment: .top)
            if isLarge { retry }
            RecordingTimer(seconds: model.shownStatus.capturedDuration, expanded: width == .regular && !isLarge)
            RecordWaveform(model: model, state: display.waveform).frame(height: waveformHeight)
            markConfirmation(display)
        }
    }

    @ViewBuilder private var retry: some View {
        if model.shownStatus.phase == .interrupted {
            Button("Try to continue now", systemImage: "arrow.clockwise") {
                Task { await model.continueAfterInterruption() }
            }
            .contentButton(.secondary)
            .font(isLarge ? .subheadline : .body)
            .disabled(model.isChangingPause)
        }
    }

    private var waveformHeight: CGFloat {
        if isLarge { return width == .regular ? 120 : 72 }
        return width == .regular ? 200 : 144
    }

    private var more: some View {
        Menu("More recording actions", systemImage: "ellipsis") {
            Button("Discard recording…", systemImage: "trash", role: .destructive) { isConfirmingDiscard = true }
        }
        .disabled(model.isChangingPause)
        .confirmationDialog("Discard this recording?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
            Button("Discard recording", role: .destructive) { Task { await model.discard() } }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("The audio will be deleted. It cannot be recovered.")
        }
    }

    /// Keeps its place, so that nothing moves when a moment is marked. The largest
    /// text sizes need the room more.
    @ViewBuilder private func markConfirmation(_ display: RecordDisplay) -> some View {
        if !isLarge || (display.controls == .session && (model.markedPosition != nil || model.lastGap != nil)) {
            ZStack {
                if display.controls != .session || display.waveform == .interrupted {
                    Text(verbatim: " ").accessibilityHidden(true)
                } else if let position = model.markedPosition {
                    Label("Marked at \(formatTranscriptTimestamp(position))", systemImage: "bookmark.fill")
                        .foregroundStyle(AvaTheme.accent)
                        .transition(.opacity)
                } else if let gap = model.lastGap {
                    Label(
                        "Gap of \(RecordWording.length(gap.duration)) marked at \(formatTranscriptTimestamp(gap.position))",
                        systemImage: "scissors"
                    )
                    .foregroundStyle(AvaTheme.secondary)
                } else {
                    Text(verbatim: " ").accessibilityHidden(true)
                }
            }
            .font(AvaTheme.metadata)
            .animation(isLarge || reduceMotion ? nil : .easeOut(duration: 0.2),
                       value: model.markedPosition)
        }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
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
        .multilineTextAlignment(.leading)
        .labelStyle(RowLabelStyle())
        .font(AvaTheme.metadata)
    }

    @ViewBuilder private var idleChoices: some View {
        @Bindable var preferences = preferences
        VStack(alignment: .leading, spacing: AvaTheme.small) {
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
        .frame(maxWidth: .infinity, alignment: .leading)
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
        .padding([.top, .horizontal], AvaTheme.inset)
        .padding(.bottom, bottomSpace)
        .frame(maxWidth: .infinity)
        .background(AvaTheme.background)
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
    let isCentred: Bool

    var body: some View {
        VStack(alignment: isCentred ? .center : .leading, spacing: AvaTheme.small) {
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
        .contentButton(.primary, minSize: RecordControls.soleSize)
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
            case .inline:
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    VStack(alignment: .leading, spacing: AvaTheme.small) {
                        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                            RowSymbol(name: content.tone.symbol).foregroundStyle(content.tone.color)
                            Text(content.title).fontWeight(.semibold).foregroundStyle(AvaTheme.ink)
                        }
                        Text(content.detail).font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary)
                            .besideRowSymbol()
                    }
                    .accessibilityElement(children: .combine)
                    outcome
                    actions.besideRowSymbol()
                    bell.besideRowSymbol()
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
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
                HStack(spacing: isInline ? AvaTheme.section : AvaTheme.groupGap) { buttons(isInline: isInline) }
            }
            VStack(alignment: .leading, spacing: isInline ? AvaTheme.small : AvaTheme.groupGap) { buttons(isInline: isInline) }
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
