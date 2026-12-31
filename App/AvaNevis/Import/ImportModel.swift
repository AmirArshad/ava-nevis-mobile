import AVCore
import SwiftUI

/// The import, one for the whole app: a second window or another tab shows the same file and
/// loses nothing.
///
/// The engine does the work. This keeps the access to the chosen file for as long as it is
/// needed, and gives it back exactly once however the import ends.
@MainActor
@Observable
final class ImportModel {
    private(set) var state = ImportState()
    /// The `SharedFile.id` currently being checked, confirmed or imported, or `nil` when idle or
    /// not a shared file.
    private(set) var currentSharedID: ImportID?
    /// Engine and language for the chosen file, or as in Settings before there is one.
    private(set) var choice: ImportChoice
    private(set) var plan: AfterStopPlan?
    /// Looked at only while the question about backups is open.
    private var hasNoRecordings = false
    private var latest: ImportResult?
    private var unfinished: [String] = []
    /// Why a file that arrived was not taken. What runs meanwhile goes on.
    private var refusal: String?

    /// The last recording saved came from another app's share button.
    private(set) var hasSavedSharedFile = false
    /// Saved after a tap on the notification: one window opens it. Claimed once via
    /// `takeRecordingToOpen()`.
    private(set) var recordingToOpen: RecordingID?
    /// This file is imported without the question, and its recording opened.
    @ObservationIgnored private var straightThrough: ImportID?

    /// The Import tab can be seen, and moves the focus of VoiceOver to a result itself.
    @ObservationIgnored var isOnScreen = false
    /// Called once a shared file's recording has been saved to the library, so its waiting copy
    /// can be removed, and before the screen is free for the next file. Never called on refusal,
    /// cancel, replacement or quit.
    @ObservationIgnored var onSavedSharedFile: (@MainActor () async -> Void)?

    let device: String
    @ObservationIgnored private let importer: any MediaImporter
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let system: ImportEnvironment
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private var file: ChosenFile?
    /// The latest piece of work. Each waits for the one before it, so that an import that was
    /// given up has cleaned up before the next begins.
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Counts the pieces of work. An earlier one changes nothing on the screen any more.
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var giveTimeBack: (@MainActor () -> Void)?
    @ObservationIgnored private var recorderWatch: Task<Void, Never>?
    @ObservationIgnored private var jobWatch: Task<Void, Never>?

    init(
        importer: any MediaImporter,
        services: AppServices,
        preferences: AppPreferences,
        system: ImportEnvironment = .live,
        device: String? = nil,
        announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) {
        self.importer = importer
        self.services = services
        self.preferences = preferences
        self.system = system
        self.device = device ?? RecordWording.device
        self.announce = announce
        choice = ImportChoice(settings: preferences)
    }

    isolated deinit {
        recorderWatch?.cancel()
        jobWatch?.cancel()
    }

    // MARK: - What is shown

    var showsBackupNote: Bool {
        BackupNote.isShown(questionSettled: preferences.backupQuestionSettled, hasNoRecordings: hasNoRecordings)
    }

    var display: ImportDisplay { ImportDisplay(state, plan: plan, audioOnly: choice.audioOnly, device: device) }

    /// What the last import came to. While another file is being dealt with, only why a
    /// further one was not taken.
    var result: ImportResult? {
        if let refusal { return .refused(refusal) }
        guard state.stage == .idle else { return nil }
        return latest ?? (unfinished.isEmpty ? nil : .unfinished(unfinished))
    }

    /// Something went wrong and was not dismissed yet.
    var hasUnreadNotice: Bool {
        switch result {
        case .refused, .unfinished: true
        case .saved, nil: false
        }
    }

    func dismissResult() {
        if refusal != nil { return refusal = nil }
        if latest == nil { unfinished = [] }
        latest = nil
        jobWatch?.cancel()
    }

    // MARK: - Life

    /// Follows the recorder whatever tab is open. Call once, at launch.
    func follow() {
        guard recorderWatch == nil else { return }
        recorderWatch = Task { [weak self, recorder = services.recorder] in
            for await status in await recorder.statusStream() {
                guard let self else { return }
                let isBusy = status.phase != .idle
                if state.recorderIsBusy != isBusy { state.recorderIsBusy = isBusy }
            }
        }
    }

    /// Clears up after an earlier run of the app and says what it did not finish.
    /// Any unfinished import whose waiting copy is still in the list is omitted: the person
    /// does not need to choose it again.
    func settleLeftovers(waiting: Set<ImportID> = []) async {
        unfinished = await importer.removeLeftovers()
            .filter { !waiting.contains($0.id) }
            .map(\.title)
    }

