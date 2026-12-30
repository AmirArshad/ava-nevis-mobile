import AVCore
import AVIntents
import AVLibrary
import AVSharedFiles
import Foundation
import LocalAuthentication
import Testing
@testable import AvaNevis

@Suite @MainActor struct BackupChoiceTests {
    @Test func theAnswerReachesTheLibraryAndIsRemembered() async {
        let script = SettingsScript()
        let choice = BackupChoiceModel(backup: script.backup, preferences: script.preferences)
        #expect(!choice.isAnswered)
        await choice.choose(false)
        #expect(await script.backup.applied == [false])
        #expect(script.preferences.includeRecordingsInDeviceBackup == false)
        await choice.choose(true)
        #expect(await script.backup.applied == [false, true])
        #expect(choice.isIncluded)
    }

    @Test func aFailureIsNotRememberedAsAChoice() async {
        let script = SettingsScript()
        await script.backup.setFails(true)
        let choice = BackupChoiceModel(backup: script.backup, preferences: script.preferences)
        #expect(await choice.choose(false) == false)
        #expect(script.preferences.includeRecordingsInDeviceBackup == nil)
        #expect(choice.problem != nil)
    }

    /// The real library and folders. A locked folder refuses the attribute.
    private func withRealFolders(
        lock locked: (AppDirectories) -> URL, _ work: (DeviceBackupSetting, AppDirectories) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directories = AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
        let setting = DeviceBackupSetting(library: FileRecordingLibrary(directories: directories), directories: directories)
        let folder = locked(directories)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            chflags(folder.path, 0)
            try? FileManager.default.removeItem(at: root)
        }
        try await work(setting, directories)
    }

    private func isInBackups(_ folder: URL) throws -> Bool {
        try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true
    }

    @Test(arguments: [true, false])
    func aTemporaryFolderThatFailsDoesNotHideWhereTheRecordingsAre(included: Bool) async throws {
        try await withRealFolders(lock: \.captures) { (setting, directories) async throws in
            let script = SettingsScript { $0.includeRecordingsInDeviceBackup = !included }
            await setting.applyAtLaunch(!included)
            #expect(chflags(directories.captures.path, UInt32(UF_IMMUTABLE)) == 0)

            let choice = BackupChoiceModel(backup: setting, preferences: script.preferences)
            #expect(await choice.choose(included))
            #expect(choice.isIncluded == included)
            #expect(try isInBackups(directories.recordings) == included)
            #expect(choice.problem?.contains("Nothing changed") == false)
            // The next launch does not take the choice back.
            await setting.applyAtLaunch(script.preferences.includeRecordingsInDeviceBackup)
            #expect(try isInBackups(directories.recordings) == included)

            chflags(directories.captures.path, 0)
            #expect(await choice.choose(included))
            #expect(choice.problem == nil)
        }
    }

    @Test(arguments: [true, false])
    func aLibraryThatFailsKeepsTheOldChoiceOnScreenAndOnDisk(included: Bool) async throws {
        try await withRealFolders(lock: \.recentlyDeleted) { (setting, directories) async throws in
            let script = SettingsScript { $0.includeRecordingsInDeviceBackup = !included }
            await setting.applyAtLaunch(!included)
            #expect(chflags(directories.recentlyDeleted.path, UInt32(UF_IMMUTABLE)) == 0)

            let choice = BackupChoiceModel(backup: setting, preferences: script.preferences)
            #expect(await choice.choose(included) == false)
            #expect(choice.isIncluded == !included)
            #expect(try isInBackups(directories.recordings) == !included)
            #expect(choice.problem?.contains("Nothing changed") == true)
        }
    }
}

