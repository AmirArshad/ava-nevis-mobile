import AVCore
import AVLibrary
import Foundation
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
        try await setting.applyAtLaunch(nil)
        #expect(try isExcluded(directories.captures) == true)
        #expect(try isExcluded(directories.transcriptionJobs) == true)
        for included in [false, true] {
            try await setting.applyAtLaunch(included)
            #expect(try isExcluded(directories.recordings) == !included)
            #expect(try isExcluded(directories.captures) == true)
            #expect(try isExcluded(directories.transcriptionJobs) == true)
        }
    }

    @Test func storageIsMeasuredFromTheFolders() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = DeviceStorage(directories: directories)
        #expect(await storage.usage().recordings == 0)
        try await storage.prepareExports()
        try FileManager.default.createDirectory(at: directories.recordings, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: directories.recordings.appendingPathComponent("meeting_1.opus"))
        let usage = await storage.usage()
        #expect(usage.recordings >= 100_000)
        #expect(usage.exports == 0)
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
        #expect(model.path == [.backup, .transcription])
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
        #expect(model.path == [.transcription])
    }

    @Test(arguments: [[], [.backup], [.backup, .transcription]] as [[FirstLaunchModel.Step]])
    func everyStepCanBeSkippedWithoutADownloadOrAChoice(path: [FirstLaunchModel.Step]) async {
        let script = SettingsScript()
        let model = FirstLaunchModel(preferences: script.preferences, path: path) {}
        model.finish()
        #expect(script.preferences.firstLaunchDone)
        #expect(script.preferences.transcriptionEngine == nil)
        #expect(script.preferences.includeRecordingsInDeviceBackup == nil)
        #expect(await script.models.installCalls == 0)
        #expect(await script.speech.installCalls.isEmpty)
        #expect(await script.backup.applied.isEmpty)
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
        #expect(lock.message?.contains("no passcode") == true)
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

        lock.windowLeft(id)
        clock.now += .seconds(15)
        lock.windowEntered(id)
        #expect(lock.isLocked)
    }

    @Test func nothingLocksWhenItIsOff() {
        let (lock, _) = make(ScriptedAuthenticator(), enabled: false)
        lock.windowEntered(id)
        lock.windowLeft(id)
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
