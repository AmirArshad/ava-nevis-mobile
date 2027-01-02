import AVCore
import SwiftUI

extension EnvironmentValues {
    /// What the setup takes from the system. Replaced in previews.
    @Entry var setupSystem = RecordEnvironment.live
}

/// A first short recording, on the ordinary recorder and into the ordinary library.
struct TryOutStep: View {
    /// The first setup's, which Record goes on with.
    @Environment(RecordModel.self) private var shared: RecordModel?
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.setupSystem) private var system
    @State private var model: TryOutModel?

    var body: some View {
        if let model {
            TryOutPage(model: model)
        } else {
            AvaTheme.background.ignoresSafeArea().onAppear {
                model = TryOutModel(
                    record: shared ?? RecordModel(services: services, preferences: preferences, system: system),
                    preferences: preferences, services: services, isFirstSetup: flow != nil
                )
            }
        }
    }
}

private struct TryOutPage: View {
    let model: TryOutModel

    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(NeedsAttentionModel.self) private var attention: NeedsAttentionModel?
    @Environment(TextSetup.self) private var texts: TextSetup?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingRecovery = false
    @State private var isChoosingLanguage = false
    @State private var isShowingDownloads = false
    @State private var transfers = Transfers()
    @State private var setUp: SetUp?
    @State private var standaloneOpening: TryOutOpening?
    /// The room for the state's name and a sentence of two lines, so that nothing below moves.
    @ScaledMetric private var statusRoom: CGFloat = 76
    @ScaledMetric private var rowRoom: CGFloat = 48

    private struct SetUp: Identifiable {
        let asset: SpeechAsset
        let language: String?
        var id: SpeechAsset { asset }
    }

    private var record: RecordModel { model.record }
    private var device: String { record.device }
    private var isLarge: Bool { typeSize.isAccessibilitySize }

    private var savedID: RecordingID? { if case .saved(let id) = model.phase { id } else { nil } }

    private var transferItems: [TransferItem] {
        SetupTransfers.speechItems(for: preferences.transcriptionRequest, preferences: preferences)
    }

    var body: some View {
        let phase = model.phase
        SetupFrame(
            .tryOut, title: String(localized: "Try recording"),
            action: savedID.map(primaryAction),
            quietAction: quietAction(for: phase),
            secondaryAction: secondaryAction(for: savedID),
            isLocked: phase == .recording,
            scrollToTop: savedID == nil ? 0 : 1
        ) {
            if let problem { notice(problem) }
            if let savedID {
                TryOutResult(id: savedID, model: model, opened: $standaloneOpening).id(savedID)
            } else {
                instruments(phase)
            }
        } controls: {
            if savedID == nil { controls(phase) }
        }
        .toolbar {
            if phase == .recording, record.display.controls == .session {
                ToolbarItem(placement: .primaryAction) { RecordMoreMenu(model: record) }
            }
        }
        .recordSession(record)
        .task(id: savedID == nil ? transferItems : []) {
            await transfers.follow(savedID == nil ? transferItems : [], services: services, speech: dependencies.speech)
        }
        .onChange(of: model.moment, initial: true) { model.follow() }
        .onChange(of: preferences.tryOutRecording) { model.resultChanged() }
        .languageSheet(isPresented: $isChoosingLanguage, selection: preferences.languages.usual) {
            SetupLanguages.save($0, in: preferences)
        }
        .sheet(item: $setUp) { SpeechAssetSetupSheet(asset: $0.asset, language: $0.language) }
        .sheet(isPresented: $isShowingDownloads) { TransferSheet(transfers: transfers) }
        .sheet(item: $standaloneOpening) { TryOutOpeningSheet(opening: $0) }
        // An earlier try-out that was cut off. Before another one takes its place.
        .recoveryOffer(when: flow != nil && phase == .idle && !isShowingRecovery)
        .sheet(isPresented: $isShowingRecovery, onDismiss: { Task { await record.recoveryClosed(unsaved: attention?.unsaved.map(\.id) ?? []) } }) {
            if let attention { RecoverySheet(model: RecoveryModel(attention: attention)) }
        }
    }

