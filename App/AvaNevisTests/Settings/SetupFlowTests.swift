import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite @MainActor struct SetupFlowTests {
    private final class Count { var value = 0 }

    @Test func thePagesFollowEachOtherAndTheLastOneFinishes() {
        let script = SettingsScript()
        let finished = Count()
        let flow = SetupFlow(preferences: script.preferences) { finished.value += 1 }
        var seen: [SetupStep] = []
        while !script.preferences.firstLaunchDone {
            seen.append(flow.step)
            flow.next(from: flow.step)
        }
        #expect(seen == SetupStep.allCases)
        #expect(finished.value == 1 && script.preferences.setupStep == nil)
        flow.finish()
        #expect(finished.value == 1)
    }

    @Test func aRelaunchGoesOnWhereItWasLeftWithTheEarlierPagesBehind() {
        let script = SettingsScript()
        let flow = SetupFlow(preferences: script.preferences) {}
        flow.next(from: .language)
        flow.next(from: .speech)
        let again = SetupFlow(preferences: script.preferences) {}
        #expect(again.step == .speakers && again.path == [.speech, .speakers])
        again.path.removeLast()
        #expect(script.preferences.setupStep == .speech, "Back is kept too")
        again.path.removeLast()
        #expect(again.step == .language && SetupFlow(preferences: script.preferences) {}.path.isEmpty)
    }

    /// The checks of a download end after the person has gone on, or the button is tapped twice.
    @Test func aLateAnswerSkipsNoPage() {
        let script = SettingsScript()
        let flow = SetupFlow(preferences: script.preferences) {}
        flow.next(from: .language)
        flow.next(from: .speech)
        flow.next(from: .speech)
        flow.next(from: .language)
        #expect(flow.step == .speakers)
    }

    @Test(arguments: SetupStep.allCases)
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
            #expect(flow.step == .tryOut && flow.path == [.speech, .speakers, .tryOut])
        }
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

    @Test func thePhonesLanguagesAreOfferedInItsOrderAndTheFirstIsChecked() {
        let shown = shown(["fa-IR", "en-GB"])
        #expect(shown.rows == ["fa", "en-GB"] && shown.checked == "fa")
    }

    @Test func aLanguageNobodyTakesIsNotOffered() {
        let some = shown(["zu-ZA", "en-GB"])
        #expect(some.rows == ["en-GB"] && some.checked == "en-GB")
        let none = shown(["zu-ZA"])
        #expect(none.rows.isEmpty && none.checked == nil)
    }

    @Test func theSavedLanguageAndThenTheTapWin() {
        var settings = LanguageSettings()
        settings.add("tr")
        #expect(shown(["fa-IR"], picked: nil, settings).checked == "tr" && shown(["fa-IR"], picked: nil, settings).rows == ["fa", "tr"])
        let picked = shown(["fa-IR"], picked: "ja-JP", settings)
        #expect(picked.checked == "ja-JP" && picked.rows == ["fa", "tr", "ja-JP"])
    }

    @Test func continueKeepsOnlyTheCheckedLanguageBesideTheOthers() {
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
