import AVCore
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

private func engineRun(_ label: String = "Parakeet v3") -> EngineRun {
    EngineRun(engine: .parakeetV3, engineLabel: label, model: "m", deviceModel: "d", osVersion: "26.0", appVersion: "1", completedAt: Date(timeIntervalSince1970: 1_700_000_000))
}

private func version(_ id: String, names: [String] = [], readable: Bool = true) -> TranscriptVersion {
    TranscriptVersion(id: TranscriptVersionID(id), engineRun: engineRun(), keptAt: Date(timeIntervalSince1970: 1_700_100_000),
                      speakerNames: names, textEdited: false, isReadable: readable)
}

private func transcript(_ text: String, speaker: String? = nil) -> Transcript {
    Transcript(segments: [TranscriptSegment(start: 0, end: 1, text: text, speaker: speaker)], language: nil, duration: 1, engineRun: engineRun())
}

private let named = TranscriptHandwork(speakerNames: ["Sara", "Robin"], textEdited: false, stamp: "stamp-1")
private let request = TranscriptionRequest(engine: .appleSpeech, language: "en-US")
private let failed = sample("a", status: .failed(code: "X", message: nil), request: request)
private let audioOnly = sample("a", status: .failed(code: TranscriptionStatus.audioOnlyCode, message: nil), audioOnly: true)

@MainActor @Suite struct ReplacementQuestionTests {
    private let library = LibraryDouble([failed])
    private let jobs = TranscriptionDouble()
    private func actions() -> RecordingActions { RecordingActions(library: library, transcription: jobs) }

    /// "Retry transcription" in the list and in the detail, in the language it had.
    @Test func aRetryAsksBeforeAnythingIsQueued() async {
        await library.set(named, for: failed.id)
        let actions = actions()
        await actions.startTranscription(failed)
        #expect(actions.sheet == .transcribeAgain(failed))
        actions.choose(request, for: failed)
        await actions.sheetClosed()
        #expect(actions.question == .replace(failed, request, named))
        #expect(await jobs.calls.isEmpty)
        #expect(await library.calls.isEmpty)
    }

    /// The other way in: the user picks a language first.
    @Test func theQuestionComesAfterTheChoiceOfLanguage() async {
        await library.set(named, for: failed.id)
        let actions = actions()
        let recording = sample("a")
        await actions.startTranscription(recording)
        #expect(actions.sheet == .transcribeAgain(recording))
        actions.choose(TranscriptionRequest(engine: .parakeetV3), for: recording)
        await actions.sheetClosed()
        #expect(actions.question == .replace(recording, TranscriptionRequest(engine: .parakeetV3), named))
        #expect(await jobs.calls.isEmpty)
    }

    @Test(arguments: [ReplacedTranscriptChoice.keepAlongside, .replace])
    func theAnswerGoesWithTheRequest(choice: ReplacedTranscriptChoice) async {
        let actions = actions()
        await actions.transcribe(failed, request, replacing: named, choice)
        #expect(await jobs.requests == [TranscriptionRequest(engine: .appleSpeech, language: "en-US", replacement: ReplacementAnswer(choice: choice, stamp: "stamp-1"))])
        #expect(actions.question == nil)
    }

    @Test(arguments: [nil, TranscriptHandwork(speakerNames: [], textEdited: false, stamp: "s")])
    func nothingIsAskedWithoutHandmadeThings(handwork: TranscriptHandwork?) async {
        await library.set(handwork, for: failed.id)
        let actions = actions()
        await actions.transcribe(failed, request)
        #expect(actions.question == nil)
        #expect(await jobs.requests == [request])
    }

    @Test func anAnswerStoredWithAnEarlierRequestIsNotUsedAgain() async {
        var old = request
        old.replacement = ReplacementAnswer(choice: .replace, stamp: "stamp-1")
        let actions = actions()
        await actions.transcribe(failed, old)
        #expect(await jobs.requests == [request])
        await library.set(named, for: failed.id)
        await actions.transcribe(failed, old)
        #expect(actions.question == .replace(failed, request, named))
        #expect(await jobs.requests.count == 1)
    }

