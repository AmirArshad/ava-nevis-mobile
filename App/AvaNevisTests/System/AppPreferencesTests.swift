import AVCore
import AVModels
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
            #expect(fresh.speakerModel == nil && !fresh.hasEarlierSpeakerDefault)
            #expect(!fresh.speakerOfferDismissed && !fresh.summaryOfferDismissed)
        }
    }

    @Test func whoFinishedTheEarlierFirstLaunchIsAskedNothingAgain() {
        withDefaults { defaults, _ in
            defaults.set(true, forKey: "firstLaunchDone")
            let updated = AppPreferences(defaults: defaults)
            #expect(updated.firstLaunchDone && updated.backupQuestionSettled)
            #expect(updated.includeRecordingsInDeviceBackup == nil)
        }
    }

    @Test func anEarlierFirstLaunchLeftHalfwayKeepsItsAnswers() {
        withDefaults { defaults, _ in
            var languages = LanguageSettings()
            languages.add("fa")
            defaults.set(try? JSONEncoder().encode(languages), forKey: "languageSettings")
            defaults.set(false, forKey: "includeRecordingsInDeviceBackup")
            let updated = AppPreferences(defaults: defaults)
            #expect(!updated.firstLaunchDone && updated.setupStep == nil)
            #expect(updated.languages.usual == "fa" && updated.backupQuestionSettled)
        }
    }

    @Test func aNewPersonIsStillAskedAboutBackupsAfterTheSetup() {
        withDefaults { defaults, _ in
            let first = AppPreferences(defaults: defaults)
            #expect(!first.backupQuestionSettled)
            first.setupStep = .tryOut
            first.tryOutRecording = RecordingID("r1")
            first.firstLaunchDone = true
            let second = AppPreferences(defaults: defaults)
            #expect(!second.backupQuestionSettled)
            #expect(second.setupStep == .tryOut && second.tryOutRecording == RecordingID("r1"))
        }
    }

    @Test func everyChoiceSurvivesARelaunch() {
        withDefaults { defaults, _ in
            let first = AppPreferences(defaults: defaults)
            first.firstLaunchDone = true
            first.includeRecordingsInDeviceBackup = false
            first.recordingReminderSeen = true
            first.languages.add("fa")
            first.languages.add("de")
            first.languages.choose(.appleSpeech, for: "de", table: EngineTable(apple: ["de-DE"]))
            first.speakerModel = ModelCatalogue.speakersNemotron
            first.recordAudioOnly = true
            first.appLockEnabled = true
            first.allowCellularModelDownloads = true
            first.speakerOfferDismissed = true
            first.summaryOfferDismissed = true
            first.lateTags = ["session": "call", "other": ""]

            let second = AppPreferences(defaults: defaults)
            #expect(second.firstLaunchDone && second.recordingReminderSeen && second.recordAudioOnly)
            #expect(second.appLockEnabled && second.allowCellularModelDownloads)
            #expect(second.speakerOfferDismissed && second.summaryOfferDismissed)
            #expect(second.includeRecordingsInDeviceBackup == false)
            #expect(second.lateTags == ["session": "call", "other": ""])
            #expect(second.languages.languages == ["fa", "de"] && second.languages.usual == "fa")
            #expect(second.languages.chosen == ["de": .appleSpeech])
            #expect(second.speakerModel == ModelCatalogue.speakersNemotron)

            second.includeRecordingsInDeviceBackup = nil
            second.languages.remove("fa")
            second.languages.remove("de")
            second.speakerModel = nil
            let third = AppPreferences(defaults: defaults)
            #expect(third.includeRecordingsInDeviceBackup == nil)
            #expect(third.languages.languages.isEmpty && third.languages.usual == nil)
            #expect(third.speakerModel == nil && !third.hasEarlierSpeakerDefault)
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

    /// Exactly what build 5 stored.
    @Test func thePreferredEngineOfBuild5GoesOnForItsLanguages() {
        withDefaults { defaults, _ in
            defaults.set(true, forKey: "firstLaunchDone")
            defaults.set(["de-DE", "ja-JP"], forKey: "systemSpeechLanguages")
            defaults.set(Data(#"{"languages":["de","fa"],"preferred":"apple-speech","usual":"de"}"#.utf8), forKey: "languageSettings")
            let read = AppPreferences(defaults: defaults)
            #expect(read.transcriptionRequest == TranscriptionRequest(engine: .appleSpeech, language: "de"))
            #expect(read.request(for: .language("fa")) == TranscriptionRequest(engine: .tinyASR, language: "fa"))
        }
    }

    /// In build 5 nobody had to choose Community-1, so nothing was stored about it.
    @Test(arguments: [
        (nil, ModelSetupState.ready, ModelCatalogue.speakers), (nil, .updateRequired, ModelCatalogue.speakers), (nil, .notInstalled, nil),
        (ModelCatalogue.speakers, .ready, ModelCatalogue.speakers), (ModelCatalogue.speakers, .notInstalled, nil),
        (ModelCatalogue.speakersNemotron, .ready, ModelCatalogue.speakersNemotron),
    ] as [(ModelID?, ModelSetupState, ModelID?)])
    func theSpeakerModelOfBuild5Stays(stored: ModelID?, state: ModelSetupState, expected: ModelID?) async {
        let suite = "PreferencesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "firstLaunchDone")
        defaults.set(stored?.rawValue, forKey: "speakerModel")
        let store = ScriptedModelStore(separate: [ModelCatalogue.speakers: .waiting(.waitingForWiFi), ModelCatalogue.speakersNemotron: .ready])
        await ModelChoices.adopt(AppPreferences(defaults: defaults), models: store)
        // Nothing is settled while the files are on their way.
        #expect(AppPreferences(defaults: defaults).speakerModel == stored)
        await store.set(state, of: ModelCatalogue.speakers)
        await ModelChoices.adopt(AppPreferences(defaults: defaults), models: store)
        #expect(AppPreferences(defaults: defaults).speakerModel == expected)
        // Installed later without having been chosen: nobody's choice.
        await store.set(.ready, of: ModelCatalogue.speakers)
        let next = AppPreferences(defaults: defaults)
        await ModelChoices.adopt(next, models: store)
        #expect(next.speakerModel == expected)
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
            func setModel(_ model: ModelID?) {}
            func availability() -> SpeakerAvailability { .ready }
            func start(_ id: RecordingID, _ request: SpeakerRequest) {}
            func cancel(_ id: RecordingID) {}
            func dropAfterSetup(of models: [ModelID]) async {}
            func jobState(for id: RecordingID) -> SpeakerJobState? { nil }
            func jobStates() -> [RecordingID: SpeakerJobState] { [:] }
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

    @Test func aRequestIsNamedAfterItsLanguageOrTheUsualOne() {
        withDefaults { defaults, _ in
            let preferences = AppPreferences(defaults: defaults)
            #expect(preferences.namedLanguage(of: nil) == nil)
            var languages = LanguageSettings()
            languages.add("en-GB")
            preferences.languages = languages
            let request = preferences.request(for: nil)
            #expect(request?.engine == .parakeetV3 && request?.language == nil, "Parakeet hears it by itself")
            #expect(preferences.namedLanguage(of: request) == "en-GB")
            #expect(preferences.namedLanguage(of: TranscriptionRequest(engine: .unassigned, language: "ja")) == "ja")
        }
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
