import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite @MainActor struct SetupFlowTests {
    private final class Count { var value = 0 }

    @Test func theFirstLaunchPagesFollowThreeStepsAndTheLastOneFinishes() {
        let script = SettingsScript()
        let finished = Count()
        let flow = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        var seen: [SetupStep] = []
        var numbers: [Int?] = []
        while !script.preferences.firstLaunchDone {
            seen.append(flow.step)
            numbers.append(flow.step.firstLaunchNumber)
            flow.next(from: flow.step)
        }
        #expect(seen == [.language, .speech, .tryOut])
        #expect(seen == SetupStep.firstLaunchSteps)
        #expect(numbers == [1, 2, 3])
        #expect(finished.value == 1 && script.preferences.setupStep == nil)
        #expect(!script.preferences.setupRecordWithoutTranscription)
        flow.finish()
        #expect(finished.value == 1)
    }

    @Test func optionalStepsHaveNoFirstLaunchNumberOrNext() {
        #expect(SetupStep.speakers.firstLaunchNumber == nil && SetupStep.speakers.nextFirstLaunch == nil)
        #expect(SetupStep.summaries.firstLaunchNumber == nil && SetupStep.summaries.nextFirstLaunch == nil)
    }

    @Test func aRelaunchGoesOnWhereItWasLeftWithTheEarlierPagesBehind() {
        let script = SettingsScript()
        let flow = SetupFlow(preferences: script.preferences) {}
        flow.next(from: .language)
        flow.next(from: .speech)
        let again = SetupFlow(preferences: script.preferences) {}
        #expect(again.step == .tryOut && again.path == [.speech, .tryOut])
        again.path.removeLast()
        #expect(script.preferences.setupStep == .speech, "Back is kept too")
        again.path.removeLast()
        #expect(again.step == .language && SetupFlow(preferences: script.preferences) {}.path.isEmpty)
    }

    @Test func legacySpeakersStepRestoresTryOut() {
        let script = SettingsScript { $0.setupStep = .speakers }
        let finished = Count()
        let flow = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        #expect(flow.step == .tryOut && flow.path == [.speech, .tryOut])
        flow.migrateIfNeeded(hasOpenRecording: false)
        #expect(!script.preferences.firstLaunchDone && finished.value == 0)
        #expect(script.preferences.setupStep == .tryOut)
    }

    @Test func legacySummariesStepFinishesWhenNoRecordingIsOpen() {
        let script = SettingsScript { $0.setupStep = .summaries }
        let finished = Count()
        let flow = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        // Migration must not mutate preferences during init, and gates UI until recorder status is checked.
        #expect(flow.awaitsLegacyMigration)
        #expect(!script.preferences.firstLaunchDone && script.preferences.setupStep == .summaries)
        flow.migrateIfNeeded(hasOpenRecording: false)
        #expect(!flow.awaitsLegacyMigration)
        #expect(script.preferences.firstLaunchDone && script.preferences.setupStep == nil)
        #expect(finished.value == 1)
    }

    @Test func legacySummariesStepWithOpenRecordingRestoresTryOut() {
        let script = SettingsScript { $0.setupStep = .summaries }
        let finished = Count()
        let flow = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        #expect(flow.awaitsLegacyMigration)
        flow.migrateIfNeeded(hasOpenRecording: true)
        #expect(!flow.awaitsLegacyMigration)
        #expect(!script.preferences.firstLaunchDone && finished.value == 0)
        #expect(flow.step == .tryOut && flow.path == [.speech, .tryOut])
        #expect(script.preferences.setupStep == .tryOut)
    }

    @Test func completedOnboardingNeverReopensForLegacyStep() {
        let script = SettingsScript {
            $0.firstLaunchDone = true
            $0.setupStep = .summaries
        }
        let finished = Count()
        let flow = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        flow.migrateIfNeeded(hasOpenRecording: false)
        #expect(script.preferences.firstLaunchDone && finished.value == 0)
    }

    @Test func recordWithoutTranscriptionPersistsDuringOnboardingAndClearsOnFinish() {
        let script = SettingsScript()
        let flow = SetupFlow(preferences: script.preferences) {}
        flow.next(from: .language)
        flow.next(from: .speech, withoutTranscription: true)
        #expect(!script.preferences.recordAudioOnly, "never changes global setting")
        #expect(script.preferences.setupRecordWithoutTranscription)
        let restored = SetupFlow(preferences: script.preferences) {}
        #expect(restored.step == .tryOut && restored.recordWithoutTranscription)
        restored.finish()
        #expect(!script.preferences.setupRecordWithoutTranscription)
    }

    /// A delayed download callback from Screen 2 must not undo "Record without transcription"
    /// after the user already moved on, and going Back lets the user change their mind.
    @Test func delayedConsentDoesNotUndoRecordWithoutTranscriptionAndBackAllowsChange() {
        let script = SettingsScript()
        let flow = SetupFlow(preferences: script.preferences) {}
        flow.next(from: .language)
        flow.next(from: .speech, withoutTranscription: true)
        #expect(flow.step == .tryOut && flow.recordWithoutTranscription)
        // Late download consent callback or repeated tap from .speech is ignored.
        flow.next(from: .speech, withoutTranscription: false)
        flow.next(from: .speech, withoutTranscription: false)
        #expect(flow.step == .tryOut && flow.recordWithoutTranscription)
        // Going back to .speech and choosing transcription clears the override.
        flow.path.removeLast()
        #expect(flow.step == .speech)
        flow.next(from: .speech, withoutTranscription: false)
        #expect(flow.step == .tryOut && !flow.recordWithoutTranscription)
    }

    /// The checks of a download end after the person has gone on, or the button is tapped twice.
    @Test func aLateAnswerSkipsNoPage() {
        let script = SettingsScript()
        let flow = SetupFlow(preferences: script.preferences) {}
        flow.next(from: .language)
        flow.next(from: .speech)
        flow.next(from: .speech)
        flow.next(from: .language)
        #expect(flow.step == .tryOut)
    }

    @Test(arguments: SetupStep.firstLaunchSteps)
    func skippingEverythingFromAnyPageChangesAndDownloadsNothing(step: SetupStep) async {
        let script = SettingsScript { $0.setupStep = step }
        let flow = SetupFlow(preferences: script.preferences) {}
        #expect(flow.step == step)
        flow.pickedLanguage = "fa"
        flow.finish()
        #expect(script.preferences.firstLaunchDone && script.preferences.languages == LanguageSettings())
        #expect(!script.preferences.backupQuestionSettled, "Library still asks")
        #expect(script.preferences.includeRecordingsInDeviceBackup == nil && script.preferences.speakerModel == nil)
        #expect(await script.models.installCalls == 0)
        #expect(await script.speech.installCalls.isEmpty)
    }

    @Test func goingThroughEveryPageDownloadsNothingByItself() async {
        let script = SettingsScript { $0.systemLanguages = ScriptedSpeech.languages }
        let flow = SetupFlow(preferences: script.preferences) {}
        SetupLanguages.save("en-GB", in: script.preferences)
        while !script.preferences.firstLaunchDone { flow.next(from: flow.step) }
        #expect(await script.models.installCalls == 0)
        #expect(await script.speech.installCalls.isEmpty)
    }

    @Test func anOpenRecordingIsShownFromEveryPage() {
        for step in SetupStep.allCases {
            let script = SettingsScript { $0.setupStep = step }
            let flow = SetupFlow(preferences: script.preferences) {}
            flow.showRecording()
            #expect(flow.step == .tryOut && flow.path == [.speech, .tryOut])
        }
    }

    @Test func finishWithDestinationPassesDestinationOnceAndIsIdempotent() {
        let script = SettingsScript { $0.setupStep = .tryOut }
        var received: [SetupDestination?] = []
        let flow = SetupFlow(preferences: script.preferences) { destination in received.append(destination) }
        let target = SetupDestination.library(HistorySelection(RecordingID("r1"), at: 4.5))
        flow.finish(opening: target)
        flow.finish(opening: .importTab)
        flow.finish(opening: nil)
        flow.finish(opening: .library(HistorySelection(RecordingID("r2"))))
        #expect(received == [target])
        #expect(script.preferences.firstLaunchDone && script.preferences.setupStep == nil)
        #expect(!script.preferences.setupRecordWithoutTranscription)
    }

    @Test func finishWithImportTabClearsOverrideAndIsIdempotent() {
        let script = SettingsScript {
            $0.setupStep = .tryOut
            $0.setupRecordWithoutTranscription = true
        }
        var received: [SetupDestination?] = []
        let flow = SetupFlow(preferences: script.preferences) { destination in received.append(destination) }
        flow.finish(opening: .importTab)
        flow.finish(opening: nil)
        flow.finish(opening: .library(HistorySelection(RecordingID("r1"))))
        #expect(received == [.importTab])
        #expect(script.preferences.firstLaunchDone && script.preferences.setupStep == nil)
        #expect(!script.preferences.setupRecordWithoutTranscription)
    }

    @Test func finishWithoutDestinationPassesNilForDoneAndSkip() {
        let script = SettingsScript { $0.setupStep = .tryOut }
        var received: [SetupDestination?] = []
        let flow = SetupFlow(preferences: script.preferences) { destination in received.append(destination) }
        flow.finish()
        #expect(received.count == 1 && received[0] == nil)
    }

    @Test func setupFinishRouteHandlesLibraryImportRecordExternalStartAndArrivals() {
        let selection = HistorySelection(RecordingID("r1"), at: 2)
        #expect(
            SetupFinishRoute.resolve(destination: .library(selection), hasExternalStart: false)
                == SetupFinishRoute(action: .openLibrary(selection), shouldActOnArrivals: false, shouldClearTabSwitch: true)
        )
        #expect(
            SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: false)
                == SetupFinishRoute(action: .openImport, shouldActOnArrivals: false, shouldClearTabSwitch: true)
        )
        #expect(
            SetupFinishRoute.resolve(destination: nil, hasExternalStart: false)
                == SetupFinishRoute(action: .showRecord, shouldActOnArrivals: true, shouldClearTabSwitch: false)
        )
        #expect(
            SetupFinishRoute.resolve(destination: .library(selection), hasExternalStart: true)
                == SetupFinishRoute(action: .keepExternalStart, shouldActOnArrivals: false, shouldClearTabSwitch: true)
        )
        #expect(
            SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: true)
                == SetupFinishRoute(action: .keepExternalStart, shouldActOnArrivals: false, shouldClearTabSwitch: true)
        )
        #expect(
            SetupFinishRoute.resolve(destination: nil, hasExternalStart: true)
                == SetupFinishRoute(action: .keepExternalStart, shouldActOnArrivals: false, shouldClearTabSwitch: true)
        )
    }

    @Test func externalStartCoversWaitingTakenRequestAndActiveRecordingOnly() {
        let selection = HistorySelection(RecordingID("r1"), at: 2)
        // Waiting Shortcut request.
        let requests = RecordingStartRequests()
        _ = requests.submit(audioOnly: nil)
        #expect(requests.ready != nil && requests.isUnderWay)
        let waitingStart = SetupFinishRoute.hasExternalStart(requestIsUnderWay: requests.isUnderWay, recordControls: .start)
        #expect(waitingStart)
        #expect(SetupFinishRoute.resolve(destination: .library(selection), hasExternalStart: waitingStart).action == .keepExternalStart)
        #expect(SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: waitingStart).action == .keepExternalStart)

        // Taken Shortcut request (ready is nil, isUnderWay stays true until Record finishes).
        let taken = requests.take()
        #expect(taken != nil && requests.ready == nil && requests.isUnderWay)
        let takenStart = SetupFinishRoute.hasExternalStart(requestIsUnderWay: requests.isUnderWay, recordControls: .start)
        #expect(takenStart)
        #expect(SetupFinishRoute.resolve(destination: .library(selection), hasExternalStart: takenStart).action == .keepExternalStart)
        #expect(SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: takenStart).action == .keepExternalStart)
        requests.finish(taken!, accepted: true)
        #expect(!requests.isUnderWay)

        // Active recording on setupRecord overrides Library and Import even without a Shortcut request.
        for active: RecordDisplay.Controls in [.starting, .session, .finishing] {
            let activeStart = SetupFinishRoute.hasExternalStart(requestIsUnderWay: false, recordControls: active)
            #expect(activeStart)
            #expect(SetupFinishRoute.resolve(destination: .library(selection), hasExternalStart: activeStart).action == .keepExternalStart)
            #expect(SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: activeStart).action == .keepExternalStart)
        }

        // Pending recording consent reminder (controls still .start, isBeginning == true) also owns Record.
        let reminderStart = SetupFinishRoute.hasExternalStart(
            requestIsUnderWay: false, recordControls: .start, recordIsBeginning: true
        )
        #expect(reminderStart)
        #expect(SetupFinishRoute.resolve(destination: .library(selection), hasExternalStart: reminderStart).action == .keepExternalStart)
        #expect(SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: reminderStart).action == .keepExternalStart)

        // Idle or absent setupRecord does not block navigation.
        #expect(!SetupFinishRoute.hasExternalStart(requestIsUnderWay: false, recordControls: .start, recordIsBeginning: false))
        #expect(!SetupFinishRoute.hasExternalStart(requestIsUnderWay: false, recordControls: nil, recordIsBeginning: false))
    }

    @Test func importTabSwitchIsGatedDuringOnboardingAndClearedWhenDismissingToLibraryImportOrExternalStart() async {
        // Order 1: arrival during onboarding (firstLaunchDone == false).
        #expect(!SetupFinishRoute.canSwitchToImport(firstLaunchDone: false, didFinishSetup: false))
        // Order 2: arrival after firstLaunchDone becomes true, before onDismiss clears didFinishSetup.
        #expect(!SetupFinishRoute.canSwitchToImport(firstLaunchDone: true, didFinishSetup: true))
        // Allowed only after onboarding dismissal completes.
        #expect(SetupFinishRoute.canSwitchToImport(firstLaunchDone: true, didFinishSetup: false))

        let shelf = TestShelf()
        let file = SharedFile(
            id: ImportID(rawValue: "f1"), file: URL(fileURLWithPath: "/tmp/Note.m4a"),
            byteCount: 100, receivedAt: .now, isNew: true
        )
        await shelf.set(files: [file])
        let waiting = WaitingFilesModel(shelf: shelf, access: { .open })
        await waiting.refreshAndAct()
        #expect(waiting.tabSwitchToken != nil)

        let libraryRoute = SetupFinishRoute.resolve(destination: .library(HistorySelection(RecordingID("r1"))), hasExternalStart: false)
        #expect(libraryRoute.shouldClearTabSwitch && !libraryRoute.shouldActOnArrivals)
        #expect(waiting.takeTabSwitch())
        #expect(waiting.tabSwitchToken == nil)
        #expect(waiting.files.count == 1, "file stays safely waiting for Import")

        // Explicit Import tab destination clears queued tab switch while preserving waiting files.
        await shelf.set(files: [SharedFile(
            id: ImportID(rawValue: "f1b"), file: URL(fileURLWithPath: "/tmp/Waiting.m4a"),
            byteCount: 150, receivedAt: .now, isNew: true
        )])
        await waiting.refreshAndAct()
        #expect(waiting.tabSwitchToken != nil)
        let importRoute = SetupFinishRoute.resolve(destination: .importTab, hasExternalStart: false)
        #expect(importRoute.action == .openImport && importRoute.shouldClearTabSwitch && !importRoute.shouldActOnArrivals)
        #expect(waiting.takeTabSwitch())
        #expect(waiting.tabSwitchToken == nil)
        #expect(waiting.files.count == 1, "file stays safely waiting for Import")

        // External start also clears any queued tab switch.
        await shelf.set(files: [SharedFile(
            id: ImportID(rawValue: "f2"), file: URL(fileURLWithPath: "/tmp/Second.m4a"),
            byteCount: 200, receivedAt: .now, isNew: true
        )])
        await waiting.refreshAndAct()
        #expect(waiting.tabSwitchToken != nil)
        let externalRoute = SetupFinishRoute.resolve(destination: nil, hasExternalStart: true)
        #expect(externalRoute.shouldClearTabSwitch && !externalRoute.shouldActOnArrivals)
        #expect(waiting.takeTabSwitch())
        #expect(waiting.tabSwitchToken == nil)

        // Deferred arrivals during onboarding are marked shown without switching tabs on later foreground refresh.
        await shelf.set(files: [SharedFile(
            id: ImportID(rawValue: "f3"), file: URL(fileURLWithPath: "/tmp/Deferred.m4a"),
            byteCount: 300, receivedAt: .now, isNew: true
        )])
        let deferred = WaitingFilesModel(shelf: shelf, access: { .open })
        await deferred.load()
        #expect(deferred.files.first?.isNew == true)
        await deferred.acknowledgeArrivalsWithoutSwitching()
        #expect(deferred.tabSwitchToken == nil)
        #expect(deferred.files.count == 1 && deferred.files.first?.isNew == false)
        await deferred.refreshAndAct()
        #expect(deferred.tabSwitchToken == nil, "later foreground refresh does not hijack Library")
    }

    private actor TestShelf: SharedFileShelf {
        private var stored: [SharedFile] = []
        func set(files: [SharedFile]) { stored = files }
        func files() -> [SharedFile] { stored }
        func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
        func markShown(_ ids: Set<ImportID>) {
            for index in stored.indices where ids.contains(stored[index].id) {
                stored[index].isNew = false
            }
        }
        func remove(_ id: ImportID) { stored.removeAll { $0.id == id } }
        func removeUnfinished() {}
    }

    @Test func anotherWindowThatFinishedIsNotUndone() {
        let script = SettingsScript()
        let finished = Count()
        let one = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        let other = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        one.finish()
        other.next(from: .language)
        other.showRecording()
        other.finish()
        #expect(finished.value == 1 && script.preferences.setupStep == nil)
    }
}

