import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

@Suite @MainActor struct SetupSpeechTests {
    private let table = EngineTable(apple: ScriptedSpeech.languages)
    private let part = ModelSetupState.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)

    private func settings(_ languages: String...) -> LanguageSettings {
        var settings = LanguageSettings()
        for language in languages { settings.add(language) }
        return settings
    }

    private func content(_ settings: LanguageSettings, _ state: ModelSetupState?, _ table: EngineTable? = nil) -> SetupSpeech.Content {
        SetupSpeech(settings, table: table ?? self.table).content(state, table: table ?? self.table)
    }

    @Test func aSkippedLanguageIsAskedForAgain() {
        #expect(content(LanguageSettings(), nil) == .chooseLanguage)
        #expect(SetupSpeech(LanguageSettings(), table: table).title == "Transcription")
    }

    @Test func theConsentStaysTheSameCardWhileItArrives() {
        let english = settings("en-GB")
        for state in [ModelSetupState.notInstalled, .updateRequired, .removing, .failed(code: "", message: "")] {
            #expect(content(english, state) == .download(.parakeet, isArriving: false))
        }
        for state in [part, .waiting(.waitingForWiFi), .verifying] {
            #expect(content(english, state) == .download(.parakeet, isArriving: true))
        }
        #expect(content(english, .ready) == .ready(isApple: false) && content(english, .preparing) == .ready(isApple: false))
        #expect(content(english, nil) == .checking, "nothing is offered before the files were looked at")
    }

    @Test func theUsualLanguageCountsAndNotTheOthers() {
        var both = settings("en-GB", "ja-JP")
        #expect(SetupSpeech(both, table: table).asset == .parakeet)
        both.setUsual("ja-JP")
        #expect(SetupSpeech(both, table: table).asset == .appleSpeech("ja-JP"))
        #expect(content(both, .ready) == .ready(isApple: true))
    }

    @Test func aLanguageWithoutAModelIsSaidOnlyForCertain() {
        #expect(content(settings("zu"), nil) == .unsupported("zu"))
        #expect(content(settings("ja"), nil, EngineTable(apple: nil)) == .checking)
    }

    @Test func whatAnEarlierVersionChoseIsShownAsItIs() {
        let parakeet = LanguageSettings.reading(engine: .parakeetV3, language: nil, firstLaunchDone: true)
        let speech = SetupSpeech(parakeet, table: table)
        #expect(speech.asset == .parakeet && speech.readyLine == "Transcription is ready")
        // Without a model there is nothing to agree to before the language is chosen.
        #expect(content(.reading(engine: nil, language: "fa", firstLaunchDone: true), nil) == .chooseLanguage)
    }

    @Test func theCountryIsLeftOut() {
        let speech = SetupSpeech(settings("en-GB"), table: table)
        #expect(speech.title == "\(LanguageNames.name("en")) transcription")
        #expect(speech.readyLine == "\(LanguageNames.name("en")) is ready")
    }
}

@Suite @MainActor struct SetupSpeakersTests {
    private let nemotron = ModelCatalogue.speakersNemotron
    private let community = ModelCatalogue.speakers

    @Test func theSizeIsWhatIsStillToCome() {
        #expect(SetupSpeakers.title(nemotron, bytes: 123_700_000, isHere: false) == "Up to 8 speakers · \(ModelSetupPresentation.bytes(123_700_000))")
        #expect(SetupSpeakers.title(community, bytes: nil, isHere: false) == "No speaker limit")
        #expect(SetupSpeakers.title(community, bytes: 21_600_000, isHere: true) == "No speaker limit")
    }

    @Test func theMainButtonFollowsTheSelection() {
        #expect(SetupSpeakers.next(selected: nil, state: nil, chosen: nil) == .nothing)
        #expect(SetupSpeakers.next(selected: nemotron, state: .notInstalled, chosen: nil) == .nothing, "its card has the button")
        #expect(SetupSpeakers.next(selected: nemotron, state: .waiting(.waitingForWiFi), chosen: nil) == .goOn)
        #expect(SetupSpeakers.next(selected: nemotron, state: .ready, chosen: community) == .use)
        #expect(SetupSpeakers.next(selected: nemotron, state: .ready, chosen: nemotron) == .goOn)
        #expect(SetupSpeakers.next(selected: nemotron, state: .failed(code: "", message: ""), chosen: nil) == .nothing)
    }
}

@Suite @MainActor struct SetupTransfersTests {
    @Test func aPageShowsTheDownloadsOfTheOthers() {
        let script = SettingsScript { $0.systemLanguages = ScriptedSpeech.languages }
        #expect(SetupTransfers.items(script.preferences, on: .tryOut).isEmpty)
        script.preferences.languages.add("en-GB")
        script.preferences.wantedSpeakerModel = ModelCatalogue.speakersNemotron
        script.preferences.wantedSummaryModel = ModelCatalogue.summaryBonsai
        let speech = TransferItem.speech(.parakeet, language: "en-GB")
        let speakers = [TransferItem.model(ModelCatalogue.speakers), .model(ModelCatalogue.speakersNemotron)]
        let summaries = TransferItem.model(ModelCatalogue.summaryBonsai)
        #expect(SetupTransfers.items(script.preferences, on: .speakers) == [speech, summaries])
        #expect(SetupTransfers.items(script.preferences, on: .tryOut) == [speech] + speakers + [summaries])
        #expect(SetupTransfers.items(script.preferences, on: .summaries) == [speech] + speakers)
    }
}