    private func primaryAction(for savedID: RecordingID) -> SetupAction {
        if let flow {
            return SetupAction(title: String(localized: "Open in Library")) {
                flow.finish(opening: .library(HistorySelection(savedID)))
            }
        }
        return SetupAction(title: String(localized: "View in Library")) {
            standaloneOpening = TryOutOpening(id: savedID)
        }
    }

    private func quietAction(for phase: TryOutModel.Phase) -> SetupAction? {
        guard let flow, TryOutImportOffer.reservesSlot(isFirstSetup: true, phase: phase) else { return nil }
        return SetupAction(title: String(localized: "Import audio or video")) {
            flow.finish(opening: .importTab)
        }
    }

    private func secondaryAction(for savedID: RecordingID?) -> SetupAction? {
        if savedID == nil {
            return flow.map { flow in SetupAction(title: String(localized: "Skip recording")) { flow.finish() } }
        }
        if let flow {
            return SetupAction(title: String(localized: "Done")) { flow.finish() }
        }
        return SetupAction(title: String(localized: "Done")) { dismiss() }
    }

    // MARK: What went wrong

    /// The saved recording has the page itself. One that is not saved keeps its card.
    private var problem: RecordNoticeContent? {
        guard case .problem? = record.notice, let notice = record.notice else { return nil }
        return RecordNoticeContent(notice, device: device, canOpenHistory: false)
    }

    private func notice(_ content: RecordNoticeContent) -> some View {
        NoticeView(content: content, recordingID: nil, dismiss: { record.dismissNotice() }) { isShowingRecovery = true }
    }

    // MARK: The recorder

