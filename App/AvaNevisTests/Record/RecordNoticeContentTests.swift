import AVCore
import Testing
@testable import AvaNevis

/// What each result says after a recording, on screen and aloud, and what can be done about it.
@Suite struct RecordNoticeContentTests {
    private static let id = RecordingID("20261225_120000")

    private func content(
        _ reason: CaptureEndReason = .stopped, _ outcome: TranscriptionOutcome? = nil, text: TextState? = nil,
        canOpenHistory: Bool = true
    ) -> RecordNoticeContent {
        RecordNoticeContent(
            .saved(.init(id: Self.id, duration: 65, endReason: reason, transcription: outcome)),
            text: text, device: "iPhone", canOpenHistory: canOpenHistory
        )
    }

    private static func job(_ state: TranscriptionJobState) -> TranscriptionOutcome {
        .queued(engine: "Parakeet v3", state: state)
    }

    struct Saved: Sendable, CustomTestStringConvertible {
        var outcome: TranscriptionOutcome?
        var text: TextState?
        var line: String?
        /// Only for what went wrong.
        var symbol: String?
        var tone: StatusLine.Tone = .neutral
        /// After the title.
        var spoken: String
        var testDescription: String { line ?? "not known yet" }
    }

    static let states: [Saved] = [
        .init(outcome: nil, text: nil, line: nil, spoken: ""),
        .init(outcome: job(.waiting(.queued)), text: .waiting(.turn), line: "Waiting for other work", spoken: " Waiting for other work."),
        .init(outcome: job(.running(fraction: 0.4)), text: .transcribing(0.4), line: "Transcribing · 40%", spoken: " Transcribing · 40%."),
        .init(outcome: job(.completed), text: .ready, line: "Transcript ready", spoken: " Transcript ready."),
        .init(outcome: .noSpeech, text: .noSpeech, line: "No speech found.", spoken: " No speech found."),
        .init(outcome: .audioOnly, text: .audioOnly, line: "Audio only", spoken: " Audio only."),
        .init(outcome: .noEngine, text: .notStarted, line: "Not transcribed yet", spoken: " Not transcribed yet."),
        .init(outcome: job(.failed(code: "E", message: "No room.")), text: .failed, line: "Couldn’t transcribe",
              symbol: "exclamationmark.triangle", tone: .warning, spoken: " Couldn’t transcribe. No room."),
        .init(outcome: .notQueued("The microphone file is damaged."), text: nil,
              line: "Not transcribed. The microphone file is damaged.", symbol: "exclamationmark.triangle",
              tone: .warning, spoken: " Not transcribed. The microphone file is damaged."),
    ]

    @Test(arguments: states)
    func aSavedRecordingIsOneRowAndOnlyAProblemHasASymbol(state: Saved) {
        let shown = content(.stopped, state.outcome, text: state.text)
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
            let shown = content(reason, state.outcome, text: state.text)
            #expect(shown.place == .row)
            #expect(shown.title == "Ended early, saved")
            #expect(shown.symbol == "exclamationmark.triangle")
            #expect(shown.tone == .warning)
            #expect(shown.detail == why)
            // Aloud: the reason in full, and what became of the transcription.
            #expect(shown.spoken == "Ended early, saved. \(why)\(state.spoken)")
            #expect(shown.actions == [.openInHistory, .dismiss])
            // Why nothing was queued, or that it failed, stays on screen.
            if state.tone == .warning {
                let notQueued = try #require(state.line)
                #expect(shown.line == "\(short)\n\(notQueued)")
            } else {
                #expect(shown.line == short)
            }
        }
    }

    @Test func aRowThatWaitsForThePersonLeadsToTheSetUp() {
        let waiting = Self.job(.waiting(.needsModelSetup))
        for text in [TextState.setUp(language: "en", bytes: 632_169_729, isUpdate: false), .chooseLanguage, .downloadFailed] {
            #expect(content(.stopped, waiting, text: text).actions == [.setUp, .dismiss])
            // The reason of an early end keeps its place, and the way on stands below it.
            let early = content(.inputLost, waiting, text: text)
            #expect(early.line == "The microphone was lost\n\(text.line(device: "iPhone"))")
            #expect(early.actions == [.setUp, .dismiss])
        }
        #expect(content(.stopped, waiting, text: .downloading(language: "en", fraction: 0.3)).actions == [.openInHistory, .dismiss])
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
