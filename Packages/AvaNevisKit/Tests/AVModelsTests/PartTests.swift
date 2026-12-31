import AVCore
@testable import AVModels
import Foundation
import Synchronization
import Testing

/// Parts of 600 kB for files above 100 kB: the encoder comes in four, the decoder in one.
private let small: (size: Int64, above: Int64) = (600_000, 100_000)
private let decoder = "Decoder.mlmodelc/weights/weight.bin"
private let bigParts = ["bytes=0-599999", "bytes=600000-1199999", "bytes=1200000-1799999", "bytes=1800000-1999999"]

/// Stands in for a session whose tasks outlive the app: it starts nothing by itself.
final class FakeTransfer: PartTransfer {
    struct State {
        var tasks: [PartID: Int64] = [:]
        var started: [PartRequest] = []
        var followers: [ModelID: @Sendable (PartEvent) -> Void] = [:]
        /// What `run.json` said at each call of `end` that had something to end.
        var ended: [DownloadRun?] = []
        /// What it answers about parts without a task.
        var fates: [PartID: PartFate] = [:]
        var delivered: [String] = []
        /// Whether the system tells that it has told everything.
        var tellsAll = true
        /// Runs before it answers about parts.
        var beforeFates: (@Sendable () async -> Void)?
        /// A task that ends right after it answered about parts.
        var endsAfterFates: PartID?
        /// Runs once, before it ends tasks.
        var beforeEnd: (@Sendable () async -> Void)?
    }
    let outlivesApp: Bool
    let state = Mutex(State())
    let limit: Int
    private let readRun: @Sendable () -> DownloadRun?

    init(limit: Int = .max, outlivesApp: Bool = false, tasks: [PartID] = [], fates: [PartID: PartFate] = [:], readRun: @escaping @Sendable () -> DownloadRun? = { nil }) {
        self.limit = limit
        self.outlivesApp = outlivesApp
        self.readRun = readRun
        state.withLock {
            for id in tasks { $0.tasks[id] = 0 }
            $0.fates = fates
        }
    }

    var started: [PartRequest] { state.withLock { $0.started } }
    var ended: [DownloadRun?] { state.withLock { $0.ended } }
    func tasks() async -> [PartID: Int64] { state.withLock { $0.tasks } }
    func follow(_ model: ModelID, _ report: @escaping @Sendable (PartEvent) -> Void) { state.withLock { $0.followers[model] = report } }
    func unfollow(_ model: ModelID) { state.withLock { $0.followers[model] = nil } }
    func start(_ part: PartRequest) {
        state.withLock {
            $0.started.append(part)
            $0.tasks[part.id] = 0
        }
    }
    func end(_ matches: @escaping @Sendable (PartID) -> Bool) async -> Bool {
        await state.withLock { state in
            defer { state.beforeEnd = nil }
            return state.beforeEnd
        }?()
        let run = readRun()
        state.withLock { state in
            let old = state.tasks.keys.filter(matches)
            if !old.isEmpty { state.ended.append(run) }
            for id in old { state.tasks[id] = nil }
        }
        return true
    }

    func fates(of parts: Set<PartID>, owed: Set<PartID>) async -> [PartID: PartFate] {
        await state.withLock { $0.beforeFates }?()
        return state.withLock { state in
            defer {
                if let id = state.endsAfterFates { (state.tasks[id], state.endsAfterFates) = (nil, nil) }
            }
            return Dictionary(uniqueKeysWithValues: parts.compactMap { id in
                (state.tasks[id] != nil ? .underWay : state.fates[id]).map { (id, $0) }
            })
        }
    }
    func delivered(_ session: String) async -> Bool {
        state.withLock { $0.delivered.append(session) }
        while !state.withLock({ $0.tellsAll }) {
            if Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func report(_ event: PartEvent, for model: ModelID = Rig.id) { state.withLock { $0.followers[model] }?(event) }

    /// The bytes of the pinned file, whether or not anybody still wants them.
    func deliver(_ part: PartRequest, of data: Data) throws {
        let start = data.startIndex + Int(part.id.offset)
        try? FileManager.default.createDirectory(at: part.place.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Moved there whole, as the system does. Half a part would be thrown away and asked for again.
        let whole = part.place.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try data[start..<start + Int(part.length)].write(to: whole)
        #expect(rename(whole.path, part.place.path) == 0)
        state.withLock { $0.tasks[part.id] = nil }
        report(.arrived(part.id))
    }

    func fail(_ part: PartRequest, _ failure: TransferFailure) {
        state.withLock { $0.tasks[part.id] = nil }
        report(.failed(part.id, failure))
    }

    func waitForStarts(_ count: Int) async -> [PartRequest] {
        _ = await eventually { self.started.count >= count }
        return started
    }
}

/// At most ten seconds.
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

extension Rig {
    var files: ModelFiles { ModelFiles(directories: directories) }
    func run(_ model: PinnedModel) -> DownloadRun? { if case .run(let run) = files.run(of: model) { run } else { nil } }
    func pinned(_ model: PinnedModel, _ path: String) -> PinnedFile { model.files.first { $0.path == path }! }
    func entry(_ model: PinnedModel, _ path: String) -> DownloadRun.File? { run(model)?.files[files.partialName(pinned(model, path))] }
    func partial(_ model: PinnedModel, _ path: String) -> Int64 { FileState.of(partialFile(model, path)).size ?? 0 }
    func ranges(_ path: String) -> [String?] { server.requests(for: Rig.address(path)).map(\.range) }

    /// Nothing is left that could connect, or that says that something should.
    func expectNoRun(_ model: PinnedModel, _ transfer: FakeTransfer? = nil) async {
        #expect(!exists(files.runFile(model)) && !exists(files.partsFolder(model)))
        if let transfer { #expect(await transfer.tasks().isEmpty) }
    }
}

@Suite(.timeLimit(.minutes(1))) struct PartTests {
    @Test func largeFilesArriveInParts() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model, parts: small)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big) == bigParts)
        #expect(rig.ranges(decoder) == ["bytes=0-299999"])
        #expect(rig.ranges("vocab.json") == [nil])
        for request in rig.server.requests {
            #expect(request.headers["user-agent"] == "AvaNevis" && request.headers["cookie"] == nil)
        }
    }

