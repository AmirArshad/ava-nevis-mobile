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
    @Environment(NeedsAttentionModel.self) private var attention: NeedsAttentionModel?
    @Environment(TextSetup.self) private var texts: TextSetup?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingRecovery = false
    @State private var isChoosingLanguage = false
    @State private var setUp: SetUp?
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

    var body: some View {
        let phase = model.phase
        let advance = SetupAdvance(flow: flow, dismiss: dismiss)
        SetupFrame(
            .tryOut, title: String(localized: "Try recording"),
            action: savedID == nil ? nil : advance.action(from: .tryOut), isLocked: phase == .recording
        ) {
            if let problem { notice(problem) }
            if let savedID {
                TryOutResult(id: savedID, model: model).id(savedID)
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
        .onChange(of: model.moment, initial: true) { model.follow() }
        .onChange(of: preferences.tryOutRecording) { model.resultChanged() }
        .languageSheet(isPresented: $isChoosingLanguage, selection: preferences.languages.usual) {
            SetupLanguages.save($0, in: preferences)
        }
        .sheet(item: $setUp) { SpeechAssetSetupSheet(asset: $0.asset, language: $0.language) }
        // An earlier try-out that was cut off. Before another one takes its place.
        .recoveryOffer(when: flow != nil && phase == .idle && !isShowingRecovery)
        .sheet(isPresented: $isShowingRecovery, onDismiss: { Task { await record.recoveryClosed(unsaved: attention?.unsaved.map(\.id) ?? []) } }) {
            if let attention { RecoverySheet(model: RecoveryModel(attention: attention)) }
        }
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
        VStack(spacing: AvaTheme.inset) {
            // Its room stays while a recording is open. The largest text needs it more.
            if phase != .recording || !isLarge {
                introduction
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(phase == .recording ? 0 : 1)
                    .accessibilityHidden(phase == .recording)
            }
            VStack(spacing: AvaTheme.gap) {
                row(phase).frame(maxWidth: .infinity, minHeight: isLarge ? nil : rowRoom)
                RecordStatusBlock(line: line(phase)).frame(minHeight: isLarge ? nil : statusRoom, alignment: .bottom)
                RecordingTimer(seconds: phase == .elsewhere ? 0 : record.shownStatus.capturedDuration)
                RecordTrace(model: record).frame(height: 64)
                RecordFacts(model: record)
            }
            .multilineTextAlignment(.center)
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Text("Tap Record, say a sentence, then tap Stop.").foregroundStyle(AvaTheme.ink)
            Text("Your recording will appear in Library as ‘\(TryOutLink.title)’.")
            if preferences.includeRecordingsInDeviceBackup == nil {
                Text("Device backups include recordings. With iCloud Backup on, they upload to iCloud.").font(.footnote)
            }
        }
        .foregroundStyle(AvaTheme.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func line(_ phase: TryOutModel.Phase) -> RecordDisplay.Line {
        if phase == .elsewhere {
            return .init(text: TextState.waiting(.recording).line(device: device), tone: .neutral, symbol: "clock")
        }
        if model.isStorageLow { return .init(text: String(localized: "Not enough space to record."), tone: .warning) }
        return record.display.line
    }

    /// One place for what a download is doing, what the text still needs, or the way out of a wait.
    @ViewBuilder private func row(_ phase: TryOutModel.Phase) -> some View {
        if phase == .recording, record.shownStatus.phase == .interrupted {
            Button("Try to continue now", systemImage: "arrow.clockwise") { Task { await record.continueAfterInterruption() } }
                .contentButton(.secondary)
                .disabled(record.isChangingPause)
        } else if model.isStorageLow {
            Button("Check again") { Task { await record.activate() } }.contentButton(.secondary)
        } else {
            VStack(spacing: AvaTheme.gap) {
                TransferRow(SetupTransfers.items(preferences, on: .tryOut))
                if phase == .idle, !preferences.recordAudioOnly { textSetup }
            }
        }
    }

    @ViewBuilder private var textSetup: some View {
        let request = preferences.transcriptionRequest
        let state = texts.flatMap { $0.before(request) }
        switch state {
        case .chooseLanguage:
            Button("Choose language") { isChoosingLanguage = true }.contentButton(.quiet)
        case .setUp:
            if let request, let asset = request.asset, let state {
                Button { setUp = SetUp(asset: asset, language: request.language) } label: { Text(verbatim: state.line(device: device)) }
                    .contentButton(.quiet)
            }
        case .unsupported:
            if let state { StatusLine(text: state.line(device: device)).font(.subheadline) }
        default: EmptyView()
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

    @Environment(AppServices.self) private var services
    @Environment(TextSetup.self) private var texts: TextSetup?
    @State private var result: RecordingDetailModel?
    @State private var actions: RecordingActions?

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            if let result, let actions {
                TryOutResultContent(model: model, result: result, actions: actions, state: result.textState(texts))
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

    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @State private var isChoosing = false
    /// A language was picked, and its consent follows once the list is closed.
    @State private var isPicked = false
    @State private var isConsentDue = false
    @State private var opened: TryOutOpening?

    private var device: String { model.record.device }

    var body: some View {
        let content = state.map(TryOutContent.init)
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            // Its own name, should it have been given another one since.
            Text(verbatim: result.recording?.title ?? TryOutLink.title).font(.headline).foregroundStyle(AvaTheme.ink)
            StatusLine(text: String(localized: "Saved in Library"), tone: .success)
            if let early = result.recording?.endReason?.earlyEndText { StatusLine(text: early, tone: .warning) }
        }
        .fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            TransferRow(transfers)
            if case .failed(let message) = result.phase {
                StatusLine(text: message, tone: .error)
                Button("Try again") { Task { await result.load() } }.contentButton(.secondary, maxWidth: .infinity)
            } else if state == .ready, let problem = result.transcriptProblem {
                StatusLine(text: String(localized: "Transcript could not be read"), tone: .error)
                note(problem)
                button(String(localized: "Try again")) { Task { await result.load() } }
            } else if let state, let content {
                status(state, content)
            }
        }
        if state == .ready { transcript }
        if content?.isPending == true { TextNoticeOfferView() }
        VStack(spacing: AvaTheme.gap) {
            Button("View in Library") { opened = TryOutOpening(id: result.id) }.contentButton(.secondary, maxWidth: .infinity)
            if flow == nil, content?.action != .recordAgain {
                Button("Record again") { model.recordAgain() }.contentButton(.quiet, maxWidth: .infinity)
            }
        }
        .sheet(item: $opened) { TryOutOpeningSheet(opening: $0) }
        .sheet(isPresented: $isChoosing, onDismiss: {
            isConsentDue = isPicked
            isPicked = false
            offerConsent()
        }) {
            NavigationStack { LanguageList(selection: result.recording?.transcriptionRequest?.language, choose: pick) }
        }
        .onChange(of: state) { offerConsent() }
    }

    /// The recording's own language first: it can be another one than the usual.
    private var transfers: [TransferItem] {
        let own = result.recording?.transcriptionRequest.flatMap { request in
            preferences.withEngine(request).asset.map { TransferItem.speech($0, language: preferences.namedLanguage(of: request)) }
        }
        let others = SetupTransfers.items(preferences, on: .tryOut)
        guard let own else { return others }
        return [own] + others.filter { item in
            if case .speech(let asset, _) = item, case .speech(let mine, _) = own { asset != mine } else { true }
        }
    }

    @ViewBuilder private func status(_ state: TextState, _ content: TryOutContent) -> some View {
        if content.showsLine {
            if case .transcribing(let fraction?) = state {
                FractionProgress(title: QueueWording.running(.transcription), fraction: fraction)
            } else {
                StatusLine(text: state.line(device: device), tone: state == .failed ? .error : state == .ready ? .success : .neutral)
            }
        }
        if state == .failed { failure }
        if content.waitsForDownload, let language = preferences.namedLanguage(of: result.recording?.transcriptionRequest) {
            note(String(localized: "Your text will appear in Library when \(LanguageNames.name(LanguageNames.base(language))) is ready."))
        }
        if content.needsSetup { note(String(localized: "Set up transcription to get the text.")) }
        switch content.action {
        case .chooseLanguage: button(String(localized: "Choose language")) { isChoosing = true }
        case .chooseAnotherLanguage: button(String(localized: "Choose another language")) { isChoosing = true }
        case .setUp: button(state.line(device: device), run: openConsent)
        case .transcribe: button(String(localized: "Transcribe"), run: transcribe)
        case .tryAgain: button(String(localized: "Try again"), run: transcribe)
        case .recordAgain: button(String(localized: "Record again")) { model.recordAgain() }
        case nil: EmptyView()
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func button(_ title: String, run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(verbatim: title) }.contentButton(.secondary, maxWidth: .infinity)
    }

    @ViewBuilder private var failure: some View {
        if let row = result.row {
            let state = TranscriptState(row: row, transcript: result.transcript, problem: result.transcriptProblem, table: preferences.table)
            if case .failed(let message, let code) = state { note(HistoryText.failure(code: code, message: message)) }
            if let technical = state.technical(result.failureDetail) { TechnicalDetails(text: technical) }
        }
    }

    @ViewBuilder private var transcript: some View {
        if result.transcriptProblem == nil, let first = result.transcript?.segments.first {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                if let run = result.recording?.engineRun { EngineBadge(name: String(localized: "\(run.engineLabel) on this \(device)")) }
                TranscriptLine(segment: first, isRightToLeft: first.text.isRightToLeft, state: .upcoming) {
                    opened = TryOutOpening(id: result.id, position: first.start)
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
            if let result { TryOutLinkContent(result: result).task { await result.run() } }
        }
        .onAppear {
            if result == nil {
                result = RecordingDetailModel(id: id, library: services.library, transcription: services.transcription)
            }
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
            if TryOutContent(state).isPending { TextNoticeOfferView() }
        }
    }
}