    /// Changed after the answer: the queue says so, and the new facts are shown.
    @Test func theQueuesGuardAsksAgainWithItsOwnFacts() async {
        let newer = TranscriptHandwork(speakerNames: ["Sara", "Mina"], textEdited: true, stamp: "stamp-2")
        await jobs.set(failure: .replacementNeedsAnswer(newer))
        let actions = actions()
        await actions.transcribe(failed, request, replacing: named, .replace)
        #expect(actions.question == .replace(failed, request, newer))
        await jobs.set(failure: nil)
        await actions.transcribe(failed, request, replacing: newer, .keepAlongside)
        #expect(await jobs.requests.last?.replacement == ReplacementAnswer(choice: .keepAlongside, stamp: "stamp-2"))
    }

    @Test func aLibraryThatCannotBeAskedStopsIt() async {
        await library.set(handworkFailure: .writeFailed("Unreadable"))
        let actions = actions()
        await actions.transcribe(failed, request)
        guard case .problem(_, "Unreadable") = actions.question else { Issue.record("no message"); return }
        #expect(await jobs.calls.isEmpty)
    }

    @Test func anAudioOnlyRecordingIsMarkedOnlyAfterTheAnswer() async {
        await library.set(named, for: audioOnly.id)
        let actions = actions()
        await actions.transcribe(audioOnly, request)
        #expect(actions.question == .replace(audioOnly, request, named))
        #expect(await library.calls.isEmpty)
        await actions.transcribe(audioOnly, request, replacing: named, .keepAlongside)
        #expect(await library.calls == ["pending a apple-speech"])
        #expect(await jobs.requests.count == 1)
    }

    @Test func anAudioOnlyRecordingTheQueueAsksAboutIsPutBack() async {
        await jobs.set(failure: .replacementNeedsAnswer(named))
        let actions = actions()
        await actions.transcribe(audioOnly, request)
        #expect(await library.calls == ["pending a apple-speech", "failed a \(TranscriptionStatus.audioOnlyCode)"])
        #expect(actions.question == .replace(audioOnly, request, named))
    }

    @Test func aJobThatEndedWithoutAnAnswerSaysSoAndAsksAgain() async {
        let status = TranscriptionStatus.failed(code: HistoryText.replacementNotConfirmedCode, message: "Queue text")
        let row = HistoryRow(recording: sample("a", status: status, request: request), job: nil)
        #expect(TranscriptState(row: row, transcript: transcript("old"), problem: nil) == .needsAnswer)
        let live = HistoryRow(recording: sample("a"), job: .failed(code: HistoryText.replacementNotConfirmedCode, message: nil))
        #expect(TranscriptState(row: live, transcript: transcript("old"), problem: nil) == .needsAnswer)
        #expect(HistoryText.failure(code: HistoryText.replacementNotConfirmedCode, message: "Queue text") == "Transcribing again needs your answer")
        #expect(HistoryText.failure(code: "X", message: "Queue text") == "Queue text")
        #expect(HistoryText.failure(code: "X", message: nil) == "Transcription failed")
        #expect(row.transcriptionAction == .retry)
        await library.set(named, for: row.id)
        let actions = actions()
        await actions.startTranscription(row.recording)
        #expect(actions.question == .replace(row.recording, request, named))
    }
}

@MainActor @Suite struct TranscribeAgainModelTests {
    private let library = LibraryDouble()
    private let jobs = TranscriptionDouble()
    private let script = SettingsScript {
        $0.systemLanguages = []
        $0.languages.add("de")
    }

    private func model(_ recording: Recording) -> TranscribeAgainModel {
        let base = script.services
        return TranscribeAgainModel(recording: recording, services: AppServices(
            recorder: base.recorder, library: library, transcription: jobs, models: base.models,
            audioDecoder: base.audioDecoder, directories: base.directories
        ), preferences: script.preferences)
    }

