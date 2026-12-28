import AVCore
import Testing
@testable import AvaNevis

/// What each result says after a recording, on screen and aloud, and what can be done about it.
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

    private static func job(_ state: TranscriptionJobState) -> TranscriptionOutcome {
        .queued(engine: "Parakeet v3", state: state)
    }

    struct Saved: Sendable, CustomTestStringConvertible {
        var outcome: TranscriptionOutcome?
        var line: String?
        var symbol: String
        var tone: StatusLine.Tone
        /// After the title.
        var spoken: String
        var testDescription: String { line ?? "not known yet" }
    }

    static let states: [Saved] = [
        .init(outcome: nil, line: nil, symbol: "checkmark.circle", tone: .success, spoken: ""),
        .init(outcome: job(.waiting(.queued)), line: "Waiting to transcribe", symbol: "clock", tone: .neutral,
              spoken: " Waiting to transcribe on this iPhone with Parakeet v3."),
        .init(outcome: job(.waiting(.deviceBusy)), line: "Waiting to transcribe", symbol: "clock", tone: .neutral,
              spoken: " Waiting to transcribe on this iPhone with Parakeet v3."),
        .init(outcome: job(.waiting(.needsModelSetup)), line: "Set up Parakeet v3 to transcribe", symbol: "gearshape",
              tone: .neutral, spoken: " Waiting to be transcribed. Set up Parakeet v3 in Settings first."),
        .init(outcome: job(.waiting(.appNotActive)), line: "Transcription paused", symbol: "pause.circle", tone: .neutral,
              spoken: " Transcription paused. Continues while AvaNevis is open."),
        .init(outcome: job(.preparing), line: "Transcribing…", symbol: "hourglass", tone: .neutral,
              spoken: " Transcribing on this iPhone with Parakeet v3."),
        .init(outcome: job(.running(fraction: 0.4)), line: "Transcribing…", symbol: "hourglass", tone: .neutral,
              spoken: " Transcribing on this iPhone with Parakeet v3."),
        .init(outcome: job(.completed), line: "Transcript ready", symbol: "checkmark.circle", tone: .success,
              spoken: " Transcribed on this iPhone with Parakeet v3."),
        .init(outcome: .noSpeech, line: "No speech transcribed", symbol: "text.bubble", tone: .neutral,
              spoken: " No speech transcribed."),
        .init(outcome: .audioOnly, line: "Audio only", symbol: "waveform", tone: .neutral,
              spoken: " Audio only, not transcribed."),
        .init(outcome: .noEngine, line: "Choose an engine to transcribe", symbol: "gearshape", tone: .neutral,
              spoken: " Not transcribed yet. Choose an engine in Settings."),
        .init(outcome: job(.failed(code: "E", message: "No room.")), line: "Transcription failed",
              symbol: "exclamationmark.triangle", tone: .warning, spoken: " Transcription failed. No room."),
        .init(outcome: job(.failed(code: "E", message: nil)), line: "Transcription failed",
              symbol: "exclamationmark.triangle", tone: .warning, spoken: " Transcription failed."),
        .init(outcome: .notQueued("The microphone file is damaged."),
              line: "Not transcribed. The microphone file is damaged.", symbol: "exclamationmark.triangle",
              tone: .warning, spoken: " Not transcribed. The microphone file is damaged."),
    ]

    @Test(arguments: states)
    func aSavedRecordingIsOneRowWithOneSymbol(state: Saved) {
        let shown = content(.stopped, state.outcome)
        #expect(shown.place == .row)
        #expect(shown.title == "Recording saved")
        #expect(shown.line == state.line)
        #expect(shown.symbol == state.symbol)
        #expect(shown.tone == state.tone)
        #expect(shown.detail == nil)
        #expect(shown.spoken == "Recording saved." + state.spoken)
        #expect(shown.actions == [.openInHistory, .dismiss])
    }

    @Test(arguments: [
        (CaptureEndReason.interruptionNotResumed, "Interrupted and couldn’t continue"),
        (.inputLost, "The microphone was lost"),
        (.storageFull, "Couldn’t write audio to storage"),
        (.recoveredAfterInterruption, "Cut off before you stopped it"),
    ])
    func anEarlyEndIsACautionThatSaysWhy(reason: CaptureEndReason, short: String) throws {
        let why = try #require(RecordWording.endedEarly(reason, device: "iPhone"))
        for state in Self.states {
            let shown = content(reason, state.outcome)
            #expect(shown.place == .row)
            #expect(shown.title == "Ended early, saved")
            #expect(shown.symbol == "exclamationmark.triangle")
            #expect(shown.tone == .warning)
            #expect(shown.detail == why)
            // Aloud: the reason in full, and what became of the transcription.
            #expect(shown.spoken == "Ended early, saved. \(why)\(state.spoken)")
            #expect(shown.actions == [.openInHistory, .dismiss])
            // Why nothing was queued is kept nowhere else, so it stays on screen.
            if case .notQueued = state.outcome {
                let notQueued = try #require(state.line)
                #expect(shown.line == "\(short)\n\(notQueued)")
            } else {
                #expect(shown.line == short)
            }
        }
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
        let problem = RecordNotice.problem(.init(title: "Recording not saved", detail: "Why.", remedy: remedy, technical: "E 1"))
        let content = RecordNoticeContent(problem, device: "iPhone", canOpenHistory: true)
        #expect(content == RecordNoticeContent(problem, device: "iPhone", canOpenHistory: false))
        #expect(content.place == .card)
        #expect(content.tone == .error)
        #expect(content.symbol == "xmark.octagon.fill")
        #expect(content.title == "Recording not saved")
        #expect(content.line == "Why.")
        #expect(content.spoken == "Recording not saved Why.")
        #expect(content.technical == "E 1")
        #expect(content.actions == actions)
    }
}
