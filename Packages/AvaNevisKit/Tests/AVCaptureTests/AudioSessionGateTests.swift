import Foundation
import Testing
@testable import AVCapture

@Suite struct AudioSessionGateTests {
    private struct Refused: Error {}

    @Test func playbackChangesTheSessionOnlyBetweenRecordings() {
        let gate = AudioSessionGate()
        var changes = 0
        #expect(gate.ifNotRecording { changes += 1 })
        gate.recordingBegins()
        #expect(!gate.ifNotRecording { changes += 1 })
        // The next recording begins before the last one has let go.
        gate.recordingBegins()
        gate.recordingEnded()
        #expect(!gate.ifNotRecording { changes += 1 })
        gate.recordingEnded()
        #expect(gate.ifNotRecording { changes += 1 })
        #expect(changes == 2)
    }

    @Test func aFailedChangeLeavesTheGateOpen() {
        let gate = AudioSessionGate()
        #expect(throws: Refused.self) { try gate.ifNotRecording { throw Refused() } }
        gate.recordingBegins()
        #expect(!gate.ifNotRecording {})
    }

    @Test func aRecordingWaitsForAChangeThatHasBegun() {
        let gate = AudioSessionGate()
        let changing = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), began = DispatchSemaphore(value: 0)
        // Threads of their own: the shared queues can be busy for seconds while the
        // other suites run beside this one, and the test must not depend on them.
        Thread.detachNewThread {
            _ = gate.ifNotRecording {
                changing.signal()
                _ = goOn.wait(timeout: .now() + 120)
            }
        }
        guard changing.wait(timeout: .now() + 60) == .success else {
            Issue.record("The change never began")
            goOn.signal()
            return
        }
        Thread.detachNewThread {
            gate.recordingBegins()
            began.signal()
        }
        #expect(began.wait(timeout: .now() + 0.1) == .timedOut)
        goOn.signal()
        #expect(began.wait(timeout: .now() + 60) == .success)
        #expect(!gate.ifNotRecording {})
    }
}
