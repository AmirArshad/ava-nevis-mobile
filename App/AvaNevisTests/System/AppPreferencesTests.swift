import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct AppPreferencesTests {
    private func withDefaults(_ body: (UserDefaults, String) throws -> Void) rethrows {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    @Test func nothingIsChosenBeforeTheUserChooses() {
        withDefaults { defaults, _ in
            let fresh = AppPreferences(defaults: defaults)
            #expect(!fresh.firstLaunchDone && !fresh.recordingReminderSeen && !fresh.recordAudioOnly)
            #expect(!fresh.appLockEnabled && !fresh.allowCellularModelDownloads)
            #expect(fresh.includeRecordingsInDeviceBackup == nil)
            #expect(fresh.languages == LanguageSettings())
            #expect(fresh.transcriptionRequest == nil)
        }
    }

    @Test func everyChoiceSurvivesARelaunch() {
        withDefaults { defaults, _ in
            let first = AppPreferences(defaults: defaults)
            first.firstLaunchDone = true
            first.includeRecordingsInDeviceBackup = false
            first.recordingReminderSeen = true
            first.languages.add("fa")
            first.languages.setPreferred(.appleSpeech)
            first.recordAudioOnly = true
            first.appLockEnabled = true
            first.allowCellularModelDownloads = true
            first.lateTags = ["session": "call", "other": ""]

            let second = AppPreferences(defaults: defaults)
            #expect(second.firstLaunchDone && second.recordingReminderSeen && second.recordAudioOnly)
            #expect(second.appLockEnabled && second.allowCellularModelDownloads)
            #expect(second.includeRecordingsInDeviceBackup == false)
            #expect(second.lateTags == ["session": "call", "other": ""])
            #expect(second.languages.languages == ["fa"] && second.languages.usual == "fa")
            #expect(second.languages.preferred == .appleSpeech)

            second.includeRecordingsInDeviceBackup = nil
            second.languages.remove("fa")
            let third = AppPreferences(defaults: defaults)
            #expect(third.includeRecordingsInDeviceBackup == nil)
            #expect(third.languages.languages.isEmpty && third.languages.usual == nil)
        }
    }

    @Test func theEngineAndLanguageOfAnEarlierVersionGoOnAsTheyWere() {
        withDefaults { defaults, _ in
            defaults.set("parakeet-v3", forKey: "transcriptionEngine")
            defaults.set("fa", forKey: "transcriptionLanguage")
            defaults.set(true, forKey: "firstLaunchDone")
            let first = AppPreferences(defaults: defaults)
            #expect(first.languages.languages == ["fa"])
            #expect(first.transcriptionRequest == TranscriptionRequest(engine: .parakeetV3, language: "fa"))
            #expect(AppPreferences(defaults: defaults).languages == first.languages)
        }
    }

    @Test func theSpeakerSwitchIsOnUntilSwitchedOffAndStaysOff() {
        withDefaults { defaults, _ in
            let first = AppPreferences(defaults: defaults)
            #expect(first.findsSpeakersAutomatically)
            first.findsSpeakersAutomatically = false
            #expect(!AppPreferences(defaults: defaults).findsSpeakersAutomatically)
        }
    }

    @Test func theServiceHearsOfTheSpeakerSwitch() async {
        actor Service: SpeakerService {
            private(set) var heard: [Bool] = []
            func setAutomatic(_ isOn: Bool) { heard.append(isOn) }
            func setModel(_ model: ModelID) {}
            func availability() -> SpeakerAvailability { .ready }
            func start(_ id: RecordingID, _ request: SpeakerRequest) {}
            func transcriptWasSaved(for id: RecordingID) {}
            func cancel(_ id: RecordingID) {}
            func setAppActive(_ active: Bool) {}
            func setRecording(_ isRecording: Bool) {}
            func jobState(for id: RecordingID) -> SpeakerJobState? { nil }
            func jobUpdates() -> AsyncStream<SpeakerJobUpdate> { AsyncStream { $0.finish() } }
        }
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults)
        preferences.findsSpeakersAutomatically = false
        let service = Service()
        let following = Task { await preferences.followSpeakerSwitch(service) }
        defer { following.cancel() }
        #expect(await eventually { await service.heard == [false] })
        preferences.findsSpeakersAutomatically = true
        #expect(await eventually { await service.heard == [false, true] })
    }

    /// An empty answer can be a passing failure, and would send English and Japanese elsewhere.
    @Test func theLastKnownLanguagesOfTheSystemStay() async {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func apple(_ languages: [String]) -> EngineDescriptor {
            EngineDescriptor(id: .appleSpeech, name: "Apple Speech", summary: "", languages: languages, requiredModel: nil)
        }
        let queue = TranscriptionDouble()
        let preferences = AppPreferences(defaults: defaults)
        preferences.languages.add("ja")
        #expect(preferences.systemLanguages == nil)
        await queue.set(engines: [(apple([]), .needsSetup)])
        await preferences.readSystemLanguages(queue)
        #expect(preferences.systemLanguages == nil && !preferences.table.isUnsupported("ja"))

        await queue.set(engines: [(apple(["ja-JP"]), .needsSetup)])
        await preferences.readSystemLanguages(queue)
        #expect(preferences.transcriptionRequest == TranscriptionRequest(engine: .appleSpeech, language: "ja"))
        await queue.set(engines: [(apple([]), .needsSetup)])
        await preferences.readSystemLanguages(queue)
        #expect(preferences.systemLanguages == ["ja-JP"])
        #expect(AppPreferences(defaults: defaults).systemLanguages == ["ja-JP"])

        await queue.set(engines: [(apple([]), .unsupportedDevice(reason: "Too old."))])
        await preferences.readSystemLanguages(queue)
        #expect(preferences.systemLanguages == [] && preferences.table.isUnsupported("ja"))
    }

    @Test func recordingsThatWaitAreLookedAtAgainWhenLanguagesChange() async {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults)
        let queue = TranscriptionDouble()
        let following = Task { await preferences.followLanguages(queue) }
        defer { following.cancel() }
        #expect(await eventually { await queue.resumes == 1 })
        preferences.systemLanguages = ["ja-JP"]
        #expect(await eventually { await queue.resumes == 2 })
        preferences.languages.add("ja")
        #expect(await eventually { await queue.resumes == 3 })
    }

    /// Another key after an update would turn the lock off without a word.
    @Test func theStoredNamesStayTheSame() {
        withDefaults { defaults, suite in
            defaults.set(true, forKey: "appLockEnabled")
            defaults.set(true, forKey: "firstLaunchDone")
            defaults.set(false, forKey: "includeRecordingsInDeviceBackup")
            let read = AppPreferences(defaults: defaults)
            #expect(read.appLockEnabled && read.firstLaunchDone)
            #expect(read.includeRecordingsInDeviceBackup == false)
        }
    }
}
