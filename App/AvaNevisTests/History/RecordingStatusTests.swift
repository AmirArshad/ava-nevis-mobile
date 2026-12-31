import AVCore
import AVModels
import Testing
@testable import AvaNevis

private let asset = SpeechAsset.tinyASR(ModelID(rawValue: "speech"))

@MainActor @Suite struct RecordingStatusTests {
    private func status(_ state: TextState, failure: (String, String?)? = nil, hasEngine: Bool = true) -> RecordingStatus {
        RecordingStatus(state, failure: failure, hasEngine: hasEngine, asset: asset, language: "en", device: "iPhone")
    }

    @Test func theLineLeadsToConsentOrToTheDownloadAndOtherwiseNowhere() {
        let setUp = status(.setUp(language: "en", bytes: 632_169_729, isUpdate: false))
        #expect(setUp.tap == .setUp(asset, language: "en"))
        #expect(setUp.text == TextState.setUp(language: "en", bytes: 632_169_729, isUpdate: false).line(device: "iPhone"))
        #expect(status(.downloadFailed).tap == .setUp(asset, language: "en"))
        for state in [TextState.downloading(language: "en", fraction: 0.3), .waitingForDownload(.waitingForWiFi, bytes: 1), .checkingDownload] {
            #expect(status(state).tap == .download(asset, language: "en"))
        }
        for state in [TextState.audioOnly, .notStarted, .chooseLanguage, .ready, .failed, .transcribing(0.5), .waiting(.turn)] {
            #expect(status(state).tap == nil)
        }
        #expect(status(.downloading(language: "en", fraction: 0.3)).fraction == 0.3)
    }

    @Test func aFailureKeepsItsReason() {
        #expect(status(.failed, failure: ("X", "The model could not be loaded.")).text == "The model could not be loaded.")
        #expect(status(.failed, failure: ("X", nil)).text == "Couldn’t transcribe")
        let answer = status(.failed, failure: (HistoryText.replacementNotConfirmedCode, nil))
        #expect(answer.text == "Transcribing again needs your answer")
        #expect(answer.tone == .warning)
    }

    @Test func aTranscriptIsReadyAndOneWithoutAnEngineIsSaidSo() {
        #expect(status(.ready).text == "Transcript ready")
        #expect(status(.ready, hasEngine: false).text == "Transcript engine unknown")
    }

    @Test func withoutTheAppsSetupTheJobAndTheLibraryCount() {
        func state(_ recording: Recording, _ job: TranscriptionJobState? = nil) -> TextState {
            RecordingStatus.of(recording, job: job, setup: nil, preferences: nil, device: "iPhone").state
        }
        #expect(state(sample("a")) == .notStarted)
        #expect(state(sample("a", audioOnly: true)) == .audioOnly)
        #expect(state(sample("a", status: .completed)) == .ready)
        #expect(state(sample("a"), .running(fraction: 0.38)) == .transcribing(0.38))
        #expect(state(sample("a"), .waiting(.needsModelSetup)) == .waiting(.checkingModel))
    }

    @Test func theBellIsForATranscriptThatIsAgreedToAndNotThere() {
        for state in [TextState.waitingForDownload(.waitingForWiFi, bytes: nil), .downloading(language: "en", fraction: 0.2),
                      .checkingDownload, .waiting(.turn), .preparing, .transcribing(0.4)] {
            #expect(TranscriptBell.isWaiting(state))
        }
        for state in [TextState.setUp(language: "en", bytes: 1, isUpdate: false), .chooseLanguage, .audioOnly, .notStarted,
                      .downloadFailed, .failed, .ready, .noSpeech] {
            #expect(!TranscriptBell.isWaiting(state))
        }
    }
}
