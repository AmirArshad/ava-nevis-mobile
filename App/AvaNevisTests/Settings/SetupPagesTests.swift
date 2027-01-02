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

    private let part = ModelSetupState.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)
    private let failure = ModelSetupState.failed(code: "", message: "")

    private func shown(kept: ModelID? = nil, chosen: ModelID? = nil, wanted: ModelID? = nil, _ one: ModelSetupState, _ two: ModelSetupState) -> ModelID {
        SetupSpeakers.shown(kept: kept, chosen: chosen, wanted: wanted, states: [community: one, nemotron: two])
    }

    @Test func thePageIsAboutOneModel() {
        #expect(shown(.notInstalled, .notInstalled) == nemotron)
        #expect(shown(chosen: community, .ready, .notInstalled) == community, "who uses it sees nothing else")
        #expect(shown(.ready, .notInstalled) == community, "what is here comes before a download")
        // What is on its way is shown, also beside a choice.
        #expect(shown(wanted: community, part, part) == community)
        #expect(shown(chosen: community, wanted: nemotron, .ready, part) == nemotron)
    }

    /// Community-1 came first and is here, and the page still says what became of the download.
    @Test func aDownloadThatStoppedStaysOnThePageItWasStartedFrom() {
        #expect(shown(kept: nemotron, .ready, .notInstalled) == nemotron)
        #expect(shown(kept: community, failure, .notInstalled) == community)
        #expect(shown(.ready, failure) == nemotron, "also when the page is opened again")
    }

    @Test func theMainButtonFollowsTheState() {
        #expect(SetupSpeakers.next(nemotron, state: nil, chosen: nil) == .nothing)
        #expect(SetupSpeakers.next(nemotron, state: .notInstalled, chosen: nil) == .nothing, "its card has the button")
        #expect(SetupSpeakers.next(nemotron, state: .waiting(.waitingForWiFi), chosen: nil) == .goOn)
        #expect(SetupSpeakers.next(nemotron, state: .ready, chosen: community) == .use)
        #expect(SetupSpeakers.next(nemotron, state: .ready, chosen: nemotron) == .goOn)
        #expect(SetupSpeakers.next(nemotron, state: failure, chosen: nil) == .nothing)
    }

    /// The download runs for one transcript, and the page is opened from another.
    @Test func aSecondTranscriptIsAskedForByTheMainButton() {
        #expect(SetupSpeakers.next(nemotron, state: part, chosen: nil, canLabel: true) == .label)
        #expect(SetupSpeakers.next(nemotron, state: .notInstalled, chosen: nil, canLabel: true) == .nothing, "the download asks for it")
        #expect(SetupSpeakers.next(nemotron, state: .ready, chosen: nil, canLabel: true) == .use)
        #expect(!LabellingNote.isTrue(part, isAskedFor: false), "nothing has asked for its labels")
        #expect(!LabellingNote.isTrue(nil, isAskedFor: false))
        #expect(LabellingNote.isTrue(part, isAskedFor: true))
        for state in [ModelSetupState.notInstalled, failure, .ready] { #expect(LabellingNote.isTrue(state, isAskedFor: false)) }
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
        _ language: String? = "en-GB", writer: SummaryWriter = .apple, wanted: ModelID? = nil, kept: ModelID? = nil,
        apple: SummaryAvailability = .deviceNotEligible, fit: SummaryModelFit = .fits, states: [ModelID: ModelSetupState] = [:]
    ) -> SetupSummaries {
        SetupSummaries(language: language, writer: writer, wanted: wanted, kept: kept, apple: apple, fit: fit, states: states)
    }

    @Test func withoutALanguageNothingIsSuggested() {
        let content = content(nil, apple: .ready)
        #expect(content.main([:]) == .chooseLanguage)
        #expect(content.suggestion == nil && content.current == nil && content.notice == nil)
    }

    @Test func aChoiceThatWorksIsShownAndNothingElse() {
        let apple = content(apple: .ready)
        #expect(apple.current == .apple && apple.suggestion == nil && apple.main([:]) == .done)
        let states = [gemma: ModelSetupState.ready]
        let own = content(writer: .downloaded(gemma), states: states)
        #expect(own.current == .downloaded(gemma) && own.notice == nil && own.main(states) == .done)
    }

    @Test func appleIsOfferedOnlyInPlaceOfAChoiceThatDoesNotWork() {
        let gone = content(writer: .downloaded(gemma), apple: .ready, states: [gemma: .notInstalled])
        #expect(gone.offersApple && gone.current == nil && gone.main([:]) == .useApple)
        #expect(gone.suggestion == nil, "one recommendation, and it needs no download")
    }

    @Test func theReasonAndTheDownloadForTheLanguageComeTogether() {
        let english = content(apple: .turnedOff)
        #expect(english.notice?.directions != nil && english.suggestion == bonsai && english.main([:]) == .none)
        let persian = content("fa", apple: .unsupportedLanguage("fa"))
        #expect(persian.notice?.reason.contains(LanguageNames.name("fa")) == true && persian.suggestion == gemma)
        #expect(content(apple: .notReady).notice?.canCheckAgain == true)
    }

    @Test func aModelThatIsHereIsTakenWithoutADownload() {
        let states = [gemma: ModelSetupState.ready]
        #expect(content(states: states).main(states) == .use(gemma))
        // Its Persian is not good, and what is here does not change that.
        #expect(content("fa", states: [bonsai: .ready]).suggestion == gemma)
    }

    @Test func aChosenModelThatIsGoneIsSetUpAgain() {
        #expect(content(writer: .downloaded(gemma), states: [gemma: .notInstalled, bonsai: .ready]).suggestion == gemma)
    }

    @Test func onceAgreedToTheSetupCanEndAtOnce() {
        let content = content(wanted: bonsai, states: [bonsai: part])
        #expect(content.arriving == bonsai && content.suggestion == nil && content.main([bonsai: part]) == .done)
    }

    @Test func aDownloadThatFailedStaysOnThePageItWasStartedFrom() {
        let failed = [gemma: ModelSetupState.failed(code: "", message: "")]
        #expect(content(kept: gemma, states: failed).suggestion == gemma)
        #expect(content(kept: gemma, apple: .ready, states: failed).current == .apple, "what works comes first")
    }

    @Test func tooLittleMemoryOffersNoDownload() {
        let content = content(fit: .tooLittleMemory)
        #expect(content.suggestion == nil && content.explanation != nil && content.main([:]) == .done)
        #expect(self.content(writer: .downloaded(bonsai), fit: .tooLittleMemory, states: [bonsai: .ready]).current == nil)
    }
}