@Suite @MainActor struct SetupLanguagesTests {
    private let table = EngineTable(apple: ScriptedSpeech.languages)

    private func shown(_ preferred: [String], picked: String? = nil, _ settings: LanguageSettings = LanguageSettings()) -> SetupLanguages {
        SetupLanguages(preferred: preferred, picked: picked, settings: settings, table: table)
    }

    @Test func onlyTheFirstSupportedPreferredLanguageIsSuggested() {
        #expect(shown(["en-GB", "fa-IR"]).selected == "en-GB")
        #expect(shown(["fa-IR", "en-GB"]).selected == "fa")
    }

    @Test func unsupportedPrimaryFallsBackToSupportedSecondaryAndNoSupportGivesNil() {
        #expect(shown(["zu-ZA", "en-GB"]).selected == "en-GB")
        #expect(shown(["zu-ZA"]).selected == nil, "never defaults to English")
        #expect(shown([]).selected == nil)
    }

    @Test func theSavedLanguageAndThenTheExplicitPickWin() {
        var settings = LanguageSettings()
        settings.add("tr")
        #expect(shown(["fa-IR"], picked: nil, settings).selected == "tr")
        #expect(shown(["fa-IR"], picked: "ja-JP", settings).selected == "ja-JP")
        #expect(shown(["en-GB"], picked: "zu", settings).selected == "zu", "explicit unsupported pick is preserved")
    }