    /// Killed at every step of the table. The next install asks for nothing that was committed.
    @Test(arguments: [
        PinnedModelStore.Step.runWritten, .partsWritten, .partStarted(600_000), .partArrived(600_000),
        .partAppended(600_000), .partCommitted(600_000), .staged(Rig.big), .allVerified, .moved, .receiptWritten, .runEnding,
    ]) func killedAt(step: PinnedModelStore.Step) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let copy = Mutex<Rig?>(nil)
        try await rig.store(model, parts: small, checkpoint: { reached in
            if reached == step { try copy.withLock { if $0 == nil { $0 = try Rig(killed: rig) } } }
        }).install(Rig.id)
        let killed = try #require(copy.withLock { $0 })
        let committed = killed.entry(model, Rig.big)?.committed
        rig.server.clearLog()
        let connections = rig.server.connectionCount

        let store = try killed.store(model, parts: small)
        await store.performHousekeeping()
        #expect(rig.server.connectionCount == connections)
        switch step {
        case .partArrived, .partAppended, .partCommitted:
            // The second part is here, and counted once, wherever it lies.
            #expect(await store.details(of: Rig.id)?.stagedBytes == 1_200_000 + 5_000 + 1_234)
        default: break
        }
        if [.runWritten, .partsWritten, .partArrived(600_000)].contains(step) { #expect(killed.run(model)?.state == .wanted) }
        try await store.install(Rig.id)
        try await killed.expectInstalled(store, model)
        let expected: [String] = switch step {
        case .runWritten, .partsWritten: bigParts
        case .partStarted: Array(bigParts.dropFirst())
        case .partArrived, .partAppended, .partCommitted: Array(bigParts.dropFirst(2))
        default: []
        }
        #expect(rig.ranges(Rig.big).compactMap(\.self) == expected)
        if step == .partCommitted(600_000) { #expect(committed == 1_200_000) }
        if step == .partAppended(600_000) { #expect(committed == 600_000) }
    }

    /// The open app writes the part itself, so its beginning is kept over a kill too.
    @Test func killedWhileAPartArrives() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .stall(after: 250_000)], for: Rig.address(Rig.big))
        let first = try rig.store(model, parts: small)
        let install = Task { try await first.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(850_000) })
        let killed = try Rig(killed: rig)
        #expect(await first.details(of: Rig.id)?.stagedBytes == 850_000 + 6_234)
        await first.cancel(Rig.id)
        _ = await install.result
        rig.server.clearLog()
        let store = try killed.store(model, parts: small)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 850_000 + 6_234)
        try await store.install(Rig.id)
        try await killed.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big) == ["bytes=850000-1199999"] + Array(bigParts[2...]))
    }

    /// A first part becomes the partial file. It is not written a second time.
    @Test func theFirstPartIsMovedAndTheOthersAreCopied() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        @Sendable func number(_ url: URL) -> Int? { try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int }
        let part = Mutex<Int?>(nil)
        try await rig.store(model, parts: small, checkpoint: { step in
            if step == .partArrived(0) {
                let folder = rig.files.partsFolder(model)
                let whole = rig.files.contents(folder).first { $0.lastPathComponent.hasSuffix("-0") }
                part.withLock { $0 = whole.flatMap(number) }
                #expect(part.withLock { $0 } != nil)
            }
            if step == .partAppended(0) { #expect(number(rig.partialFile(model, Rig.big)) == part.withLock { $0 }) }
        }).install(Rig.id)
        #expect(rig.ranges(Rig.big) == bigParts)
    }

    /// Killed around the move of the first part: it is fetched once, whoever finds it.
    @Test(arguments: [PinnedModelStore.Step.partArrived(0), .partAppended(0), .partCommitted(0)], 0..<4)
    func killedAroundTheMoveOfTheFirstPart(step: PinnedModelStore.Step, finder: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        let copy = Mutex<Rig?>(nil)
        try await rig.store(model, parts: small, checkpoint: { reached in
            if reached == step { try copy.withLock { if $0 == nil { $0 = try Rig(killed: rig) } } }
        }).install(Rig.id)
        let killed = try #require(copy.withLock { $0 })
        rig.server.clearLog()
        let store = try killed.store(model, parts: small)
        switch finder {
        case 0: await store.continueWanted()
        case 1: try await store.install(Rig.id)
        case 2:
            // Ended instead: what is in the partial file stays for the next tap.
            await store.cancel(Rig.id)
            #expect(await store.details(of: Rig.id)?.stagedBytes == (step == .partArrived(0) ? 0 : 600_000))
            try await store.install(Rig.id)
        default:
            await store.setAllowsCellular(true)
            await store.continueWanted()
            #expect(await store.state(of: Rig.id) == .ready || step == .partArrived(0))
            try await store.install(Rig.id)
        }
        try await killed.expectInstalled(store, model, contents: [Rig.contents()[1]])
        // A part that is still in its place is given up by both, as it always was.
        if finder < 2 || step != .partArrived(0) { #expect(rig.ranges(Rig.big) == Array(bigParts.dropFirst())) }
    }

    /// The note about the move cannot be written.
    @Test func aMovedPartStaysWhenTheRecordCannotBeWritten() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .partAppended(0), parts: small).install(Rig.id) }
        #expect(rig.partial(model, Rig.big) == 600_000)
        rig.server.clearLog()
        let store = try rig.store(model, parts: small)
        try await store.install(Rig.id)
        #expect(rig.ranges(Rig.big) == Array(bigParts.dropFirst()))
    }

    /// Half a part behind `committed`, as a kill during the copy leaves it.
    @Test(arguments: [600_001, 900_000, 1_199_999]) func killedInTheMiddleOfAppending(length: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let copy = Mutex<Rig?>(nil)
        try await rig.store(model, parts: small, checkpoint: { step in
            if step == .partAppended(600_000) { try copy.withLock { $0 = try Rig(killed: rig) } }
        }).install(Rig.id)
        let killed = try #require(copy.withLock { $0 })
        // What had not reached the disk may be anything.
        let bytes = try Data(contentsOf: killed.partialFile(model, Rig.big))
        try (bytes.prefix(600_000) + Data(count: length - 600_000)).write(to: killed.partialFile(model, Rig.big))
        let store = try killed.store(model, parts: small)
        try await store.install(Rig.id)
        try await killed.expectInstalled(store, model)
    }

    @Test func aLostConnectionGoesOnInsideThePart() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: 100_000), .hangUp(after: 1)], for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 2, parts: small)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big) == ["bytes=0-599999", "bytes=100000-599999", "bytes=100001-599999"] + Array(bigParts.dropFirst()))
    }

    @Test func aPartIsTriedFiveTimesAndWhatArrivedStays() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal] + Array(repeating: .hangUp(after: 10), count: 9), for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 20, parts: small)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_DOWNLOAD_FAILED")
        #expect(rig.ranges(Rig.big).count == 6)
        #expect(rig.partial(model, Rig.big) == 600_050)
        await rig.expectNoRun(model)
        // Without a record the length of the partial file is where it goes on.
        rig.server.plan([], for: Rig.address(Rig.big))
        rig.server.clearLog()
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big).first == "bytes=600050-1200049")
    }

    // MARK: Which answers count

    @Test func onlyTheExactPartIsAccepted() throws {
        func refusal(_ status: Int, _ range: String?, length: Int? = 100, at address: String = "https://huggingface.co/a") throws -> TransferFailure? {
            var headers = ["Content-Length": length.map(String.init), "Content-Range": range].compactMapValues(\.self)
            headers["Content-Type"] = "text/html"
            let response = try #require(HTTPURLResponse(
                url: URL(string: address)!, statusCode: status, httpVersion: nil, headerFields: headers
            ))
            return DownloadRules.refusal(of: response, for: 100..<200, of: 1_000, policy: .production)
        }
        #expect(try refusal(206, "bytes 100-199/1000") == nil)
        #expect(try refusal(206, "bytes 100-199/1000", length: nil) == nil)
        for range in [nil, "bytes 0-99/1000", "bytes 100-198/1000", "bytes 100-200/1000", "bytes 100-199/1001", "bytes 100-199/*", "x"] {
            #expect(try refusal(206, range) == .unexpectedAnswer)
        }
        #expect(try refusal(206, "bytes 100-199/1000", length: 99) == .unexpectedAnswer)
        #expect(try refusal(200, nil, length: 1_000) == .wholeFile)
        #expect(try refusal(200, "bytes 100-199/1000") == .wholeFile)
        #expect(try refusal(416, "bytes */1000") == .unexpectedAnswer)
        #expect(try refusal(403, nil) == .server(403))
        for address in ["https://example.com/a", "http://huggingface.co/a"] {
            #expect(try refusal(206, "bytes 100-199/1000", at: address) == .refusedAddress)
        }
    }

    /// A source that sends whole files is left at once, before a byte of it is written.
    @Test(arguments: [LoopbackServer.Behaviour.ignoreRange, .body(Data("<html>sign in</html>".utf8))])
    func aWholeFileInsteadOfAPartEndsTheSource(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.normal, behaviour], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 3, parts: small)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.mirrorServer.requests(for: Rig.mirrorAddress(Rig.big)).map(\.range) == Array(bigParts.prefix(2)))
        #expect(rig.ranges(Rig.big) == Array(bigParts.dropFirst()))
        #expect(rig.ranges(decoder) == ["bytes=0-299999"])
    }

    @Test func aWholeFileFromTheOnlySourceKeepsWhatIsCommitted() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .ignoreRange], for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 3, parts: small)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(rig.partial(model, Rig.big) == 600_000)
        await rig.expectNoRun(model)
    }

    /// The part a source leaves half done is finished by the next one, and both are recorded.
    @Test func theOriginalGoesOnInsideAPart() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.hangUp(after: 250_000), .status(404)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 1, parts: small)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big).first == "bytes=250000-849999")
        // The mirror does not have this one file, and is still asked for the next.
        #expect(rig.ranges(decoder).isEmpty)
        guard case .valid(let receipt) = rig.files.receipt(in: rig.installFolder()) else { return #expect(Bool(false)) }
        #expect(receipt.sources?[Rig.big] == [Rig.mirror, Rig.original])
    }

    @Test func aRedirectElsewhereIsRefusedForAPartToo() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        let other = LoopbackServer()
        try await other.start()
        rig.mirrorServer.plan([.normal, .redirect("http://127.0.0.1:\(other.port)/x")], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 3, parts: small)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_SOURCE_REFUSED")
        #expect(other.connectionCount == 0 && rig.server.requests.isEmpty)
        #expect(rig.partial(model, Rig.big) == 600_000)
        await rig.expectNoRun(model)
    }

    /// Right in size and range, wrong inside: only the hash of the whole can tell.
    @Test func aWrongPartIsCaughtByTheHashOfTheWhole() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.serve(Rig.bytes(2_000_000, seed: 77), at: Rig.address(Rig.big))
        let store = try rig.store(model, parts: small)
        await #expect(throws: ModelSetupError.verificationFailed(file: Rig.big)) { try await store.install(Rig.id) }
        await rig.expectNotInstalled(store)
        #expect(!rig.exists(rig.partialFile(model, Rig.big)))
        await rig.expectNoRun(model)
        rig.server.serve(Rig.contents()[1].data, at: Rig.address(Rig.big))
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    // MARK: Build 7

    @Test(arguments: [1, 600_000, 1_999_999, 2_000_000]) func aPartialFileOfBuild7GoesOn(length: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try rig.files.prepareRoots()
        try rig.files.createFolder(rig.files.partialFolder(model))
        try Rig.contents()[1].data.prefix(length).write(to: rig.partialFile(model, Rig.big))
        let store = try rig.store(model, parts: small)
        #expect(await store.details(of: Rig.id)?.stagedBytes == Int64(length))
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big).first == (length == 2_000_000 ? nil : "bytes=\(length)-\(min(length + 600_000, 2_000_000) - 1)"))
    }

    /// Build 7 went on, or deleted the partial file, while the record of this build lay beside it.
    @Test(arguments: [0, 300_000, 700_000, 1_300_000]) func build7ChangedThePartialFile(length: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let copy = Mutex<Rig?>(nil)
        try await rig.store(model, parts: small, checkpoint: { step in
            if step == .partArrived(600_000) { try copy.withLock { $0 = try Rig(killed: rig) } }
        }).install(Rig.id)
        let killed = try #require(copy.withLock { $0 })
        try Rig.contents()[1].data.prefix(length).write(to: killed.partialFile(model, Rig.big))
        let store = try killed.store(model, parts: small)
        try await store.install(Rig.id)
        try await killed.expectInstalled(store, model)
    }

    // MARK: The record

    @Test func aRecordThatCannotBeReadDecidesNothing() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .stall(after: 100)], for: Rig.address(Rig.big))
        let first = try rig.store(model, parts: small)
        let install = Task { try await first.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(600_100) })
        let killed = try Rig(killed: rig)
        await first.cancel(Rig.id)
        _ = await install.result
        let url = killed.files.runFile(model)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        let connections = rig.server.connectionCount
        let store = try killed.store(model, parts: small)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(rig.server.connectionCount == connections)
        #expect(killed.exists(url) && killed.partial(model, Rig.big) == 600_000)
        #expect(killed.files.contents(killed.files.partsFolder(model)).count == 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try await store.install(Rig.id)
        try await killed.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big).contains("bytes=600100-1199999"))
    }

    @Test(arguments: ["", "{}", #"{"version":2}"#]) func aDamagedRecordIsNoConsent(text: String) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try rig.files.prepareRoots()
        for folder in [rig.files.partialFolder(model), rig.files.partsFolder(model)] { try rig.files.createFolder(folder) }
        try Rig.contents()[1].data.prefix(700_000).write(to: rig.partialFile(model, Rig.big))
        try Data("x".utf8).write(to: rig.files.partsFolder(model).appendingPathComponent("a-b-600000"))
        try Data(text.utf8).write(to: rig.files.runFile(model))
        let store = try rig.store(model, parts: small)
        await store.performHousekeeping()
        await rig.expectNoRun(model)
        #expect(rig.partial(model, Rig.big) == 700_000 && rig.server.connectionCount == 0)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    @Test func gapsAreFilledWithoutOverlap() {
        let source = Rig.original
        for seed in 0..<200 as Range<Int64> {
            var file = DownloadRun.File(committed: seed * 7 % 500)
            for offset in stride(from: Int64(500 + seed), to: 1_000, by: 170) where offset % 3 != 0 {
                file.add(.init(offset: offset, length: min(100, 1_000 - offset), source: source))
            }
            while let gap = file.nextGap(size: 1_000, partSize: 90) {
                #expect(gap.length > 0 && gap.length <= 90)
                file.add(.init(offset: gap.offset, length: gap.length, source: source))
            }
            var position = file.committed
            for part in file.parts {
                #expect(part.offset == position)
                position = part.end
            }
            #expect(position == 1_000)
        }
    }

    /// On a full disk the end cannot be written. A kill right after it must not leave a wanted run.
    @Test func aCancelOnAFullDiskIsDurable() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .stall(after: 100)], for: Rig.address(Rig.big))
        let copy = Mutex<Rig?>(nil)
        let store = try rig.store(model, parts: small, checkpoint: { step in
            if step == .writingRun(.cancelled) { throw POSIXError(.ENOSPC) }
            if step == .runEnding { try copy.withLock { if $0 == nil { $0 = try Rig(killed: rig) } } }
        })
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(600_100) })
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await rig.expectNoRun(model)
        #expect(rig.partial(model, Rig.big) == 600_000)

        let killed = try #require(copy.withLock { $0 })
        #expect(killed.run(model) == nil)
        let connections = rig.server.connectionCount
        let next = try killed.store(model, parts: small)
        await next.continueWanted()
        #expect(rig.server.connectionCount == connections)
        #expect(await next.details(of: Rig.id)?.stagedBytes == 600_000 + 6_234)
    }

    /// The record can be neither changed nor deleted, so it would go on at the next opening.
    @Test func aCancelThatCannotBeMadeDurableIsSaid() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .stall(after: 100)], for: Rig.address(Rig.big))
        let store = try rig.store(model, parts: small)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(600_100) })
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.stagingFolder().path)
        await store.cancel(Rig.id)
        _ = await install.result
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_FILE_ERROR")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.stagingFolder().path)
        await store.cancel(Rig.id)
        await rig.expectNoRun(model)
    }

    /// "The system cannot say" is not "there is nothing".
    @Test func aPartialFileThatCannotBeSeenIsNotEmpty() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let copy = Mutex<Rig?>(nil)
        try await rig.store(model, parts: small, checkpoint: { step in
            if step == .partCommitted(600_000) { try copy.withLock { $0 = try Rig(killed: rig) } }
        }).install(Rig.id)
        let killed = try #require(copy.withLock { $0 })
        rig.server.clearLog()
        let connections = rig.server.connectionCount
        let folder = killed.files.partialFolder(model).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
        #expect(FileState.of(killed.partialFile(model, Rig.big)).kind == .unknown)
        let store = try killed.store(model, parts: small)
        await store.continueWanted()
        #expect(killed.run(model)?.state == .wanted && killed.entry(model, Rig.big)?.committed == 1_200_000)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(rig.server.connectionCount == connections)
        #expect(killed.exists(killed.files.runFile(model)))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        #expect(killed.partial(model, Rig.big) == 1_200_000)
        try await store.install(Rig.id)
        try await killed.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big) == Array(bigParts.dropFirst(2)))
    }

    /// Damaged after it was verified: it is found by its hash and arrives again.
    @Test(arguments: [Rig.big, "vocab.json"]) func aDamagedStagedFileArrivesAgain(path: String) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .allVerified, parts: small).install(Rig.id) }
        let url = rig.files.stagedFiles(model).appendingPathComponent(path)
        try Data(count: Int(try #require(FileState.of(url).size))).write(to: url)
        rig.server.clearLog()
        let store = try rig.store(model, parts: small)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(Set(rig.server.requests.map(\.path)) == [Rig.address(path)])
    }

    @Test func aCheckIsToldFromADownload() async throws {
        let rig = try await Rig()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        let store = try rig.store(model, beforeUseCheck: { for await _ in gate { break } })
        // As the app asks.
        let service: any ModelSetupService = store
        #expect(await !service.isCheckingInstalled(Rig.id))
        let check = Task { try await store.verifyInstalled(Rig.id) }
        #expect(await eventually { await store.state(of: Rig.id) == .verifying })
        #expect(await service.isCheckingInstalled(Rig.id))
        open.finish()
        #expect(try await check.value)
        #expect(await !service.isCheckingInstalled(Rig.id))

        let other = try Rig(killed: rig)
        try FileManager.default.removeItem(at: other.installFolder())
        rig.server.plan([.stall(after: 1)], for: Rig.address(Rig.big))
        let loading = try other.store(model)
        let install = Task { try await loading.install(Rig.id) }
        #expect(await eventually { rig.server.requests(for: Rig.address(Rig.big)).count == 2 })
        #expect(await !loading.isCheckingInstalled(Rig.id))
        await loading.cancel(Rig.id)
        _ = await install.result
    }

    // MARK: Storage

    @Test func bytesAreCountedOnce() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try rig.files.prepareRoots()
        for folder in [rig.files.partialFolder(model), rig.files.partsFolder(model)] { try rig.files.createFolder(folder) }
        let name = rig.files.partialName(rig.pinned(model, Rig.big)), generation = UUID()
        func id(_ offset: Int64) -> PartID { PartID(generation: generation, model: Rig.id, file: name, offset: offset) }
        try Data(count: 700_000).write(to: rig.partialFile(model, Rig.big))
        // Half appended, whole, and still arriving.
        try Data(count: 600_000).write(to: rig.files.part(id(600_000), of: model))
        try Data(count: 5_000).write(to: ModelFiles.arriving(rig.files.part(id(1_200_000), of: model)))
        #expect(rig.files.stagedBytes(model) == 1_205_000)
        #expect(rig.files.stagedBytes(model, receiving: [id(1_200_000): 5_000, id(1_800_000): 9]) == 1_205_009)
        #expect(rig.files.stagedBytes(model, receiving: [id(1_800_000): 900_000]) == 1_405_000)
    }

    @Test func roomForOnePartIsAskedFor() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let needed = model.totalSizeBytes * 2 + 600_000 + PinnedModelStore.storageMargin
        let store = try rig.store(model, freeBytes: needed - 1, parts: small)
        await #expect(throws: ModelSetupError.notEnoughStorage(neededBytes: needed, freeBytes: needed - 1)) {
            try await store.install(Rig.id)
        }
        #expect(rig.server.connectionCount == 0)
        await rig.expectNoRun(model)
        try await rig.store(model, freeBytes: needed, parts: small).install(Rig.id)
    }

    @Test func nothingElseTouchesTheModelWhileAPartArrives() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .stall(after: 100)], for: Rig.address(Rig.big))
        let store = try rig.store(model, parts: small)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(600_100) })
        await #expect(throws: ModelSetupError.busy) { try await store.verifyInstalled(Rig.id) }
        await #expect(throws: ModelSetupError.busy) { try await store.remove(Rig.id) }
        await #expect(throws: ModelSetupError.busy) { try await store.discardPartial(Rig.id) }
        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        // A cancel keeps what had arrived before it.
        #expect(await store.details(of: Rig.id)?.stagedBytes == 600_100 + 6_234)
        await rig.expectNoRun(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    /// In the open app the other choice costs no byte: the beginning of the part is kept.
    @Test func theOtherChoiceKeepsThePartThatArrives() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .stall(after: 100)], for: Rig.address(Rig.big))
        let choices = Mutex<[Bool]>([])
        let store = try rig.store(model, parts: small, allowsCellular: true, onConnect: { choice in choices.withLock { $0.append(choice) } })
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.hasArrived(600_100) })
        let before = try #require(rig.run(model))
        #expect(before.consent.allowsCellular && !choices.withLock { $0.contains(false) })
        await store.setAllowsCellular(false)
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big) == bigParts.prefix(2) + ["bytes=600100-1200099", "bytes=1200100-1800099", "bytes=1800100-1999999"])
        #expect(choices.withLock { Array($0.drop(while: { $0 })) } == Array(repeating: false, count: 4))
    }
}