@Suite struct RealFolderTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directories: AppDirectories { AppDirectories(root: root, exports: root.appendingPathComponent("Exports")) }

    private func isExcluded(_ folder: URL) throws -> Bool? {
        // A new URL, because the values are cached in the old one.
        try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    }

    @Test func theChoiceMovesTheRecordingsAndNeverTheWorkingFolders() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let setting = DeviceBackupSetting(library: FileRecordingLibrary(directories: directories), directories: directories)
        await setting.applyAtLaunch(nil)
        #expect(try isExcluded(directories.captures) == true)
        #expect(try isExcluded(directories.transcriptionJobs) == true)
        #expect(try isExcluded(directories.workQueue) == true)
        #expect(try isExcluded(directories.importStaging) == true)
        for included in [false, true] {
            await setting.applyAtLaunch(included)
            #expect(try isExcluded(directories.recordings) == !included)
            #expect(try isExcluded(directories.captures) == true)
            #expect(try isExcluded(directories.transcriptionJobs) == true)
            #expect(try isExcluded(directories.workQueue) == true)
            #expect(try isExcluded(directories.importStaging) == true)
        }
    }

    /// A locked folder refuses the attribute that keeps it out of backups.
    @Test func aFolderThatCannotBeLeftOutIsReportedAndTheRestStillApplies() async throws {
        let shared = SharedFileFolder(root: root.appendingPathComponent("SharedFiles"))
        let waiting = shared.root.appendingPathComponent("waiting")
        defer {
            for folder in [directories.captures, waiting] { chflags(folder.path, 0) }
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: waiting, withIntermediateDirectories: true)
        let library = ScriptedBackup()
        let setting = DeviceBackupSetting(library: library, directories: directories, sharedFiles: shared)
        for locked in [directories.captures, waiting] {
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            for folder in [directories.captures, directories.transcriptionJobs, directories.workQueue, directories.importStaging, shared.root] {
                var url = URL(fileURLWithPath: folder.path)
                var values = URLResourceValues()
                values.isExcludedFromBackup = false
                try? url.setResourceValues(values)
            }
            #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
            await #expect(throws: TemporaryFilesNotExcluded.self) { try await setting.setIncludedInDeviceBackup(false) }
            #expect(try isExcluded(directories.transcriptionJobs) == true)
            #expect(try isExcluded(directories.workQueue) == true)
            #expect(try isExcluded(directories.importStaging) == true)
            #expect(try isExcluded(shared.root) == true)
            chflags(locked.path, 0)
        }
        #expect(await library.applied == [false, false])
    }

    @Test func storageIsMeasuredFromTheFolders() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = DeviceStorage(directories: directories, library: EmptyLibrary())
        #expect(await storage.usage().recordings == 0)
        try await storage.prepareExports()
        try FileManager.default.createDirectory(at: directories.recordings, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: directories.recordings.appendingPathComponent("meeting_1.opus"))
        let usage = await storage.usage()
        #expect(usage.recordings >= 100_000)
        #expect(usage.exports == 0)
    }

    @Test func recentlyDeletedIsItsOwnFigureAndCountedOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryDouble()
        await library.set(entries: [deletedSample("a", bytes: 70_000), deletedSample("b", bytes: 30_000)])
        let storage = DeviceStorage(directories: directories, library: library)
        let deleted = directories.root.appendingPathComponent("recently-deleted/entry", isDirectory: true)
        try FileManager.default.createDirectory(at: deleted, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: deleted.appendingPathComponent("meeting_1.opus"))
        let usage = await storage.usage()
        #expect(usage.recentlyDeleted == 100_000)
        #expect(usage.recordings == 0)
        #expect(usage.models == 0)

        await library.set(failure: .writeFailed("No access"))
        #expect(await storage.usage().recentlyDeleted == nil, "unknown is not nothing")
    }
}

@Suite @MainActor struct FirstLaunchTests {
    @Test func theStepsFollowEachOther() {
        let script = SettingsScript()
        var finished = 0
        let model = FirstLaunchModel(preferences: script.preferences) { finished += 1 }
        model.next()
        #expect(model.path == [.backup])
        model.next()
        #expect(model.path == [.backup, .languages])
        #expect(!script.preferences.firstLaunchDone)
        model.next()
        #expect(script.preferences.firstLaunchDone)
        model.finish()
        #expect(finished == 1)
    }