@Suite @MainActor struct SetupValueTests {
    private let part = ModelSetupState.downloading(receivedBytes: 30, totalBytes: 100, fraction: 0.3)
    private let model = ModelCatalogue.summaryBonsai

    @Test func aDownloadIsOneShortWord() {
        #expect(SetupValue.files(.ready) == "On device" && SetupValue.files(.notInstalled) == "Off")
        #expect(SetupValue.files(part) == QueueWording.percent(0.3))
        #expect(SetupValue.files(.waiting(.waitingForWiFi)) == "Waiting for Wi-Fi")
        #expect(SetupValue.files(.failed(code: "", message: "")) == "Download failed")
    }

    @Test func transcriptionFollowsTheLanguage() {
        #expect(SetupValue.speech(.chooseLanguage, nil) == "Off")
        #expect(SetupValue.speech(.unsupported("zu"), nil) == "Not available")
        #expect(SetupValue.speech(.download(.parakeet, isArriving: true), part) == QueueWording.percent(0.3))
    }

    @Test func speakersWithoutAChoiceAreOff() {
        #expect(SetupValue.speakers(nil, nil, isChosen: false) == "Off")
        #expect(SetupValue.speakers(ModelCatalogue.speakers, .ready, isChosen: true) == "On device")
        #expect(SetupValue.speakers(ModelCatalogue.speakers, .ready, isChosen: false) == "Off")
    }

    @Test func summariesSayTheSystemsModelOrTheDownload() {
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .ready, fit: .fits, state: nil) == "On device")
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .turnedOff, fit: .fits, state: nil) == "Off")
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .deviceNotEligible, fit: .fits, state: nil) == "Off")
        #expect(SetupValue.summaries(.apple, wanted: model, apple: .ready, fit: .fits, state: part) == QueueWording.percent(0.3))
        #expect(SetupValue.summaries(.downloaded(model), wanted: nil, apple: .turnedOff, fit: .fits, state: .ready) == "On device")
        // Nothing can write one here, also not a model that was chosen on another device.
        #expect(SetupValue.summaries(.apple, wanted: nil, apple: .deviceNotEligible, fit: .tooLittleMemory, state: nil) == "Not available")
        #expect(SetupValue.summaries(.downloaded(model), wanted: nil, apple: .deviceNotEligible, fit: .unknown, state: .notInstalled) == "Not available")
    }

    @Test func theTryOutSaysWhereItsTextStands() {
        #expect(SetupValue.tryOut(nil, hasRecordings: nil, device: "iPhone") == "Checking")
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
        #expect(SetupValue.summaryModel(.apple, apple: .ready, fit: .fits) == "Apple Intelligence")
        #expect(SetupValue.summaryModel(.apple, apple: nil, fit: .fits) == "Apple Intelligence", "before the system has answered")
        for problem in [SummaryAvailability.deviceNotEligible, .turnedOff, .unsupportedLanguage("fa"), .notReady] {
            let steps = SetupValue.summaries(.apple, wanted: nil, apple: problem, fit: .fits, state: nil)
            #expect(SetupValue.summaryModel(.apple, apple: problem, fit: .fits) == steps && steps != "Apple Intelligence")
        }
    }
}

@Suite @MainActor struct ConsentStorageTextTests {
    @Test func formatsCompactStorageSummaryForEveryCombination() {
        let needed = Int64(1_300_000_000)
        let free = Int64(48_000_000_000)
        let neededText = ModelSetupPresentation.bytes(needed)
        let freeText = ModelSetupPresentation.bytes(free)

        let both = ConsentStorageText.summary(needed: needed, free: free)
        #expect(both.primary == "Needs \(neededText) free to install")
        #expect(both.secondary == "\(freeText) available")

        let noFree = ConsentStorageText.summary(needed: needed, free: nil)
        #expect(noFree.primary == "Needs \(neededText) free to install")
        #expect(noFree.secondary == "Available space not reported by the system.")

        let onlyFree = ConsentStorageText.summary(needed: nil, free: free)
        #expect(onlyFree.primary == "\(freeText) available")
        #expect(onlyFree.secondary == nil)

        let neither = ConsentStorageText.summary(needed: nil, free: nil)
        #expect(neither.primary == "Available space not reported by the system.")
        #expect(neither.secondary == nil)
    }
}
