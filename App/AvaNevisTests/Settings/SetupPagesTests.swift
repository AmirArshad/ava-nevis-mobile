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
        #expect(SetupSpeakers.detail(nemotron) == "Nemotron 3 · Best in our tests")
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
    private let part = ModelSetupState.downloading(receivedBytes: 30, totalBytes: 100, fraction: 0.3)
    private let failure = ModelSetupState.failed(code: "", message: "")

    @Test func oneDownloadSaysWhatItIsAndHowFar() {
        let speech = SetupTransfers(speech: part, language: "en-GB", bytes: 100)
        #expect(speech.line == "Downloading \(LanguageNames.name("en")) · \(QueueWording.percent(0.3))" && speech.fraction == 0.3)
        #expect(SetupTransfers(speakers: part).line == "Speakers · \(QueueWording.percent(0.3))")
        let waiting = SetupTransfers(summaries: .waiting(.waitingForWiFi))
        #expect(waiting.line == "Summaries · Waiting for Wi-Fi" && waiting.fraction == nil, "no part is invented")
    }

    @Test func severalAreCountedAndAFailureIsSaid() {
        #expect(SetupTransfers(speech: part, language: "en", speakers: part).line == "2 downloads")
        let failed = SetupTransfers(speech: failure, language: "en", speakers: part)
        #expect(failed.line == "2 downloads · Needs attention" && failed.fraction == nil)
    }

    /// Nothing that was never agreed to, or that is done, has a row.
    @Test func onlyWhatIsOnItsWayHasARow() {
        for state in [ModelSetupState.notInstalled, .ready, .preparing, .updateRequired, .removing] {
            #expect(SetupTransfers(speech: state, language: "en", speakers: state, summaries: state).line == nil)
        }
        #expect(SetupTransfers().line == nil)
    }

    @Test func aPageDoesNotRepeatItsOwnDownload() {
        let both = SetupTransfers(speakers: part, summaries: failure)
        #expect(both.besides(.speakers).line == "Summaries · Download failed")
        #expect(both.besides(.speech) == both && both.besides(nil) == both)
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