@Suite @MainActor struct SetupSummariesTests {
    private let bonsai = ModelCatalogue.summaryBonsai
    private let gemma = ModelCatalogue.summaryGemma
    private let part = ModelSetupState.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)

    private func content(
        _ language: String? = "en-GB", writer: SummaryWriter = .apple, wanted: ModelID? = nil,
        apple: SummaryAvailability = .deviceNotEligible, fit: SummaryModelFit = .fits, states: [ModelID: ModelSetupState] = [:]
    ) -> SetupSummaries {
        SetupSummaries(language: language, writer: writer, wanted: wanted, apple: apple, fit: fit, states: states)
    }

    @Test func withoutALanguageNothingIsSuggested() {
        let content = content(nil, apple: .ready)
        #expect(content.main(selected: nil, states: [:]) == .chooseLanguage)
        #expect(content.suggestion == nil && content.current == nil && content.notice == nil)
    }

    @Test func aChoiceThatWorksIsShownAndNothingElse() {
        let apple = content(apple: .ready)
        #expect(apple.current == .apple && apple.suggestion == nil && apple.main(selected: nil, states: [:]) == .done)
        let states = [gemma: ModelSetupState.ready]
        let own = content(writer: .downloaded(gemma), states: states)
        #expect(own.current == .downloaded(gemma) && own.notice == nil && own.main(selected: nil, states: states) == .done)
    }

    @Test func appleIsOfferedOnlyInPlaceOfAChoiceThatDoesNotWork() {
        let gone = content(writer: .downloaded(gemma), apple: .ready, states: [gemma: .notInstalled])
        #expect(gone.offersApple && gone.current == nil && gone.main(selected: nil, states: [:]) == .useApple)
        #expect(gone.main(selected: bonsai, states: [:]) == .none, "the selected download has its own button")
    }

    @Test func theReasonAndTheDownloadForTheLanguageComeTogether() {
        let english = content(apple: .turnedOff)
        #expect(english.notice?.directions != nil && english.suggestion == bonsai && english.main(selected: nil, states: [:]) == .none)
        let persian = content("fa", apple: .unsupportedLanguage("fa"))
        #expect(persian.notice?.reason.contains(LanguageNames.name("fa")) == true && persian.suggestion == gemma)
        #expect(content(apple: .notReady).notice?.canCheckAgain == true)
    }

    @Test func aModelThatIsHereIsTakenWithoutADownload() {
        let states = [bonsai: ModelSetupState.ready]
        #expect(content(states: states).main(selected: bonsai, states: states) == .use(bonsai))
        #expect(content(states: states).main(selected: nil, states: states) == .none)
    }

    @Test func onceAgreedToTheSetupCanEndAtOnce() {
        let content = content(wanted: bonsai, states: [bonsai: part])
        #expect(content.arriving == bonsai && content.suggestion == nil && content.main(selected: bonsai, states: [bonsai: part]) == .done)
    }

    @Test func tooLittleMemoryOffersNoDownload() {
        let content = content(fit: .tooLittleMemory)
        #expect(content.suggestion == nil && content.explanation != nil && content.main(selected: nil, states: [:]) == .done)
        #expect(self.content(writer: .downloaded(bonsai), fit: .tooLittleMemory, states: [bonsai: .ready]).current == nil)
    }
}

@Suite @MainActor struct SetupValueTests {
    private let part = ModelSetupState.downloading(receivedBytes: 30, totalBytes: 100, fraction: 0.3)
    private let model = ModelCatalogue.summaryBonsai

    @Test func aDownloadIsOneShortWord() {
        #expect(SetupValue.files(.ready) == "On device" && SetupValue.files(.notInstalled) == "Not set up")
        #expect(SetupValue.files(part) == QueueWording.percent(0.3))
        #expect(SetupValue.files(.waiting(.waitingForWiFi)) == "Waiting for Wi-Fi")
        #expect(SetupValue.files(.failed(code: "", message: "")) == "Download failed")
    }

    @Test func transcriptionFollowsTheLanguage() {
        #expect(SetupValue.speech(.chooseLanguage, nil) == "Not set up")
        #expect(SetupValue.speech(.unsupported("zu"), nil) == "Not available")
        #expect(SetupValue.speech(.download(.parakeet, isArriving: true), part) == QueueWording.percent(0.3))
    }

    @Test func speakersWithoutAChoiceAreNotSetUp() {
        #expect(SetupValue.speakers(nil, nil, isChosen: false) == "Not set up")
        #expect(SetupValue.speakers(ModelCatalogue.speakers, .ready, isChosen: true) == "On device")
        #expect(SetupValue.speakers(ModelCatalogue.speakers, .ready, isChosen: false) == "Choose a model")
    }

