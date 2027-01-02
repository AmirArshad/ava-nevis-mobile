import AVCore
import SwiftUI

/// A result the user has to see after a recording, until they dismiss it.
enum RecordNotice: Equatable {
    struct Saved: Equatable {
        var id: RecordingID
        var duration: TimeInterval
        var endReason: CaptureEndReason
        /// What it asked for when it was saved, or was given since.
        var request: TranscriptionRequest?
        /// `nil` while it is being found out.
        var transcription: TranscriptionOutcome?
    }

    struct Problem: Equatable {
        enum Remedy { case none, recovery, settings }
        var title: String
        var detail: String
        var remedy: Remedy = .none
        /// The error itself, for whoever asks.
        var technical: String?
    }

    case saved(Saved)
    case problem(Problem)
}

/// The Record screen's state.
///
/// The recorder owns the truth: this only mirrors its streams and remembers which
/// request of the user is still on its way. It lives as long as the screen, not as
/// long as the screen is visible, so another tab does not lose anything. A new one
/// picks up a running session from `status()`.
@MainActor
@Observable
final class RecordModel {
    /// What stands before the microphone on a sheet. The system asks for the permission by itself.
    enum StartStep: Equatable { case reminder, denied }

    private enum Request { case starting, stopping, discarding }

    struct Haptic: Equatable {
        var kind: RecordingHaptic
        var count = 0
    }

    // MARK: Shown

    private(set) var status = RecorderStatus.idle
    private(set) var waveform = WaveformBuffer()
    private(set) var startStep: StartStep?
    private(set) var isAskingForMicrophone = false
    /// The last session this model started itself. The one shown can be another window's.
    private(set) var startedSession: CaptureSessionID?
    var isStarting: Bool { request == .starting }
    /// A start is decided or a recording is open: other sheets give way.
    var isBeginning: Bool { startStep != nil || display.controls != .start }
    private(set) var notice: RecordNotice?
    /// Position of the moment just marked, for a few seconds.
    private(set) var markedPosition: TimeInterval?
    /// Pause or Resume is on its way.
    private(set) var isChangingPause = false
    private(set) var haptic = Haptic(kind: .start)
    private(set) var expectedInput: AudioInputDescriptor?
    private(set) var idleStorage: StorageEstimate?
    private(set) var plan: AfterStopPlan
    private(set) var microphoneIsDenied = false
    /// Looked at only while the question about backups is open.
    private(set) var hasNoRecordings = false
    private(set) var canAskForNotifications = false
    /// `nil` until the system has been asked, or when it cannot say.
    private(set) var liveActivitiesEnabled: Bool?
    /// Chosen for the next recording.
    private var chosenTag: String?
    private var chosenPick: LanguagePick?
    /// Why the recording does not have the tag that was chosen.
    private(set) var tagProblem: RecordWording.Message?

    private var request: Request?
    @ObservationIgnored private var isMarking = false

    // MARK: Used

