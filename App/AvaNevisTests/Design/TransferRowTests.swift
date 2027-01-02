import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

private let speech = TransferItem.speech(.parakeet, language: "en-GB")
private let pack = TransferItem.speech(.appleSpeech("de-DE"), language: "de-DE")
private let speakers = TransferItem.model(ModelCatalogue.speakersNemotron)
private let total: Int64 = 632_169_729

@MainActor private func content(
    _ state: ModelSetupState, of item: TransferItem = speech, wasArriving: Bool = false
) -> TransferContent? {
    TransferContent(item: item, state: state, bytes: total, wasArriving: wasArriving, device: "iPhone")
}

private func downloading(_ fraction: Double, total: Int64? = total) -> ModelSetupState {
    .downloading(receivedBytes: 187_400_000, totalBytes: total, fraction: fraction)
}

@Suite @MainActor struct TransferContentTests {
    private let english = LanguageNames.name("en")
    private let size = ModelSetupPresentation.bytes(total)
    private let percent = QueueWording.percent(0.3)

    @Test func nothingIsSaidAboutADownloadNobodyAskedFor() {
        for state: ModelSetupState in [
            .notInstalled, .updateRequired, .removing, .ready, .preparing,
            .failed(code: ModelSetupPresentation.removeFailedCode, message: "No."),
        ] { #expect(content(state) == nil) }
    }

    @Test func speechIsNamedByItsLanguageAndSaysWhatIsMeasured() {
        let shown = content(downloading(0.3))
        #expect(shown?.line == "Downloading \(english) · \(percent)")
        #expect(shown?.announcement == "Downloading \(english)")
        #expect(shown?.amounts == "\(ModelSetupPresentation.bytes(187_400_000)) of \(size)")
        #expect(shown?.canBeControlled == true)
        let unmeasured = content(downloading(0, total: nil))
        #expect(unmeasured?.line == "Downloading \(english)")
        #expect(unmeasured?.fraction == nil && unmeasured?.amounts == nil)
        #expect(content(.waiting(.waitingForWiFi))?.line == "Waiting for Wi-Fi · \(size)")
        #expect(content(.verifying)?.line == "Checking download…")
        let failed = content(.failed(code: "MODEL_DOWNLOAD_FAILED", message: "No."))
        #expect(failed?.line == "\(english) download failed · Try again")
        #expect(failed?.isFailed == true && failed?.canBeControlled == false)
    }

    @Test func applesPackSaysOnlyWhatTheSystemReportsAndCannotBeControlled() {
        let shown = content(downloading(0.42, total: nil), of: pack)
        #expect(shown?.line == "Apple Speech · \(QueueWording.percent(0.42))")
        #expect(shown?.amounts == nil && shown?.canBeControlled == false)
    }

    @Test func otherModelsAreNamedByWhatTheyAreFor() {
        #expect(content(downloading(0.3), of: speakers)?.line == "Speaker labels · Downloading · \(percent)")
        #expect(content(.waiting(.waitingForConnection), of: speakers)?.line == "Speaker labels · Waiting for a connection · \(size)")
        #expect(content(.ready, of: .model(ModelCatalogue.summaryGemma), wasArriving: true)?.line == "Ready for summaries")
    }

    @Test func arrivingIsNewsOnlyWhereItWasSeenOnItsWay() {
        #expect(content(.ready) == nil)
        #expect(content(.ready, wasArriving: true)?.line == "\(english) is ready")
    }

    @Test func oneRowCountsSeveralAndSaysWhenOneNeedsAttention() throws {
        let running = try #require(content(downloading(0.3)))
        let other = try #require(content(.verifying, of: speakers))
        let failed = try #require(content(.failed(code: "X", message: "No."), of: speakers))
        let finished = try #require(content(.ready, of: speakers, wasArriving: true))
        #expect(TransferSummary([]) == nil)
        #expect(TransferSummary([running])?.line == running.line)
        #expect(TransferSummary([running])?.fraction == 0.3)
        let two = TransferSummary([running, other])
        #expect(two?.line == "2 downloads")
        #expect(two?.fraction == nil && two?.needsAttention == false)
        #expect(TransferSummary([running, failed])?.line == "2 downloads · Needs attention")
        // What arrived yields to what still runs, and stands alone when nothing does.
        #expect(TransferSummary([finished, running])?.line == running.line)
        #expect(TransferSummary([finished])?.line == finished.line)
        #expect(TransferSummary([finished])?.open.isEmpty == true)
    }
}

@Suite @MainActor struct TransfersTests {
    @Test func followingShowsTheDownloadUntilItIsCancelledAndStartsNone() async {
        let store = ScriptedModelStore(separate: [:])
        let script = SettingsScript(models: store)
        let transfers = Transfers()
        #expect(!transfers.hasLoaded)
        let following = Task { await transfers.follow([speakers], services: script.services, speech: script.speech) }
        #expect(await eventually { transfers.hasLoaded })
        await store.set(downloading(0.3), of: ModelCatalogue.speakersNemotron)
        #expect(await eventually { transfers.contents(device: "iPhone").first?.fraction == 0.3 })
        await store.set(.ready, of: ModelCatalogue.speakersNemotron)
        #expect(await eventually { transfers.contents(device: "iPhone").first?.isFinished == true })
        await store.set(.notInstalled, of: ModelCatalogue.speakersNemotron)
        #expect(await eventually { transfers.contents(device: "iPhone").isEmpty })
        await store.set(.ready, of: ModelCatalogue.speakersNemotron)
        #expect(await eventually { transfers.contents(device: "iPhone").isEmpty })
        #expect(await store.installCalls == 0)
        following.cancel()
    }

    @Test func hasLoadedTracksEmptyAndSwitchedItemLists() async {
        let store = ScriptedModelStore(separate: [:])
        let script = SettingsScript(models: store)
        let transfers = Transfers()
        #expect(!transfers.hasLoaded)
        await transfers.follow([], services: script.services, speech: script.speech)
        #expect(transfers.hasLoaded)

        let first = Task { await transfers.follow([speakers], services: script.services, speech: script.speech) }
        #expect(await eventually { transfers.hasLoaded })
        first.cancel()

        // Switching to another item resets until the new item reports.
        let second = Task { await transfers.follow([speech], services: script.services, speech: script.speech) }
        #expect(await eventually { transfers.hasLoaded })
        second.cancel()
    }

    @Test func setupTransfersSpeechItemsExcludeUnrelatedSpeakerAndSummaryModels() {
        let script = SettingsScript {
            $0.systemLanguages = ScriptedSpeech.languages
            var languages = LanguageSettings()
            languages.add("en-GB")
            $0.languages = languages
            $0.wantedSpeakerModel = ModelCatalogue.speakersNemotron
            $0.wantedSummaryModel = ModelCatalogue.summaryGemma
        }
        let items = SetupTransfers.speechItems(for: script.preferences.transcriptionRequest, preferences: script.preferences)
        #expect(items == [.speech(.parakeet, language: "en-GB")])
        #expect(SetupTransfers.speechItems(for: nil, preferences: script.preferences).isEmpty)
    }
}