    private func instruments(_ phase: TryOutModel.Phase) -> some View {
        let guidance = guidance(phase)
        return VStack(spacing: AvaTheme.section) {
            // Its room stays while a recording is open. The largest text needs it more.
            if phase != .recording || !isLarge {
                introduction
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(phase == .recording ? 0 : 1)
                    .accessibilityHidden(phase == .recording)
            }
            VStack(spacing: AvaTheme.gap) {
                RecordStatusBlock(line: line(phase)).frame(minHeight: isLarge ? nil : statusRoom, alignment: .bottom)
                RecordingTimer(seconds: phase == .elsewhere ? 0 : record.shownStatus.capturedDuration)
                RecordTrace(model: record).frame(height: 64)
                RecordFacts(model: record)
            }
            .multilineTextAlignment(.center)
            VStack(spacing: AvaTheme.inset) {
                belowFacts(phase, guidance: guidance)
                    .frame(maxWidth: .infinity, minHeight: isLarge ? nil : rowRoom)
                if phase != .recording || !isLarge {
                    Text(verbatim: TryOutBackupCopy.text(choice: preferences.includeRecordingsInDeviceBackup))
                        .font(.footnote)
                        .foregroundStyle(AvaTheme.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .opacity(phase == .recording ? 0 : 1)
                        .accessibilityHidden(phase == .recording)
                }
            }
            .multilineTextAlignment(.center)
        }
    }

    private var introduction: some View {
        Text("Tap Record, say a sentence, then tap Stop.")
            .foregroundStyle(AvaTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func guidance(_ phase: TryOutModel.Phase) -> TryOutGuidance {
        let isBlocked = phase == .elsewhere || model.isStorageLow || record.microphoneIsDenied
        let isAudioOnly = model.recordWithoutTranscription || preferences.recordAudioOnly
        let speechState = isAudioOnly ? nil : texts.flatMap { $0.before(preferences.transcriptionRequest) }
        return TryOutGuidance(
            phase: phase, isRecordingBlocked: isBlocked, isAudioOnly: isAudioOnly,
            speechState: speechState, device: device
        )
    }

    private func line(_ phase: TryOutModel.Phase) -> RecordDisplay.Line {
        if phase == .elsewhere {
            return .init(text: TextState.waiting(.recording).line(device: device), tone: .neutral, symbol: "clock")
        }
        if model.isStorageLow { return .init(text: String(localized: "Not enough space to record."), tone: .warning) }
        return record.display.line
    }

    /// Below `RecordFacts` so variable guidance never shifts the timer or trace.
    @ViewBuilder private func belowFacts(_ phase: TryOutModel.Phase, guidance: TryOutGuidance) -> some View {
        if phase == .recording, record.shownStatus.phase == .interrupted {
            Button("Try to continue now", systemImage: "arrow.clockwise") { Task { await record.continueAfterInterruption() } }
                .contentButton(.secondary)
                .disabled(record.isChangingPause)
        } else if model.isStorageLow {
            Button("Check again") { Task { await record.activate() } }.contentButton(.secondary)
        } else if phase != .recording || !isLarge {
            guidanceView(guidance)
                .opacity(phase == .recording ? 0 : 1)
                .accessibilityHidden(phase == .recording)
        }
    }

    @ViewBuilder private func guidanceView(_ guidance: TryOutGuidance) -> some View {
        switch guidance {
        case .none:
            EmptyView()
        case .audioOnly:
            if let text = guidance.text {
                Text(verbatim: text)
                    .foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .downloadPending, .downloadFailed:
            VStack(spacing: AvaTheme.small) {
                if let text = guidance.text {
                    Text(verbatim: text)
                        .font(.subheadline)
                        .foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Downloads") { isShowingDownloads = true }.contentButton(.quiet)
            }
        case .chooseLanguage:
            Button("Choose language") { isChoosingLanguage = true }.contentButton(.quiet)
        case .setUp(let label):
            if let request = preferences.transcriptionRequest, let asset = request.asset {
                Button { setUp = SetUp(asset: asset, language: request.language) } label: { Text(verbatim: label) }
                    .contentButton(.quiet)
            }
        case .unsupported(let label):
            StatusLine(text: label).font(.subheadline)
        }
    }

    private func controls(_ phase: TryOutModel.Phase) -> some View {
        Group {
            if phase == .elsewhere || phase == .idle && !record.microphoneIsDenied {
                RecordButton { Task { await model.start() } }.disabled(phase == .elsewhere || model.isStorageLow)
            } else {
                RecordActions(model: record)
            }
        }
        .padding(.horizontal, AvaTheme.inset)
        .padding(.top, AvaTheme.gap)
        .frame(maxWidth: .infinity)
    }
}

/// What became of the try-out: saved at once, and its text when it is there.
private struct TryOutResult: View {
    let id: RecordingID
    let model: TryOutModel
    @Binding var opened: TryOutOpening?

    @Environment(AppServices.self) private var services
    @Environment(TextSetup.self) private var texts: TextSetup?
    @State private var result: RecordingDetailModel?
    @State private var actions: RecordingActions?

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.section) {
            if let result, let actions {
                TryOutResultContent(
                    model: model, result: result, actions: actions, state: result.textState(texts), opened: $opened
                )
                    .recordingActions(actions)
                    .task { await result.run() }
                    .onChange(of: result.phase, initial: true) { _, phase in
                        if phase == .gone { Task { await model.forget(id) } }
                    }
                    .onChange(of: result.recording?.transcriptionRequest, initial: true) { _, request in
                        // Its language need not be one of the chosen ones.
                        if let request { texts?.need([request]) }
                    }
            }
        }
        .onAppear {
            guard result == nil else { return }
            result = RecordingDetailModel(id: id, library: services.library, transcription: services.transcription)
            actions = RecordingActions(library: services.library, transcription: services.transcription, work: services.work)
        }
    }
}

private struct TryOutResultContent: View {
    let model: TryOutModel
    let result: RecordingDetailModel
    let actions: RecordingActions
    let state: TextState?
    @Binding var opened: TryOutOpening?

    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @AccessibilityFocusState private var isSavedFocused: Bool
    @State private var didFocusSaved = false
    @State private var announcer = TryOutAnnouncer()
    @State private var isChoosing = false
    @State private var isShowingDownloads = false
    @State private var transfers = Transfers()
    /// A language was picked, and its consent follows once the list is closed.
    @State private var isPicked = false
    @State private var isConsentDue = false

    private var device: String { model.record.device }

    private var resolution: TryOutTranscriptResolution {
        TryOutTranscriptResolution(
            phase: result.phase,
            state: state,
            recordingTranscription: result.recording?.transcription,
            transcript: result.transcript,
            problem: result.transcriptProblem
        )
    }

    private var showsInlineRecordAgain: Bool {
        if case .status(.noSpeech) = resolution { return true }
        return false
    }

    var body: some View {
        let resolved = resolution
        Group {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                StatusLine(text: String(localized: "Recording saved in Library"), tone: .success)
                    .accessibilityFocused($isSavedFocused)
                // Only once metadata loads, in the script-aware recording name face.
                if let title = result.recording?.title {
                    Text(verbatim: title)
                        .font(AvaTheme.recordingName(title))
                        .foregroundStyle(AvaTheme.secondary)
                        .besideRowSymbol()
                }
                if let early = result.recording?.endReason?.earlyEndText { StatusLine(text: early, tone: .warning) }
            }
            .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                switch resolved {
                case .loadFailed(let message):
                    StatusLine(text: message, tone: .error)
                    quietButton(String(localized: "Try again")) { Task { await result.load() } }
                case .loading:
                    Text(verbatim: String(localized: "Transcript pending"))
                        .font(AvaTheme.heading)
                        .foregroundStyle(AvaTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                case .unreadable(let problem):
                    StatusLine(text: String(localized: "Transcript could not be read"), tone: .error)
                    note(problem)
                    quietButton(String(localized: "Try again")) { Task { await result.load() } }
                case .ready:
                    EmptyView()
                case .status(let state):
                    status(state, TryOutContent(state, device: device))
                }
            }
            if case .ready(let first) = resolved { transcript(first) }
            if case .status(let state) = resolved, TryOutContent(state, device: device).isPending {
                TextNoticeOfferView()
            }
            if flow == nil, !showsInlineRecordAgain {
                quietButton(String(localized: "Record again")) { model.recordAgain() }
            }
        }
        .task {
            guard !didFocusSaved else { return }
            didFocusSaved = true
            isSavedFocused = true
        }
        .task(id: transferItems) { await transfers.follow(transferItems, services: services, speech: dependencies.speech) }
        .sheet(isPresented: $isShowingDownloads) { TransferSheet(transfers: transfers) }
        .sheet(isPresented: $isChoosing, onDismiss: {
            isConsentDue = isPicked
            isPicked = false
            offerConsent()
        }) {
            NavigationStack { LanguageList(selection: result.recording?.transcriptionRequest?.language, choose: pick) }
        }
        .onChange(of: state, initial: true) { _, _ in offerConsent() }
        .onChange(of: resolved, initial: true) { _, next in
            if let message = announcer.observe(next, device: device) {
                AccessibilityNotification.Announcement(message).post()
            }
        }
    }

    /// Only the speech download for this recording (or the default speech request before load).
    private var transferItems: [TransferItem] {
        SetupTransfers.tryOutItems(
            for: result.recording?.transcriptionRequest, state: state, isShowing: isShowingDownloads,
            preferences: preferences
        )
    }

    @ViewBuilder private func status(_ state: TextState, _ content: TryOutContent) -> some View {
        if let heading = content.heading {
            Text(verbatim: heading)
                .font(AvaTheme.heading)
                .foregroundStyle(AvaTheme.ink)
                .accessibilityAddTraits(.isHeader)
        }
        if content.showsLine {
            StatusLine(
                text: content.line ?? state.line(device: device),
                tone: content.isError ? .error : state == .ready ? .success : .neutral
            )
        }
        if state == .failed { failure }
        if let detail = content.detail { note(detail) }
        if content.needsSetup { note(String(localized: "Set up transcription to get the text.")) }
        switch content.action {
        case .chooseLanguage: quietButton(String(localized: "Choose language")) { isChoosing = true }
        case .chooseAnotherLanguage: quietButton(String(localized: "Choose another language")) { isChoosing = true }
        case .setUp: quietButton(state.line(device: device), run: openConsent)
        case .transcribe: quietButton(String(localized: "Transcribe"), run: transcribe)
        case .tryAgain: quietButton(String(localized: "Try again"), run: transcribe)
        case .recordAgain: quietButton(String(localized: "Record again")) { model.recordAgain() }
        case .downloads: quietButton(String(localized: "Downloads")) { isShowingDownloads = true }
        case nil: EmptyView()
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func quietButton(_ title: String, run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(verbatim: title) }.contentButton(.quiet)
    }

    @ViewBuilder private var failure: some View {
        if let row = result.row {
            let state = TranscriptState(row: row, transcript: result.transcript, problem: result.transcriptProblem, table: preferences.table)
            if case .failed(let message, let code) = state { note(HistoryText.failure(code: code, message: message)) }
            if let technical = state.technical(result.failureDetail) { TechnicalDetails(text: technical) }
        }
    }

    private func transcript(_ first: TranscriptSegment) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            if let run = result.recording?.engineRun { EngineBadge(name: String(localized: "\(run.engineLabel) on this \(device)")) }
            TryOutTranscriptPreview(
                segment: first,
                hint: flow != nil ? String(localized: "Opens in Library") : String(localized: "Views in Library")
            ) {
                switch TryOutTranscriptDestination.resolve(id: result.id, start: first.start, isFirstSetup: flow != nil) {
                case .finishToLibrary(let selection): flow?.finish(opening: .library(selection))
                case .openSheet(let opening): opened = opening
                }
            }
        }
    }

    // MARK: What can be done

    private func pick(_ language: String) {
        guard let recording = result.recording else { return }
        SetupLanguages.save(language, in: preferences)
        guard let request = preferences.request(for: .language(language)) else { return }
        isPicked = true
        // The queue takes a language for a recording without a transcript, and leaves it so.
        if recording.audioOnly { return start(recording, request) }
        Task {
            // Record's notice about it is there after the setup, and knows it then.
            if await model.record.chooseSavedLanguage(language, of: recording.id) != nil { return }
            // Said here instead.
            model.record.dismissTagProblem()
            await actions.changeLanguage(of: recording, to: request)
        }
    }

    /// Straight to the sized consent after a language was picked, and never without that.
    private func offerConsent() {
        guard isConsentDue, let state else { return }
        switch state {
        case .setUp:
            isConsentDue = false
            openConsent()
        // Not said yet.
        case .audioOnly, .chooseLanguage, .checkingLanguage, .notStarted, .unsupported: break
        default: isConsentDue = false
        }
    }

    private func openConsent() {
        guard let request = result.recording?.transcriptionRequest.map(preferences.withEngine), let asset = request.asset else { return }
        actions.sheet = .setUp(asset, language: preferences.namedLanguage(of: request))
    }

    /// The same audio, in the language it has.
    private func transcribe() {
        guard let recording = result.recording else { return }
        let request = recording.transcriptionRequest.map(preferences.withEngine) ?? preferences.request(for: nil)
        guard let request, request.engine != .unassigned else { return isChoosing = true }
        start(recording, request)
    }

    private func start(_ recording: Recording, _ request: TranscriptionRequest) {
        Task {
            await actions.transcribe(recording, request)
            await model.record.followSaved(recording.id)
        }
    }
}

/// Tappable first-segment preview: tapping anywhere on the pill or text opens Library at `segment.start`.
private struct TryOutTranscriptPreview: View {
    let segment: TranscriptSegment
    let hint: String
    let open: () -> Void
    @Environment(\.layoutDirection) private var layout

