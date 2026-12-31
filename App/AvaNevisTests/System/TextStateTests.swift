import AVCore
import Foundation
import Testing
@testable import AvaNevis

@Suite struct TextStateTests {
    @Test func aDownloadNobodyAgreedToNeverSoundsUnderWay() {
        for state in [nil, ModelSetupState.notInstalled] {
            let shown = TextState(asset: state, language: "en-GB", bytes: 632_169_729)
            #expect(shown == .setUp(language: "en-GB", bytes: 632_169_729, isUpdate: false))
            #expect(shown?.needsPerson == true && shown?.isDownload == false)
            let line = shown?.line(device: "iPhone") ?? ""
            #expect(line.contains("English") && line.contains("632") && !line.contains("Parakeet"))
        }
    }

    @Test func aDownloadUnderWayIsShownForAWaitingJob() {
        let download = TextState(asset: .downloading(receivedBytes: 3, totalBytes: 10, fraction: 0.3), language: "en", bytes: 10)
        #expect(TextState(job: .waiting(.needsModelSetup), wait: nil, download: download) == .downloading(language: "en", fraction: 0.3))
        // The queue names the missing model as its own reason too.
        #expect(TextState(job: .waiting(.queued), wait: .needsModel(nil), download: download) == .downloading(language: "en", fraction: 0.3))
        // Its files have just come: nobody has to do anything.
        #expect(TextState(job: .waiting(.needsModelSetup), wait: nil, download: nil) == .waiting(.checkingModel))
    }

    @Test func missingFilesHoldAQueuedJobBackBeforeAnythingElse() {
        let setUp = TextState.setUp(language: "en", bytes: 1, isUpdate: false)
        #expect(TextState(job: .waiting(.queued), wait: nil, download: setUp) == setUp)
        #expect(TextState(job: .waiting(.deviceBusy), wait: .lowPower, download: setUp) == setUp)
    }

    @Test func aRecordingJustSavedSaysTheSameAsEverywhere() {
        let setUp = TextState.setUp(language: "en", bytes: 1, isUpdate: false)
        func shown(_ outcome: TranscriptionOutcome, download: TextState? = nil, before: TextState? = nil) -> TextState? {
            TextState(outcome: outcome, wait: nil, download: download, before: before)
        }
        #expect(shown(.queued(engine: "P", state: .waiting(.needsModelSetup)), download: setUp) == setUp)
        #expect(shown(.noEngine, before: .chooseLanguage) == .chooseLanguage)
        #expect(shown(.noEngine) == .notStarted)
        #expect(shown(.audioOnly) == .audioOnly && shown(.noSpeech) == .noSpeech)
        // Why it was not queued is said by the notice itself.
        #expect(shown(.notQueued("Why.")) == nil)
    }

    @Test func onlyWhatWaitsForThePersonOpensASetUp() {
        let id = RecordingID("r")
        let setUp = TextState.setUp(language: "en", bytes: 1, isUpdate: false)
        #expect(SavedSetup.after(tapping: setUp, of: id, asset: .parakeet, language: "en") == .download(id, asset: .parakeet, language: "en"))
        #expect(SavedSetup.after(tapping: .chooseLanguage, of: id, asset: nil, language: nil) == .language(id))
        #expect(SavedSetup.after(tapping: .transcribing(nil), of: id, asset: .parakeet, language: "en") == nil)
    }

    /// Parakeet is asked without a language. "Recording saved" and "Import saved" ask here.
    @Test @MainActor func theConsentNamesTheLanguageAlsoForARequestWithoutOne() {
        let id = RecordingID("r")
        let setUp = TextState.setUp(language: "en-GB", bytes: 1, isUpdate: false)
        let bench = RecordBench()
        var languages = LanguageSettings()
        languages.add("en-GB")
        bench.preferences.languages = languages
        let texts = TextSetup(services: bench.services, preferences: bench.preferences, speech: nil)
        let request = bench.preferences.request(for: nil)
        #expect(request?.engine == .parakeetV3 && request?.language == nil)
        #expect(texts.setup(tapping: setUp, of: id, request: request) == .download(id, asset: .parakeet, language: "en-GB"))
        // A language of its own is named, not the usual one.
        let own = TranscriptionRequest(engine: .parakeetV3, language: "de")
        #expect(texts.setup(tapping: setUp, of: id, request: own) == .download(id, asset: .parakeet, language: "de"))
        #expect(texts.setup(tapping: .chooseLanguage, of: id, request: nil) == .language(id))
        #expect(texts.setup(tapping: .ready, of: id, request: request) == nil)
    }

    @Test func transcriptionIsOfferedOnlyWhereThePersonCanDoSomething() {
        let setUp = TextState.setUp(language: "en", bytes: 1, isUpdate: false)
        for state in [setUp, .chooseLanguage, .downloadFailed, .checkingDownload, .downloading(language: "en", fraction: 0.3)] {
            #expect(TextOffer(audioOnly: false, before: state)?.state == state)
            #expect(TextOffer(audioOnly: true, before: state) == nil, "no transcript is wanted")
        }
        for state in [nil, TextState.checkingLanguage, .unsupported(language: "zu")] {
            #expect(TextOffer(audioOnly: false, before: state) == nil)
        }
    }

    @Test func aJobSaysWhyItWaits() {
        #expect(TextState(job: .waiting(.deviceBusy), wait: .lowPower, download: nil) == .waiting(.lowPower))
        #expect(TextState(job: .waiting(.queued), wait: nil, download: nil) == .waiting(.turn))
        #expect(TextState(job: .waiting(.appNotActive), wait: nil, download: nil) == .waiting(.leftApp))
        #expect(TextState(job: .running(fraction: 0.38), wait: nil, download: nil).fraction == 0.38)
    }

    @Test func aFinishedDownloadStandsInTheWayOfNothing() {
        #expect(TextState(asset: .ready, language: "en", bytes: 1) == nil)
        #expect(TextState(asset: .preparing, language: "en", bytes: 1) == nil)
    }

    @Test func theStepsKeepTheirOrder() {
        #expect(SetupStep.allCases.map(\.rawValue) == ["language", "speech", "speakers", "tryOut", "summaries"])
        #expect(SetupStep.tryOut.next == .summaries && SetupStep.summaries.next == nil && SetupStep.tryOut.number == 4)
    }
}
