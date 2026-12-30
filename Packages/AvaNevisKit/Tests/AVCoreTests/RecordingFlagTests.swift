import Foundation
import Synchronization
import Testing
@testable import AVCore

/// From the first moment of a recording the gate lets nobody in or on.
@Suite(.timeLimit(.minutes(1))) struct RecordingFlagTests {
    private let gate = HeavyWorkGate(), job = WorkJobID(), next = WorkJobID()

    @Test func nobodyPassesTheGate() async throws {
        #expect(!gate.recording.isOn)
        gate.recording.set(true)
        #expect(await gate.tryAcquire(owner: "a", for: job) == nil)
        gate.recording.set(false)
        let lease = try #require(await gate.tryAcquire(owner: "a", for: job))
        #expect(await gate.mayGoOn(lease))
        gate.recording.set(true)
        #expect(await !gate.mayGoOn(lease))
        #expect(await gate.pass(lease, to: next) == nil)
        // It can be given back all the same, and nobody who waits gets it.
        let waiting = Task { try await gate.acquire(owner: "b", for: next) }
        while await gate.waiterCount == 0 { await Task.yield() }
        await gate.release(lease)
        #expect(await gate.holder == nil)
        #expect(await gate.waiterCount == 1)
        // The list that comes after a recording hands it over.
        gate.recording.set(false)
        await gate.arrange([next])
        #expect(try await waiting.value.job == next)
    }

    /// Whoever waits hears of it once for each recording, without holding up the one who says so.
    @Test func itsEndIsTold() {
        let count = Mutex(0), flag = RecordingFlag()
        flag.whenOver { count.withLock { $0 += 1 } }
        for isOn in [false, true, true, false, false, true, false] { flag.set(isOn) }
        #expect(count.withLock { $0 } == 2)
    }
}