    @Test func unresolvedSystemLanguagesNeverSuggestUnsupportedLanguage() {
        let unresolved = EngineTable(apple: nil)
        #expect(SetupLanguages(preferred: ["zu-ZA"], picked: nil, settings: LanguageSettings(), table: unresolved).selected == nil)
        // Before Apple Speech reports regional variants, base English is supported via Parakeet.
        #expect(SetupLanguages(preferred: ["zu-ZA", "en-GB"], picked: nil, settings: LanguageSettings(), table: unresolved).selected == "en")
        #expect(SetupLanguages(preferred: ["zu-ZA"], picked: "zu", settings: LanguageSettings(), table: unresolved).selected == "zu")
    }

    @Test func lateSystemLanguagesNeverOverrideExplicitOrSavedChoice() {
        var settings = LanguageSettings()
        settings.add("zu")
        let before = SetupLanguages(preferred: ["en-GB"], picked: nil, settings: settings, table: EngineTable(apple: nil))
        let after = SetupLanguages(preferred: ["en-GB"], picked: nil, settings: settings, table: table)
        #expect(before.selected == "zu" && after.selected == "zu")

        let pickedBefore = SetupLanguages(preferred: ["en-GB"], picked: "ja-JP", settings: LanguageSettings(), table: EngineTable(apple: nil))
        let pickedAfter = SetupLanguages(preferred: ["en-GB"], picked: "ja-JP", settings: LanguageSettings(), table: table)
        #expect(pickedBefore.selected == "ja-JP" && pickedAfter.selected == "ja-JP")
    }