/// A few bytes from each source before anything large is asked for.
@Suite(.timeLimit(.minutes(1))) struct PreflightTests {
    @Test func bothSourcesAreAskedAfterTheRecordIsWritten() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        let store = try rig.store(model, parts: small, allowsCellular: true, checkpoint: { step in
            if step == .runWritten { #expect(rig.server.connectionCount + rig.mirrorServer.connectionCount == 0) }
        })
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.mirrorServer.probes.map(\.path) == [Rig.mirrorAddress(Rig.big)])
        #expect(rig.server.probes.map(\.path) == [Rig.address(Rig.big)])
        #expect(rig.server.requests.isEmpty)
    }

    /// The second source is only there in case. Nothing large waits for it.
    @Test func aSourceThatHangsHoldsUpNoLargeFile() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.server.planProbes([.stall(after: 0)])
        let transfer = FakeTransfer(outlivesApp: true)
        let store = try rig.store(model, parts: small, transfer: transfer)
        let install = Task { try await store.install(Rig.id) }
        #expect(await transfer.waitForStarts(5).count == 5)
        #expect(await eventually { rig.server.probes.count == 1 })
        // Should the app be ended now, the one that passed may be asked for more.
        #expect(rig.run(model)?.checked == [Rig.mirror])
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        await rig.expectNoRun(model, transfer)
    }

    @Test func aModelOfSmallFilesHasNone() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        try await rig.store(model).install(Rig.id)
        #expect(rig.mirrorServer.probes.isEmpty && rig.server.connectionCount == 0)
    }

    /// Nothing has to be asked for, so nothing connects.
    @Test func noneWhenEveryPartIsHere() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        try rig.files.prepareRoots()
        try rig.files.createFolder(rig.files.partialFolder(model))
        try Rig.contents()[1].data.write(to: rig.partialFile(model, Rig.big))
        let store = try rig.store(model, parts: small)
        try await store.install(Rig.id)
        #expect(await store.state(of: Rig.id) == .ready && rig.server.connectionCount == 0)
    }

    @Test(arguments: [LoopbackServer.Behaviour.status(404), .status(503), .ignoreRange, .body(Data("<html>".utf8)), .wrongTotal, .wrongRange])
    func aMirrorThatDoesNotPassIsNotAskedForParts(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.planProbes([behaviour])
        let store = try rig.store(model, parts: small)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.mirrorServer.requests(for: Rig.mirrorAddress(Rig.big)).isEmpty)
        #expect(rig.ranges(Rig.big) == bigParts)
    }

    /// As for every other request: an address that is not allowed is no reason to ask elsewhere.
    @Test func aMirrorThatLeadsElsewhereEndsTheDownload() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.planProbes([.redirect("https://example.com/x")])
        let store = try rig.store(model, retries: 3, parts: small)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_SOURCE_REFUSED")
        #expect(rig.server.connectionCount == 0 && rig.mirrorServer.requests.isEmpty)
        await rig.expectNoRun(model)
    }

    /// The second source is only left out. It is then not there when the first one fails later.
    @Test(arguments: [LoopbackServer.Behaviour.redirect("https://example.com/x"), .status(503), .wrongTotal])
    func anOriginalThatDoesNotPassIsLeftOut(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.server.planProbes([behaviour, behaviour])
        rig.mirrorServer.plan([.normal, .status(404)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 3, parts: small)
        await #expect(throws: ModelSetupError.downloadFailed("the server returned an error (404)")) { try await store.install(Rig.id) }
        #expect(rig.server.requests.isEmpty && rig.server.probes.count == 1)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    @Test func aMirrorThatStumblesIsAskedAgain() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.planProbes([.status(503), .status(503)])
        let store = try rig.store(model, retries: 2, parts: small)
        try await store.install(Rig.id)
        #expect(rig.mirrorServer.probes.count == 3 && rig.server.requests.isEmpty)
    }

    @Test func aCancelEndsIt() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.planProbes([.stall(after: 0)])
        let store = try rig.store(model, parts: small)
        let install = Task { try await store.install(Rig.id) }
        #expect(await eventually { rig.mirrorServer.probes.count == 1 })
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(rig.server.connectionCount == 0)
        await rig.expectNoRun(model)
    }
}

