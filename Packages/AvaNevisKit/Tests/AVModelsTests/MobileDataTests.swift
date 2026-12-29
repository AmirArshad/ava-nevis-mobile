import AVCore
@testable import AVModels
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct MobileDataTests {
    private final class Choices: Sendable {
        private let list = Mutex<[Bool]>([])
        var all: [Bool] { list.withLock { $0 } }
        func add(_ choice: Bool) { list.withLock { $0.append(choice) } }
    }

    /// Asks the store itself: its stream leaves out progress that follows too quickly.
    private func hasArrived(_ bytes: Int64, in store: PinnedModelStore) async -> Bool {
        for _ in 0..<2_000 {
            if await store.state(of: Rig.id).received ?? 0 >= bytes { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// The same download goes on with the other setting: nobody asked for it to end, so
    /// `install` does not return, and what has arrived is not fetched again.
    @Test(arguments: [1, 2]) func aRunningDownloadTakesTheOtherSetting(changes: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.stall(after: 500_000)], for: Rig.address(Rig.big))
        let choices = Choices()
        let store = try rig.store(model, onConnect: { choices.add($0) })
        let log = await StateLog(store)
        let install = Task { try await store.install(Rig.id) }
        #expect(await hasArrived(505_000, in: store))

        // Twice comes back to the first setting and must not end the download either.
        for change in 1...changes { await store.setAllowsCellular(change == 1) }
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(choices.all == [false, changes == 1])
        #expect(rig.server.requests(for: Rig.address(Rig.big)).map(\.range) == [nil, "bytes=500000-"])
        #expect(await !log.states.contains { $0.failureCode != nil })
    }

    @Test func aCancelWinsOverTheSwitch() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.stall(after: 500_000)], for: Rig.address(Rig.big))
        let store = try rig.store(model)
        let install = Task { try await store.install(Rig.id) }
        #expect(await hasArrived(505_000, in: store))
        async let change: Void = store.setAllowsCellular(true)
        async let cancel: Void = store.cancel(Rig.id)
        _ = await (change, cancel)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await store.details(of: Rig.id)?.stagedBytes ?? 0 > 0)
    }

    @Test func theSwitchAloneStartsNothing() async throws {
        let rig = try await Rig()
        let store = try rig.store(try rig.publish())
        await store.setAllowsCellular(true)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(rig.server.connectionCount == 0)
    }

    @Test func aPartialUpdateIsDeletedWithoutTheSetBesideIt() async throws {
        let rig = try await Rig()
        try await rig.store(try rig.publish()).install(Rig.id)
        let corrected = try rig.publishCorrected()
        rig.server.plan([.hangUp(after: 1_000)], for: Rig.address(Rig.correctedMil))
        let store = try rig.store(corrected)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.details(of: Rig.id)?.stagedBytes ?? 0 > 0)

        try await store.discardPartial(Rig.id)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)
        try await rig.expectUpdateRequired(store)
    }

    @Test func aPartIsNotDeletedWhileItArrives() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.stall(after: 500_000)], for: Rig.address(Rig.big))
        let store = try rig.store(model)
        let install = Task { try await store.install(Rig.id) }
        #expect(await hasArrived(505_000, in: store))
        await #expect(throws: ModelSetupError.busy) { try await store.discardPartial(Rig.id) }
        await store.cancel(Rig.id)
        _ = await install.result
        try await store.discardPartial(Rig.id)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)
        #expect(await store.state(of: Rig.id) == .notInstalled)
    }
}