    @Test func continueKeepsOnlyTheSelectedLanguageBesideTheOthers() {
        let script = SettingsScript { for language in ["tr", "de-DE"] { $0.languages.add(language) } }
        SetupLanguages.save("fa", in: script.preferences)
        #expect(script.preferences.languages.languages == ["tr", "de-DE", "fa"])
        #expect(script.preferences.languages.usual == "fa")
    }

    @Test func whatAnEarlierVersionChoseGoesOnWhenNothingWasChanged() {
        let script = SettingsScript { $0.keep(engine: .parakeetV3, language: "fa") }
        SetupLanguages.save("fa", in: script.preferences)
        #expect(script.preferences.languages.kept?.engine == .parakeetV3)
        SetupLanguages.save("tr", in: script.preferences)
        #expect(script.preferences.languages.kept == nil && script.preferences.languages.usual == "tr")
        // Without an engine the setup would lead nowhere.
        let none = SettingsScript { $0.keep(engine: nil, language: "fa") }
        SetupLanguages.save("fa", in: none.preferences)
        #expect(none.preferences.languages.kept == nil && none.preferences.languages.usual == "fa")
    }
}

@Suite @MainActor struct TryOutLinkTests {
    private struct Bench {
        let library: LibraryDouble
        let preferences: AppPreferences
        let link: TryOutLink
        let session = CaptureSessionID()
        let directories = AppDirectories.temporary()

