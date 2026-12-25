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
        DispatchQueue.global().async {
            _ = gate.ifNotRecording {
                changing.signal()
                _ = goOn.wait(timeout: .now() + 10)
            }
        }
        #expect(changing.wait(timeout: .now() + 5) == .success)
        DispatchQueue.global().async {
            gate.recordingBegins()
            began.signal()
        }
        #expect(began.wait(timeout: .now() + 0.1) == .timedOut)
        goOn.signal()
        #expect(began.wait(timeout: .now() + 5) == .success)
        #expect(!gate.ifNotRecording {})
    }
}