/// The next opening of the app after a kill.
@Suite(.timeLimit(.minutes(1))) struct ContinueTests {
    /// The files as a kill at `step` leaves them.
    private func killed(at step: PinnedModelStore.Step) async throws -> (rig: Rig, model: PinnedModel) {
        let rig = try await Rig()
        let model = try rig.publish()
        let copy = Mutex<Rig?>(nil)
        try await rig.store(model, parts: small, checkpoint: { reached in
            if reached == step { try copy.withLock { if $0 == nil { $0 = try Rig(killed: rig) } } }
        }).install(Rig.id)
        rig.server.clearLog()
        return (try #require(copy.withLock { $0 }), model)
    }

    @Test(arguments: [
        PinnedModelStore.Step.runWritten, .partsWritten, .partStarted(600_000), .partArrived(600_000),
        .partAppended(600_000), .partCommitted(600_000), .staged(Rig.big), .allVerified,
    ]) func aWantedDownloadGoesOn(step: PinnedModelStore.Step) async throws {
        let (rig, model) = try await killed(at: step)
        let store = try rig.store(model, parts: small)
        await store.continueWanted()
        try await rig.expectInstalled(store, model)
        // Once is enough, and afterwards nothing is wanted.
        rig.server.clearLog()
        await store.continueWanted()
        #expect(rig.server.requests.isEmpty)
    }

    /// Killed between the move of the finished file and the note about it.
    @Test func aFinishedFileIsNotTakenForAnothersWork() async throws {
        let (rig, model) = try await killed(at: .partCommitted(1_800_000))
        let target = rig.files.stagedFiles(model).appendingPathComponent(Rig.big)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: rig.partialFile(model, Rig.big), to: target)
        let store = try rig.store(model, parts: small)
        await store.continueWanted()
        try await rig.expectInstalled(store, model)
        #expect(rig.ranges(Rig.big).isEmpty)
    }

    /// Build 7 cannot write a cancel into `run.json`. Whatever it changed ends the run.
    @Test(arguments: [0, 599_999, 600_001, 1_300_000]) func aChangeByBuild7WaitsForATap(length: Int) async throws {
        let (rig, model) = try await killed(at: .partArrived(600_000))
        #expect(rig.partial(model, Rig.big) == 600_000)
        if length == 0 {
            try FileManager.default.removeItem(at: rig.partialFile(model, Rig.big))
        } else {
            try Rig.contents()[1].data.prefix(length).write(to: rig.partialFile(model, Rig.big))
        }
        try await expectATapIsNeeded(rig, model, allowsCellular: false)
    }

    @Test func anotherCellularChoiceWaitsForATap() async throws {
        let (rig, model) = try await killed(at: .partArrived(600_000))
        try await expectATapIsNeeded(rig, model, allowsCellular: true)
    }

    private func expectATapIsNeeded(_ rig: Rig, _ model: PinnedModel, allowsCellular: Bool) async throws {
        let connections = rig.server.connectionCount
        let store = try rig.store(model, parts: small, allowsCellular: allowsCellular)
        await store.continueWanted()
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(rig.server.connectionCount == connections)
        await rig.expectNoRun(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    /// Between the decision and the first step the run ended, or is another one.
    @Test(arguments: [0, 1, 2]) func whatChangedSinceTheDecisionIsNotTakenForConsent(change: Int) async throws {
        let (rig, model) = try await killed(at: .partArrived(600_000))
        let connections = rig.server.connectionCount
        let store = try rig.store(model, parts: small, checkpoint: { step in
            guard step == .continuing else { return }
            guard change > 0 else { return try rig.files.deleteRun(of: model) }
            var run = try #require(rig.run(model))
            if change == 1 { run.generation = UUID() } else { run.consent.allowsCellular = true }
            try rig.files.write(run, of: model)
        })
        await store.continueWanted()
        #expect(rig.server.connectionCount == connections)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await rig.expectNoRun(model)
    }

    /// Whenever the cancel comes, once it has returned nothing goes on.
    @Test func aCancelIsNotOvertaken() async throws {
        let (rig, model) = try await killed(at: .partArrived(600_000))
        for turns in 0..<40 {
            let next = try Rig(killed: rig)
            let transfer = FakeTransfer()
            let store = try next.store(model, parts: small, transfer: transfer)
            await store.performHousekeeping()
            let going = Task { await store.continueWanted() }
            for _ in 0..<turns { await Task.yield() }
            await store.cancel(Rig.id)
            let count = transfer.started.count
            await going.value
            #expect(transfer.started.count == count)
            #expect(await store.state(of: Rig.id) == .notInstalled)
            await next.expectNoRun(model, transfer)
        }
    }

    /// Build 7 went on during the small files, which it fetches one after the other.
    @Test(arguments: [0, 1, 2, 3]) func aChangeByBuild7AmongSmallFiles(change: Int) async throws {
        // All of them arrive whole, and the first is here.
        let rig = try await Rig()
        let model = try rig.publish()
        let copy = Mutex<Rig?>(nil)
        let first = Rig.contents()[0].path
        try await rig.store(model, checkpoint: { step in
            if step == .staged(first) { try copy.withLock { $0 = try Rig(killed: rig) } }
        }).install(Rig.id)
        let killed = try #require(copy.withLock { $0 })
        func stage(_ index: Int) throws {
            let (path, data) = Rig.contents()[index]
            let url = killed.files.stagedFiles(model).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        switch change {
        case 0: try FileManager.default.removeItem(at: killed.files.stagedFiles(model).appendingPathComponent(first))
        case 1: for index in 1...2 { try stage(index) }
        case 2:
            try stage(1)
            try Data(count: 5).write(to: killed.partialFile(model, "vocab.json"))
        default:
            // As a kill of this build leaves it: the next one moved, and not noted.
            try stage(1)
        }
        let connections = rig.server.connectionCount
        let store = try killed.store(model)
        await store.continueWanted()
        if change == 3 { return try await killed.expectInstalled(store, model) }
        #expect(rig.server.connectionCount == connections)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await killed.expectNoRun(model)
    }

    @Test func nothingGoesOnThatHasEnded() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.normal, .hangUp(after: 10)], for: Rig.address(Rig.big))
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, parts: small).install(Rig.id) }
        let connections = rig.server.connectionCount
        let store = try rig.store(model, parts: small)
        await store.continueWanted()
        #expect(rig.server.connectionCount == connections)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 600_010 + 6_234)
    }
}