    @Test func theBackupQuestionIsAskedOnce() {
        let script = SettingsScript { $0.includeRecordingsInDeviceBackup = false }
        let model = FirstLaunchModel(preferences: script.preferences) {}
        model.next()
        #expect(model.path == [.languages])
    }

    @Test(arguments: [[], [.backup], [.backup, .languages]] as [[FirstLaunchModel.Step]])
    func everyStepCanBeSkippedWithoutADownloadOrAChoice(path: [FirstLaunchModel.Step]) async {
        let script = SettingsScript()
        let model = FirstLaunchModel(preferences: script.preferences, path: path) {}
        model.finish()
        #expect(script.preferences.firstLaunchDone)
        #expect(script.preferences.languages == LanguageSettings())
        #expect(script.preferences.includeRecordingsInDeviceBackup == nil)
        #expect(await script.models.installCalls == 0)
        #expect(await script.speech.installCalls.isEmpty)
        #expect(await script.backup.applied.isEmpty)
    }

    @Test func fromTheFirstDownloadOnEveryChangeIsKept() {
        let script = SettingsScript { $0.systemLanguages = ["de-DE"] }
        let model = FirstLaunchModel(preferences: script.preferences) {}
        model.propose(["fa"])
        model.draft.add("de")
        #expect(script.preferences.languages == LanguageSettings(), "nothing before a download or Done")
        model.keepLanguages()
        model.draft.remove("fa")
        #expect(script.preferences.languages.languages == ["de"])
        // The app was quit and opened again: still every change.
        let again = FirstLaunchModel(preferences: script.preferences) {}
        again.draft.add("fr")
        again.draft.remove("fr")
        again.draft.remove("de")
        #expect(script.preferences.languages.languages.isEmpty)
        again.draft.add("de")
        model.finish()
        // Edited in Settings since: a download that ends now changes only its own language.
        script.preferences.languages.add("tr")
        model.keepLanguages()
        model.use(.appleSpeech, for: "de")
        #expect(script.preferences.languages.languages == ["de", "tr"])
        #expect(script.preferences.languages.chosen == ["de": .appleSpeech])
    }

    @Test func aModelTakenBeforeAnythingIsKeptStaysInTheDraft() {
        let script = SettingsScript { $0.systemLanguages = ["de-DE"] }
        let model = FirstLaunchModel(preferences: script.preferences) {}
        model.draft.add("de")
        model.use(.appleSpeech, for: "de")
        #expect(model.draft.chosen == ["de": .appleSpeech])
        #expect(script.preferences.languages == LanguageSettings())
    }

    @Test func whatIsAddedBeforeTheProposalIsNotReplaced() {
        let script = SettingsScript()
        let model = FirstLaunchModel(preferences: script.preferences) {}
        model.draft.add("fa")
        model.propose(["de"])
        #expect(model.draft.languages == ["fa"])
        let changed = FirstLaunchModel(preferences: script.preferences) {}
        changed.draft.add("de")
        changed.draft.remove("de")
        changed.propose(["de"])
        #expect(changed.draft.languages.isEmpty, "taken away stays away")
        let early = FirstLaunchModel(preferences: script.preferences) {}
        early.draft.add("tr")
        early.keepLanguages()
        #expect(script.preferences.languages.languages == ["tr"], "Done before the system has answered")
    }
}

@Suite @MainActor struct AppLockTests {
    @MainActor final class Clock { var now = ContinuousClock.now }
    private final class Window {}

    private let clock = Clock()
    private let window = Window()
    private var id: ObjectIdentifier { ObjectIdentifier(window) }

    private func make(_ authenticator: ScriptedAuthenticator, enabled: Bool) -> (AppLockController, AppPreferences) {
        let script = SettingsScript { $0.appLockEnabled = enabled }
        let clock = clock
        return (AppLockController(
            preferences: script.preferences, authenticator: authenticator, gracePeriod: .seconds(15), now: { clock.now }
        ), script.preferences)
    }