    private var edge: Alignment {
        guard let isRightToLeft = segment.text.isRightToLeft else { return .leading }
        return isRightToLeft == (layout == .rightToLeft) ? .leading : .trailing
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .center, spacing: AvaTheme.groupGap) {
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    DurationText(seconds: segment.start)
                        .font(AvaTheme.timestamp)
                        .foregroundStyle(AvaTheme.timestampInk)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(AvaTheme.timestampFill, in: .capsule)
                        .overlay { Capsule().strokeBorder(AvaTheme.timestampEdge) }
                    SpokenText(text: segment.text)
                        .writingDirection(strategy: .contentBased)
                        .multilineTextAlignment(strategy: .writingDirectionBased)
                        .foregroundStyle(AvaTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: edge)
                }
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(AvaTheme.inset)
            .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
        }
        .buttonStyle(NoticeButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(DurationText.spoken(segment.start)), \(segment.text)")
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
    }
}

/// The try-out in Library's own page, over the setup.
struct TryOutOpening: Identifiable, Equatable {
    let id: RecordingID
    var position: TimeInterval?
}

struct TryOutOpeningSheet: View {
    let opening: TryOutOpening
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            RecordingDetail(id: opening.id, position: opening.position)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Below a text that is still on its way.
struct TextNoticeOfferView: View {
    @Environment(\.setupSystem) private var system
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var offer: TextNoticeOffer?

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            switch offer?.state {
            case .offer:
                Button("Notify me when the transcript is ready", systemImage: "bell") { Task { await offer?.ask() } }
                    .contentButton(.quiet)
                words(Text("AvaNevis can also notify you about other tasks and downloads."))
            case .on: words(Text("Notifications are on."))
            case .off:
                words(Text("Notifications are off. Check Library for your transcript."))
                Button("Open AvaNevis settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
                .contentButton(.quiet)
            case .some(.none), nil: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            let offer = offer ?? TextNoticeOffer(system: system)
            self.offer = offer
            await offer.look()
        }
    }

