#if os(iOS)
import AVFAudio
import Foundation
import Testing
@testable import AVCapture

/// Reading the audio session's notifications. Touches no session and no microphone.
/// The contexts that iOS 27 sends instead can only be made by the system, so of those
/// only their absence is tested.
@Suite(.timeLimit(.minutes(5))) struct MicrophoneNotificationTests {
    private typealias Info = MicrophoneAudioSource.NotificationInfo

    @Test func theBeginningOfAnInterruption() {
        let info = Info(interruption: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        #expect(info.wasInterrupted && !info.interruptionEnded && !info.shouldResume)
    }

    @Test(arguments: [true, false]) func theEndOfAnInterruptionCarriesTheSystemsAdvice(shouldResume: Bool) {
        let options: AVAudioSession.InterruptionOptions = shouldResume ? .shouldResume : []
        let info = Info(interruption: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: options.rawValue,
        ])
        #expect(!info.wasInterrupted && info.interruptionEnded && info.shouldResume == shouldResume)
    }

    /// Without the option there is no advice to go on.
    @Test func anEndWithoutOptionsDoesNotResume() {
        let info = Info(interruption: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        #expect(info.interruptionEnded && !info.shouldResume)
    }

    @Test func whatCannotBeReadIsNoInterruption() {
        for content: [AnyHashable: Any]? in [nil, [:], [AVAudioSessionInterruptionTypeKey: "began"], [AVAudioSessionInterruptionTypeKey: UInt(99)]] {
            let info = Info(interruption: content)
            #expect(!info.wasInterrupted && !info.interruptionEnded && !info.shouldResume)
        }
        let info = Info(Notification(name: AVAudioSession.interruptionNotification))
        #expect(!info.wasInterrupted && !info.interruptionEnded && !info.shouldResume)
    }
}
#endif