    @Test func itStartsOnTheLanguageThatFailed() async {
        let model = model(sample("a", status: .failed(code: "X", message: nil), request: TranscriptionRequest(engine: .parakeetV3, language: "fr")))
        await model.load()
        #expect(model.pick == .language("fr"))
        #expect(model.request == TranscriptionRequest(engine: .parakeetV3, language: "fr"))
    }

    @Test func whatItShowsIsWhatItAsksForWhenTheLanguagesChange() async {
        let model = model(sample("a", status: .completed))
        model.choose(.automatic)
        #expect(model.pick == .automatic)
        script.preferences.languages.add("fa")
        #expect(model.pick == .language("de"))
        #expect(model.request?.language == "de")
    }

    @Test func aChoiceMadeWhileItLoadsStays() async {
        await library.set(transcript("old"), for: RecordingID("a"))
        await jobs.hold(nil)
        let model = model(sample("a", status: .completed))
        let loading = Task { await model.load() }
        #expect(await eventually { await jobs.isAsked(nil) })
        model.choose(.language("fa"))
        await jobs.answer(nil)
        await loading.value
        #expect(model.pick == .language("fa"))
    }

    @Test func anAnswerAboutAnotherLanguageSaysNothing() async {
        await jobs.set(.unsupportedDevice(reason: "Too old."), of: .parakeetV3)
        let model = model(sample("a"))
        model.choose(.language("fr"))
        await jobs.hold(.parakeetV3)
        let first = Task { await model.check() }
        #expect(await eventually { await jobs.isAsked(.parakeetV3) })
        model.choose(.language("fa"))
        await jobs.set(.needsSetup, of: .tinyASR)
        await model.check()
        #expect(model.availability(of: .tinyASR) == .needsSetup && !model.canStart)
        await jobs.answer(.parakeetV3)
        await first.value
        #expect(model.availability(of: .tinyASR) == .needsSetup)
        model.choose(.language("fr"))
        #expect(model.availability(of: .parakeetV3) == .unsupportedDevice(reason: "Too old."))
        #expect(!model.canStart)
    }

    /// Persian was added since: Parakeet cannot find that out.
    @Test func automaticGivesWayToTheUsualLanguage() async {
        await library.set(transcript("old"), for: RecordingID("a"))
        let before = model(sample("a", status: .completed))
        await before.load()
        #expect(before.pick == .automatic)
        script.preferences.languages.add("fa")
        let after = model(sample("a", status: .completed))
        await after.load()
        #expect(after.pick == .language("de"))
        after.choose(.automatic)
        #expect(after.request == TranscriptionRequest(engine: .parakeetV3, language: "de"))
    }

    @Test func aTranscriptSaysItsLanguage() {
        var made = transcript("old")
        #expect(made.pick == .automatic)
        made.language = "fa"
        #expect(made.pick == .language("fa"))
        made.language = nil
        made.engineRun.engine = .appleSpeech
        #expect(made.pick == nil)
    }
}

@MainActor @Suite struct TranscribeAgainModelChoiceTests {
    private let library = LibraryDouble()
    private let jobs = TranscriptionDouble()
    private let script = SettingsScript {
        $0.systemLanguages = ["fr-FR"]
        $0.languages.add("fr")
    }

    private func model(_ recording: Recording = sample("a")) -> TranscribeAgainModel {
        let base = script.services
        return TranscribeAgainModel(recording: recording, services: AppServices(
            recorder: base.recorder, library: library, transcription: jobs, models: base.models,
            audioDecoder: base.audioDecoder, directories: base.directories
        ), preferences: script.preferences)
    }

    /// Apple's pack for French is missing and Parakeet is there.
    private func french() async -> TranscribeAgainModel {
        await jobs.set(.needsSetup, of: .appleSpeech)
        let model = model()
        model.choose(.language("fr"))
        await model.check()
        return model
    }