    private func words(_ text: Text) -> some View {
        text.font(.footnote).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// On the page after it: the way to the try-out, once the row of the downloads says nothing more
/// about it.
struct TryOutLinkRow: View {
    let id: RecordingID
    @Environment(AppServices.self) private var services
    @State private var result: RecordingDetailModel?

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            if let result { TryOutLinkContent(result: result) }
        }
        // Not on the content: it draws nothing before the recording is read, and would never start.
        .task {
            let result = result ?? RecordingDetailModel(id: id, library: services.library, transcription: services.transcription)
            self.result = result
            await result.run()
        }
    }
}

private struct TryOutLinkContent: View {
    let result: RecordingDetailModel
    @Environment(TextSetup.self) private var texts: TextSetup?
    @Environment(AppPreferences.self) private var preferences
    @State private var opened: TryOutOpening?

    var body: some View {
        if let recording = result.recording, let state = result.textState(texts) {
            let asset = texts?.asset(for: recording.transcriptionRequest)
            if !SetupTransfers.saysAll(about: state, of: asset, in: SetupTransfers.items(preferences, on: .summaries)) {
                Button { opened = TryOutOpening(id: result.id) } label: {
                    HStack(spacing: AvaTheme.gap) {
                        Text(verbatim: QueueWording.joined([recording.title, state.line(device: SettingsDependencies.deviceName)]))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(AvaTheme.ink)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, AvaTheme.groupGap)
                    .padding(.vertical, AvaTheme.gap)
                    .frame(minHeight: AvaTheme.target)
                }
                .buttonStyle(NoticeButtonStyle())
                .sheet(item: $opened) { TryOutOpeningSheet(opening: $0) }
            }
            if TryOutContent(state, device: SettingsDependencies.deviceName).isPending { TextNoticeOfferView() }
        }
    }
}