    @Test func summariesSayTheSystemsModelOrTheDownload() {
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .ready, state: nil) == "On device")
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .turnedOff, state: nil) == "Off")
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .deviceNotEligible, state: nil) == "Not set up")
        #expect(SetupValue.summaries(.apple, wanted: model, apple: .ready, state: part) == QueueWording.percent(0.3))
        #expect(SetupValue.summaries(.downloaded(model), wanted: nil, apple: .turnedOff, state: .ready) == "On device")
    }

    @Test func theTryOutSaysWhereItsTextStands() {
        #expect(SetupValue.tryOut(nil, device: "iPhone") == "Not tried yet")
        #expect(SetupValue.tryOut(nil, hasRecordings: true, device: "iPhone") == "Done", "as the row in Settings counts it")
        #expect(SetupValue.tryOut(.ready, device: "iPhone") == "Transcript ready")
        var recording = Recording(id: RecordingID("r1"), title: "Try-out", date: .now, duration: 4)
        recording.transcription = .pending
        #expect(TextState(recording, job: nil) == .notStarted && TextState(recording, job: .running(fraction: 0.4)) == .transcribing(0.4))
        recording.audioOnly = true
        #expect(TextState(recording, job: nil) == .audioOnly)
    }
}

@Suite struct SetupFooterTests {
    @Test func theFooterScrollsWithLargeTextAndWhereItWouldTakeHalfThePage() {
        #expect(!SetupFooter.scrolls(isLargeText: false, footer: 140, page: 600))
        #expect(SetupFooter.scrolls(isLargeText: true, footer: 140, page: 600))
        #expect(SetupFooter.scrolls(isLargeText: false, footer: 160, page: 300))
        #expect(!SetupFooter.scrolls(isLargeText: false, footer: 0, page: 0), "before it was measured")
    }
}

@Suite @MainActor struct SetupDownloadTests {
    @Test func aCardThatLeavesDoesNotTakeTheButtonOfTheNext() {
        let download = SetupDownload()
        let (first, second) = (UUID(), UUID())
        download.offer(SetupAction(title: "Download 1") {}, by: first)
        download.offer(SetupAction(title: "Download 2") {}, by: second)
        download.withdraw(by: first)
        #expect(download.action?.title == "Download 2")
        download.withdraw(by: second)
        #expect(download.action == nil)
    }
}

@Suite @MainActor struct SummaryModelValueTests {
    @Test func settingsNamesApplesModelOnlyWhereItWorks() {
        #expect(SetupValue.summaryModel(.apple, apple: .ready) == "Apple Intelligence")
        #expect(SetupValue.summaryModel(.apple, apple: nil) == "Apple Intelligence", "before the system has answered")
        for problem in [SummaryAvailability.deviceNotEligible, .turnedOff, .unsupportedLanguage("fa"), .notReady] {
            let steps = SetupValue.summaries(.apple, wanted: nil, apple: problem, state: nil)
            #expect(SetupValue.summaryModel(.apple, apple: problem) == steps && steps != "Apple Intelligence")
        }
    }
}

@Suite @MainActor struct SetupProgressTests {
    private func progress(
        language: String? = "en", speech: SetupSpeech.Content = .ready(isApple: false), speakers: ModelID? = ModelCatalogue.speakers,
        speakerState: ModelSetupState? = .ready, hasRecordings: Bool? = true, writer: SummaryWriter = .apple,
        writerState: ModelSetupState? = nil, apple: SummaryAvailability? = .ready, fits: Bool = true
    ) -> SetupProgress {
        SetupProgress(
            language: language, speech: speech, speakers: speakers, speakerState: speakerState, hasRecordings: hasRecordings,
            writer: writer, writerState: writerState, apple: apple, summariesFit: fits
        )
    }

    @Test func theRowSaysAtAGlanceWhetherSomethingIsOpen() {
        #expect(progress().line == "Done")
        #expect(progress(speakers: nil, hasRecordings: false).line == "3 of 5 done")
        #expect(progress(language: nil, speech: .chooseLanguage, speakers: nil, hasRecordings: false, apple: .turnedOff).line == "0 of 5 done")
        #expect(progress(hasRecordings: nil).line == "Checking" && progress(speakerState: nil).line == "Checking")
    }

    @Test func aModelCountsOnceItCanBeUsed() {
        let bonsai = SummaryWriter.downloaded(ModelCatalogue.summaryBonsai)
        #expect(progress(speakerState: .notInstalled).line == "4 of 5 done")
        #expect(progress(writer: bonsai, writerState: .verifying).line == "4 of 5 done")
        #expect(progress(writer: bonsai, writerState: .ready, apple: .deviceNotEligible).line == "Done")
    }

    @Test func whatThisDeviceCannotDoIsNotLeftOpen() {
        #expect(progress(apple: .deviceNotEligible, fits: false).line == "Done")
        #expect(progress(apple: .deviceNotEligible).line == "4 of 5 done")
    }
}