    /// The system takes the time in the background back when it is used up.
    func appBecameActive() async {
        if giveTimeBack != nil { holdTime() }
        await refresh()
    }

    /// Call when the tab appears and when the app becomes active: an engine may have been set
    /// up, or room made.
    func refresh() async {
        await replan()
        await lookAgain()
        if !preferences.backupQuestionSettled { hasNoRecordings = await BackupNote.isEmpty(services.library) }
    }

    /// Call when the choice for the file changes. The file is not looked at again.
    func replan() async {
        await preferences.readSystemLanguages(services.transcription)
        let request = choice.request
        let found = await TranscriptionHandoff(library: services.library, transcription: services.transcription).plan(for: request, table: preferences.table)
        // The user may have changed the choice meanwhile.
        if choice.request == request { plan = found }
    }

    /// Only a file that did not fit, for which room may have been made.
    private func lookAgain() async {
        guard state.stage == .confirming, let candidate = state.candidate, !candidate.fits,
              let again = try? await importer.inspect(candidate.file), state.candidate == candidate else { return }
        state.candidate = again
    }

    // MARK: - Choosing

    /// The one way in for a file, wherever it comes from.
    func choose(_ url: URL, from origin: ImportOrigin) {
        // Taken over before anything is decided, so that a refused copy goes too.
        let sharedID: ImportID? = if case .shared(let id) = origin { id } else { nil }
        let file = ChosenFile(inbox: origin.temporaryFolder, sharedID: sharedID)
        guard admit(file) else { return }
        if origin.opensAccess, system.openAccess(url) { file.access = url }
        begin(with: file, stage: .checking, name: Self.name(of: url)) { [self] isCurrent in
            try await look(at: url, from: origin, isCurrent)
        }
    }

    /// A file that waits. It stays in the list until its recording is saved.
    func choose(_ file: SharedFile) { choose(file.file, from: .shared(file.id)) }

    /// The person tapped the notification for this file: it is imported as Settings say, and its
    /// recording opened. Whatever needs a decision stops at the confirm step. A file that is
    /// being decided on or imported stays.
    func openStraight(_ file: SharedFile) {
        if currentSharedID != file.id {
            guard state.stage == .idle, !state.recorderIsBusy else { return }
            choose(file)
        }
        guard currentSharedID == file.id else { return }
        straightThrough = file.id
        if state.stage == .confirming {
            // It was looked at some time ago.
            Task {
                await lookAgain()
                await startStraight(file.id)
            }
        }
    }

    /// Only when a transcript will come of it.
    private func startStraight(_ id: ImportID) async {
        await replan()
        guard straightThrough == id, currentSharedID == id, state.stage == .confirming else { return }
        if case .transcribe = plan { start() }
        if state.stage == .confirming { straightThrough = nil }
    }

    func takeRecordingToOpen() -> RecordingID? {
        defer { recordingToOpen = nil }
        return recordingToOpen
    }

    /// A video from Photos is not a file yet: it is brought into a folder first, and then goes
    /// the way of every other file.
    func choose(_ video: VideoTransfer) {
        let file = ChosenFile()
        guard admit(file) else { return }
        begin(with: file, stage: .fetching(.photos, fraction: nil), name: nil) { [self] isCurrent in
            let url: URL, inbox: URL
            do {
                inbox = try await importer.makeInbox()
                file.inbox = inbox
                url = try await video.triedTwice(pause: system.pauseBeforeSecondTry).load(inbox) { fraction in
                    Task { @MainActor in self.report(fraction, isCurrent) }
                }
            } catch {
                throw ImportFailure(fetching: error, from: .photos)
            }
            try await look(at: url, from: .photos(inbox: inbox), isCurrent)
        }
    }

    /// The file could not even be chosen.
    func choosingFailed(_ error: any Error) {
        let failure = ImportFailure(fetching: error, from: .elsewhere)
        if failure != .refused(.cancelled) { refuse(ImportWording.sentence(for: failure, device: device)) }
    }

    /// The one place that decides whether a file may come in. What runs already is never
    /// disturbed. A file that only waits for the user's decision gives way to the new one.
    private func admit(_ file: ChosenFile) -> Bool {
        let isImporting = if case .importing = state.stage { true } else { false }
        guard state.recorderIsBusy || isImporting else { return true }
        refuse(isImporting ? ImportWording.sentence(for: .busy, device: device) : ImportWording.recordingIsOpen)
        Task { await letGo(file) }
        return false
    }

    private func refuse(_ sentence: String) {
        refusal = sentence
        speak(.refused(sentence))
    }

