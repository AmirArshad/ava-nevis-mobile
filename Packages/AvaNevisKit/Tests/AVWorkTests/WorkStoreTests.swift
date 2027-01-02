import AVCore
import Foundation
import Testing
@testable import AVWork

@Suite struct WorkStoreTests {
    private let world: Installation
    private let store: WorkStore
    private let id = WorkJobID(rawValue: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
    private let file = "11111111-2222-3333-4444-555555555555.json"
    private let text = """
        {"version":1,"id":"11111111-2222-3333-4444-555555555555","recording":"20261230_170000","kind":"summary","origin":"person","position":7,"paused":false,\
        "asked":"2026-12-30T17:00:00Z","starts":0,"request":{"writer":"apple","once":false,"format":"meeting","replaces":"s1"},"failure":null}
        """

    init() throws {
        world = try Installation()
        store = WorkStore(root: world.root)
    }

    private var entry: WorkEntry {
        WorkEntry(
            id: id, recordingID: RecordingID("20261230_170000"), kind: .summary, origin: .person, position: 7,
            asked: Date(timeIntervalSince1970: 1_798_650_000), request: WorkRequest(writer: "apple", once: false, format: "meeting", replaces: "s1")
        )
    }

    private func put(_ text: String, _ name: String? = nil) throws { try Data(text.utf8).write(to: world.root.appendingPathComponent(name ?? file)) }

    @Test func theFormatOfTheContract() throws {
        try put(text)
        #expect(try store.read().entries == [entry])
        try store.write(entry)
        let written = try world.json(id)
        #expect(written as NSDictionary == (try JSONSerialization.jsonObject(with: Data(text.utf8))) as! NSDictionary)
        var failed = entry
        failed.failure = WorkFailure(code: "X", message: "m", model: ModelID(rawValue: "a"), remedy: .setUpModel)
        failed.isPaused = true
        try store.write(failed)
        #expect(try store.read().entries == [failed])
    }

    /// Builds 1 to 3 wrote none of the later fields, and one version only that a setup is followed.
    @Test func olderFilesOfSpeakersAreRead() throws {
        for (request, expected) in [
            (#"{"speakers":3}"#, WorkRequest(speakers: 3)),
            (#"{"afterSetup":true}"#, WorkRequest(afterSetup: true)),
        ] {
            try put(text.replacing("\"summary\"", with: "\"speakers\"")
                .replacing(#"{"writer":"apple","once":false,"format":"meeting","replaces":"s1"}"#, with: request))
            let contents = try store.read()
            #expect(contents.entries.map(\.request) == [expected])
        }
        var named = entry
        named.request = WorkRequest(afterSetup: true, setupOf: ModelID(rawValue: "a"))
        try store.write(named)
        #expect(try store.read().entries == [named])
    }

    @Test(arguments: ["{", "", "{\"version\":1}", "{\"version\":0}", "[]"]) func damagedIsNotAbsent(_ content: String) throws {
        try put(content)
        let contents = try store.read()
        #expect(contents.damaged == [id] && contents.entries.isEmpty && contents.newer.isEmpty)
        try store.setAside(id)
        #expect(try store.read().damaged.isEmpty)
        #expect(try String(contentsOf: world.root.appendingPathComponent("damaged/\(file)"), encoding: .utf8) == content)
    }

    @Test func aFileOfAnotherJobIsDamaged() throws {
        try put(text, "\(UUID().uuidString).json")
        #expect(try store.read().damaged.count == 1)
    }

    @Test func aHigherVersionIsNeitherReadNorDamaged() throws {
        try put(#"{"version":2,"kind":"something new"}"#)
        let contents = try store.read()
        #expect(contents.newer == [id] && contents.damaged.isEmpty && contents.entries.isEmpty)
    }

    @Test func otherNamesAreLeftAlone() throws {
        for name in ["\(id.rawValue.uuidString).pieces.json", ".\(file).tmp-1", "notes.json"] { try put("{", name) }
        #expect(try store.read().damaged.isEmpty)
    }

    // MARK: Finished pieces

    @Test func thePiecesGoWithTheirJob() throws {
        try store.write(entry)
        #expect(store.pieces(of: id) == nil)
        try store.write(pieces: Data("one".utf8), of: id)
        try store.write(pieces: Data("two".utf8), of: id)
        try store.write(entry)
        #expect(store.pieces(of: id) == Data("two".utf8))
        #expect(try store.read().pieces == [id] && store.read().entries == [entry])
        try store.remove(id)
        #expect(world.files.isEmpty)
    }

    /// The job is still there after a removal that failed, and so is what was done of it.
    @Test func aJobThatCannotBeRemovedKeepsItsPieces() throws {
        try store.write(entry)
        try store.write(pieces: Data("one".utf8), of: id)
        var refusing = store
        refusing.removeFile = { _ in throw POSIXError(.EIO) }
        #expect(throws: POSIXError.self) { try refusing.remove(id) }
        #expect(store.pieces(of: id) != nil)
    }

    /// The app ended between the two removals. What a later version of the app wrote is not touched.
    @Test func piecesWithoutAJobGoAtTheNextStart() async throws {
        let later = WorkJobID(), waiting = WorkJobID(), a = RecordingID("a")
        world.add(a)
        world.change { $0.saved.append(.init(kind: .transcription, recording: a, job: WorkJobID())) }
        try put(#"{"version":2}"#, "\(later.rawValue.uuidString).json")
        try store.write(WorkEntry(id: waiting, recordingID: a, kind: .summary, origin: .person, position: 0, asked: entry.asked))
        for job in [id, later, waiting] { try store.write(pieces: Data("one".utf8), of: job) }
        try put("{", "notes.pieces.json")
        let launch = await Launch(world, active: false)
        #expect(await launch.job(waiting) != nil)
        #expect(store.pieces(of: id) == nil)
        #expect(store.pieces(of: later) != nil && store.pieces(of: waiting) != nil && world.files["notes.pieces.json"] != nil)
    }

    /// The app ended between a file and its name. What is in it is a transcript's text, so it goes
    /// at the next start that could read everything, and nothing that only looks like it does.
    @Test func halfWrittenFilesGoAtTheNextStart() async throws {
        let waiting = WorkJobID(), a = RecordingID("a")
        world.add(a)
        world.change { $0.saved.append(.init(kind: .transcription, recording: a, job: WorkJobID())) }
        try store.write(WorkEntry(id: waiting, recordingID: a, kind: .summary, origin: .person, position: 0, asked: entry.asked))
        let end = ".tmp-\(UUID().uuidString)", job = id.rawValue.uuidString
        let ours = [id, waiting].flatMap { [".\($0.rawValue.uuidString).json\(end)", ".\($0.rawValue.uuidString).pieces.json\(end)"] }
        let others = [
            "\(job).json\(end)", ".\(job).json.tmp-1", ".\(job).json\(end)x", ".\(job).other.json\(end)", ".notes.json\(end)", ".\(job)\(end)",
            ".aaaaaaaa-2222-3333-4444-555555555555.json\(end)", ".DS_Store",
        ]
        for name in ours + others { try put("{", name) }
        let names = { try Set(FileManager.default.contentsOfDirectory(atPath: world.root.path)) }

        // Not while something cannot be read.
        let before = try names()
        let launch = await Launch(world, active: false, starts: false)
        await launch.transcription.set { $0.cannotRead = true }
        #expect(await launch.queue.start() == false)
        #expect(try names() == before)

        await launch.transcription.set { $0.cannotRead = false }
        #expect(await launch.queue.start())
        #expect(try names() == before.subtracting(ours))
        #expect(await launch.job(waiting) != nil)
    }

    enum End: CaseIterable { case cancelled, dismissed, deleted, done }

    /// They stay with a job that waits or has failed, and are gone with every end of it.
    @Test(arguments: End.allCases) func theyStayAsLongAsTheJob(_ end: End) async throws {
        let a = RecordingID("a")
        world.add(a)
        world.change { $0.saved.append(.init(kind: .transcription, recording: a, job: WorkJobID())) }
        let launch = await Launch(world), queue = launch.queue
        await launch.summary.set { $0.isHeld = true }
        let job = await queue.add(.summary, for: a, WorkRequest(), origin: .person)
        try await launch.runs(job)
        #expect(await queue.savePieces(Data("one".utf8), of: job))
        #expect(await !queue.savePieces(Data("one".utf8), of: WorkJobID()))
        if end == .dismissed { await launch.summary.set { $0.failure = WorkFailure(code: "NO", remedy: .retry) } } else {
            try await queue.pause(job)
        }
        await launch.summary.set { $0.isHeld = false }
        try await eventually("it stopped") { await world.gate.holder == nil }
        #expect(await queue.pieces(of: job) == Data("one".utf8))
        // It does not run now.
        #expect(await !queue.savePieces(Data("two".utf8), of: job))

        switch end {
        case .cancelled: try await queue.cancel(job)
        case .dismissed: try await queue.dismiss(job)
        case .deleted:
            world.change { $0.recordings = [] }
            await queue.recordingWasDeleted(a)
        case .done:
            try await queue.resume(job)
            try await launch.isDone()
        }
        #expect(world.files.isEmpty)
        #expect(await queue.pieces(of: job) == nil)
    }

    @Test(arguments: [false, true]) func oneFileWithoutAccessIsNoAnswerAtAll(theFolder: Bool) throws {
        try put(text)
        try put(text, "\(UUID().uuidString).json")
        let path = theFolder ? world.root.path : world.root.appendingPathComponent(file).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        #expect(throws: NoAccess.self) { try store.read() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        #expect(try store.read().entries.count == 1)
    }

    @Test func noFolderIsAnEmptyOrder() throws {
        let store = WorkStore(root: world.root.appendingPathComponent("new/work-queue"))
        #expect(try store.read().entries.isEmpty)
        try store.remove(id)
        try store.write(entry)
        #expect(try store.read().entries == [entry])
        try store.remove(id)
        #expect(try store.read().entries.isEmpty)
    }
}