/// With tasks that go on by themselves, as those of the system will.
@Suite(.timeLimit(.minutes(1))) struct OutstandingPartTests {
    private let data = Rig.contents()[1].data

    /// One file of 2 MB in parts of 100 kB, so more parts than may be outstanding.
    private func begin(parts size: Int64 = 100_000, retries: Int = 0) async throws -> (rig: Rig, model: PinnedModel, transfer: FakeTransfer, store: PinnedModelStore, install: Task<Void, any Error>) {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        let transfer = FakeTransfer(readRun: { rig.run(model) })
        let store = try rig.store(model, retries: retries, parts: (size, 1), transfer: transfer, allowsCellular: true)
        let install = Task { try await store.install(Rig.id) }
        #expect(await transfer.waitForStarts(8).count == 8)
        return (rig, model, transfer, store, install)
    }

    @Test func eightAreOutstandingInWhateverOrderTheyArrive() async throws {
        let (rig, model, transfer, store, install) = try await begin()
        let first = transfer.started
        #expect(first.map(\.id.offset) == (0..<8).map { $0 * 100_000 })
        #expect(rig.entry(model, Rig.big)?.parts.count == 8)
        // Not the first: nothing to append, so nothing new is asked for either.
        for part in first.dropFirst().reversed() { try transfer.deliver(part, of: data) }
        #expect(await eventually { await store.state(of: Rig.id).received == 700_000 })
        #expect(transfer.started.count == 8 && rig.partial(model, Rig.big) == 0)
        try transfer.deliver(first[0], of: data)
        #expect(await transfer.waitForStarts(16).count == 16)
        #expect(rig.entry(model, Rig.big)?.committed == 800_000)
        for part in transfer.started.dropFirst(8) { try transfer.deliver(part, of: data) }
        for part in await transfer.waitForStarts(20).dropFirst(16) { try transfer.deliver(part, of: data) }
        try await install.value
        try await rig.expectInstalled(store, model, contents: [Rig.contents()[1]])
        #expect(transfer.started.count == 20 && transfer.ended.isEmpty)
        #expect(rig.server.requests.isEmpty)
    }

    /// Progress comes many times a second, so it is counted without a look at the disk.
    @Test func theFiguresAreRightWithoutReadingTheDiskEachTime() async throws {
        let (rig, model, transfer, store, install) = try await begin(retries: 1)
        let parts = transfer.started
        func expect(_ received: Int64) async {
            _ = await eventually { await store.state(of: Rig.id).received == received }
            #expect(await store.state(of: Rig.id).received == received)
        }
        // Two that wait for the first one.
        for part in parts[1...2] { try transfer.deliver(part, of: data) }
        await expect(200_000)
        let folder = rig.files.partsFolder(model).path
        #expect(chmod(folder, 0) == 0)
        transfer.report(.progress(parts[4].id, 5_000))
        await expect(205_000)
        #expect(chmod(folder, 0o700) == 0)

        // Appended.
        try transfer.deliver(parts[0], of: data)
        #expect(await transfer.waitForStarts(11).count == 11)
        transfer.report(.progress(parts[4].id, 7_000))
        await expect(307_000)
        // Lost, so it begins anew.
        transfer.report(.progress(parts[5].id, 9_000))
        await expect(316_000)
        transfer.fail(parts[5], .connection("lost"))
        #expect(await transfer.waitForStarts(12).count == 12)
        transfer.report(.progress(parts[5].id, 1))
        await expect(307_001)

        // Ended and begun again: what the tasks had is gone, and what was appended counts.
        await store.cancel(Rig.id)
        _ = await install.result
        #expect(await store.details(of: Rig.id)?.stagedBytes == 300_000)
        let again = Task { try await store.install(Rig.id) }
        let first = await transfer.waitForStarts(20)[12]
        #expect(first.id.offset == 300_000)
        transfer.report(.progress(first.id, 1_000))
        await expect(301_000)
        await store.cancel(Rig.id)
        _ = await again.result
    }

    @Test func oneFailedPartEndsTheOtherSeven() async throws {
        let (rig, model, transfer, store, install) = try await begin()
        let parts = transfer.started
        try transfer.deliver(parts[0], of: data)
        #expect(await transfer.waitForStarts(9).count == 9)
        transfer.fail(parts[3], .refusedAddress)
        await #expect(throws: ModelSetupError.self) { try await install.value }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_SOURCE_REFUSED")
        // Written first, then ended.
        #expect(transfer.ended.map { $0?.state } == [.failed])
        await rig.expectNoRun(model, transfer)
        #expect(rig.partial(model, Rig.big) == 100_000)
    }

    @Test func aCancelIsWrittenBeforeTheTasksEnd() async throws {
        let (rig, model, transfer, store, install) = try await begin()
        let parts = transfer.started
        for part in parts.prefix(2) { try transfer.deliver(part, of: data) }
        #expect(await eventually { rig.entry(model, Rig.big)?.committed == 200_000 })
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(transfer.ended.map { $0?.state } == [.cancelled])
        await rig.expectNoRun(model, transfer)
        // A delivery that comes too late changes nothing.
        try transfer.deliver(parts[2], of: data)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(rig.partial(model, Rig.big) == 200_000)
        let next = try rig.store(model, parts: (100_000, 1), transfer: transfer)
        await next.performHousekeeping()
        await rig.expectNoRun(model, transfer)
    }

    /// Killed after `cancelled` was written: the next launch ends the tasks and throws away what came.
    @Test func killedInTheMiddleOfACancel() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        let copy = Mutex<Rig?>(nil)
        let transfer = FakeTransfer()
        let first = try rig.store(model, parts: (100_000, 1), transfer: transfer, checkpoint: { step in
            if step == .runEnding { try copy.withLock { if $0 == nil { $0 = try Rig(killed: rig) } } }
        })
        let install = Task { try await first.install(Rig.id) }
        let parts = await transfer.waitForStarts(8)
        try transfer.deliver(parts[0], of: data)
        #expect(await eventually { rig.entry(model, Rig.big)?.committed == 100_000 })
        await first.cancel(Rig.id)
        _ = await install.result

        let killed = try #require(copy.withLock { $0 })
        #expect(killed.run(model)?.state == .cancelled)
        try data[data.startIndex + 100_000..<data.startIndex + 200_000].write(to: killed.files.part(parts[1].id, of: model))
        let system = FakeTransfer(tasks: parts.dropFirst(2).map(\.id))
        let store = try killed.store(model, parts: (100_000, 1), transfer: system)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await killed.expectNoRun(model, system)
        #expect(killed.partial(model, Rig.big) == 100_000 && system.started.isEmpty)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 100_000)
    }

    @Test func aNewChoiceIsWrittenBeforeTheOldTasksEnd() async throws {
        let (rig, model, transfer, store, install) = try await begin()
        let old = transfer.started
        #expect(old.allSatisfy { $0.allowsCellular })
        try transfer.deliver(old[0], of: data)
        #expect(await transfer.waitForStarts(9).count == 9)
        await store.setAllowsCellular(false)
        let new = await transfer.waitForStarts(17).dropFirst(9)
        #expect(transfer.ended.count == 1 && transfer.ended[0]?.consent.allowsCellular == false)
        #expect(transfer.ended[0]?.generation == new.first?.id.generation && transfer.ended[0]?.state == .wanted)
        #expect(new.allSatisfy { !$0.allowsCellular && $0.id.generation != old[0].id.generation })
        #expect(new.map(\.id.offset) == (1..<9).map { $0 * 100_000 })
        // An old task still delivers, with something else in it.
        try transfer.deliver(old[1], of: Data(count: data.count))
        #expect(rig.entry(model, Rig.big)?.committed == 100_000)
        var done = 9
        while done < 28 {
            for part in await transfer.waitForStarts(done + 1).dropFirst(done) {
                try transfer.deliver(part, of: data)
                done += 1
            }
        }
        try await install.value
        try await rig.expectInstalled(store, model, contents: [Rig.contents()[1]])
    }

    /// After a kill the tasks of the system go on. Only the parts without one are handed over.
    @Test func partsThatHaveATaskAreNotAskedForAgain() async throws {
        let rig = try await Rig()
        let model = try rig.publish(contents: [Rig.contents()[1]])
        let copy = Mutex<Rig?>(nil)
        let transfer = FakeTransfer()
        let first = try rig.store(model, parts: (100_000, 1), transfer: transfer, checkpoint: { step in
            if step == .partStarted(200_000) { try copy.withLock { if $0 == nil { $0 = try Rig(killed: rig) } } }
        })
        let install = Task { try await first.install(Rig.id) }
        let parts = await transfer.waitForStarts(8)
        await first.cancel(Rig.id)
        _ = await install.result

        let killed = try #require(copy.withLock { $0 })
        let system = FakeTransfer(tasks: parts.prefix(3).map(\.id))
        let store = try killed.store(model, parts: (100_000, 1), transfer: system)
        await store.performHousekeeping()
        #expect(await system.tasks().count == 3 && system.ended.isEmpty)
        let again = Task { try await store.install(Rig.id) }
        #expect(await system.waitForStarts(5).map(\.id) == parts.dropFirst(3).map(\.id))
        await store.cancel(Rig.id)
        _ = await again.result
        await killed.expectNoRun(model, system)
    }

    /// The catalogue of an update of the app asks for other files than were agreed to.
    @Test func anotherManifestEndsTheOldRun() async throws {
        let (rig, model, transfer, store, install) = try await begin()
        let killed = try Rig(killed: rig)
        let old = transfer.started
        await store.cancel(Rig.id)
        _ = await install.result
        for revision in [Rig.revisionA, Rig.revisionB] {
            let next = try Rig(killed: killed)
            let other = try rig.publish(revision: revision, variant: "int4", seed: 9)
            let system = FakeTransfer(tasks: old.map(\.id))
            let updated = try next.store(other, parts: (100_000, 1), transfer: system)
            #expect(await updated.state(of: Rig.id) == .notInstalled)
            await next.expectNoRun(model, system)
            await next.expectNoRun(other, system)
            #expect(system.started.isEmpty)
        }
    }

    @Test func removingAndDeletingPartsEndAWantedRun() async throws {
        let (rig, model, transfer, store, install) = try await begin()
        let killed = try Rig(killed: rig)
        let old = transfer.started
        await store.cancel(Rig.id)
        _ = await install.result
        for way in 0..<3 {
            let next = try Rig(killed: killed)
            let system = FakeTransfer(tasks: old.map(\.id), readRun: { next.run(model) })
            let store = try next.store(model, parts: (100_000, 1), transfer: system)
            await store.performHousekeeping()
            #expect(await system.tasks().count == 8)
            switch way {
            case 0: await store.cancel(Rig.id)
            case 1: try await store.discardPartial(Rig.id)
            default: try await store.remove(Rig.id)
            }
            #expect(system.ended.map { $0?.state } == [.cancelled])
            await next.expectNoRun(model, system)
            #expect(await store.state(of: Rig.id) == .notInstalled)
        }
    }
}
