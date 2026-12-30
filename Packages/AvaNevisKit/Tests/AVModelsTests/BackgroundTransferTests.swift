import AVCore
@testable import AVModels
import Foundation
import Synchronization
import Testing

/// The session of the system itself, on this Mac and with a server on this Mac. What iOS does with
/// an app that is suspended, killed or swiped away can only be seen on a device.
@Suite(.serialized, .timeLimit(.minutes(1))) struct BackgroundTransferTests {
    private static let body = Rig.bytes(300_000, seed: 5)

    private final class Bench: Sendable {
        let server = LoopbackServer()
        let folder = scratchFolder.appendingPathComponent("AVModelsTests-\(UUID().uuidString)")
        let identifier = "com.avanevis.tests.\(UUID().uuidString)"
        let events = Mutex<[PartEvent]>([])
        let generation = UUID()

        init() async throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await server.start()
            server.serve(BackgroundTransferTests.body, at: "/file")
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        /// How often it was asked where a part belongs.
        let looks = Mutex(0)

        func transfer(ports: [Int] = [], patience: Duration = .milliseconds(500)) -> BackgroundTransfer {
            let policy = DownloadPolicy(scheme: "http", hosts: ["127.0.0.1"], ports: Set(ports + [Int(server.port)]))
            let transfer = BackgroundTransfer(identifier: identifier, policy: policy, patience: patience) { [folder, weak self] id in
                self?.looks.withLock { $0 += 1 }
                return FileState.of(folder).kind == .folder ? folder.appendingPathComponent(id.fileName) : nil
            }
            transfer.follow(Rig.id) { [weak self] event in self?.events.withLock { $0.append(event) } }
            return transfer
        }

        func request(_ offset: Int64, _ length: Int64 = 100_000, cellular: Bool = true) -> PartRequest {
            let id = PartID(generation: generation, model: Rig.id, file: "f", offset: offset)
            return PartRequest(
                id: id, url: server.origin.appendingPathComponent("file"), length: length, total: 300_000,
                allowsCellular: cellular, place: folder.appendingPathComponent(id.fileName)
            )
        }

        var endings: [PartEvent] {
            events.withLock { $0.filter { if case .progress = $0 { false } else if case .waiting = $0 { false } else { true } } }
        }
        func waitForEndings(_ count: Int) async -> [PartEvent] {
            _ = await eventually { self.endings.count >= count }
            return endings
        }
    }

    @Test func partsArriveAtTheirPlaces() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer()
        defer { transfer.shutDown() }
        #expect(await transfer.tasks().isEmpty)
        #expect(bench.server.connectionCount == 0)
        let parts = [bench.request(0), bench.request(100_000), bench.request(200_000)]
        for part in parts { transfer.start(part) }
        #expect(Set(await bench.waitForEndings(3)) == Set(parts.map { .arrived($0.id) }))
        for part in parts {
            let start = Int(part.id.offset)
            #expect(try Data(contentsOf: part.place) == Self.body[start..<start + 100_000])
        }
        #expect(Set(bench.server.requests.map(\.range)) == ["bytes=0-99999", "bytes=100000-199999", "bytes=200000-299999"])
        for request in bench.server.requests {
            #expect(request.headers["user-agent"] == "AvaNevis" && request.headers["cookie"] == nil)
            #expect(request.headers["accept-language"] == "*" && request.headers["accept-encoding"] == "identity")
        }
        #expect(await transfer.tasks().isEmpty)
    }

    @Test(arguments: [
        (LoopbackServer.Behaviour.ignoreRange, TransferFailure.wholeFile), (.body(Data("<html>".utf8)), .wholeFile),
        (.wrongRange, .unexpectedAnswer), (.wrongTotal, .unexpectedAnswer), (.status(403), .server(403)), (.status(404), .server(404)),
    ]) func anyOtherAnswerIsThrownAway(behaviour: LoopbackServer.Behaviour, failure: TransferFailure) async throws {
        let bench = try await Bench()
        let transfer = bench.transfer()
        defer { transfer.shutDown() }
        bench.server.plan([behaviour], for: "/file")
        let part = bench.request(100_000)
        transfer.start(part)
        #expect(await bench.waitForEndings(1) == [.failed(part.id, failure)])
        #expect(FileState.of(part.place).kind == .nothing)
    }

    /// The system follows a redirect without asking. What comes from there has no place here.
    @Test(arguments: [true, false]) func theLastAddressDecides(isAllowed: Bool) async throws {
        let bench = try await Bench()
        let other = LoopbackServer()
        try await other.start()
        other.serve(Self.body, at: "/blob")
        bench.server.plan([.redirect("http://127.0.0.1:\(other.port)/blob")], for: "/file")
        let transfer = bench.transfer(ports: isAllowed ? [Int(other.port)] : [])
        defer { transfer.shutDown() }
        let part = bench.request(100_000)
        transfer.start(part)
        #expect(await bench.waitForEndings(1) == [isAllowed ? .arrived(part.id) : .failed(part.id, .refusedAddress)])
        #expect(FileState.of(part.place).kind == (isAllowed ? .file : .nothing))
        #expect(other.requests.map(\.range) == ["bytes=100000-199999"])
    }

    @Test func endReturnsWhenNoTaskIsLeft() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer()
        defer { transfer.shutDown() }
        bench.server.plan([.stall(after: 10), .stall(after: 10)], for: "/file")
        let parts = [bench.request(0), bench.request(100_000, cellular: false)]
        for part in parts { transfer.start(part) }
        #expect(await transfer.tasks().count == 2)
        // Also in a task that is cancelled itself.
        let ending = Task {
            while !Task.isCancelled { await Task.yield() }
            return await transfer.end { $0.offset == 0 }
        }
        ending.cancel()
        #expect(await ending.value)
        #expect(await transfer.tasks().keys.map(\.offset) == [100_000])
        #expect(await transfer.end { _ in true })
        #expect(await transfer.tasks().isEmpty)
    }

    /// The run is over, so there is nowhere to put it.
    @Test func whatNobodyWantsHasNoPlace() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer()
        defer { transfer.shutDown() }
        try FileManager.default.removeItem(at: bench.folder)
        let part = bench.request(0)
        transfer.start(part)
        #expect(await bench.waitForEndings(1) == [.failed(part.id, .cancelled)])
        #expect(FileState.of(bench.folder).kind == .nothing)
    }

    @Test func whatHappenedUnseenIsToldWhenAsked() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer()
        defer { transfer.shutDown() }
        transfer.unfollow(Rig.id)
        bench.server.plan([.normal, .status(404), .stall(after: 1)], for: "/file")
        let parts = [bench.request(0), bench.request(100_000), bench.request(200_000)]
        for (index, part) in parts.enumerated() {
            transfer.start(part)
            #expect(await eventually { bench.server.requests.count == index + 1 })
        }
        let unknown = bench.request(50).id
        let fates = await transfer.fates(of: Set(parts.map(\.id) + [unknown]), owed: Set(parts.map(\.id)))
        #expect(fates == [parts[0].id: .arrived, parts[1].id: .failed(.server(404)), parts[2].id: .underWay])
    }

    /// Every look asks the system for all its tasks, so there are few of them, and news end the wait at once.
    @Test func waitingForNewsLooksSeldomAndEndsWithThem() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer(patience: .seconds(1))
        defer { transfer.shutDown() }
        let unknown = bench.request(50).id
        #expect(await transfer.fates(of: [unknown], owed: [unknown]).isEmpty)
        #expect((2...12).contains(bench.looks.withLock { $0 }))

        transfer.unfollow(Rig.id)
        bench.server.plan([.stall(after: 1)], for: "/file")
        let part = bench.request(0)
        transfer.start(part)
        #expect(await eventually { bench.server.requests.count == 1 })
        // The end of the task comes long before it is time for another look.
        let began = ContinuousClock.now
        #expect(await transfer.end { _ in true })
        #expect(ContinuousClock.now - began < .milliseconds(180))
        #expect(await transfer.tasks().isEmpty)
    }

    /// The word of the system, and a cancel, end the wait when they come.
    @Test(arguments: [true, false]) func theEndOfTheWaitIsNoticedAtOnce(isTold: Bool) async throws {
        let bench = try await Bench()
        let transfer = bench.transfer()
        defer { transfer.shutDown() }
        let waiting = Task { await transfer.delivered("a") }
        try await Task.sleep(for: .milliseconds(30))
        let began = ContinuousClock.now
        if isTold { transfer.toldAll("a") } else { waiting.cancel() }
        #expect(await waiting.value == isTold)
        #expect(ContinuousClock.now - began < .milliseconds(150))
    }

    // MARK: When the system has told everything

    /// Only the system's word ends the wait, however long it takes, or the end of the time.
    @Test func theWaitEndsWithTheWordOfTheSystem() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer(patience: .milliseconds(1))
        defer { transfer.shutDown() }
        let isBack = Mutex(false)
        let waiting = Task {
            let isTold = await transfer.delivered("a")
            isBack.withLock { $0 = true }
            return isTold
        }
        try await Task.sleep(for: .milliseconds(60))
        transfer.toldAll("b")
        try await Task.sleep(for: .milliseconds(60))
        #expect(!isBack.withLock { $0 })
        transfer.toldAll("a")
        #expect(await waiting.value)

        let late = Task { await transfer.delivered("a") }
        late.cancel()
        #expect(await !late.value)
    }

    /// It can come before anybody waits, however long: a launch can be slow. When something else came
    /// after it, it may be about an earlier batch, and it counts once nothing more comes.
    @Test(arguments: [true, false], [true, false]) func aWordThatCameBeforeCounts(isOverdue: Bool, hasNewsSince: Bool) async throws {
        let bench = try await Bench()
        let transfer = bench.transfer(patience: .milliseconds(50))
        defer { transfer.shutDown() }
        if isOverdue {
            let first = Task { await transfer.delivered("a") }
            first.cancel()
            #expect(await !first.value)
        }
        transfer.toldAll("a")
        try await Task.sleep(for: .milliseconds(120))
        if hasNewsSince { transfer.hasNews("a") }
        let began = ContinuousClock.now
        #expect(await transfer.delivered("a"))
        if hasNewsSince { #expect(ContinuousClock.now - began > .milliseconds(20)) }

        // It counted once.
        let next = Task { await transfer.delivered("a") }
        next.cancel()
        #expect(await !next.value)
    }

    /// Nobody looks at the time while iOS has frozen the app, and what the system owes comes only after it.
    @Test func aFreezeDoesNotUseUpTheWaitAfterALateWord() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer(patience: .milliseconds(800))
        defer { transfer.shutDown() }
        let first = Task { await transfer.delivered("a") }
        first.cancel()
        #expect(await !first.value)
        transfer.toldAll("a")
        try await Task.sleep(for: .milliseconds(1_000))
        let began = ContinuousClock.now
        #expect(await transfer.delivered("a"))
        #expect(ContinuousClock.now - began > .milliseconds(200))
    }

    /// The word about a batch whose time was over does not stand for the next batch.
    @Test(arguments: [true, false]) func aLateWordIsNotForTheNextBatch(isWaiting: Bool) async throws {
        let bench = try await Bench()
        let transfer = bench.transfer(patience: .seconds(30))
        defer { transfer.shutDown() }
        let first = Task { await transfer.delivered("a") }
        first.cancel()
        #expect(await !first.value)
        if !isWaiting { transfer.toldAll("a") }
        let isBack = Mutex(false)
        let next = Task {
            let isTold = await transfer.delivered("a")
            isBack.withLock { $0 = true }
            return isTold
        }
        if isWaiting { transfer.toldAll("a") }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!isBack.withLock { $0 })
        transfer.toldAll("a")
        #expect(await next.value)
    }

    /// The system may say it once for both.
    @Test func oneWordForTwoBatchesIsEnoughAfterAWhile() async throws {
        let bench = try await Bench()
        let transfer = bench.transfer(patience: .milliseconds(100))
        defer { transfer.shutDown() }
        let first = Task { await transfer.delivered("a") }
        first.cancel()
        _ = await first.value
        let hasBegun = Mutex(false)
        let next = Task {
            hasBegun.withLock { $0 = true }
            return await transfer.delivered("a")
        }
        #expect(await eventually { hasBegun.withLock { $0 } })
        transfer.toldAll("a")
        #expect(await next.value)
    }

    /// The whole way of a download, with the sessions of the system in it.
    @Test func aModelIsInstalledThroughTheSystem() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        let files = rig.files, catalogue = try ModelCatalogue(models: [model])
        let transfer = BackgroundTransfer(
            identifier: "com.avanevis.tests.\(UUID().uuidString)",
            policy: DownloadPolicy(scheme: "http", hosts: ["127.0.0.1"], ports: [Int(rig.server.port), Int(rig.mirrorServer.port)]),
            patience: .milliseconds(500)
        ) { files.placeOfDelivery($0, in: catalogue) }
        defer { transfer.shutDown() }
        let store = try rig.store(model, retries: 1, parts: (600_000, 100_000), transfer: transfer, allowsCellular: true)
        await store.performHousekeeping()
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)
        #expect(rig.server.connectionCount + rig.mirrorServer.connectionCount == 0)
        // The mirror fails in the middle, so one part has to come from the original.
        rig.mirrorServer.plan([.normal, .status(404)], for: Rig.mirrorAddress(Rig.big))
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(!rig.server.requests(for: Rig.address(Rig.big)).isEmpty)
        #expect(await transfer.tasks().isEmpty)
    }

    /// A part that must not use cellular data is in a session that cannot.
    @Test func eachChoiceHasASessionOfItsOwn() {
        let names = BackgroundTransfer.identifiers("a.models")
        #expect(names.wifiOnly != names.cellular)
        for allowed in [false, true] {
            let configuration = DownloadRules.backgroundConfiguration("a", allowsCellular: allowed)
            #expect(configuration.identifier == "a" && !configuration.isDiscretionary)
            #expect(configuration.httpCookieStorage == nil && configuration.urlCache == nil && configuration.urlCredentialStorage == nil)
            #expect(!configuration.httpShouldSetCookies && configuration.httpCookieAcceptPolicy == .never)
            #expect(configuration.allowsCellularAccess == allowed)
            #expect(configuration.allowsExpensiveNetworkAccess == allowed && configuration.allowsConstrainedNetworkAccess == allowed)
        }
    }

    @Test func onlySwipingTheAppAwayIsThePersonsDoing() {
        func cancelled(_ reason: Int?) -> TransferFailure {
            BackgroundTransfer.failure(URLError(.cancelled, userInfo: reason.map { [NSURLErrorBackgroundTaskCancelledReasonKey: $0] } ?? [:]))
        }
        #expect(cancelled(NSURLErrorCancelledReasonUserForceQuitApplication) == .userQuit)
        #expect(cancelled(NSURLErrorCancelledReasonBackgroundUpdatesDisabled) == .connection("the connection was lost"))
        #expect(cancelled(NSURLErrorCancelledReasonInsufficientSystemResources) == .connection("the connection was lost"))
        #expect(cancelled(nil) == .cancelled)
        #expect(BackgroundTransfer.failure(URLError(.timedOut)) == .connection("the connection was lost"))
        #expect(BackgroundTransfer.failure(URLError(.cannotFindHost)) == .unreachable)
    }
}