    @Test func theModelsThatKnowTheLanguageWithTheAppsOneSelected() {
        let model = model()
        model.choose(.language("fr"))
        #expect(model.engines == [.parakeetV3, .appleSpeech])
        #expect(model.selected == .parakeetV3)
        script.preferences.languages.choose(.appleSpeech, for: "fr", table: script.preferences.table)
        #expect(model.selected == .appleSpeech)
        model.choose(.language("fa"))
        #expect(model.engines == [.tinyASR] && model.selected == .tinyASR)
    }

    @Test func automaticIsParakeetOnly() {
        let model = model()
        model.choose(.automatic)
        #expect(model.pick == .automatic)
        #expect(model.engines == [.parakeetV3])
        #expect(model.request == TranscriptionRequest(engine: .parakeetV3))
    }

    @Test func aLanguageNobodyKnowsOffersNoModel() {
        let model = model()
        model.choose(.language("zu"))
        #expect(model.engines.isEmpty && model.selected == nil && model.request == nil && !model.canStart)
    }

    @Test func aChoiceHoldsForThisRunOnly() async {
        let before = script.preferences.languages
        let model = model()
        model.choose(.language("fr"))
        await model.check()
        model.choose(.appleSpeech)
        #expect(model.request == TranscriptionRequest(engine: .appleSpeech, language: "fr") && model.canStart)
        model.choose(.language("fa"))
        #expect(model.selected == .tinyASR)
        model.choose(.language("fr"))
        #expect(model.selected == .parakeetV3, "the app's one again")
        #expect(script.preferences.languages == before)
    }

    @Test func aModelThatNoLongerKnowsTheLanguageGivesWay() {
        let model = model()
        model.choose(.language("fr"))
        model.choose(.appleSpeech)
        script.preferences.systemLanguages = []
        #expect(model.engines == [.parakeetV3])
        #expect(model.request == TranscriptionRequest(engine: .parakeetV3, language: "fr"))
    }

    @Test func aDownloadThatEndsSelectsIt() async {
        let model = await french()
        model.offer(.appleSpeech)
        #expect(model.selected == .parakeetV3, "nothing moves before it can be used")
        model.heard(.downloading(receivedBytes: 0, totalBytes: 0, fraction: 0.5))
        model.consentClosed(.downloading(receivedBytes: 0, totalBytes: 0, fraction: 0.5))
        await jobs.set(.ready, of: .appleSpeech)
        await model.check()
        #expect(model.selected == .appleSpeech && model.canStart)
    }

    @Test(arguments: [ModelSetupState.notInstalled, .failed(code: "X", message: "No")])
    func aDownloadThatIsCancelledOrFailsKeepsTheChoice(end: ModelSetupState) async {
        for closedFirst in [true, false] {
            let model = await french()
            model.offer(.appleSpeech)
            // Closed while it runs, before or without a change of its state being heard.
            if closedFirst { model.consentClosed(.verifying) } else { model.heard(.downloading(receivedBytes: 0, totalBytes: 0, fraction: 0.5)) }
            model.heard(end)
            await jobs.set(.ready, of: .appleSpeech)
            await model.check()
            #expect(model.selected == .parakeetV3)
        }
    }

    @Test func aConsentLeftWithoutAgreeingKeepsTheChoice() async {
        let model = await french()
        model.offer(.appleSpeech)
        model.heard(.notInstalled)
        model.consentClosed(.notInstalled)
        await jobs.set(.ready, of: .appleSpeech)
        await model.check()
        #expect(model.selected == .parakeetV3)
    }

    @Test func aDownloadThatEndsAfterAnotherChoiceSelectsNothing() async {
        for other in [false, true] {
            await jobs.set(.needsSetup, of: .appleSpeech)
            let model = await french()
            model.offer(.appleSpeech)
            if other { model.choose(.language("fa")); model.choose(.language("fr")) } else { model.choose(.parakeetV3) }
            await jobs.set(.ready, of: .appleSpeech)
            await model.check()
            #expect(model.selected == .parakeetV3)
        }
    }

