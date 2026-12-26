import AVCore
import Foundation
import Testing
@testable import AvaNevis

private let phases: [RecorderPhase] = [.idle, .starting, .recording, .paused, .interrupted, .stopping, .cancelling]
private let warnings: [RecorderWarning] = [.noAudioArriving, .storageLow, .storageCritical, .liveEncodingFailed, .writeFailed]

/// Every phase, with and without audio, with every set of warnings: 448 cases.
private let everyStatus: [RecorderStatus] = phases.flatMap { phase in
    [true, false].flatMap { arriving in
        (0..<(1 << warnings.count)).map { bits in
            let set = warnings.indices.filter { bits & (1 << $0) != 0 }.map { warnings[$0] }
            return RecorderStatus(phase: phase, audioArriving: arriving, warnings: Set(set))
        }
    }
}

@Suite struct RecordDisplayTests {
    private func display(_ status: RecorderStatus) -> RecordDisplay { RecordDisplay(status: status, device: "iPhone") }

    @Test func onlyRecordingWithArrivingAudioLooksLive() {
        #expect(everyStatus.count == 448)
        for status in everyStatus {
            let shown = display(status)
            let mayLookLive = status.phase == .recording && status.audioArriving && !status.warnings.contains(.noAudioArriving)
            #expect((shown.waveform == .live) == mayLookLive, "\(status)")
            #expect(!shown.line.text.hasPrefix("Recording") || mayLookLive, "\(status)")
            #expect(shown.line.tone != .recording || mayLookLive, "\(status)")
        }
    }

    @Test func missingAudioAlwaysWarnsAndWinsOverEveryOtherWarning() {
        for status in everyStatus where status.phase == .recording
            && (!status.audioArriving || status.warnings.contains(.noAudioArriving)) {
            let shown = display(status)
            #expect(shown.waveform == .noAudio)
            #expect(shown.concern == .noAudio)
            #expect(shown.line.tone == .warning)
            #expect(shown.line.text == (status.warnings.contains(.noAudioArriving) ? "No audio arriving" : "Waiting for audio"))
            #expect(shown.line.detail == (status.warnings.contains(.noAudioArriving)
                ? "Nothing is being recorded. Check the microphone."
                : "The recording is open, but no audio is arriving yet."))
        }
    }

    @Test func thePriorityOfTheOtherWarnings() {
        for status in everyStatus where status.phase == .paused || display(status).waveform == .live {
            let expected: RecordConcern? =
                status.warnings.contains(.writeFailed) ? .writeFailed
                : status.warnings.contains(.storageCritical) ? .storageCritical
                : status.warnings.contains(.storageLow) ? .storageLow
                : status.warnings.contains(.liveEncodingFailed) ? .liveEncodingFailed : nil
            let shown = display(status)
            #expect(shown.concern == expected)
            let prefix = status.phase == .paused ? "Paused" : "Recording"
            #expect(shown.line.text.hasPrefix(prefix))
            #expect((shown.line.tone == .warning) == (expected != nil && expected != .liveEncodingFailed))
        }
    }

    @Test func anInterruptionSpeaksWhateverElseIsWrong() {
        for status in everyStatus where status.phase == .interrupted {
            let shown = display(status)
            #expect(shown.waveform == .interrupted)
            #expect(shown.line.text == "Interrupted")
            #expect(shown.line.tone == .warning)
            #expect(shown.line.detail?.contains("gap is marked") == true)
        }
    }

    @Test func theControlsFollowThePhaseAlone() {
        for status in everyStatus {
            let expected: RecordDisplay.Controls = switch status.phase {
            case .idle: .start
            case .starting: .starting
            case .recording, .paused, .interrupted: .session
            case .stopping, .cancelling: .finishing
            }
            #expect(display(status).controls == expected)
        }
        #expect(display(RecorderStatus(phase: .starting)).line.text == "Starting")
        #expect(display(RecorderStatus(phase: .stopping)).line.text == "Saving")
        #expect(display(RecorderStatus(phase: .cancelling)).line.text == "Discarding recording")
    }
}

