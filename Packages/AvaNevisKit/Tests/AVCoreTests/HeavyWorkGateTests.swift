import Foundation
import Testing
@testable import AVCore

@Suite(.timeLimit(.minutes(1))) struct HeavyWorkGateTests {
    @Test func onlyOneHolderAtATime() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "transcription")
        #expect(await gate.tryAcquire(owner: "summary") == nil)
        #expect(await gate.holder == "transcription")
        await gate.release(first)
        let second = await gate.tryAcquire(owner: "summary")
        #expect(second != nil)
        #expect(await gate.holder == "summary")
    }

    @Test func waitersAreServedInOrder() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a")
        let order = Recorder()
        let b = Task { let lease = try await gate.acquire(owner: "b"); await order.add("b"); await gate.release(lease) }
        await gate.waitForWaiters(1)
        let c = Task { let lease = try await gate.acquire(owner: "c"); await order.add("c"); await gate.release(lease) }
        await gate.waitForWaiters(2)
        await gate.release(first)
        try await b.value
        try await c.value
        #expect(await order.values == ["b", "c"])
        #expect(await gate.holder == nil)
    }

    @Test func aCancelledWaiterGivesUpItsPlace() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a")
        let waiting = Task { try await gate.acquire(owner: "b") }
        await gate.waitForWaiters(1)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        await gate.release(first)
        #expect(await gate.holder == nil)
    }

    @Test func aWaiterCancelledJustBeforeItsTurnDoesNotKeepTheGate() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a")
        let waiting = Task { try await gate.acquire(owner: "b") }
        await gate.waitForWaiters(1)
        await gate.release(first, rightAfterCancelling: waiting)
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        #expect(await gate.holder == nil)
    }

    @Test func releasingAStaleLeaseDoesNothing() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a")
        await gate.release(first)
        let second = try await gate.acquire(owner: "b")
        await gate.release(first)
        #expect(await gate.holder == "b")
        await gate.release(second)
    }

    private actor Recorder {
        var values: [String] = []
        func add(_ value: String) { values.append(value) }
    }
}

private extension HeavyWorkGate {
    func waitForWaiters(_ count: Int) async {
        while waiterCount < count { await Task.yield() }
    }

    /// Both in one step on the gate, so that the cancelled waiter is still in the
    /// queue when its turn comes.
    func release(_ lease: Lease, rightAfterCancelling waiting: Task<Lease, any Error>) {
        waiting.cancel()
        release(lease)
    }
}