    @Test func applesListArrivingLate() async {
        script.preferences.languages.choose(.appleSpeech, for: "fr", table: script.preferences.table)
        script.preferences.systemLanguages = nil
        let model = model()
        model.choose(.language("fr"))
        #expect(model.selected == nil && !model.canStart, "nobody takes it until the system has said")
        script.preferences.systemLanguages = ["fr-FR"]
        await model.check()
        #expect(model.selected == .appleSpeech && model.canStart)
    }

    private func systemOffers(_ languages: [String]) async {
        let apple = EngineDescriptor(id: .appleSpeech, name: "Apple Speech", summary: "", languages: languages, requiredModel: nil)
        await jobs.set(engines: [(apple, .ready)])
    }

    private func started(_ model: TranscribeAgainModel, closing: Bool = false, offering: [String] = ["fr-FR"]) async -> [TranscriptionRequest] {
        await systemOffers(offering)
        let actions = RecordingActions(library: library, transcription: jobs)
        actions.sheet = .transcribeAgain(model.recording)
        if closing { actions.sheet = nil }
        await model.start(actions)
        await actions.sheetClosed()
        return await jobs.requests
    }

    @Test func whatIsShownIsWhatIsSent() async {
        let model = model()
        model.choose(.language("fr"))
        model.choose(.appleSpeech)
        await model.check()
        #expect(await started(model) == [TranscriptionRequest(engine: .appleSpeech, language: "fr")])
    }

    @Test func nothingIsSentWhenTheModelWasRemovedMeanwhile() async {
        let model = model()
        model.choose(.language("fr"))
        await model.check()
        await systemOffers(["fr-FR"])
        await jobs.set(.needsSetup, of: .parakeetV3)
        let actions = RecordingActions(library: library, transcription: jobs)
        actions.sheet = .transcribeAgain(model.recording)
        await model.start(actions)
        await actions.sheetClosed()
        #expect(await jobs.requests.isEmpty)
        #expect(actions.sheet != nil && !model.canStart)
    }

    @Test func nothingIsSentWhenTheLanguageWasLostMeanwhile() async {
        let model = model()
        model.choose(.language("fr"))
        model.choose(.appleSpeech)
        await model.check()
        #expect(model.canStart)
        #expect(await started(model, offering: ["de-DE"]).isEmpty)
    }

    @Test func nothingIsSentAfterTheSheetWasLeft() async {
        let model = model()
        model.choose(.language("fr"))
        await model.check()
        #expect(await started(model, closing: true).isEmpty)
    }

    @Test func theOnlyModelThatIsMissingIsSetUpFromTheBottom() async {
        await jobs.set(.needsSetup, of: .tinyASR)
        await jobs.set(.needsSetup, of: .appleSpeech)
        let model = model()
        model.choose(.language("fa"))
        await model.check()
        #expect(model.onlyMissing == .tinyASR)
        model.choose(.language("fr"))
        await model.check()
        #expect(model.onlyMissing == nil)
    }

    @Test func whatARowSays() {
        func row(_ availability: EngineAvailability?, _ state: ModelSetupState? = nil, selected: Bool = false) -> TranscribeAgainRow {
            TranscribeAgainRow(availability: availability, state: state, isSelected: selected)
        }
        #expect(row(nil) == .checking)
        #expect(row(.ready, selected: true) == .inUse)
        #expect(row(.ready) == .onDevice)
        #expect(row(.needsSetup, .notInstalled) == .download(isNeeded: false))
        #expect(row(.needsSetup, nil, selected: true) == .download(isNeeded: true))
        let failed = ModelSetupState.failed(code: "X", message: "No")
        for state in [.verifying, .updateRequired, failed] { #expect(row(.needsSetup, state, selected: true) == .setup(state)) }
        #expect(row(.unsupportedDevice(reason: "Too old.")) == .unavailable("Too old."))
    }
}

@Suite struct ReplacementWordingTests {
    private func message(_ names: [String], edited: Bool = false) -> String {
        HistoryText.replacementMessage(TranscriptHandwork(speakerNames: names, textEdited: edited, stamp: "s"))
            .replacing("\u{2068}", with: "").replacing("\u{2069}", with: "")
    }