    let device: String
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let system: RecordEnvironment
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private let markDuration: Duration
    @ObservationIgnored private var subscriptions: [Task<Void, Never>] = []
    @ObservationIgnored private var jobWatch: Task<Void, Never>?
    @ObservationIgnored private var markTimer: Task<Void, Never>?
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var options: RecordingOptions?
    /// The last status of an open session: the timer stands still on it while the
    /// recording is saved, although the recorder is idle already.
    @ObservationIgnored private var lastSession = RecorderStatus.idle
    /// How many levels the recorder had sent when the waveform last began from nothing.
    /// Older ones are never drawn again.
    @ObservationIgnored private var waveformBegin = Task { 0 }
    /// How many levels the recorder has sent, as far as they were drawn. `nil` while
    /// nobody looks at the waveform.
    @ObservationIgnored private(set) var levelsDrawn: Int?
    /// The latest call of `followLevels()`. An earlier one draws nothing more.
    @ObservationIgnored private var follower = 0
    /// Who waits for the recordings of `AppPreferences.lateTags` to be in the library.
    @ObservationIgnored private var lateTags: [CaptureSessionID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lateLanguages: [CaptureSessionID: Task<Void, Never>] = [:]

    private var recorder: any Recorder { services.recorder }

    init(
        services: AppServices,
        preferences: AppPreferences,
        system: RecordEnvironment = .live,
        device: String? = nil,
        markDuration: Duration = .seconds(3),
        announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) {
        self.services = services
        self.preferences = preferences
        self.system = system
        self.device = device ?? RecordWording.device
        self.markDuration = markDuration
        self.announce = announce
        plan = preferences.recordAudioOnly ? .audioOnly : .noLanguage
    }

    isolated deinit {
        for task in subscriptions { task.cancel() }
        jobWatch?.cancel()
        markTimer?.cancel()
        for task in lateTags.values { task.cancel() }
        for task in lateLanguages.values { task.cancel() }
    }

    // MARK: - What is shown

    /// The recorder's status, with a request that is still being carried out.
    var shownStatus: RecorderStatus {
        var shown = status
        switch request {
        case nil:
            break
        case .starting:
            if shown.phase == .idle { shown.phase = .starting }
        case .stopping:
            shown = lastSession
            shown.phase = .stopping
        case .discarding:
            shown = lastSession
            shown.phase = .cancelling
        }
        return shown
    }

    var display: RecordDisplay {
        var display = RecordDisplay(status: shownStatus, device: device)
        if display.controls == .start, microphoneIsDenied {
            display.line = .init(
                text: String(localized: "Microphone access is off"),
                detail: String(localized: "Allow microphone access in Settings to record."),
                tone: .warning, symbol: "mic.slash"
            )
        }
        return display
    }

    /// The recorder's while a recording is open, the choice for the next one before.
    var tag: String? {
        switch display.controls {
        case .start, .starting: chosenTag
        case .session, .finishing: shownStatus.tag
        }
    }

    /// The language of the open recording, or what was chosen for the next one.
    var languagePick: LanguagePick? {
        switch display.controls {
        case .start, .starting: preferences.languages.valid(chosenPick, preferences.table)
        case .session, .finishing: shownStatus.transcription?.pick
        }
    }

    var showsBackupNote: Bool {
        BackupNote.isShown(questionSettled: preferences.backupQuestionSettled, hasNoRecordings: hasNoRecordings)
    }

    /// Before a recording only, and only when it is known that the Lock Screen will not show it.
    var showsLiveActivityOffer: Bool { display.controls == .start && liveActivitiesEnabled == false }

    var inputName: String? {
        shownStatus.phase == .idle || shownStatus.phase == .starting
            ? (shownStatus.input ?? expectedInput)?.name
            : shownStatus.input?.name
    }

    var storage: StorageEstimate? { shownStatus.phase == .idle ? idleStorage : shownStatus.storage ?? idleStorage }

    /// The latest gap the user did not make, for "the gap is marked".
    var lastGap: CaptureGap? {
        guard display.controls == .session, status.phase != .interrupted else { return nil }
        return status.gaps.last { $0.reason != .userPause }
    }

    // MARK: - Life

    /// Call each time the screen appears and each time the app becomes active.
    func activate() async {
        // They may have been switched in Settings meanwhile.
        liveActivitiesEnabled = system.liveActivitiesEnabled()
        subscribe()
        receive(await recorder.status())
        // The user is back from Settings, where the microphone was allowed.
        if startStep == .denied, system.microphonePermission() != .denied { dismissStartSheet() }
        await refreshIdle()
    }

    /// For a switch in Settings beside the app, which stays active then.
    func followLiveActivities() async {
        for await isEnabled in system.liveActivityChanges() { liveActivitiesEnabled = isEnabled }
    }

    private func subscribe() {
        guard subscriptions.isEmpty else { return }
        let recorder = recorder
        subscriptions = [
            Task { [weak self] in
                for await status in await recorder.statusStream() {
                    guard let self else { return }
                    self.receive(status)
                }
            },
            Task { [weak self] in
                for await event in await recorder.eventStream() {
                    guard let self else { return }
                    await self.receive(event)
                }
            },
        ]
        // Left by an earlier run: their recordings may be recovered now.
        for session in preferences.lateTags.keys { deliverLateTag(of: CaptureSessionID(rawValue: session)) }
        for session in preferences.lateLanguages.keys { deliverLateLanguage(of: CaptureSessionID(rawValue: session)) }
    }

    /// Draws the levels until the task is cancelled. Call it only while the waveform can
    /// be seen: twenty readings per second are a waste behind a locked screen. The status
    /// and the events are followed all the time and do not depend on it.
    func followLevels() async {
        follower += 1
        let me = follower
        // What it showed when it was last seen may be long over.
        waveform = WaveformBuffer()
        let (recent, stream) = await recorder.followLevels()
        // It can begin anew once more while the recorder is asked.
        var asked: Task<Int, Never>
        var begin: Int
        repeat {
            asked = waveformBegin
            begin = await asked.value
        } while asked != waveformBegin
        guard me == follower, !Task.isCancelled else { return }

        // The last seconds, as if it had been looked at all along.
        let sent = max(0, recent.total - begin)
        let kept = recent.levels.suffix(sent)
        var refilled = WaveformBuffer(skipped: sent - kept.count)
        for level in kept { refilled.append(level) }
        waveform = refilled
        var count = recent.total
        levelsDrawn = count
        defer { if me == follower { levelsDrawn = nil } }
        for await level in stream {
            guard me == follower, !Task.isCancelled else { return }
            count += 1
            levelsDrawn = count
            if count > begin { waveform.append(level) }
        }
    }

    /// Old bars must not come back as if they were new sound, also not with a screen that
    /// was away.
    private func clearWaveform() {
        waveform = WaveformBuffer()
        if let levelsDrawn {
            waveformBegin = Task { levelsDrawn }
        } else {
            waveformBegin = Task { [recorder] in await recorder.recentLevels().total }
        }
    }

    private func refreshIdle() async {
        microphoneIsDenied = system.microphonePermission() == .denied
        expectedInput = system.expectedInput()
        idleStorage = await system.storage(services.directories)
        await refreshPlan()
        if !preferences.backupQuestionSettled { hasNoRecordings = await BackupNote.isEmpty(services.library) }
    }

    /// Call when the choices in `AppPreferences` change.
    func refreshPlan() async {
        guard !preferences.recordAudioOnly else { return plan = .audioOnly }
        await preferences.readSystemLanguages(services.transcription)
        let request = preferences.request(for: chosenPick)
        let found = await handoff.plan(for: request, table: preferences.table)
        // The user may have changed the choice meanwhile.
        guard preferences.request(for: chosenPick) == request else { return }
        plan = found
    }

    private func receive(_ new: RecorderStatus) {
        let old = status
        let wasLive = LiveWaveform.State(status: old) == .live
        status = new
        if new.phase != .idle { lastSession = new }
        if new.sessionID != old.sessionID { markedPosition = nil }
        // `start()` has cleared it before the first sound. Asking again now, where the new
        // recording's levels begin, could come after some of them.
        let isNewToTheWaveform = new.sessionID != old.sessionID && request != .starting
        if isNewToTheWaveform || (wasLive && LiveWaveform.State(status: new) != .live) { clearWaveform() }

        if new.warnings.contains(.noAudioArriving), !old.warnings.contains(.noAudioArriving) {
            warn(String(localized: "No audio arriving. The recording is still open, but nothing is being recorded."))
        }
        let serious: Set<RecorderWarning> = [.writeFailed, .storageCritical, .storageSlow]
        if !new.warnings.intersection(serious).isSubset(of: old.warnings), new.phase == .recording || new.phase == .paused {
            let line = RecordDisplay(status: new, device: device).line
            warn([line.text, line.detail].compactMap { $0 }.joined(separator: ". "))
        }
        if old.phase != .idle, new.phase == .idle { Task { await refreshIdle() } }
    }

    private func receive(_ event: RecorderEvent) async {
        switch event {
        case .interrupted:
            warn(String(localized: "Recording interrupted. Nothing is being recorded."))
        case .resumedAfterInterruption(let gap):
            announce(String(localized: "Recording continues. A gap of \(RecordWording.length(gap)) is marked."))
            pulse(.start)
        case .interruptionEndedByPause:
            break
        case .discarded(let session):
            forgetLateTag(of: session)
            forgetLateLanguage(of: session)
        case .endedEarly(let recording):
            // A Stop that is waiting gets the same answer itself.
            guard request != .stopping, !isShowing(recording.recordingID) else { return }
            pulse(.warning)
            await showSaved(recording)
        case .endedEarlyUnsaved(let id, let reason, let technical):
            guard request != .stopping else { return }
            let why = RecordWording.endedEarly(reason, device: device) ?? ""
            let audio = await recorder.unsavedAudio(of: id)
            let detail = switch audio {
            case .recoverable: String(localized: "\(why) The audio so far is on this \(device) and can be recovered.")
            case .notChecked: why + " " + RecordWording.audioNotChecked
            case .none: String(localized: "\(why) No recoverable audio was found.")
            }
            pulse(.warning)
            show(.init(
                title: String(localized: "Recording ended early and was not saved"),
                detail: detail,
                remedy: audio == .recoverable ? .recovery : .none,
                technical: technical
            ))
        }
    }

    // MARK: - Tag

    /// The recording a menu opened now is about. `nil`: the next one.
    var tagSession: CaptureSessionID? {
        switch display.controls {
        case .start, .starting: nil
        case .session, .finishing: lastSession.sessionID
        }
    }

    /// - Parameter session: `tagSession` when the menu was opened. That recording can be
    ///   over by now, and the choice is still about it.
    func chooseTag(_ slug: String?, for session: CaptureSessionID?) async {
        guard let session = session ?? tagSession else {
            if display.controls == .start { chosenTag = slug }
            return
        }
        switch await recorder.setTag(slug, for: session) {
        case .changed:
            receive(await recorder.status())
        case .notOpen:
            preferences.lateTags[session.rawValue] = slug ?? ""
            deliverLateTag(of: session)
        case .notWritten(let reason):
            tell(.init(
                title: String(localized: "The tag was not changed"),
                detail: String(localized: "\(reason.text) The recording is not affected.")
            ))
        }
    }

    func dismissTagProblem() { tagProblem = nil }

    private func tell(_ problem: RecordWording.Message) {
        tagProblem = problem
        warn("\(problem.title). \(problem.detail)")
    }

    /// The recorder is saving already, so the tag is not in what it saves. The library gets
    /// it as soon as the recording is there, however the recording was stopped, and also
    /// when it is only recovered by a later run of the app.
    private func deliverLateTag(of session: CaptureSessionID) {
        lateTags[session]?.cancel()
        lateTags[session] = deliver(session) { [weak self, library = services.library, preferences] recording in
            // Without an entry another window has given it.
            guard let tag = preferences.lateTags[session.rawValue] else { return }
            var problem: RecordWording.Message?
            do {
                try await library.setTag(tag.isEmpty ? nil : tag, for: recording.id)
            } catch {
                problem = .init(title: String(localized: "The tag was not saved"), detail: HistoryText.message(for: error))
            }
            // A later choice has its own task.
            guard !Task.isCancelled else { return }
            self?.forgetLateTag(of: session)
            if let problem { self?.tell(problem) }
        } gone: { [weak self] in
            self?.forgetLateTag(of: session)
        }
    }

    /// Waits until the recording of `session` is in the library, and hands it over.
    /// `gone`: it will never be there.
    private func deliver(
        _ session: CaptureSessionID, to take: @escaping @MainActor (Recording) async -> Void, gone: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        let folder = services.directories.captures.appendingPathComponent("\(session.rawValue).capture").path
        return Task { [library = services.library] in
            // The first change says to look now.
            for await _ in await library.changes() {
                // Asked first: the recorder removes the folder only once the recording is listed.
                let mayStillBeSaved = FileManager.default.fileExists(atPath: folder)
                let recording: Recording?
                do { recording = try await library.recording(savedFrom: session) } catch { continue }
                guard !Task.isCancelled else { return }
                if let recording { return await take(recording) }
                if mayStillBeSaved { continue }
                return gone()
            }
        }
    }

    private func forgetLateTag(of session: CaptureSessionID) {
        preferences.lateTags[session.rawValue] = nil
        lateTags.removeValue(forKey: session)?.cancel()
    }

    // MARK: - Language

    /// - Parameter session: `tagSession` when the menu was opened, as for a tag.
    func chooseLanguage(_ pick: LanguagePick, for session: CaptureSessionID?) async {
        guard let session = session ?? tagSession else {
            if display.controls == .start {
                chosenPick = pick
                await refreshPlan()
            }
            return
        }
        guard let request = preferences.request(for: pick) else { return }
        switch await recorder.setTranscription(request, for: session) {
        case .changed:
            receive(await recorder.status())
        case .notOpen:
            preferences.lateLanguages[session.rawValue] = request
            deliverLateLanguage(of: session)
        case .notWritten(let reason):
            tell(.init(
                title: String(localized: "The language was not changed"),
                detail: String(localized: "\(reason.text) The recording is not affected.")
            ))
        }
    }

    /// Like a late tag, through the queue, which takes it only while nothing has started.
    private func deliverLateLanguage(of session: CaptureSessionID) {
        lateLanguages[session]?.cancel()
        lateLanguages[session] = deliver(session) { [weak self, preferences, transcription = services.transcription] recording in
            guard let request = preferences.lateLanguages[session.rawValue].map(preferences.withEngine) else { return }
            var problem: RecordWording.Message?
            do {
                if try await !transcription.change(recording.id, to: request) {
                    problem = .init(title: String(localized: "The language was not changed"), detail: HistoryText.languageTooLate)
                }
            } catch {
                problem = .init(title: String(localized: "The language was not changed"), detail: HistoryText.message(for: error))
            }
            // A later choice has its own task.
            guard !Task.isCancelled else { return }
            self?.forgetLateLanguage(of: session)
            if let problem { self?.tell(problem) }
        } gone: { [weak self] in
            self?.forgetLateLanguage(of: session)
        }
    }

    private func forgetLateLanguage(of session: CaptureSessionID) {
        preferences.lateLanguages[session.rawValue] = nil
        lateLanguages.removeValue(forKey: session)?.cancel()
    }

    // MARK: - Start

    /// Reminder (once), then the system's question about the microphone, then the recorder.
    /// - Parameter audioOnly: set by a start that came from Siri, a shortcut, the
    ///   Action Button or Control Center. `nil` means the user's own setting.
    func startTapped(audioOnly: Bool? = nil) async {
        guard request == nil, startStep == nil, !isAskingForMicrophone, status.phase == .idle else { return }
        _ = await beginStart(audioOnly: audioOnly)
    }

    private func beginStart(audioOnly: Bool?) async -> RecordingStartRequests.Answer {
        audioOnlyOverride = audioOnly
        notice = nil
        guard preferences.recordingReminderSeen else {
            startStep = .reminder
            return .waiting
        }
        return await checkMicrophone()
    }

    /// A start that came from outside the app. It can be the first thing this model
    /// does, so the recorder is asked what it is doing before anything is decided.
    /// - Returns: `declined` when a start or a recording is open already. Nothing was changed.
    func startFromOutside(audioOnly: Bool?) async -> RecordingStartRequests.Answer {
        subscribe()
        receive(await recorder.status())
        guard request == nil, startStep == nil, !isAskingForMicrophone, status.phase == .idle else { return .declined }
        return await beginStart(audioOnly: audioOnly)
    }

    func acceptReminder() async {
        guard startStep == .reminder, !isAskingForMicrophone else { return }
        preferences.recordingReminderSeen = true
        _ = await checkMicrophone()
    }

    private func checkMicrophone() async -> RecordingStartRequests.Answer {
        switch system.microphonePermission() {
        case .undetermined:
            return await askForMicrophone()
        case .denied:
            microphoneIsDenied = true
            startStep = .denied
            return .waiting
        case .granted:
            startStep = nil
            return await start()
        }
    }

    private func askForMicrophone() async -> RecordingStartRequests.Answer {
        // The reminder stays behind the system's question, so that nothing flashes by.
        let step = startStep
        isAskingForMicrophone = true
        let isGranted = await system.requestMicrophone()
        isAskingForMicrophone = false
        microphoneIsDenied = !isGranted
        // The user closed the sheet meanwhile: they do not want to record now.
        guard startStep == step else { return .cancelled }
        guard isGranted else {
            startStep = .denied
            return .waiting
        }
        startStep = nil
        return await start()
    }

    func dismissStartSheet() {
        startStep = nil
        audioOnlyOverride = nil
    }

    /// "Audio only" asked for by the start in progress, when it differs from the setting.
    private var audioOnlyOverride: Bool?
    /// The start that has not asked the recorder yet, and the end of its wait for the
    /// waveform. `cancelStart()` takes it away.
    @ObservationIgnored private var unasked: (id: UUID, wait: AsyncStream<Void>.Continuation)?

    private func start() async -> RecordingStartRequests.Answer {
        guard request == nil else { return .declined }
        subscribe()
        request = .starting
        cancelRequested = false
        let me = UUID()
        let (waiting, wait) = AsyncStream<Void>.makeStream()
        unasked = (me, wait)
        clearWaveform()
        Task { [waveformBegin] in
            _ = await waveformBegin.value
            wait.finish()
        }
        for await _ in waiting {}
        // Cancelled meanwhile: the microphone is not opened. A later start can be under way.
        guard unasked?.id == me else { return .cancelled }
        unasked = nil
        let audioOnly = audioOnlyOverride ?? preferences.recordAudioOnly
        audioOnlyOverride = nil
        // With what is known of the languages now: a start waits for no answer about them, and
        // the queue gives an engine to a language that had none yet.
        let options = RecordingOptions(
            // Audio only keeps the language too, for when it is transcribed after all.
            audioOnly: audioOnly, transcription: preferences.request(for: chosenPick), tag: chosenTag
        )
        do {
            let session = try await recorder.start(options)
            startedSession = session
            self.options = options
            receive(await recorder.status())
            request = nil
            if cancelRequested {
                await discard()
                return .cancelled
            }
            // The recording has them now. The next one starts without.
            chosenTag = nil
            chosenPick = nil
            pulse(.start)
            return .started(session)
        } catch {
            receive(await recorder.status())
            request = nil
            if cancelRequested { return .cancelled }
            if error == .microphoneDenied {
                microphoneIsDenied = true
                startStep = .denied
            } else {
                report(error, during: .start)
            }
            // Another window's recording came first. It is not the one that was asked for.
            if case .invalidState = error { return .declined }
            return .waiting
        }
    }

    /// Gives up a start whose microphone has not opened yet.
    func cancelStart() async {
        guard shownStatus.phase == .starting else { return }
        // The recorder has not been asked yet: there is nothing to tell it or to wait for.
        if let unasked {
            // Its wait ends now, so that a Shortcut that asked for it hears of the cancel
            // before another recording can begin.
            unasked.wait.finish()
            self.unasked = nil
            request = nil
            audioOnlyOverride = nil
            return
        }
        cancelRequested = true
        // The recorder may not have begun yet, or may have just opened. `start()`
        // looks at `cancelRequested` for both.
        try? await recorder.discard()
    }

    // MARK: - Session

    func togglePause() async {
        guard request == nil, !isChangingPause else { return }
        let resuming = status.phase == .paused
        guard resuming || status.phase == .recording else { return }
        await changePause(resuming: resuming)
    }

    /// The system does not always say that an interruption is over.
    func continueAfterInterruption() async {
        guard request == nil, !isChangingPause, status.phase == .interrupted else { return }
        await changePause(resuming: true)
    }

    private func changePause(resuming: Bool) async {
        isChangingPause = true
        defer { isChangingPause = false }
        notice = nil
        do {
            if resuming { try await recorder.resume() } else { try await recorder.pause() }
        } catch {
            report(error, during: resuming ? .resume : .pause)
        }
        receive(await recorder.status())
    }

    func mark() async {
        guard request == nil, !isMarking, display.waveform == .live else { return }
        // A second tap meanwhile is the same moment.
        isMarking = true
        defer { isMarking = false }
        let session = status.sessionID
        let result = await recorder.markIfRecording()
        receive(await recorder.status())
        // Confirm only what the recorder has really kept, and at its own position: Shortcuts can mark too.
        // Another recording can have begun meanwhile.
        guard case .marked(let position) = result, status.sessionID == session else { return }
        markedPosition = position
        pulse(.mark)
        announce(String(localized: "Moment marked at \(DurationText.spoken(position))"))
        markTimer?.cancel()
        markTimer = Task { [weak self, markDuration] in
            guard (try? await Task.sleep(for: markDuration)) != nil else { return }
            self?.markedPosition = nil
        }
    }

    // MARK: - Stop and Discard

    func stop() async {
        guard request == nil, display.controls == .session else { return }
        request = .stopping
        notice = nil
        do {
            let recording = try await recorder.stop()
            receive(await recorder.status())
            request = nil
            pulse(recording.endReason == .stopped ? .stop : .warning)
            await showSaved(recording)
        } catch {
            receive(await recorder.status())
            request = nil
                report(error, during: .stop)
        }
    }

    /// The user has confirmed. Never saves, never queues, never opens History.
    func discard() async {
        guard request == nil, display.controls == .session else { return }
        request = .discarding
        notice = nil
        let session = lastSession.sessionID
        do {
            try await recorder.discard()
            forgetDiscarded(session)
            announce(String(localized: "Recording discarded"))
        } catch {
            // The audio went, and only the library's copy of it stayed.
            if case .saveFailed(let why) = error, why == .onlyLibraryCopyStayed {
                forgetDiscarded(session)
                pulse(.warning)
                show(.init(title: String(localized: "Recording discarded"), detail: why.text, remedy: .none, technical: error.technical))
            } else {
                report(error, during: .discard)
            }
        }
        receive(await recorder.status())
        request = nil
    }

    private func forgetDiscarded(_ session: CaptureSessionID?) {
        options = nil
        if let session {
            forgetLateTag(of: session)
            forgetLateLanguage(of: session)
        }
    }

    // MARK: - Notices

    func dismissNotice() {
        notice = nil
        jobWatch?.cancel()
    }

    /// The user asked to be told when a recording is interrupted.
    func allowNotifications() async {
        _ = await system.requestNotifications()
        canAskForNotifications = await system.canAskForNotifications()
    }

    /// The sheet that offers recovery is gone.
    /// - Parameter unsaved: the captures that still wait for an answer. A warning about one that
    ///   was recovered or discarded is over.
    func recoveryClosed(unsaved: [CaptureSessionID]) async {
        if case .problem(let problem) = notice, problem.remedy == .recovery,
           let session = lastSession.sessionID, !unsaved.contains(session) { dismissNotice() }
        await refreshIdle()
    }

    private var handoff: TranscriptionHandoff {
        TranscriptionHandoff(library: services.library, transcription: services.transcription)
    }

    func isShowing(_ id: RecordingID) -> Bool {
        if case .saved(let saved) = notice { saved.id == id } else { false }
    }

    private func showSaved(_ recording: StoppedRecording) async {
        jobWatch?.cancel()
        notice = .saved(.init(id: recording.recordingID, duration: recording.duration, endReason: recording.endReason))
        announce(recording.endReason == .stopped
            ? String(localized: "Recording saved, \(DurationText.spoken(recording.duration))")
            : String(localized: "Recording ended early and was saved, \(DurationText.spoken(recording.duration))"))
        let options = options
        self.options = nil
        canAskForNotifications = await system.canAskForNotifications()

        // A language chosen while it was being saved goes first, so the old one is never asked.
        if let session = lastSession.sessionID { await lateLanguages[session]?.value }
        let id = recording.recordingID
        let request = (try? await services.library.recording(id))?.transcriptionRequest ?? options?.transcription
        setRequest(request, for: id)
        let origin: WorkOrigin = recording.endReason == .stopped ? .person : .automatic
        let watch = await handoff.follow(id, options: options, origin: origin) { [weak self] in self?.setOutcome($0, for: id) }
        // The notice can be gone by now.
        if isShowing(id) { jobWatch = watch } else { watch?.cancel() }
    }

    /// The language of the saved recording, chosen from its notice.
    /// - Returns: what it asks for now. `nil`: nothing was changed.
    func chooseSavedLanguage(_ code: String, of id: RecordingID) async -> TranscriptionRequest? {
        guard let request = preferences.request(for: .language(code)) else { return nil }
        do {
            guard try await services.transcription.change(id, to: request) else { return nil }
        } catch {
            tell(.init(title: String(localized: "The language was not changed"), detail: HistoryText.message(for: error)))
            return nil
        }
        setRequest(request, for: id)
        await followSaved(id)
        return request
    }

    /// Call when another page asked for the text of the saved recording: what the notice says
    /// is from before.
    func followSaved(_ id: RecordingID) async {
        guard isShowing(id) else { return }
        jobWatch?.cancel()
        let watch = await handoff.follow(id, options: nil, origin: .person) { [weak self] in self?.setOutcome($0, for: id) }
        if isShowing(id) { jobWatch = watch } else { watch?.cancel() }
    }

    private func setRequest(_ request: TranscriptionRequest?, for id: RecordingID) {
        guard case .saved(var saved) = notice, saved.id == id else { return }
        saved.request = request
        notice = .saved(saved)
    }

    private func setOutcome(_ outcome: TranscriptionOutcome, for id: RecordingID) {
        guard case .saved(var saved) = notice, saved.id == id else { return }
        saved.transcription = outcome
        notice = .saved(saved)
    }

    private func report(_ error: RecorderError, during action: RecordWording.Action) {
        guard let message = RecordWording.message(for: error, during: action, device: device) else { return }
        let remedy: RecordNotice.Problem.Remedy = switch error {
        case .microphoneDenied: .settings
        case .saveFailed where action == .stop: .recovery
        default: .none
        }
        pulse(.warning)
        show(.init(title: message.title, detail: message.detail, remedy: remedy, technical: error.technical))
    }

    private func show(_ problem: RecordNotice.Problem) {
        jobWatch?.cancel()
        notice = .problem(problem)
        announce("\(problem.title). \(problem.detail)")
    }

    private func warn(_ text: String) {
        pulse(.warning)
        announce(text)
    }

    private func pulse(_ kind: RecordingHaptic) { haptic = Haptic(kind: kind, count: haptic.count + 1) }
}