    private func report(_ fraction: Double, _ isCurrent: () -> Bool) {
        guard isCurrent(), case .fetching(let source, let before) = state.stage else { return }
        // Once for each part in a hundred that can be seen.
        let shown = (min(1, max(0, fraction)) * 100).rounded(.down) / 100
        if shown > before ?? 0 { change { $0.stage = .fetching(source, fraction: shown) } }
    }

    private func begin(
        with file: ChosenFile, stage: ImportState.Stage, name: String?,
        _ body: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async throws -> Void
    ) {
        abandon()
        latest = nil
        hasSavedSharedFile = false
        recordingToOpen = nil
        refusal = nil
        unfinished = []
        jobWatch?.cancel()
        self.file = file
        currentSharedID = file.sharedID
        choice = ImportChoice(settings: preferences)
        change { $0 = ImportState(stage: stage, name: name, recorderIsBusy: $0.recorderIsBusy) }
        run { [self] isCurrent in
            do {
                try await body(isCurrent)
            } catch {
                if isCurrent() { await end(ImportFailure(fetching: error, from: .elsewhere)) }
            }
        }
    }

    /// Everything that happens to a file until the user decides, the same for every origin.
    private func look(at url: URL, from origin: ImportOrigin, _ isCurrent: () -> Bool) async throws {
        if origin.needsFetch {
            let source = await system.source(url)
            if let source, isCurrent() { change { $0.stage = .fetching(source, fraction: nil) } }
            do {
                try await system.fetch(url)
            } catch {
                throw ImportFailure(fetching: error, from: source ?? origin.source)
            }
        }
        guard isCurrent() else { return }
        change {
            $0.stage = .checking
            $0.name = Self.name(of: url)
        }
        let candidate = try await importer.inspect(url)
        guard isCurrent() else { return }
        change {
            $0.stage = .confirming
            $0.name = candidate.title
            $0.candidate = candidate
        }
        announce(ImportWording.readyToImport)
        if let id = currentSharedID, straightThrough == id { await startStraight(id) }
    }