    @Test func fewNamesAreNamed() {
        #expect(message(["Sara"]).hasPrefix("The new transcript won’t include your speaker name: Sara."))
        #expect(message(["Sara", "Robin"]).hasPrefix("The new transcript won’t include your speaker names: Sara and Robin."))
        // Two speakers with one name are one name.
        #expect(message(["Sara", "Sara"]).hasPrefix("The new transcript won’t include your speaker name: Sara."))
        #expect(!message(["Sara"]).contains("text"))
    }

    @Test func manyNamesAreCounted() {
        let text = message(["Sara", "Robin", "Mina", "Jonas"])
        #expect(text.hasPrefix("The new transcript won’t include your 4 speaker names."))
        #expect(!text.contains("Sara"))
    }

    @Test func editedTextIsSaid() {
        #expect(message([], edited: true).hasPrefix("The new transcript won’t include your text edits."))
        #expect(!message([], edited: true).contains("speaker"))
        #expect(message(["Sara"], edited: true).contains("Sara. It won’t include your text edits either."))
    }

    @Test(arguments: [["Sara"], ["A", "B", "C", "D"], []] as [[String]], [false, true])
    func theLossIsNeverSoftened(names: [String], edited: Bool) {
        let words = message(names, edited: edited).lowercased().split { !$0.isLetter }
        #expect(!words.contains("may") && !words.contains("might") && !words.contains("could"))
        #expect(message(names, edited: edited).contains("not moved to Recently Deleted"))
    }

    @Test func aPersianNameKeepsItsDirectionToItself() {
        let text = HistoryText.replacementMessage(TranscriptHandwork(speakerNames: ["سارا", "Robin"], textEdited: false, stamp: "s"))
        // The system can add marks of its own around these.
        #expect(text.contains("\u{2068}سارا\u{2069}"))
        #expect(text.contains("\u{2069} and \u{2068}Robin\u{2069}"))
    }
}

@MainActor @Suite struct OlderTranscriptsTests {
    private let library = LibraryDouble([sample("a", status: .completed)])
    private let id = RecordingID("a")

    private func following(_ model: OlderTranscriptsModel, _ body: () async -> Void) async {
        let task = Task { await model.run() }
        #expect(await eventually { model.phase == .ready })
        await body()
        task.cancel()
    }

    @Test func theListFollowsTheLibrary() async {
        await library.set(versions: [version("1")])
        let model = OlderTranscriptsModel(id: id, library: library)
        await following(model) {
            #expect(model.versions.map(\.id.rawValue) == ["1"])
            await library.set(versions: [version("2"), version("1")])
            await library.send(.updated(id))
            #expect(await eventually { model.versions.map(\.id.rawValue) == ["2", "1"] })
        }
    }

    @Test func theDetailCountsThemAndSaysWhenItCannot() async {
        await library.set(versions: [version("1"), version("2")])
        let model = RecordingDetailModel(id: id, library: library, transcription: TranscriptionDouble())
        #expect(model.olderCount == 0)
        await model.load()
        #expect(model.olderCount == 2)
        await library.set(versionsFailure: .writeFailed("No"))
        await model.load()
        #expect(model.olderCount == nil)
        #expect(model.phase == .ready)
    }

    @Test func aDeletedOneLeavesTheListAndCloses() async {
        await library.set(versions: [version("2"), version("1")])
        let model = OlderTranscriptsModel(id: id, library: library, path: [TranscriptVersionID("2")])
        await following(model) {
            #expect(model.path == [TranscriptVersionID("2")])
            await model.delete(version("2"))
            #expect(await library.calls == ["delete version a 2"])
            #expect(model.versions.map(\.id.rawValue) == ["1"])
            #expect(model.path.isEmpty)
            #expect(model.question == nil)
        }
    }