    @Test func turningItOnNeedsASuccess() async {
        let authenticator = ScriptedAuthenticator(answers: [.cancelled, .failed, .success])
        let (lock, preferences) = make(authenticator, enabled: false)
        #expect(await lock.enable() == false)
        #expect(lock.message == nil)
        #expect(await lock.enable() == false)
        #expect(lock.message != nil)
        #expect(!preferences.appLockEnabled)
        #expect(await lock.enable())
        #expect(preferences.appLockEnabled)
        #expect(!lock.isLocked)
    }

    @Test func thePasscodeIsTheFallback() async {
        let biometric = ScriptedAuthenticator(answers: [.unavailable, .success])
        #expect(await make(biometric, enabled: false).0.enable())
        #expect(biometric.asked == [.biometrics, .biometricsOrPasscode])

        let passcode = ScriptedAuthenticator(.passcodeOnly, answers: [.success])
        #expect(await make(passcode, enabled: false).0.enable())
        #expect(passcode.asked == [.biometricsOrPasscode])

        let none = ScriptedAuthenticator(.none, answers: [.success])
        let (lock, _) = make(none, enabled: false)
        #expect(await lock.enable() == false)
        #expect(none.asked.isEmpty)
        #expect(lock.message?.contains("No device passcode") == true)
    }

    @Test func aLaunchStartsLockedOnlyWhenEnabled() {
        #expect(make(ScriptedAuthenticator(), enabled: true).0.isLocked)
        #expect(!make(ScriptedAuthenticator(), enabled: false).0.isLocked)
    }

    @Test func leavingLocksAfterTheGracePeriod() async {
        let (lock, _) = make(ScriptedAuthenticator(answers: [.success, .success]), enabled: true)
        lock.windowEntered(id)
        await lock.unlock()
        #expect(!lock.isLocked)

        lock.windowLeft(id)
        clock.now += .seconds(14)
        lock.windowEntered(id)
        #expect(!lock.isLocked)

        #expect(!lock.isClosed)
        lock.windowLeft(id)
        #expect(lock.isClosed, "away, and nobody has checked yet")
        clock.now += .seconds(15)
        lock.windowEntered(id)
        #expect(lock.isLocked && lock.isClosed)
    }

    @Test func nothingLocksWhenItIsOff() {
        let (lock, _) = make(ScriptedAuthenticator(), enabled: false)
        lock.windowEntered(id)
        lock.windowLeft(id)
        #expect(!lock.isClosed)
        clock.now += .seconds(3600)
        lock.windowEntered(id)
        #expect(!lock.isLocked)
    }

    @Test func anotherWindowOnScreenKeepsItOpen() async {
        let (lock, _) = make(ScriptedAuthenticator(answers: [.success]), enabled: true)
        let second = Window()
        lock.windowEntered(id)
        lock.windowEntered(ObjectIdentifier(second))
        await lock.unlock()
        lock.windowLeft(id)
        clock.now += .seconds(3600)
        lock.windowEntered(id)
        #expect(!lock.isLocked)
    }

    /// The prompt itself makes the window inactive and active again.
    @Test func aCancelledPromptDoesNotComeBackByItself() async {
        let authenticator = ScriptedAuthenticator()
        let (lock, _) = make(authenticator, enabled: true)
        lock.windowEntered(id)
        await lock.promptOnce()
        await lock.promptOnce()
        #expect(authenticator.asked.count == 1)
        #expect(lock.isLocked)
        lock.windowLeft(id)
        lock.windowEntered(id)
        await lock.promptOnce()
        #expect(authenticator.asked.count == 2)
    }

    @Test func aLockedAppCannotTurnTheLockOff() {
        let (lock, preferences) = make(ScriptedAuthenticator(), enabled: true)
        lock.disable()
        #expect(preferences.appLockEnabled)
    }

    @Test func aRecordingStaysVisibleWhileLocked() {
        let (lock, _) = make(ScriptedAuthenticator(), enabled: true)
        lock.recorderStatus = RecorderStatus(phase: .recording, capturedDuration: 754, audioArriving: true)
        #expect(lock.isLocked)
        let shown = CoverRecordingStatus(lock.recorderStatus)
        #expect(shown?.text == "Recording in progress")
        #expect(shown?.elapsed == 754)
    }

