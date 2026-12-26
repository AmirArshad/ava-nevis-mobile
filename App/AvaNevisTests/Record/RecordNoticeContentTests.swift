import AVCore
import Testing
@testable import AvaNevis

/// What each result says after a recording, where, and what can be done about it.
@Suite struct RecordNoticeContentTests {
    private static let id = RecordingID("20261225_120000")

    private func content(
        _ reason: CaptureEndReason = .stopped, _ outcome: TranscriptionOutcome? = nil, canOpenHistory: Bool = true
    ) -> RecordNoticeContent {
        RecordNoticeContent(
            .saved(.init(id: Self.id, duration: 65, endReason: reason, transcription: outcome)),
            device: "iPhone", canOpenHistory: canOpenHistory
        )
    }

    @Test func anOrdinaryStopIsSaidWithoutACard() {
        let content = content()
        #expect(content.place == .inline)
        #expect(content.tone == .success)
        #expect(content.title == "Recording saved")
        #expect(content.detail == "\(RecordWording.length(65)) of audio is on this iPhone.")
        #expect(content.outcome == nil)
        #expect(content.actions == [.openInHistory, .dismiss])
    }

    @Test(arguments: [
        (TranscriptionOutcome.audioOnly, StatusLine.Tone.neutral, "waveform"),
        (.noEngine, .neutral, nil),
        (.notQueued("The microphone file is damaged."), .warning, nil),
        (.queued(engine: "Parakeet v3", state: .waiting(.queued)), .neutral, "clock"),
        (.queued(engine: "Parakeet v3", state: .waiting(.deviceBusy)), .neutral, "clock"),
        (.queued(engine: "Parakeet v3", state: .waiting(.needsModelSetup)), .neutral, "clock"),
        (.queued(engine: "Parakeet v3", state: .waiting(.appNotActive)), .neutral, "clock"),
        (.queued(engine: "Parakeet v3", state: .preparing), .neutral, "hourglass"),
        (.queued(engine: "Parakeet v3", state: .running(fraction: 0.4)), .neutral, "hourglass"),
        (.queued(engine: "Parakeet v3", state: .completed), .success, nil),
        (.queued(engine: "Parakeet v3", state: .failed(code: "E", message: "No room.")), .error, nil),
        (.queued(engine: "Parakeet v3", state: .failed(code: "E", message: nil)), .error, nil),
    ] as [(TranscriptionOutcome, StatusLine.Tone, String?)])
    func everyOutcomeKeepsItsWordsAndSymbol(outcome: TranscriptionOutcome, tone: StatusLine.Tone, symbol: String?) {
        for reason in [CaptureEndReason.stopped, .inputLost] {
            let shown = content(reason, outcome)
            #expect(shown.outcome == .init(text: outcome.text(device: "iPhone"), tone: tone, symbol: symbol))
            // The save stays true, whatever became of the transcription.
            #expect(shown.title == content(reason).title)
            #expect(shown.detail == content(reason).detail)
            #expect(shown.actions == content(reason).actions)
        }
    }

    @Test(arguments: [CaptureEndReason.interruptionNotResumed, .inputLost, .storageFull, .recoveredAfterInterruption])
    func anEarlyEndStaysACardAndSaysWhy(reason: CaptureEndReason) throws {
        let content = content(reason, .noEngine)
        let why = try #require(RecordWording.endedEarly(reason, device: "iPhone"))
        #expect(content.place == .card)
        #expect(content.tone == .warning)
        #expect(content.title == "Recording ended early and was saved")
        #expect(content.detail == "\(why) \(RecordWording.length(65)) of audio is on this iPhone.")
        #expect(content.actions == [.openInHistory, .dismiss])
    }

    @Test func withoutAHistoryToOpenOnlyDismissIsLeft() {
        #expect(content(canOpenHistory: false).actions == [.dismiss])
        #expect(content(.inputLost, canOpenHistory: false).actions == [.dismiss])
    }

    @Test(arguments: [
        (RecordNotice.Problem.Remedy.recovery, [RecordNoticeContent.Action.recoverAudio, .dismiss]),
        (.settings, [.openSettings, .dismiss]),
        (.none, [.dismiss]),
    ])
    func aProblemStaysACardWithItsRemedy(remedy: RecordNotice.Problem.Remedy, actions: [RecordNoticeContent.Action]) {
        let content = RecordNoticeContent(
            .problem(.init(title: "Recording not saved", detail: "Why.", remedy: remedy)), device: "iPhone", canOpenHistory: true
        )
        #expect(content == RecordNoticeContent(.problem(.init(title: "Recording not saved", detail: "Why.", remedy: remedy)), device: "iPhone", canOpenHistory: false))
        #expect(content.place == .card)
        #expect(content.tone == .error)
        #expect(content.title == "Recording not saved")
        #expect(content.detail == "Why.")
        #expect(content.outcome == nil)
        #expect(content.actions == actions)
    }
}
