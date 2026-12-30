import Foundation
import Testing
@testable import AVCore

@Suite(.timeLimit(.minutes(1))) struct HeavyWorkGateTests {
    @Test func onlyOneHolderAtATime() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "transcription", for: WorkJobID())
        #expect(await gate.tryAcquire(owner: "summary", for: WorkJobID()) == nil)
        #expect(await gate.holder == "transcription")
        await gate.release(first)
        let second = await gate.tryAcquire(owner: "summary", for: WorkJobID())
        #expect(second != nil)
        #expect(await gate.holder == "summary")
    }

    @Test func waitersAreServedInOrder() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a", for: WorkJobID())
        let order = Recorder()
        let b = Task { let lease = try await gate.acquire(owner: "b", for: WorkJobID()); await order.add("b"); await gate.release(lease) }
        await gate.waitForWaiters(1)
        let c = Task { let lease = try await gate.acquire(owner: "c", for: WorkJobID()); await order.add("c"); await gate.release(lease) }
        await gate.waitForWaiters(2)
        await gate.release(first)
        try await b.value
        try await c.value
        #expect(await order.values == ["b", "c"])
        #expect(await gate.holder == nil)
    }

    @Test func aCancelledWaiterGivesUpItsPlace() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a", for: WorkJobID())
        let waiting = Task { try await gate.acquire(owner: "b", for: WorkJobID()) }
        await gate.waitForWaiters(1)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        await gate.release(first)
        #expect(await gate.holder == nil)
    }

    @Test func aWaiterCancelledJustBeforeItsTurnDoesNotKeepTheGate() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a", for: WorkJobID())
        let waiting = Task { try await gate.acquire(owner: "b", for: WorkJobID()) }
        await gate.waitForWaiters(1)
        await gate.release(first, rightAfterCancelling: waiting)
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        #expect(await gate.holder == nil)
    }

    @Test func releasingAStaleLeaseDoesNothing() async throws {
        let gate = HeavyWorkGate()
        let first = try await gate.acquire(owner: "a", for: WorkJobID())
        await gate.release(first)
        let second = try await gate.acquire(owner: "b", for: WorkJobID())
        await gate.release(first)
        #expect(await gate.holder == "b")
        await gate.release(second)
    }

    // MARK: Following a list

    @Test func aFreeGateIsRefusedToAJobThatIsNotFirst() async throws {
        let gate = HeavyWorkGate()
        let first = WorkJobID(), second = WorkJobID()
        await gate.arrange([first, second])
        #expect(await gate.tryAcquire(owner: "b", for: second) == nil)
        #expect(await gate.holder == nil)
        #expect(await gate.tryAcquire(owner: "a", for: first)?.job == first)
    }

    @Test func theListDecidesAndNotTheOrderOfArrival() async throws {
        let gate = HeavyWorkGate()
        let running = WorkJobID(), a = WorkJobID(), b = WorkJobID()
        await gate.arrange([running, a, b])
        let lease = try await gate.acquire(owner: "running", for: running)
        let later = Task { try await gate.acquire(owner: "b", for: b) }
        await gate.waitForWaiters(1)
        let earlier = Task { try await gate.acquire(owner: "a", for: a) }
        await gate.waitForWaiters(2)
        await gate.arrange([a, b])
        #expect(await gate.holder == "running")
        await gate.release(lease)
        let granted = try await earlier.value
        #expect(granted.job == a)
        await gate.release(granted)
        #expect(await gate.holder == nil)
        await gate.arrange([b])
        #expect(try await later.value.job == b)
    }

    @Test func aWaitingJobThatIsHeldIsToldAndCanAskAgain() async throws {
        let gate = HeavyWorkGate()
        let running = WorkJobID(), held = WorkJobID()
        await gate.arrange([running, held])
        let lease = try await gate.acquire(owner: "running", for: running)
        let waiting = Task { try await gate.acquire(owner: "held", for: held) }
        await gate.waitForWaiters(1)
        await gate.arrange([running])
        await #expect(throws: HeavyWorkGate.NotNow.self) { _ = try await waiting.value }
        await #expect(throws: HeavyWorkGate.NotNow.self) { _ = try await gate.acquire(owner: "held", for: held) }
        await gate.release(lease)
        await gate.arrange([held])
        #expect(try await gate.acquire(owner: "held", for: held).job == held)
    }

    @Test func aNewListWakesTheFirstJobOnAFreeGate() async throws {
        let gate = HeavyWorkGate()
        let absent = WorkJobID(), waiter = WorkJobID()
        await gate.arrange([absent, waiter])
        let waiting = Task { try await gate.acquire(owner: "waiter", for: waiter) }
        await gate.waitForWaiters(1)
        #expect(await gate.holder == nil)
        await gate.arrange([waiter])
        #expect(try await waiting.value.job == waiter)
    }

    @Test func theHolderGoesOnOnlyWhileItIsFirst() async throws {
        let gate = HeavyWorkGate()
        let a = WorkJobID(), b = WorkJobID()
        await gate.arrange([a, b])
        let lease = try await gate.acquire(owner: "a", for: a)
        #expect(await gate.mayGoOn(lease))
        await gate.arrange([b, a])
        #expect(await !gate.mayGoOn(lease))
        await gate.arrange([])
        #expect(await !gate.mayGoOn(lease))
        await gate.arrange([a])
        #expect(await gate.mayGoOn(lease))
        await gate.release(lease)
        #expect(await !gate.mayGoOn(lease))
    }

    @Test func anOwnerKeepsTheGateOnlyForTheFirstJob() async throws {
        let gate = HeavyWorkGate()
        let a = WorkJobID(), b = WorkJobID(), c = WorkJobID()
        await gate.arrange([a, b, c])
        let lease = try await gate.acquire(owner: "transcription", for: a)
        await gate.arrange([b, c])
        #expect(await gate.pass(lease, to: c) == nil)
        let passed = try #require(await gate.pass(lease, to: b))
        #expect(passed.job == b)
        // The old lease is worth nothing any more.
        await gate.release(lease)
        #expect(await gate.holder == "transcription")
        await gate.release(passed)
        #expect(await gate.holder == nil)
    }

    // MARK: Resting

    @Test func nobodyGetsTheGateDuringTheRest() async throws {
        let rest = Rest()
        let gate = HeavyWorkGate { await rest.sleep($0) }
        let a = WorkJobID(), b = WorkJobID()
        let lease = try await gate.acquire(owner: "a", for: a)
        let release = Task { await gate.release(lease, resting: .seconds(10)) }
        await rest.begins()
        #expect(await rest.lengths == [.seconds(10)])
        // Neither whoever comes, nor the one that had it, and a new list changes nothing.
        let waiting = Task { try await gate.acquire(owner: "b", for: b) }
        await gate.waitForWaiters(1)
        await gate.arrange([b])
        #expect(await gate.tryAcquire(owner: "b", for: b) == nil)
        await gate.arrange([a, b])
        #expect(await !gate.mayGoOn(lease))
        #expect(await gate.pass(lease, to: a) == nil)
        await gate.release(lease)
        await gate.release(lease, resting: .seconds(10))
        #expect(await gate.holder == "a")
        #expect(await rest.lengths.count == 1)
        await gate.arrange([b])
        // The rest is the device's: it does not end with the one who asked for it.
        release.cancel()
        for _ in 0..<50 { await Task.yield() }
        #expect(await gate.holder == "a")

        await rest.end()
        await release.value
        #expect(try await waiting.value.owner == "b")
    }

    private actor Rest {
        private(set) var lengths: [Duration] = []
        private var sleeper: CheckedContinuation<Void, Never>?
        func sleep(_ length: Duration) async {
            lengths.append(length)
            await withCheckedContinuation { sleeper = $0 }
        }
        func begins() async { while sleeper == nil { await Task.yield() } }
        func end() {
            sleeper?.resume()
            sleeper = nil
        }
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