    @Test func aFailedDeleteIsReportedUnlessItIsGone() async {
        await library.set(versions: [version("1")])
        let model = OlderTranscriptsModel(id: id, library: library)
        await library.set(versionDeletionFailure: .writeFailed("Full"))
        await model.delete(version("1"))
        guard case .problem(_, "Full") = model.question else { Issue.record("no message"); return }
        #expect(model.versions.count == 1)
        model.question = nil
        await library.set(versionDeletionFailure: nil)
        await model.delete(version("gone"))
        #expect(model.question == nil)
    }

    @Test func oneThatCannotBeReadIsListedAndNotOpened() async {
        await library.set(versions: [version("1", readable: false)])
        let model = OlderTranscriptsModel(id: id, library: library, path: [TranscriptVersionID("1")])
        await model.load()
        #expect(model.versions.map(\.isReadable) == [false])
        #expect(model.path.isEmpty)
        await model.delete(version("1", readable: false))
        #expect(model.versions.isEmpty)
    }

    @Test func anUnreadableListIsAFailure() async {
        await library.set(versionsFailure: .writeFailed("No"))
        let model = OlderTranscriptsModel(id: id, library: library)
        await model.load()
        #expect(model.phase == .failed("No"))
    }

    @Test func itIsReadWithItsOwnNames() async throws {
        await library.set(transcript("new", speaker: "Speaker 1"), for: id)
        await library.set(transcript("old", speaker: "سارا"), for: TranscriptVersionID("1"))
        let model = OlderTranscriptsModel(id: id, library: library)
        #expect(try await model.transcript(TranscriptVersionID("1")).segments.map(\.speaker) == ["سارا"])
        await #expect(throws: LibraryError.versionNotFound(id, TranscriptVersionID("2"))) { try await model.transcript(TranscriptVersionID("2")) }
    }

    @Test func everyFormatIsExportedFromTheOlderOne() async {
        await library.set(transcript("old"), for: TranscriptVersionID("1"))
        let model = ShareModel(library: library, decoder: CountingDecoder(frameCount: 1), version: TranscriptVersionID("1"))
        for format in ShareFormat.transcripts {
            await model.make(sample("a"), as: format)
            guard case .ready(let url) = model.phase else { Issue.record("\(format): \(model.phase)"); continue }
            #expect(url.deletingPathExtension().lastPathComponent == "1")
        }
        #expect(await library.calls == ["export a 1 md", "export a 1 txt", "export a 1 srt", "export a 1 vtt"])
        let gone = ShareModel(library: library, decoder: CountingDecoder(frameCount: 1), version: TranscriptVersionID("2"))
        await gone.make(sample("a"), as: .transcript(.markdown))
        #expect(gone.phase == .failed("This older transcript is no longer in the library."))
    }
}

/// The questions as the system shows them, and the app lock above them.
@MainActor @Suite(.oneAtATimeOnScreen) struct TranscribingAgainScreenTests {
    private let library = LibraryDouble([failed])
    private let jobs = TranscriptionDouble()

    /// Does what a tap does: the alert goes away and then its button acts.
    private func tap(_ title: String, in alert: UIAlertController) throws {
        let action = try #require(alert.actions.first { $0.title == title })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = action.value(forKey: "handler").map { unsafeBitCast($0 as AnyObject, to: Handler.self) }
        alert.dismiss(animated: true) { handler?(action) }
    }

    private func show(_ actions: RecordingActions) throws -> Hosted { try Hosted(Color.clear.recordingActions(actions)) }