@Suite struct RecordWordingTests {
    private let allErrors: [RecorderError] = [
        .microphoneDenied, .invalidState(.recording), .invalidState(.idle), .storageFull,
        .startFailed("Reason."), .saveFailed("Reason."), .noAudio,
    ]
    private let actions: [RecordWording.Action] = [.start, .pause, .resume, .stop, .discard, .recover, .discardRecovered]

    @Test func everyErrorHasAMessageExceptSuperseded() {
        for action in actions {
            #expect(RecordWording.message(for: .superseded, during: action, device: "iPhone") == nil)
            for error in allErrors {
                let message = RecordWording.message(for: error, during: action, device: "iPhone")
                #expect(message?.title.isEmpty == false)
                #expect(message?.detail.isEmpty == false)
            }
        }
    }

    @Test func aFailedSaveIsNeverCalledSaved() throws {
        let message = try #require(RecordWording.message(for: .saveFailed("Disk."), during: .stop, device: "iPhone"))
        #expect(message.title == "Recording not saved")
        #expect(message.detail.contains("kept on this iPhone"))
        #expect(message.detail.contains("for recovery"))
        let discard = try #require(RecordWording.message(for: .saveFailed("Disk."), during: .discard, device: "iPhone"))
        #expect(discard.title == "Recording not discarded")
    }

    @Test func theReasonOfAFailedStartIsShown() throws {
        let message = try #require(RecordWording.message(for: .startFailed("Busy."), during: .start, device: "iPhone"))
        #expect(message.detail.contains("Busy."))
        #expect(message.detail.contains("Nothing was recorded"))
        let resume = try #require(RecordWording.message(for: .startFailed("Busy."), during: .resume, device: "iPhone"))
        #expect(!resume.detail.contains("Nothing was recorded"))
        #expect(resume.detail.contains("Audio so far is on this iPhone"))
    }

    @Test(arguments: [CaptureEndReason.interruptionNotResumed, .inputLost, .storageFull, .recoveredAfterInterruption])
    func anEarlyEndSaysSoAndIsNeverACrash(_ reason: CaptureEndReason) throws {
        let why = try #require(RecordWording.endedEarly(reason, device: "iPhone"))
        // The title says that it ended early, the text below it says why.
        let event = RecorderEvent.endedEarly(.init(recordingID: .init("1"), duration: 60, endReason: reason))
        let alert = RecordingNotifier.alert(for: event, recordingTitle: nil, isRecoverable: false, device: "iPhone")
        #expect(alert.title.contains("ended early"))
        #expect(alert.body.contains(why))
        #expect(!"\(alert.title) \(alert.body)".lowercased().contains("crash"))
    }

    @Test func anOrdinaryStopIsNotAnEarlyEnd() {
        #expect(RecordWording.endedEarly(.stopped, device: "iPhone") == nil)
    }

    @Test func timeLeftIsRoundedDown() {
        #expect(RecordWording.timeLeft(59) == "Less than a minute left")
        #expect(RecordWording.timeLeft(0) == "Less than a minute left")
        #expect(RecordWording.timeLeft(20 * 60 + 59) == "About 20 minutes left")
        #expect(RecordWording.timeLeft(6 * 3600 + 3599) == "About 6 hours left")
    }

    @Test func notificationsHideTheTitleWhenNoneIsGiven() {
        let event = RecorderEvent.endedEarly(.init(recordingID: .init("1"), duration: 60, endReason: .inputLost))
        let open = RecordingNotifier.alert(for: event, recordingTitle: "Salary talk", isRecoverable: false, device: "iPhone")
        let hidden = RecordingNotifier.alert(for: event, recordingTitle: nil, isRecoverable: false, device: "iPhone")
        #expect(open.body.contains("Salary talk"))
        #expect(!open.title.contains("Salary talk"))
        #expect(!hidden.body.contains("Salary talk"))
        #expect(hidden.title == "Recording ended early and was saved")
        #expect(hidden.body.contains("The microphone was lost"))
    }
}
