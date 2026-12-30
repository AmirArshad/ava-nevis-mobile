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