    private func commands(_ recorder: SystemRecorderDouble) -> RecordingCommands {
        RecordingCommands(AppRecordingActions(
            recorder: recorder, requests: RecordingStartRequests(), queueTranscription: { _ in }
        ))
    }

    @Test func stopWorksOnTheCoverAndTheAppStaysLocked() async {
        let authenticator = ScriptedAuthenticator()
        let (lock, _) = make(authenticator, enabled: true)
        let recorder = SystemRecorderDouble()
        let status = RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true)
        await recorder.send(status)
        lock.recorderStatus = status
        await lock.stopRecording(with: commands(recorder))
        #expect(await recorder.calls == ["stop"])
        #expect(lock.stopResult == .init(text: "Recording saved, 1 minute, 5 seconds.", isSaved: true))
        #expect(lock.isLocked)
        #expect(authenticator.asked.isEmpty)
    }

    @Test func aFailedStopOnTheCoverIsNotCalledSaved() async {
        let (lock, _) = make(ScriptedAuthenticator(), enabled: true)
        let recorder = SystemRecorderDouble()
        await recorder.set(stop: .failure(.saveFailed("disk")))
        let status = RecorderStatus(phase: .paused, sessionID: CaptureSessionID())
        await recorder.send(status)
        lock.recorderStatus = status
        await lock.stopRecording(with: commands(recorder))
        #expect(lock.stopResult?.isSaved == false)
        #expect(lock.stopResult?.text.contains("could not be saved") == true)
        #expect(lock.stopResult?.text.contains("disk") == false)
    }

    @Test(arguments: [RecorderPhase.idle, .starting, .recording, .paused, .interrupted, .stopping, .cancelling])
    func theCoverHasStopOnlyForAnOpenRecording(_ phase: RecorderPhase) {
        let shown = CoverRecordingStatus(RecorderStatus(phase: phase, audioArriving: true))
        #expect((shown?.canStop ?? false) == [.recording, .paused, .interrupted].contains(phase))
    }

    @Test func lockingNeverTouchesTheRecorder() async {
        let (lock, _) = make(ScriptedAuthenticator(answers: [.success]), enabled: true)
        let recorder = SystemRecorderDouble()
        lock.windowEntered(id)
        await lock.unlock()
        await recorder.send(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true))
        lock.recorderStatus = await recorder.status()
        lock.windowLeft(id)
        clock.now += .seconds(60)
        lock.windowEntered(id)
        #expect(lock.isLocked)
        #expect(await recorder.calls.isEmpty)
        #expect(await recorder.status().phase == .recording)
    }

    @Test(arguments: [
        (LAError.Code.userCancel, AuthenticationOutcome.cancelled), (.appCancel, .cancelled), (.systemCancel, .cancelled),
        (.userFallback, .unavailable), (.biometryNotAvailable, .unavailable), (.biometryNotEnrolled, .unavailable),
        (.biometryLockout, .unavailable), (.passcodeNotSet, .unavailable),
        (.authenticationFailed, .failed), (.invalidContext, .failed), (.notInteractive, .failed),
    ])
    func theSystemsAnswersAreRead(_ code: LAError.Code, _ outcome: AuthenticationOutcome) {
        #expect(DeviceOwnerAuthenticator.outcome(for: code) == outcome)
    }

    @Test func theCoverIsHonestAboutEveryPhase() {
        func shown(_ phase: RecorderPhase, arriving: Bool = true, _ warnings: Set<RecorderWarning> = []) -> CoverRecordingStatus? {
            CoverRecordingStatus(RecorderStatus(phase: phase, audioArriving: arriving, warnings: warnings))
        }
        #expect(CoverRecordingStatus(nil) == nil)
        #expect(shown(.idle) == nil)
        #expect(shown(.recording, arriving: false)?.tone == .warning)
        #expect(shown(.recording, [.noAudioArriving])?.tone == .warning)
        #expect(shown(.paused)?.text == "Recording paused")
        #expect(shown(.interrupted)?.text == "Recording interrupted")
        #expect(shown(.stopping)?.text == "Saving the recording")
    }
}
