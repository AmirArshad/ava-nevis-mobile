import AVCore
@testable import AVModels
import Foundation
import Synchronization
import Testing

/// What happens to a download when the app is left, ended by the system or swiped away. The tasks of
/// the system are a stand-in here; the session itself is in `BackgroundTransferTests`.
@Suite(.timeLimit(.minutes(1))) struct WithoutTheAppTests {
    private static let data = Rig.contents()[1].data
    private static let size: (size: Int64, above: Int64) = (100_000, 1)

    /// Eight parts of 100 kB of one file of 2 MB are with the system, and the app was killed.
    private struct Killed {
        var rig: Rig
        var model: PinnedModel
        var parts: [PartRequest]
        var ids: [PartID] { parts.map(\.id) }

        /// Puts whole parts where the system's deliveries go.
        func arrive(_ indices: some Sequence<Int>, damaged: Bool = false) throws -> [PartID: PartFate] {
            var fates: [PartID: PartFate] = [:]
            for index in indices {
                let id = parts[index].id, start = data.startIndex + Int(id.offset)
                let bytes = damaged ? Data(count: 100_000) : data[start..<start + 100_000]
                try bytes.write(to: rig.files.part(id, of: model))
                fates[id] = .arrived
            }
            return fates
        }

        func store(
            _ transfer: FakeTransfer, freeBytes: Int64? = nil, allowsCellular: Bool = true,
            checkpoint: (@Sendable (PinnedModelStore.Step) throws -> Void)? = nil, beforeUseCheck: @escaping @Sendable () async -> Void = {}
        ) throws -> PinnedModelStore {
            try rig.store(
                model, freeBytes: freeBytes, parts: size, transfer: transfer, allowsCellular: allowsCellular,
                checkpoint: checkpoint, beforeUseCheck: beforeUseCheck
            )
        }
        var committed: Int64? { rig.entry(model, Rig.big)?.committed }
    }

    private func killed(mirror: Bool = false) async throws -> Killed {
        let rig = try await Rig()
        let contents = [Rig.contents()[1]]
        if mirror {
            try await rig.mirrorServer.start()
            rig.mirrorServer.serve(Self.data, at: Rig.mirrorAddress(Rig.big))
        }
        let model = try rig.publish(contents: contents, mirror: mirror ? Rig.mirror : nil)
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: Self.size, transfer: transfer, allowsCellular: true)
        let install = Task { try await store.install(Rig.id) }
        let parts = await transfer.waitForStarts(8)
        #expect(await eventually { rig.entry(model, Rig.big)?.parts.allSatisfy { $0.isHandedOver == true } == true })
        // The second source is asked after that, and its few bytes lie beside the parts for a moment.
        #expect(await eventually { rig.run(model)?.checked?.count == model.sources.count })
        let copy = try Rig(killed: rig)
        await store.cancel(Rig.id)
        _ = await install.result
        rig.server.clearLog()
        rig.mirrorServer.clearLog()
        return Killed(rig: copy, model: model, parts: parts)
    }

    // MARK: A launch for deliveries

    @Test func deliveriesAreAppendedAndTheNextPartsAskedFor() async throws {
        let killed = try await killed(mirror: true)
        let connections = killed.rig.server.connectionCount + killed.rig.mirrorServer.connectionCount
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(0..<7))
        let store = try killed.store(system, beforeUseCheck: { Issue.record("a model was checked") })
        await store.takeDeliveries(of: "s")
        #expect(system.state.withLock { $0.delivered } == ["s"])
        #expect(killed.committed == 700_000)
        // Seven more, from the source that passed the check, and the one under way is left alone.
        #expect(system.started.map(\.id.offset) == (8..<15).map { $0 * 100_000 })
        #expect(system.started.allSatisfy { $0.url.path == Rig.mirrorAddress(Rig.big) && $0.allowsCellular })
        #expect(killed.rig.entry(killed.model, Rig.big)?.parts.allSatisfy { $0.isHandedOver == true } == true)
        #expect(killed.rig.files.contents(killed.rig.files.partsFolder(killed.model)).isEmpty)
        #expect(killed.rig.server.connectionCount + killed.rig.mirrorServer.connectionCount == connections)
    }

    /// The last one ends between the question about parts and the one about tasks. Its file comes a moment later.
    @Test func aPartThatEndsMeanwhileIsNotAskedForAgain() async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(0..<7))
        system.state.withLock {
            $0.endsAfterFates = killed.ids[7]
            $0.beforeFates = { [unowned system] in
                guard await system.tasks().isEmpty, let arrived = try? killed.arrive([7]) else { return }
                system.state.withLock { $0.fates.merge(arrived) { $1 } }
            }
        }
        await (try killed.store(system)).takeDeliveries(of: "s")
        #expect(!system.started.isEmpty && !system.started.contains { $0.id == killed.ids[7] })
    }

    @Test(arguments: 0..<6) func anyDoubtWaitsForTheOpening(doubt: Int) async throws {
        let killed = try await killed()
        var fates = try killed.arrive(0..<7)
        switch doubt {
        case 0: fates[killed.ids[7]] = .failed(.server(403))
        case 1: fates[killed.ids[7]] = .failed(.userQuit)
        // Nothing is known of the last one.
        case 2: break
        default: fates[killed.ids[7]] = .arrived
        }
        if doubt >= 3 { _ = try killed.arrive([7]) }
        if doubt == 3 {
            var run = try #require(killed.rig.run(killed.model))
            run.checked = nil
            try killed.rig.files.write(run, of: killed.model)
        }
        let system = FakeTransfer(limit: 8, outlivesApp: true, fates: fates)
        let store = try killed.store(system, freeBytes: doubt == 4 ? 1_000 : nil, allowsCellular: doubt != 5)
        await store.takeDeliveries(of: "s")
        // What came is kept in any case.
        #expect(killed.committed == (doubt >= 3 ? 800_000 : 700_000))
        #expect(system.started.isEmpty && killed.rig.run(killed.model)?.state == .wanted)
    }

    /// Before the first unlock after a restart nothing can be read.
    @Test func whatCannotBeReadIsLeftAlone() async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(0..<7))
        let url = killed.rig.files.runFile(killed.model)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        let store = try killed.store(system)
        await store.takeDeliveries(of: "s")
        #expect(await system.tasks().count == 1 && system.started.isEmpty)
        #expect(killed.rig.files.contents(killed.rig.files.partsFolder(killed.model)).count == 7)
        #expect(killed.rig.partial(killed.model, Rig.big) == 0)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        await store.takeDeliveries(of: "s")
        #expect(killed.committed == 700_000 && system.started.count == 7)
    }

    /// Build 7 went on or deleted the file, so the person may have ended the download there. What
    /// has arrived must not cover that up.
    @Test(arguments: [0, 150_000, 250_000]) func aChangeByAnotherBuildIsNotCoveredUp(length: Int) async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(2..<7))
        var run = try #require(killed.rig.run(killed.model))
        let name = killed.rig.files.partialName(killed.model.files[0])
        run.files[name]?.committed = 200_000
        run.files[name]?.parts.removeFirst(2)
        try killed.rig.files.write(run, of: killed.model)
        try Self.data.prefix(length).write(to: killed.rig.partialFile(killed.model, Rig.big))
        let connections = killed.rig.server.connectionCount
        let store = try killed.store(system)
        await store.takeDeliveries(of: "s")
        #expect(system.started.isEmpty)
        await killed.rig.expectNoRun(killed.model, system)
        await store.continueWanted()
        #expect(system.started.isEmpty && killed.rig.server.connectionCount == connections)
        #expect(await store.state(of: Rig.id) == .notInstalled)
    }

    /// A kill of this build in the middle of an append is no change by another one.
    @Test(arguments: [0, 50_000, 100_000]) func aKillWhileAppendingIsNoChange(length: Int) async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(0..<7))
        var run = try #require(killed.rig.run(killed.model))
        run.files[killed.rig.files.partialName(killed.model.files[0])]?.isAppending = true
        try killed.rig.files.write(run, of: killed.model)
        try Data(count: length).write(to: killed.rig.partialFile(killed.model, Rig.big))
        await (try killed.store(system)).takeDeliveries(of: "s")
        #expect(killed.committed == 700_000 && system.started.count == 7)
        #expect(try Data(contentsOf: killed.rig.partialFile(killed.model, Rig.big)) == Self.data.prefix(700_000))
    }

    @Test func aPartialFileThatCannotBeSeenIsLeftAlone() async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(0..<7))
        let folder = killed.rig.files.partialFolder(killed.model).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
        let store = try killed.store(system)
        await store.takeDeliveries(of: "s")
        #expect(killed.rig.run(killed.model)?.state == .wanted && system.started.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        await store.takeDeliveries(of: "s")
        #expect(killed.committed == 700_000 && system.started.count == 7)
    }

    /// The person taps while the app looks for tasks that nobody wants.
    @Test func aDownloadBegunDuringTheCleanupKeepsItsTasks() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        let old = PartID(generation: UUID(), model: Rig.id, file: "old", offset: 0)
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [old])
        let store = try rig.store(model, parts: Self.size, transfer: system, allowsCellular: true)
        let install = Mutex<Task<Void, any Error>?>(nil)
        system.state.withLock { $0.beforeEnd = {
            install.withLock { $0 = Task { try await store.install(Rig.id) } }
            _ = await system.waitForStarts(8)
        } }
        await store.takeDeliveries(of: "s")
        #expect(await Set(system.tasks().keys) == Set(system.started.map(\.id)) && system.started.count == 8)
        await store.cancel(Rig.id)
        _ = await install.withLock { $0 }?.result
    }

    /// Back on screen the app does not wait for the system to tell the rest.
    @Test(arguments: [true, false]) func onScreenNobodyWaitsForTheRest(isThereFirst: Bool) async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: try killed.arrive(0..<7))
        system.state.withLock { $0.tellsAll = false }
        let store = try killed.store(system)
        if isThereFirst { await store.setAppLeft(false, order: 1) }
        let taking = Task { await store.takeDeliveries(of: "s") }
        #expect(await eventually { system.state.withLock { $0.delivered } == ["s"] })
        if !isThereFirst {
            #expect(killed.committed == 0)
            await store.setAppLeft(false, order: 1)
        }
        await taking.value
        #expect(killed.committed == 700_000)
    }

    @Test func aFileThatIsWholeIsHashedAndTheRestWaitsForTheOpening() async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, fates: try killed.arrive(0..<8))
        let store = try killed.store(system)
        await store.takeDeliveries(of: "s")
        for count in [16, 20] {
            for part in system.started.suffix(count == 16 ? 8 : 4) {
                try system.deliver(part, of: Self.data)
                system.state.withLock { $0.fates[part.id] = .arrived }
            }
            await store.takeDeliveries(of: "s")
        }
        #expect(system.started.count == 12)
        let staged = killed.rig.files.stagedFiles(killed.model).appendingPathComponent(Rig.big)
        #expect(try Data(contentsOf: staged) == Self.data)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        let connections = killed.rig.server.connectionCount
        await store.continueWanted()
        try await killed.rig.expectInstalled(store, killed.model, contents: [Rig.contents()[1]])
        #expect(killed.rig.server.connectionCount == connections)
    }

    @Test func aWrongFileEndsTheRun() async throws {
        let killed = try await killed()
        // The rest of it is here, and one part has other bytes.
        try (Self.data.prefix(1_900_000)).write(to: killed.rig.partialFile(killed.model, Rig.big))
        var run = try #require(killed.rig.run(killed.model))
        let name = killed.rig.files.partialName(killed.model.files[0])
        run.files[name] = .init(committed: 1_900_000, parts: [.init(offset: 1_900_000, length: 100_000, source: Rig.original, isHandedOver: true)])
        try killed.rig.files.write(run, of: killed.model)
        var last = killed.ids[0]
        last.offset = 1_900_000
        try Data(count: 100_000).write(to: killed.rig.files.part(last, of: killed.model))
        let system = FakeTransfer(limit: 8, outlivesApp: true, fates: [last: .arrived])
        let store = try killed.store(system)
        await store.takeDeliveries(of: "s")
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_VERIFICATION_FAILED")
        await killed.rig.expectNoRun(killed.model, system)
        #expect(!killed.rig.exists(killed.rig.partialFile(killed.model, Rig.big)))
    }

    /// The system's time is over: nothing ends, and nothing is lost.
    @Test func whenTheTimeIsOverTheRestWaits() async throws {
        let killed = try await killed()
        let system = FakeTransfer(limit: 8, outlivesApp: true, fates: try killed.arrive(0..<8))
        let store = try killed.store(system)
        let work = Task {
            while !Task.isCancelled { await Task.yield() }
            await store.takeDeliveries(of: "s")
        }
        work.cancel()
        await work.value
        #expect(killed.rig.run(killed.model)?.state == .wanted && system.started.isEmpty)
        await store.takeDeliveries(of: "s")
        #expect(killed.committed == 800_000)
    }

    /// The app was only suspended: the download itself deals with the news before the time is given back.
    @Test func aSuspendedDownloadDealsWithItItself() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: Self.size, transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        for part in await transfer.waitForStarts(8) { try transfer.deliver(part, of: Self.data) }
        await store.takeDeliveries(of: "s")
        #expect(rig.entry(model, Rig.big)?.committed == 800_000 && transfer.started.count == 16)
        for part in transfer.started.suffix(8) { try transfer.deliver(part, of: Self.data) }
        await store.takeDeliveries(of: "s")
        #expect(transfer.started.count == 20)
        for part in transfer.started.suffix(4) { try transfer.deliver(part, of: Self.data) }
        // Returns also when the download ends meanwhile.
        await store.takeDeliveries(of: "s")
        try await install.value
        try await rig.expectInstalled(store, model, contents: [Rig.contents()[1]])
    }

    // MARK: The next opening

    /// Ended by the system: what has a task goes on, what failed is asked for again, and the
    /// foreground check comes before that.
    @Test func afterTheSystemEndedTheAppOnlyWhatIsMissingIsAskedFor() async throws {
        let killed = try await killed()
        var fates = try killed.arrive(0..<2)
        fates[killed.ids[4]] = .failed(.connection("x"))
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [2, 3, 5, 6, 7].map { killed.ids[$0] }, fates: fates)
        let store = try killed.store(system)
        let going = Task { await store.continueWanted() }
        #expect(await system.waitForStarts(3).map(\.id.offset) == [400_000, 800_000, 900_000])
        #expect(killed.rig.server.probes.count == 1 && killed.rig.server.requests.isEmpty)
        #expect(killed.committed == 200_000)
        await store.cancel(Rig.id)
        await going.value
        await killed.rig.expectNoRun(killed.model, system)
    }

    /// Swiped away: iOS says so of each task, or nothing is known of a part that had one.
    @Test(arguments: [true, false]) func afterASwipeNothingGoesOnBeforeATap(isTold: Bool) async throws {
        let killed = try await killed()
        var fates = try killed.arrive(0..<2)
        if isTold { for id in killed.ids[2...] { fates[id] = .failed(.userQuit) } }
        let connections = killed.rig.server.connectionCount
        let system = FakeTransfer(limit: 8, outlivesApp: true, fates: fates)
        let store = try killed.store(system)
        await store.continueWanted()
        #expect(killed.rig.server.connectionCount == connections && system.started.isEmpty)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await killed.rig.expectNoRun(killed.model, system)
        #expect(killed.rig.partial(killed.model, Rig.big) == 200_000)

        let install = Task { try await store.install(Rig.id) }
        #expect(await system.waitForStarts(8).first?.id.offset == 200_000)
        await store.cancel(Rig.id)
        _ = await install.result
    }

    /// The system keeps its tasks while nobody is at the download, so the choice has to reach them.
    @Test func anotherChoiceReachesTasksNobodyFollows() async throws {
        let killed = try await killed()
        let rig = killed.rig, model = killed.model
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: killed.ids, readRun: { rig.run(model) })
        let store = try killed.store(system)
        await store.setAllowsCellular(false)
        #expect(await eventually { await system.tasks().isEmpty })
        #expect(system.ended.map { $0?.consent.allowsCellular } == [false])
        let going = Task { await store.continueWanted() }
        #expect(await system.waitForStarts(8).allSatisfy { !$0.allowsCellular })
        await store.cancel(Rig.id)
        await going.value
    }

    /// On a full disk the choice cannot be written. Cellular data stops all the same, and nothing is
    /// asked for in its place. Wi-Fi tasks may go on when cellular data becomes allowed.
    @Test(arguments: [false, true]) func aChoiceThatCannotBeWrittenStillStopsCellular(allowed: Bool) async throws {
        let killed = try await killed()
        if allowed {
            var run = try #require(killed.rig.run(killed.model))
            run.consent.allowsCellular = false
            try killed.rig.files.write(run, of: killed.model)
        }
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: killed.ids)
        let store = try killed.store(system, allowsCellular: !allowed, checkpoint: { step in
            if case .writingRun = step { throw POSIXError(.ENOSPC) }
        })
        await store.setAllowsCellular(allowed)
        if allowed {
            for _ in 0..<50 { await Task.yield() }
            #expect(await system.tasks().count == 8)
        } else {
            #expect(await eventually { await system.tasks().isEmpty })
        }
        await store.takeDeliveries(of: "s")
        #expect(system.started.isEmpty && killed.rig.run(killed.model)?.consent.allowsCellular == !allowed)
    }

    /// The choice is changed before the opening has looked at the download. That is no tap for it.
    @Test(arguments: [true, false], [1, 2]) func anotherChoiceAfterASwipeIsNoTap(isTold: Bool, changes: Int) async throws {
        let killed = try await killed()
        var fates = try killed.arrive(0..<2)
        if isTold { for id in killed.ids[2...] { fates[id] = .failed(.userQuit) } }
        let connections = killed.rig.server.connectionCount
        let system = FakeTransfer(limit: 8, outlivesApp: true, fates: fates)
        let store = try killed.store(system)
        for change in 1...changes { await store.setAllowsCellular(change == 2) }
        // Nor does it go on without the app, or after another kill.
        await store.takeDeliveries(of: "s")
        #expect(system.started.isEmpty)
        let again = Killed(rig: try Rig(killed: killed.rig), model: killed.model, parts: killed.parts)
        await store.continueWanted()
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await killed.rig.expectNoRun(killed.model, system)

        let next = FakeTransfer(limit: 8, outlivesApp: true)
        let later = try again.store(next, allowsCellular: changes == 2)
        await later.continueWanted()
        #expect(next.started.isEmpty && killed.rig.server.connectionCount == connections)
        await again.rig.expectNoRun(again.model, next)
    }

    /// Ended between the move of the first part and the note about it. That part is in its place no more,
    /// and nothing is known of its task: still no swipe, and it is not asked for again.
    @Test(arguments: [false, true]) func aMovedFirstPartIsNoSwipe(isForDeliveries: Bool) async throws {
        let killed = try await killed()
        let first = killed.ids[0], file = killed.model.files[0]
        _ = try killed.arrive([0])
        var run = try #require(killed.rig.run(killed.model))
        run.files[first.file]?.isAppending = true
        try killed.rig.files.write(run, of: killed.model)
        try await killed.rig.files.begin(file, of: killed.model, with: killed.rig.files.part(first, of: killed.model))

        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: Array(killed.ids.dropFirst()))
        let store = try killed.store(system)
        let going = Task { if isForDeliveries { await store.takeDeliveries(of: "s") } else { await store.continueWanted() } }
        // The eighth place is free for the next part.
        #expect(await system.waitForStarts(1).map(\.id.offset) == [800_000])
        #expect(killed.committed == 100_000 && killed.rig.run(killed.model)?.state == .wanted)
        await store.cancel(Rig.id)
        await going.value
    }

    /// The same, and the disk is so full at the launch that the move cannot be noted at once.
    @Test func aMovedFirstPartIsNoSwipeOnAFullDisk() async throws {
        let killed = try await killed()
        let first = killed.ids[0], file = killed.model.files[0]
        let fates = try killed.arrive(0..<7).filter { $0.key != first }
        var run = try #require(killed.rig.run(killed.model))
        run.files[first.file]?.isAppending = true
        try killed.rig.files.write(run, of: killed.model)
        try await killed.rig.files.begin(file, of: killed.model, with: killed.rig.files.part(first, of: killed.model))

        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [killed.ids[7]], fates: fates)
        let isFull = Mutex(true)
        let store = try killed.store(system, checkpoint: { step in
            if case .writingRun = step, isFull.withLock({ was in defer { was = false }; return was }) { throw POSIXError(.ENOSPC) }
        })
        let going = Task { await store.continueWanted() }
        #expect(await system.waitForStarts(7).map(\.id.offset) == (8..<15).map { $0 * 100_000 })
        #expect(killed.committed == 700_000 && isFull.withLock { !$0 })
        await store.cancel(Rig.id)
        await going.value
    }

    /// The choice about cellular data changes while the first part is moved, and then the app is ended.
    @Test func anotherChoiceDuringTheMoveOfTheFirstPart() async throws {
        let killed = try await killed()
        let first = killed.ids[0], file = killed.model.files[0]
        _ = try killed.arrive([0])
        var run = try #require(killed.rig.run(killed.model))
        run.files[first.file]?.isAppending = true
        try killed.rig.files.write(run, of: killed.model)
        await (try killed.store(FakeTransfer(limit: 8, outlivesApp: true, tasks: Array(killed.ids.dropFirst())))).setAllowsCellular(false)
        try await killed.rig.files.begin(file, of: killed.model, with: killed.rig.files.part(first, of: killed.model))

        let system = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try killed.store(system, allowsCellular: false)
        let going = Task { try await store.install(Rig.id) }
        #expect(await system.waitForStarts(8).map(\.id.offset) == (1..<9).map { $0 * 100_000 })
        #expect(killed.committed == 100_000)
        await store.cancel(Rig.id)
        _ = await going.result
    }

    /// The choice changes when parts are here that nobody has taken in yet, also behind a gap.
    @Test func whatIsHereSurvivesAnotherChoice() async throws {
        let killed = try await killed()
        let fates = try killed.arrive([0, 1, 3])
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [2, 4, 5, 6, 7].map { killed.ids[$0] }, fates: fates)
        let store = try killed.store(system)
        await store.setAllowsCellular(false)
        let going = Task { await store.continueWanted() }
        let offsets = await system.waitForStarts(7).map(\.id.offset)
        #expect(offsets == [2, 4, 5, 6, 7, 8, 9].map { $0 * 100_000 })
        #expect(killed.committed == 200_000)
        await store.cancel(Rig.id)
        await going.value
    }

    /// The same while the download waits for the answer of the second source.
    @Test func whatIsHereSurvivesAnotherChoiceDuringTheCheckOfTheSources() async throws {
        let rig = try await Rig()
        try await rig.mirrorServer.start()
        rig.mirrorServer.serve(Self.data, at: Rig.mirrorAddress(Rig.big))
        let model = try rig.publish(contents: [Rig.contents()[1]], mirror: Rig.mirror)
        rig.server.planProbes([.stall(after: 0)])
        let system = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: Self.size, transfer: system, allowsCellular: true)
        let install = Task { try await store.install(Rig.id) }
        let parts = await system.waitForStarts(8)
        #expect(await eventually { rig.server.probes.count == 1 })
        for part in parts.prefix(4) {
            let start = Self.data.startIndex + Int(part.id.offset)
            try Self.data[start..<start + 100_000].write(to: part.place)
            system.state.withLock { $0.tasks[part.id] = nil }
        }
        await store.setAllowsCellular(false)
        let started = await system.waitForStarts(16).dropFirst(8)
        #expect(started.map(\.id.offset) == (4..<12).map { $0 * 100_000 } && started.allSatisfy { !$0.allowsCellular })
        #expect(await eventually { rig.entry(model, Rig.big)?.committed == 400_000 })
        await store.cancel(Rig.id)
        _ = await install.result
    }

    /// The same while the opening waits for what the system owes about the swipe.
    @Test func anotherChoiceWhileTheSwipeIsLookedAt() async throws {
        let killed = try await killed()
        let connections = killed.rig.server.connectionCount
        let system = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try killed.store(system)
        let isChanged = Mutex(false)
        system.state.withLock { $0.beforeFates = {
            if isChanged.withLock({ was in defer { was = true }; return !was }) { await store.setAllowsCellular(false) }
        } }
        await store.continueWanted()
        #expect(isChanged.withLock { $0 } && system.started.isEmpty)
        #expect(killed.rig.server.connectionCount == connections)
        await killed.rig.expectNoRun(killed.model, system)
    }

    /// No swipe: some have a task, some came, one failed. Our own end of the tasks is not taken for one.
    @Test(arguments: [true, false]) func anotherChoiceWithoutASwipeGoesOn(isBeforeHousekeeping: Bool) async throws {
        let killed = try await killed()
        var fates = try killed.arrive(0..<2)
        fates[killed.ids[4]] = .failed(.connection("x"))
        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: [2, 3, 5, 6, 7].map { killed.ids[$0] }, fates: fates)
        let store = try killed.store(system)
        if !isBeforeHousekeeping { await store.performHousekeeping() }
        await store.setAllowsCellular(false)
        let going = Task { await store.continueWanted() }
        let started = await system.waitForStarts(8)
        #expect(started.count == 8 && started.allSatisfy { !$0.allowsCellular })
        #expect(await system.tasks().keys.allSatisfy { $0.generation != killed.ids[0].generation })
        await store.cancel(Rig.id)
        await going.value
        await killed.rig.expectNoRun(killed.model, system)
    }

    // MARK: Leaving the app while the sources are checked

    /// Nothing is large here but for `hasLarge`, and then that one is with the system already.
    @Test(arguments: [false, true]) func leavingDoesNotWaitForTheSourceThatIsOnlyThereInCase(hasLarge: Bool) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        let contents = Dictionary(uniqueKeysWithValues: Rig.contents().map { ($0.path, $0.data) })
        let byName = Dictionary(uniqueKeysWithValues: model.files.map { (rig.files.partialName($0), contents[$0.path]!) })
        rig.server.planProbes([.stall(after: 0)])
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: hasLarge ? (600_000, 1_000_000) : (3_000_000, 3_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.server.probes.count == 1 })

        let leaving = Task { await store.setAppLeft(true, order: 1) }
        let isHandedOver = await eventually { transfer.started.count == (hasLarge ? 7 : 4) }
        // A check that is waited for ends by nothing else, and the time limit cannot end these waits.
        if !isHandedOver { await store.cancel(Rig.id) }
        try #require(isHandedOver)
        await leaving.value
        #expect(transfer.started.allSatisfy { $0.url.path.hasPrefix("/Mirror/") })
        #expect(rig.run(model)?.checked == [Rig.mirror])
        #expect(await store.smallFetches.isEmpty)

        for part in transfer.started { try transfer.deliver(part, of: try #require(byName[part.id.file])) }
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.isEmpty && rig.mirrorServer.requests.isEmpty)
    }

    /// Nothing goes to the system unchecked: a source is asked also by a download of an app that is
    /// left, and the next one if it cannot serve. No other one only in case.
    @Test(arguments: [false, true]) func leftBeforeAnySourceWasCheckedTheFirstThatPassesIsEnough(isFirstGone: Bool) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        if isFirstGone { rig.mirrorServer.planProbes([.status(404)]) }
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (3_000_000, 3_000_000), transfer: transfer)
        await store.setAppLeft(true, order: 1)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { transfer.started.count == 4 })
        #expect(rig.mirrorServer.probes.count == 1 && rig.server.probes.count == (isFirstGone ? 1 : 0))
        #expect(transfer.started.allSatisfy { $0.url.path.hasPrefix(isFirstGone ? "/Test/" : "/Mirror/") })
        await store.cancel(Rig.id)
        _ = await install.result
    }

    /// The source whose check was given up is checked once the other one cannot serve a file, and not
    /// used if it does not pass. The app is still away, or back.
    @Test(arguments: [false, true], [false, true]) func aSourceThatWasNotWaitedForIsCheckedWhenItIsNeeded(isBack: Bool, passes: Bool) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        let contents = Dictionary(uniqueKeysWithValues: Rig.contents().map { ($0.path, $0.data) })
        let byName = Dictionary(uniqueKeysWithValues: model.files.map { (rig.files.partialName($0), contents[$0.path]!) })
        rig.server.planProbes([.stall(after: 0)] + (passes ? [] : [.status(404)]))
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (3_000_000, 3_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.server.probes.count == 1 })
        await store.setAppLeft(true, order: 1)
        let started = transfer.started
        #expect(started.count == 4 && started.allSatisfy { $0.url.path.hasPrefix("/Mirror/") })
        if isBack { await store.setAppLeft(false, order: 2) }

        transfer.fail(try #require(started.first), .server(404))
        if passes {
            #expect(await transfer.waitForStarts(5).count == 5)
            #expect(rig.run(model)?.checked == [Rig.mirror, Rig.original])
            for part in transfer.started.dropFirst() { try transfer.deliver(part, of: try #require(byName[part.id.file])) }
            try await install.value
            try await rig.expectInstalled(store, model)
        } else {
            await #expect(throws: ModelSetupError.downloadFailed("the server returned an error (404)")) { try await install.value }
        }
        #expect(rig.server.probes.count == 2)
        #expect(transfer.started.dropFirst(4).map { $0.url.path.hasPrefix("/Test/") } == (passes ? [true] : []))
    }

    @Test func leavingDoesNotGiveUpTheFirstCheck() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.planProbes([.stall(after: 0)])
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (3_000_000, 3_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.mirrorServer.probes.count == 1 })
        let leaving = Task { await store.setAppLeft(true, order: 1) }
        while await !store.isLeft { await Task.yield() }
        // The download stays wanted, and nothing unchecked is with the system.
        #expect(await store.smallFetches.isEmpty)
        #expect(transfer.started.isEmpty && rig.server.probes.isEmpty && rig.run(model)?.state == .wanted)
        await store.cancel(Rig.id)
        await leaving.value
        _ = await install.result
    }

    @Test func backBeforeTheCheckWasGivenUpItIsAskedAgain() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.server.planProbes([.stall(after: 0)])
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (3_000_000, 3_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.server.probes.count == 1 })
        await store.leaveAndReturn()
        let isAskedAgain = await eventually { rig.server.probes.count == 2 }
        if !isAskedAgain { await store.cancel(Rig.id) }
        try #require(isAskedAgain)
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(transfer.started.isEmpty)
    }

    @Test func aCancelAtTheMomentOfLeavingStaysACancel() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.server.planProbes([.stall(after: 0)])
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (3_000_000, 3_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.server.probes.count == 1 })
        await store.leaveAndCancel()
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await store.smallFetches.isEmpty)
        #expect(transfer.started.isEmpty)
        await rig.expectNoRun(model, transfer)
    }

    // MARK: Leaving the app

    /// Leaving stops the small file, and the app is back before that is dealt with.
    @Test func aQuickReturnEndsNothing() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.stall(after: 100_000)], for: Rig.address("Decoder.mlmodelc/weights/weight.bin"))
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (600_000, 2_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.ranges("Decoder.mlmodelc/weights/weight.bin").count == 1 && rig.hasArrived(100_000) })
        let leaving = Task { await store.setAppLeft(true, order: 1) }
        while await !store.isLeft { await Task.yield() }
        await store.setAppLeft(false, order: 2)
        // Who left does not wait for the rest of the download.
        await leaving.value
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges("Decoder.mlmodelc/weights/weight.bin") == [nil, "bytes=100000-"] && transfer.started.isEmpty)
    }

    @Test func whatIsMissingOfTheSmallFilesIsHandedOver() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let contents = Dictionary(uniqueKeysWithValues: Rig.contents().map { ($0.path, $0.data) })
        let byName = Dictionary(uniqueKeysWithValues: model.files.map { (rig.files.partialName($0), contents[$0.path]!) })
        // The encoder is large, and the decoder stops in the middle.
        rig.server.plan([.stall(after: 100_000)], for: Rig.address("Decoder.mlmodelc/weights/weight.bin"))
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (600_000, 1_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(100_000) })
        // The large one was handed over before any small file was fetched.
        #expect(transfer.started.map(\.id.offset) == [0, 600_000, 1_200_000, 1_800_000])

        await store.setAppLeft(true, order: 1)
        let new = transfer.started.dropFirst(4)
        #expect(new.map(\.id.offset) == [100_000, 0] && new.map(\.length) == [200_000, 1_234])
        let requests = rig.server.requests.count
        for part in transfer.started { try transfer.deliver(part, of: try #require(byName[part.id.file])) }
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.count == requests)
    }

    /// Nobody hears of the parts while the small files are fetched, and a source that failed then
    /// is not asked again.
    @Test func aPartThatFailedMeanwhileComesFromTheOtherSource() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.stall(after: 100_000)], for: Rig.mirrorAddress("Decoder.mlmodelc/weights/weight.bin"))
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, parts: (600_000, 1_000_000), transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(100_000) })
        let failed = transfer.started[1].id
        transfer.state.withLock { state in
            state.tasks[failed] = nil
            state.fates[failed] = .failed(.server(404))
        }
        await store.setAppLeft(true, order: 1)
        #expect(await eventually { transfer.started.count { $0.id == failed } == 2 })
        #expect(transfer.started.last { $0.id == failed }?.url.path == Rig.address(Rig.big))
        await store.cancel(Rig.id)
        _ = await install.result
    }

    /// The news of leaving can come after that of the return.
    @Test func aLateDepartureChangesNothing() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let store = try rig.store(model, transfer: transfer)
        await store.setAppLeft(false, order: 2)
        await store.setAppLeft(true, order: 1)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(transfer.started.isEmpty)
    }

    /// Killed while small files were with the system: they stay with it.
    @Test func smallFilesWithTheSystemStayThereAfterAKill() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.stall(after: 100_000)], for: Rig.address("Decoder.mlmodelc/weights/weight.bin"))
        let transfer = FakeTransfer(limit: 8, outlivesApp: true)
        let first = try rig.store(model, parts: (600_000, 1_000_000), transfer: transfer)
        let install = Task { try await first.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(100_000) })
        await first.setAppLeft(true, order: 1)
        let killed = try Rig(killed: rig)
        let parts = transfer.started
        await first.cancel(Rig.id)
        _ = await install.result
        rig.server.clearLog()

        let system = FakeTransfer(limit: 8, outlivesApp: true, tasks: parts.map(\.id))
        let store = try killed.store(model, parts: (600_000, 1_000_000), transfer: system)
        let going = Task { await store.continueWanted() }
        #expect(await eventually { rig.server.probes.count == 1 })
        let contents = Dictionary(uniqueKeysWithValues: Rig.contents().map { ($0.path, $0.data) })
        for part in parts {
            var here = part
            here.place = killed.files.part(part.id, of: model)
            let file = model.files.first { killed.files.partialName($0) == part.id.file }!
            try system.deliver(here, of: contents[file.path]!)
        }
        await going.value
        try await killed.expectInstalled(store, model)
        #expect(system.started.isEmpty && rig.server.requests.isEmpty)
    }
}

/// Both are in line for the store before the request that leaving gives up can answer.
private extension PinnedModelStore {
    func leaveAndReturn() async {
        let leaving = Task { await setAppLeft(true, order: 1) }
        let returning = Task { await setAppLeft(false, order: 2) }
        await leaving.value
        await returning.value
    }

    func leaveAndCancel() async {
        let leaving = Task { await setAppLeft(true, order: 1) }
        let cancelling = Task { await cancel(Rig.id) }
        await leaving.value
        await cancelling.value
    }
}