        @MainActor init(_ items: [Recording] = []) {
            library = LibraryDouble(items)
            preferences = SettingsScript().preferences
            link = TryOutLink(preferences: preferences, library: library, directories: directories)
        }

        func leaveCapture() throws {
            let folder = directories.captures.appendingPathComponent("\(session.rawValue).capture")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    private func recording(_ id: String) -> Recording {
        Recording(id: RecordingID(id), title: "31 Dec 2026", date: .now, duration: 4)
    }

    @Test func theNameComesOnlyWithTheSavedRecording() async throws {
        let bench = Bench()
        defer { bench.directories.remove() }
        try bench.leaveCapture()
        bench.link.started(bench.session)
        await bench.link.settle()
        #expect(bench.preferences.tryOutRecording == nil && bench.preferences.tryOutSession != nil)
        #expect(await bench.library.calls.isEmpty)

        await bench.library.set(items: [recording("r1")])
        await bench.library.set(savedFrom: bench.session, RecordingID("r1"))
        await bench.link.settle()
        #expect(bench.preferences.tryOutRecording == RecordingID("r1") && bench.preferences.tryOutSession == nil)
        #expect(await bench.library.calls == ["rename r1 \(TryOutLink.title)"])
        // Renamed by the person since: it keeps that name.
        await bench.link.settle()
        #expect(await bench.library.calls.count == 1)
    }

    @Test func aDiscardedTryOutIsForgottenAndTheEarlierOneStays() async {
        let bench = Bench([recording("r1")])
        bench.preferences.tryOutRecording = RecordingID("r1")
        bench.link.started(bench.session)
        await bench.link.settle()
        #expect(bench.preferences.tryOutSession == nil && bench.preferences.tryOutRecording == RecordingID("r1"))
    }

    @Test func aDeletedTryOutIsForgotten() async throws {
        let bench = Bench([recording("r1")])
        bench.preferences.tryOutRecording = RecordingID("r1")
        await bench.link.settle()
        #expect(bench.preferences.tryOutRecording == RecordingID("r1"))
        try await bench.library.delete(RecordingID("r1"))
        await bench.link.settle()
        #expect(bench.preferences.tryOutRecording == nil)
    }

    @Test func aLibraryThatCannotBeReadForgetsNothing() async {
        let bench = Bench()
        bench.preferences.tryOutRecording = RecordingID("r1")
        bench.link.started(bench.session)
        await bench.library.set(failure: .writeFailed("No access"))
        await bench.link.settle()
        #expect(bench.preferences.tryOutRecording == RecordingID("r1") && bench.preferences.tryOutSession != nil)
    }

    /// The link follows the library during `steps`, as it does for the life of the app.
    private func following(_ bench: Bench, _ steps: () async throws -> Void) async rethrows {
        let link = bench.link
        let task = Task { await link.follow() }
        defer { task.cancel() }
        try await steps()
    }

    @Test func aSettledTryOutIsNotLookedUpAtUnrelatedChanges() async {
        let bench = Bench([recording("r1"), recording("r2")])
        defer { bench.directories.remove() }
        let id = RecordingID("r1"), other = RecordingID("r2")
        bench.preferences.tryOutRecording = id
        await following(bench) {
            #expect(await becomesTrue { await bench.library.readOne == [id] })
            for change in [LibraryChange.added(other), .updated(other), .updated(id), .deleted(other), .recentlyDeletedChanged] {
                await bench.library.send(change)
            }
            // The list can have been replaced: this one is a reason to look, and comes last.
            await bench.library.send(.reloaded)
            #expect(await becomesTrue { await bench.library.readOne.count >= 2 })
            // Time for a look too many to show.
            try? await Task.sleep(for: .milliseconds(50))
            #expect(await bench.library.readOne == [id, id])
        }
    }

    @Test func aTryOutThatIsSavedAndDeletedWhileTheAppRunsIsFollowed() async throws {
        let bench = Bench()
        defer { bench.directories.remove() }
        let id = RecordingID("r1")
        try await following(bench) {
            await bench.library.send(.recentlyDeletedChanged)
            try bench.leaveCapture()
            bench.link.started(bench.session)
            await bench.library.set(items: [recording("r1")])
            await bench.library.set(savedFrom: bench.session, id)
            await bench.library.send(.added(id))
            #expect(await becomesTrue { bench.preferences.tryOutRecording == id && bench.preferences.tryOutSession == nil })
            try await bench.library.delete(id)
            #expect(await becomesTrue { bench.preferences.tryOutRecording == nil })
        }
    }

    /// Restored before anybody looked: it is there again, and stays the try-out.
    @Test func aTryOutThatIsRestoredAtOnceIsKept() async throws {
        let bench = Bench([recording("r1")])
        defer { bench.directories.remove() }
        let id = RecordingID("r1")
        bench.preferences.tryOutRecording = id
        try await following(bench) {
            #expect(await becomesTrue { await bench.library.readOne == [id] })
            await bench.library.send(.deleted(id))
            await bench.library.send(.added(id))
            #expect(await becomesTrue { await bench.library.readOne.count == 2 })
            #expect(bench.preferences.tryOutRecording == id)
            try await bench.library.delete(id)
            #expect(await becomesTrue { bench.preferences.tryOutRecording == nil })
        }
    }

    @Test func aReloadWithoutTheTryOutForgetsIt() async {
        let bench = Bench([recording("r1")])
        defer { bench.directories.remove() }
        bench.preferences.tryOutRecording = RecordingID("r1")
        await following(bench) {
            #expect(await becomesTrue { await bench.library.readOne.count == 1 })
            await bench.library.set(items: [])
            await bench.library.send(.reloaded)
            #expect(await becomesTrue { bench.preferences.tryOutRecording == nil })
        }
    }

    /// The one change that said it was deleted could not be acted on. Any later one is good enough.
    @Test func aLookThatFailedIsDoneAgainAtTheNextChange() async {
        let bench = Bench([recording("r1")])
        defer { bench.directories.remove() }
        let id = RecordingID("r1")
        bench.preferences.tryOutRecording = id
        await following(bench) {
            #expect(await becomesTrue { await bench.library.readOne.count == 1 })
            await bench.library.set(items: [])
            await bench.library.set(failure: .writeFailed("No access"))
            await bench.library.send(.deleted(id))
            #expect(await becomesTrue { await bench.library.readOne.count == 2 })
            #expect(bench.preferences.tryOutRecording == id)
            await bench.library.set(failure: nil)
            await bench.library.send(.updated(RecordingID("r2")))
            #expect(await becomesTrue { bench.preferences.tryOutRecording == nil })
        }
    }

    @Test func bothSurviveARelaunch() {
        let suite = "TryOut-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AppPreferences(defaults: defaults)
        (first.tryOutSession, first.tryOutRecording) = ("s1", RecordingID("r1"))
        let second = AppPreferences(defaults: defaults)
        #expect(second.tryOutSession == "s1" && second.tryOutRecording == RecordingID("r1"))
        second.tryOutSession = nil
        #expect(AppPreferences(defaults: defaults).tryOutSession == nil)
    }
}