    private static func name(of url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    // MARK: - Importing

    func start() {
        guard state.stage == .confirming, !state.recorderIsBusy, let candidate = state.candidate, candidate.fits else { return }
        let options = choice.options
        let importID = file?.sharedID ?? ImportID()
        let isShared = file?.sharedID != nil
        change {
            $0.stage = .importing(.converting(seconds: 0, total: candidate.duration))
            $0.fraction = ImportDisplay.fraction(0, of: candidate.duration)
        }
        run { [self] _ in
            // Every one, in order: how far it got must stay when it waits for a recording. They
            // come a few times per second at most.
            let (updates, sink) = AsyncStream.makeStream(of: ImportProgress.self)
            let reading = Task { for await progress in updates { receive(progress) } }
            let result: Result<ImportedRecording, ImportError>
            do throws(ImportError) {
                result = .success(try await importer.run(candidate, as: importID, options: options) { sink.yield($0) })
            } catch {
                result = .failure(error)
            }
            sink.finish()
            await reading.value
            switch result {
            case .success(let recording):
                // On its own: a Cancel that came too late must not keep the copy.
                if isShared, let onSavedSharedFile { await Task { await onSavedSharedFile() }.value }
                let opens = importID == straightThrough
                await end(.saved(.init(recording: recording, request: options.transcription)))
                hasSavedSharedFile = isShared && isShowing(recording.recordingID)
                await handOver(recording.recordingID, options: options)
                // Not over what the person has begun since.
                if opens, isShowing(recording.recordingID), !state.recorderIsBusy { recordingToOpen = recording.recordingID }
            case .failure(let error):
                await end(.refused(error))
            }
        }
    }

    private func receive(_ progress: ImportProgress) {
        guard case .importing = state.stage else { return }
        change {
            $0.stage = .importing(progress)
            switch progress {
            case .converting(let seconds, let total): $0.fraction = ImportDisplay.fraction(seconds, of: total)
            case .waitingForRecording: break
            // It cannot be cancelled any more.
            case .saving: $0.isCancelling = false
            }
        }
    }

    func cancel() {
        switch state.stage {
        case .idle, .importing(.saving): return
        case .importing:
            // The engine answers once everything it wrote is gone, or that it had saved already.
            change { $0.isCancelling = true }
            work?.cancel()
        case .fetching, .checking, .confirming:
            abandon()
            reset()
            announce(ImportWording.cancelled)
        }
    }

    // MARK: - Ends

    private func end(_ failure: ImportFailure) async {
        if failure == .refused(.cancelled) {
            announce(ImportWording.cancelled)
            await end(ImportResult?.none)
        } else {
            await end(.refused(ImportWording.sentence(for: failure, device: device)))
        }
    }

    /// The file is not needed any more. The screen shows the result and is free for the next
    /// file at once.
    private func end(_ result: ImportResult?) async {
        let file = file
        self.file = nil
        reset()
        if case .saved = result { hasNoRecordings = false }
        latest = result
        if let result { speak(result) }
        await letGo(file)
    }

    private func reset() {
        straightThrough = nil
        currentSharedID = nil
        change { $0 = ImportState(recorderIsBusy: $0.recorderIsBusy) }
    }

    /// Gives up the file and whatever is done with it.
    private func abandon() {
        guard let file else { return }
        self.file = nil
        currentSharedID = nil
        straightThrough = nil
        work?.cancel()
        run { [self] _ in await letGo(file) }
    }

    /// The one place where the access ends and the copy goes.
    private func letGo(_ file: ChosenFile?) async {
        guard let file else { return }
        if let url = file.access {
            file.access = nil
            system.closeAccess(url)
        }
        if let inbox = file.inbox {
            file.inbox = nil
            await importer.removeInbox(inbox)
        }
    }

    /// The language of the saved recording, chosen from its notice.
    /// - Returns: what it asks for now. `nil`: nothing was changed.
    func chooseSavedLanguage(_ code: String, of id: RecordingID) async -> TranscriptionRequest? {
        guard let request = preferences.request(for: .language(code)) else { return nil }
        guard (try? await services.transcription.change(id, to: request)) == true,
              case .saved(var saved) = latest, saved.recording.recordingID == id else { return nil }
        saved.request = request
        latest = .saved(saved)
        jobWatch?.cancel()
        await handOver(id, options: RecordingOptions(transcription: request))
        return request
    }

    private func handOver(_ id: RecordingID, options: RecordingOptions) async {
        let handoff = TranscriptionHandoff(library: services.library, transcription: services.transcription)
        // On its own: the import may have been cancelled too late, or the next file be chosen
        // already, and the recording is still handed over.
        let watch = await Task {
            await handoff.follow(id, options: options, origin: .person) { self.setOutcome($0, for: id) }
        }.value
        if isShowing(id) { jobWatch = watch } else { watch?.cancel() }
    }

    private func isShowing(_ id: RecordingID) -> Bool {
        if case .saved(let saved) = latest { saved.recording.recordingID == id } else { false }
    }

    private func setOutcome(_ outcome: TranscriptionOutcome, for id: RecordingID) {
        guard case .saved(var saved) = latest, saved.recording.recordingID == id else { return }
        saved.transcription = outcome
        latest = .saved(saved)
    }

    private func speak(_ result: ImportResult) {
        guard !isOnScreen else { return }
        let content = RecordNoticeContent(result, device: device, canOpenHistory: false)
        announce([content.title, content.detail].compactMap { $0 }.joined(separator: ". "))
    }

    // MARK: - Work

    /// Says a new phase once.
    private func change(_ change: (inout ImportState) -> Void) {
        let before = ImportDisplay.status(of: state)?.text
        change(&state)
        if let now = ImportDisplay.status(of: state)?.text, now != before { announce(now) }
    }

    private func run(_ body: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> Void) {
        let earlier = work
        round += 1
        let me = round
        holdTime()
        work = Task {
            await earlier?.value
            await body { self.round == me && !self.state.isCancelling }
            if round == me { endTime() }
        }
    }

    private func holdTime() {
        let earlier = giveTimeBack
        giveTimeBack = system.holdTime()
        earlier?()
    }

    private func endTime() {
        giveTimeBack?()
        giveTimeBack = nil
    }
}

/// What has to be given back for a chosen file.
@MainActor
private final class ChosenFile {
    /// Set while the access to a file of another app is open.
    var access: URL?
    /// The folder with a copy that was made for the import.
    var inbox: URL?
    /// Set when the file came from the waiting list.
    var sharedID: ImportID?

    init(inbox: URL? = nil, sharedID: ImportID? = nil) {
        self.inbox = inbox
        self.sharedID = sharedID
    }
}

#if DEBUG
/// For the debug host only, where no recorder and no queue bring these about.
extension ImportModel {
    func pretendRecorder(isBusy: Bool) { state.recorderIsBusy = isBusy }
    func show(outcome: TranscriptionOutcome) {
        if case .saved(let saved) = latest { setOutcome(outcome, for: saved.recording.recordingID) }
    }
}
#endif
