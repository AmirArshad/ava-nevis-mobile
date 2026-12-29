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
    /// The list of every language, and the recording it is about.
    @State private var isChoosingLanguage = false
    @State private var languageSession: CaptureSessionID?
    @State private var scroll = ScrollPosition(edge: .top)
    /// Of everything between the bars.
    @State private var height: CGFloat = 0
    /// Of the status and the notice above it.
    @State private var usedHeadHeight: CGFloat = 0

    /// What `refreshPlan()` depends on.
    private struct Choices: Equatable {
        var audioOnly: Bool
        var request: TranscriptionRequest?
        var systemLanguages: [String]?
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
                VStack(spacing: AvaTheme.gap) {
                    facts(marks: display.controls == .session && display.waveform != .interrupted)
                    if display.controls == .session, display.waveform != .interrupted { gapNote }
                }
                // In the free room, where they move nothing. The largest text has the way to go
                // on above the timer.
                if display.waveform == .interrupted, !isLarge { retry }
                if display.controls == .start { idleChoices }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: AvaTheme.columnWidth)
            .padding(.horizontal, AvaTheme.inset)
            // A tall card grows into the room above before it moves the timer.
            .padding(.top, isLarge ? topSpace : max(AvaTheme.gap, topSpace - max(0, usedHeadHeight - headHeight)))
            .padding(.bottom, AvaTheme.gap)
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
                languageMenu.disabled(display.controls == .starting || display.controls == .finishing)
            }
            ToolbarItem(placement: .primaryAction) {
                tagMenu.disabled(display.controls == .starting || display.controls == .finishing)
            }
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
        .task(id: Choices(
            audioOnly: preferences.recordAudioOnly, request: preferences.transcriptionRequest,
            systemLanguages: preferences.systemLanguages
        )) {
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
        .alert(
            Text(verbatim: model.tagProblem?.title ?? ""),
            isPresented: Binding(get: { model.tagProblem != nil }, set: { if !$0 { model.dismissTagProblem() } }),
            presenting: model.tagProblem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(verbatim: problem.detail)
        }
        .languageSheet(isPresented: $isChoosingLanguage, selection: model.languagePick?.language) { code in
            let session = languageSession
            Task { await model.chooseLanguage(.language(code), for: session) }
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
        return NoticeView(content: content, recordingID: id, dismiss: { model.dismissNotice() }) { isShowingRecovery = true }
    }

    private var canSeeWaveform: Bool { scenePhase == .active && settings?.appLock.isLocked != true }

    private var isLarge: Bool { typeSize.isAccessibilitySize }

    /// The room above the timer, the same in every state: for the status, and above it the
    /// notice of a saved recording or the sentence of a warning. The timer and all below it
    /// stay where they are when a recording starts, pauses or is saved.
    @ScaledMetric private var headHeight: CGFloat = 174
    /// The upper part of that room, in whose middle the row of a saved recording stands,
    /// however many lines it has.
    @ScaledMetric private var noticeRoom: CGFloat = 112
    /// What the page and its controls take on a phone without the trace.
    @ScaledMetric private var heightWithoutTrace: CGFloat = 488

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
    /// near the thumb, clearly above the tab bar.
    private var bottomSpace: CGFloat {
        AvaTheme.inset * 2 + (width == .regular ? freeHeight * 0.4 : 0)
    }

    /// The status, close to the timer, and above it what the last recording came to.
    private func head(_ display: RecordDisplay, _ notice: RecordNoticeContent?) -> some View {
        let status = RecordStatusBlock(line: display.line)
        return Group {
            if let notice, notice.place == .row, !isLarge {
                VStack(spacing: 0) {
                    noticeView(notice).frame(maxWidth: .infinity, minHeight: noticeRoom)
                    status.frame(minHeight: headHeight - noticeRoom, alignment: .bottom)
                }
            } else {
                VStack(spacing: AvaTheme.inset) {
                    if let notice { noticeView(notice) }
                    status
                }
                .frame(minHeight: isLarge ? nil : headHeight, alignment: .bottom)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { usedHeadHeight = $0 }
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

    /// A long name, or large text, would crowd the title: a globe stands for it in the bar,
    /// and the name stands under the storage.
    private var isLanguageCrowded: Bool { isLarge || LanguageNames.name(model.languagePick).count > 10 }

    private var languageLabel: String {
        model.tagSession == nil ? String(localized: "Next recording language") : String(localized: "Recording language")
    }

    private var languageMenu: some View {
        let pick = model.languagePick
        // The recording can end while the menu is open, and its choice is still about that one.
        let session = model.tagSession
        return Menu {
            LanguageChoices(selection: pick) { chosen in
                Task { await model.chooseLanguage(chosen, for: session) }
            } other: {
                languageSession = session
                isChoosingLanguage = true
            }
        } label: {
            if isLanguageCrowded {
                Label("Language", systemImage: "globe").labelStyle(.iconOnly)
            } else {
                Text(verbatim: LanguageNames.name(pick))
            }
        }
        .accessibilityLabel(languageLabel)
        .accessibilityValue(LanguageNames.name(pick))
    }

    /// Optional, and never asked for.
    private var tagMenu: some View {
        // The recording can end while the menu is open, and its choice is still about that one.
        let tag = model.tag
        let label = TagWording.label(tag)
        let shown = label == nil ? nil : tag
        let session = model.tagSession
        return Menu("Recording tag", systemImage: label == nil ? "tag" : "tag.fill") {
            RecordingTagPicker(selection: Binding {
                shown
            } set: { slug in
                // Choosing "No tag" again must not remove a tag this app does not know.
                guard slug != shown else { return }
                Task { await model.chooseTag(slug, for: session) }
            })
        }
        .accessibilityValue(label ?? String(localized: "No tag"))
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

    /// The microphone, the storage and a marked moment: each line is centred on the axis of the
    /// timer, its symbol and its words as one.
    private func facts(marks: Bool) -> some View {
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
            // Without a choice the sentence below asks for one.
            if isLanguageCrowded, model.languagePick != nil {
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
        .frame(maxWidth: textWidth)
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

    /// Of centred lines, which are hard to read when long.
    private var textWidth: CGFloat? { isLarge ? nil : 320 }

    @ViewBuilder private var idleChoices: some View {
        Text(model.plan.text(device: model.device))
            .font(.footnote)
            .foregroundStyle(AvaTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: textWidth)
        if case .language(let code)? = model.languagePick, preferences.table.isWeak(code), !preferences.recordAudioOnly {
            Text(verbatim: LanguageNames.weak)
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: textWidth)
        }
        if !attention.unsaved.isEmpty {
            Button("Recordings to recover: \(attention.unsaved.count)", systemImage: "arrow.counterclockwise") {
                isShowingRecovery = true
            }
            .contentButton(.quiet)
            .font(.footnote)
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
        .padding(.horizontal, AvaTheme.inset)
        .padding(.top, AvaTheme.gap)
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
    var minSize = RecordControls.soleSize
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            Label("Open Settings", systemImage: "gearshape")
        }
        .contentButton(.primary, minSize: minSize)
        .accessibilityHint("Opens the AvaNevis page in Settings")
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
