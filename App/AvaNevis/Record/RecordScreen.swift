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
    /// The largest text needs the room of a large title.
    @Environment(\.dynamicTypeSize) private var typeSize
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
            .brandedTitle("Record", inline: typeSize.isAccessibilitySize)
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
        ScrollView {
            // Everything stands on the axis of the timer.
            VStack(spacing: isLarge ? AvaTheme.gap : AvaTheme.inset) {
                VStack(spacing: AvaTheme.gap) {
                    head(display, notice)
                    if isLarge { retry }
                    RecordingTimer(seconds: model.shownStatus.capturedDuration, expanded: width == .regular && !isLarge)
                }
                RecordWaveform(model: model, state: display.waveform, isSeen: canSeeWaveform).frame(height: waveformHeight)
                facts
                // In the free room, where they move nothing. The largest text has the way to go
                // on above the timer.
                if display.waveform == .interrupted {
                    if !isLarge { retry }
                } else if display.controls == .session {
                    markConfirmation
                }
                if display.controls == .start { idleChoices }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: AvaTheme.columnWidth)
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
            // Always there, so that the bar stays still: dimmed while nothing can be chosen.
            ToolbarItem(placement: .primaryAction) {
                switch display.controls {
                case .start, .starting: options.disabled(display.controls == .starting)
                case .session, .finishing: more.disabled(display.controls == .finishing)
                }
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

    /// The room above the timer, the same in every state: for the status, and above it the
    /// banner of a saved recording or the sentence of a warning. The timer and all below it
    /// stay where they are when a recording starts, pauses or is saved.
    @ScaledMetric private var headHeight: CGFloat = 174
    /// What the page and its controls take on a phone without the trace.
    @ScaledMetric private var heightWithoutTrace: CGFloat = 472

    private static let tallestTrace: CGFloat = 168

    /// What the window has more than the page and its controls need. It depends on nothing
    /// else, so that everything has the same place in every state.
    private var freeHeight: CGFloat {
        isLarge ? 0 : max(0, height - heightWithoutTrace - (width == .regular ? 240 : Self.tallestTrace))
    }

    private var topSpace: CGFloat {
        isLarge ? AvaTheme.gap : max(AvaTheme.gap, freeHeight * (width == .regular ? 0.4 : 0.5))
    }

    /// In a tall wide window the controls stay near what they control. On a phone they are
    /// at the edge, near the thumb.
    private var bottomSpace: CGFloat {
        if isLarge { return AvaTheme.gap }
        return AvaTheme.inset + (width == .regular ? freeHeight * 0.4 : 0)
    }

    /// The status, close to the timer, and above it what the last recording came to.
    private func head(_ display: RecordDisplay, _ notice: RecordNoticeContent?) -> some View {
        // A banner with a reason is taller, and takes some of the room below it.
        VStack(spacing: isLarge ? AvaTheme.inset : notice?.detail == nil ? 28 : 20) {
            if let notice { noticeView(notice) }
            RecordStatusBlock(line: display.line)
        }
        .frame(minHeight: isLarge ? nil : headHeight, alignment: .bottom)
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
        // A short phone gives up some of the trace before the page has to scroll.
        return width == .regular ? 200 : min(Self.tallestTrace, max(64, height - heightWithoutTrace))
    }

    /// What the next recording is made with. The sentence on the page says what is chosen.
    private var options: some View {
        @Bindable var preferences = preferences
        return Menu("Recording options", systemImage: "ellipsis") {
            Toggle("Record audio only", systemImage: "waveform", isOn: $preferences.recordAudioOnly)
        }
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
    @ViewBuilder private var markConfirmation: some View {
        if !isLarge || model.markedPosition != nil || model.lastGap != nil {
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
        }
        .multilineTextAlignment(.leading)
        .labelStyle(RowLabelStyle())
        .font(AvaTheme.metadata)
        .frame(maxWidth: textWidth)
    }

    /// Of centred lines, which are hard to read when long.
    private var textWidth: CGFloat? { isLarge ? nil : 320 }

    @ViewBuilder private var idleChoices: some View {
        Text(model.plan.text(device: model.device))
            .font(.footnote)
            .foregroundStyle(AvaTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: textWidth)
        if !attention.unsaved.isEmpty {
            Button("Recordings to recover: \(attention.unsaved.count)", systemImage: "arrow.counterclockwise") {
                isShowingRecovery = true
            }
            .contentButton(.secondary)
        }
        // Below everything, where it moves nothing. Only a tap on it asks for the permission.
        if case .saved = model.notice, model.canAskForNotifications {
            Button("Notify me if a recording is interrupted", systemImage: "bell") {
                Task { await model.allowNotifications() }
            }
            .contentButton(.quiet)
            .font(.subheadline)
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
    let isSeen: Bool

    var body: some View {
        LiveWaveform(buffer: model.waveform, state: state, isSeen: isSeen)
    }
}

/// The one status line, with a sentence below it when the state needs one.
private struct RecordStatusBlock: View {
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

private struct BannerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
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
                InfoCard(title: content.title, purpose: content.detail ?? "", tone: content.tone) {
                    outcome.font(.subheadline)
                    actions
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
            Button("Dismiss", systemImage: "xmark") { model.dismissNotice() }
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
            case .dismiss: Button("Dismiss") { model.dismissNotice() }.contentButton(.secondary)
            }
        }
    }
}
