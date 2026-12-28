import AVCore
import AVIntents
import AppIntents
import Foundation
import Testing

@Suite struct IntentDeclarationTests {
    @Test func startAlwaysRunsWithTheAppInTheForeground() {
        #expect(StartRecordingIntent.supportedModes == .foreground)
        #expect(!StartRecordingIntent.supportedModes.contains(.background))
    }

    @Test func toggleAndResumeMayAskForTheForeground() {
        for modes in [ToggleRecordingIntent.supportedModes, ResumeRecordingIntent.supportedModes] {
            #expect(modes == [.background, .foreground(.dynamic)])
        }
    }

    @Test func stopPauseAndMarkNeverNeedTheScreen() {
        for modes in [StopRecordingIntent.supportedModes, PauseRecordingIntent.supportedModes, MarkMomentIntent.supportedModes] {
            #expect(modes == .background)
        }
    }

    /// What Siri says must never claim a recording when there is none.
    @Test func onlyArrivingAudioIsCalledRecording() {
        let claims: Set<RecordingReply> = [.started, .resumed]
        let others: [RecordingReply] = [
            .startedWithoutAudio, .startWaitsInApp, .startNotShown, .startWaitsForUnlock, .startNeedsSetup, .nothingToSave, .nothingRecording, .paused,
            .alreadyPaused, .notMarkedWhile(.paused), .notMarkedWhile(.interrupted), .busy(.starting), .busy(.stopping),
            .endedUnsaved,
        ]
        for reply in claims { #expect(String(localized: reply.text).hasPrefix("Recording")) }
        for reply in others {
            let text = String(localized: reply.text)
            #expect(!text.hasPrefix("Recording.") && !text.hasPrefix("Recording again"), "\(text)")
        }
        #expect(String(localized: RecordingReply.saved(65).text) == "Recording saved, 1 minute, 5 seconds.")
    }
}