    @Test func theQuestionFollowsTheSheetOnScreen() async throws {
        await library.set(named, for: failed.id)
        let bench = RecordBench(library: library)
        let actions = RecordingActions(library: library, transcription: jobs)
        let hosted = try Hosted(
            Color.clear.recordingActions(actions).environment(bench.services).environment(bench.preferences)
        )
        let recording = sample("a", title: "Talk")
        await actions.startTranscription(recording)
        #expect(await eventually { hosted.window.rootViewController?.presentedViewController != nil })
        actions.choose(TranscriptionRequest(engine: .parakeetV3), for: recording)
        #expect(await eventually { hosted.alert?.title == "Transcribe “Talk” again?" })
        let alert = try #require(hosted.alert)
        #expect(alert.message == HistoryText.replacementMessage(named))
        #expect(Set(alert.actions.map(\.title)) == ["Transcribe and keep old", "Transcribe and replace old", "Cancel"])
        #expect(alert.actions.first { $0.title == "Transcribe and replace old" }?.style == .destructive)
        #expect(alert.actions.first { $0.title == "Transcribe and keep old" }?.style == .default)
        #expect(await jobs.calls.isEmpty)
    }

    @Test(arguments: ["Transcribe and keep old", "Transcribe and replace old", "Cancel"])
    func eachButtonDoesWhatItSays(button: String) async throws {
        await library.set(named, for: failed.id)
        let actions = RecordingActions(library: library, transcription: jobs)
        let hosted = try show(actions)
        await actions.transcribe(failed, request)
        #expect(await eventually { hosted.alert != nil })
        try tap(button, in: #require(hosted.alert))
        #expect(await eventually { actions.question == nil && hosted.alert == nil })
        if button == "Cancel" {
            try await Task.sleep(for: .milliseconds(200))
            #expect(await jobs.calls.isEmpty)
            #expect(await library.calls.isEmpty)
        } else {
            let choice: ReplacedTranscriptChoice = button.hasSuffix("keep old") ? .keepAlongside : .replace
            #expect(await eventually { await jobs.requests.map(\.replacement) == [ReplacementAnswer(choice: choice, stamp: "stamp-1")] })
        }
    }

    private func expectCovered(_ hosted: Hosted) {
        #expect(hosted.cover?.isKeyWindow == true)
        #expect(hosted.cover?.isOpaque == true)
        #expect(hosted.cover?.accessibilityViewIsModal == true)
        #expect(hosted.cover?.frame == hosted.window.frame)
    }

    @Test func theLockCoversTheQuestion() async throws {
        await library.set(named, for: failed.id)
        let bench = RecordBench(library: library)
        let script = SettingsScript { $0.appLockEnabled = true }
        let actions = RecordingActions(library: library, transcription: jobs)
        let hosted = try Hosted(
            NavigationStack { RecordingDetail(id: failed.id) }.recordingActions(actions).appLock()
                .environment(bench.services).environment(bench.preferences).environment(script.dependencies)
        )
        #expect(await eventually { hosted.cover != nil })
        await actions.transcribe(failed, request)
        #expect(await eventually { hosted.alert?.title == "Transcribe “Title” again?" })
        expectCovered(hosted)
    }

    /// The list, an open transcript above it, and the question above both.
    @Test func theLockCoversOlderTranscripts() async throws {
        await library.set(versions: [version("1", names: ["Sara"])])
        await library.set(transcript("Private", speaker: "Sara"), for: TranscriptVersionID("1"))
        let bench = RecordBench(library: library)
        let script = SettingsScript { $0.appLockEnabled = true }
        let actions = RecordingActions(library: library, transcription: jobs)
        let model = OlderTranscriptsModel(id: failed.id, library: library)
        let hosted = try Hosted(
            NavigationStack { RecordingDetail(id: failed.id) }
                .sheet(isPresented: .constant(true)) {
                    OlderTranscriptsSheet(recording: failed, opening: TranscriptVersionID("1")).olderTranscriptQuestions(model)
                }
                .appLock()
                .environment(bench.services).environment(bench.preferences).environment(script.dependencies)
        )
        #expect(await eventually { hosted.cover != nil && hosted.window.rootViewController?.presentedViewController != nil })
        expectCovered(hosted)
        model.question = .delete(version("1"))
        #expect(await eventually { hosted.alert?.title == "Delete this older transcript?" })
        #expect(hosted.alert?.message?.contains("not moved to Recently Deleted") == true)
        expectCovered(hosted)
        withExtendedLifetime(actions) {}
    }
}
