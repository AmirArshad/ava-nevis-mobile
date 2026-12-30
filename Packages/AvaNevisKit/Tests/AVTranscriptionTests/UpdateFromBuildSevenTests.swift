import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// The folders of build 7, byte for byte as it writes them. Never made with today's encoder.
enum BuildSeven {
    enum Folder: String, CaseIterable, Sendable { case waiting, halfDone, finishedNotSaved, failedNotTold }

    static let job = "73BC99B8-1830-4EB2-AAF6-83F7656C6B52"

    static func jobFile(sequence: Int = 4, starts: Int = 0, recording: String = "20260101_120000", id: String = job, outcome: String = "") -> String {
        #"{"starts":\#(starts),"recordingID":"\#(recording)","id":"\#(id)","request":{"engine":"parakeet-v3","language":"en"},"sequence":\#(sequence),"startedAtWindow":0\#(outcome)}"#
    }
    static let failure = #","outcome":{"failed":{"message":"Transcription was cancelled.","code":"CANCELLED"}}"#
    private static let binding = #""binding":{"identity":{"variant":"","revision":"rev-1","model":"model-parakeet-v3"},"layout":2,"engine":"parakeet-v3","audio":"5-307adf39f23daebb772283bdda71cb2c2a7485a614315a9880c3b29a5c1ec2d7"}"#
    static let windows = [
        #"{"compute":{"requested":"cpuAndNeuralEngine"},"index":0,"pieces":[{"e":1.5,"t":"one","b":true,"s":1}],\#(binding),"start":0,"lookahead":[],"end":453600}"#,
        #"{"compute":{"requested":"cpuAndNeuralEngine"},"index":1,"pieces":[{"e":40.5,"t":"two","b":true,"s":40}],\#(binding),"start":453600,"lookahead":[],"end":901440}"#,
        #"{"compute":{"requested":"cpuAndNeuralEngine"},"index":2,"pieces":[{"e":70.5,"t":"three","b":true,"s":70}],\#(binding),"start":901440,"end":1280000,"lookahead":[]}"#,
    ]
    static let result = #"{"engineRun":{"deviceModel":"iPhone18,2","appVersion":"0.1 (1)","completedAt":721692800,"model":"model-parakeet-v3","requestedCompute":"cpuAndNeuralEngine","engineLabel":"parakeet-v3","engine":"parakeet-v3","osVersion":"26.1","modelRevision":"rev-1"},"segments":[{"words":[{"start":1,"end":1.5,"text":"one"}],"end":1.5,"start":1,"text":"one"},{"words":[{"start":40,"end":40.5,"text":"two"}],"end":40.5,"start":40,"text":"two"},{"words":[{"start":70,"end":70.5,"text":"three"}],"end":70.5,"start":70,"text":"three"}],"language":"en","duration":80}"#

    static func files(_ folder: Folder) -> [String: String] {
        switch folder {
        case .waiting: ["job.json": jobFile()]
        case .halfDone: ["job.json": jobFile(starts: 1), "window-000000.json": windows[0], "window-000001.json": windows[1]]
        case .finishedNotSaved: [
            "job.json": jobFile(starts: 1), "window-000000.json": windows[0], "window-000001.json": windows[1], "window-000002.json": windows[2],
            "result.json": result,
        ]
        case .failedNotTold: ["job.json": jobFile(outcome: failure)]
        }
    }

    /// Its reader, as it was: what it does not take is a job that it deletes.
    static func reads(_ folder: URL) -> Bool {
        struct Record: Decodable {
            enum Outcome: Decodable { case failed(code: String, message: String?) }
            struct Request: Decodable {
                struct Answer: Decodable { var choice: String, stamp: String }
                var engine: String, language: String?, replacement: Answer?
            }
            var id: UUID, recordingID: String, request: Request, sequence: Int, outcome: Outcome?, starts: Int, startedAtWindow: Int
        }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return false }
        return record.id == UUID(uuidString: folder.lastPathComponent)
    }
}

/// The first launch after the update from build 7, and saved jobs that cannot be read for a while.
@Suite(.timeLimit(.minutes(1))) struct UpdateFromBuildSevenTests {
    private static let words = [
        SpokenWord(start: 1, end: 1.5, text: "one"), SpokenWord(start: 40, end: 40.5, text: "two"), SpokenWord(start: 70, end: 70.5, text: "three"),
    ]

    private func world(_ folder: BuildSeven.Folder) async throws -> World {
        let world = try World(words: Self.words)
        try await world.add { $0.transcription = .pending; $0.transcriptionRequest = World.request }
        try write(BuildSeven.files(folder), to: BuildSeven.job, in: world)
        return world
    }

    private func write(_ files: [String: String], to job: String, in world: World) throws {
        let folder = world.directories.transcriptionJobs.appendingPathComponent(job)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in files { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
    }

    /// Every file with its bytes.
    private func contents(_ world: World) throws -> [String: Data] {
        var all: [String: Data] = [:]
        for folder in world.jobFolders {
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                all["\(folder.lastPathComponent)/\(name)"] = try Data(contentsOf: folder.appendingPathComponent(name))
            }
        }
        return all
    }

    @Test(arguments: BuildSeven.Folder.allCases) func aSavedJobEndsOnce(_ folder: BuildSeven.Folder) async throws {
        let world = try await world(folder)
        #expect(BuildSeven.reads(world.jobFolders[0]))
        let queue = await world.launch()
        await queue.resumePending()
        if folder == .failedNotTold {
            #expect(await world.library.status(World.id) == .failed(code: "CANCELLED", message: "Transcription was cancelled."))
            #expect(await world.library.saves.isEmpty)
        } else {
            try await queue.wait(for: .completed)
            #expect(await world.library.saves.map(\.wordTexts) == [["one", "two", "three"]])
        }
        // Only the windows that are not there yet.
        let asked = switch folder {
        case .waiting: 3
        case .halfDone: 1
        case .finishedNotSaved, .failedNotTold: 0
        }
        #expect(await world.engine.offsets.count == asked)
        if folder == .halfDone { #expect(await world.engine.offsets[0] > 45) }
        #expect(world.jobFolders.isEmpty)
    }

    @Test(arguments: [BuildSeven.Folder.waiting, .halfDone]) func readingChangesNoByteAndBuildSevenCanGoOn(_ folder: BuildSeven.Folder) async throws {
        let world = try await world(folder)
        let before = try contents(world)
        let queue = await world.launch(active: false)
        await queue.resumePending()
        #expect(await queue.jobState(for: World.id) == .waiting(.appNotActive))
        #expect(try contents(world) == before)

        // Used for a while, and then the app is ended.
        let used = await world.launch { $0.behaviours = [0: .hangIgnoringCancel] }
        await used.resumePending()
        let engine = world.engine
        try await eventually("a window runs") { await engine.offsets.count == 1 }
        #expect(world.jobFolders.count == 1)
        #expect(BuildSeven.reads(world.jobFolders[0]))
    }

    // MARK: Without access

    enum Refused: String, CaseIterable, Sendable {
        case theList = "", folder, job = "job.json", window = "window-000001.json", result = "result.json"
    }

    /// Takes away the right to read, as the lock of the iPhone does before its first unlock.
    private func setReadable(_ readable: Bool, _ what: Refused, in world: World) throws {
        let list = world.directories.transcriptionJobs, job = list.appendingPathComponent(BuildSeven.job)
        let url = switch what {
        case .theList: list
        case .folder: job
        case .job, .window, .result: job.appendingPathComponent(what.rawValue)
        }
        let isFolder = what == .theList || what == .folder
        try FileManager.default.setAttributes([.posixPermissions: readable ? (isFolder ? 0o755 : 0o644) : 0], ofItemAtPath: url.path)
    }

    @Test(arguments: Refused.allCases) func oneRefusedReadStopsEverythingUntilTheNextOpening(_ refused: Refused) async throws {
        let world = try await world(refused == .result ? .finishedNotSaved : .halfDone)
        // One that has no job yet, a second saved job, and a folder that makes no sense.
        let withoutJob = RecordingID("b"), other = RecordingID("c")
        for id in [withoutJob, other] { try await world.add(id) { $0.transcription = .pending; $0.transcriptionRequest = World.request } }
        let otherJob = UUID().uuidString
        try write(["job.json": BuildSeven.jobFile(sequence: 2, recording: other.rawValue, id: otherJob)], to: otherJob, in: world)
        try write(["job.json": "{", "window-000000.json": BuildSeven.windows[0]], to: UUID().uuidString, in: world)
        let before = try contents(world)

        try setReadable(false, refused, in: world)
        let queue = await world.launch()
        await queue.resumePending()
        // Opened again, and still refused, as with a disk error on an unlocked iPhone.
        await world.desk.setAppActive(false)
        await world.desk.setAppActive(true)
        await queue.resumePending()
        await #expect(throws: TranscriptionError.self) { try await queue.enqueue(withoutJob, request: World.request) }
        await #expect(throws: TranscriptionError.self) { try await queue.enqueuePending(withoutJob, request: World.request, origin: .person) }
        await #expect(throws: TranscriptionError.self) { try await queue.change(withoutJob, to: World.request) }
        await queue.cancel(World.id)
        await queue.dropJobIfDeleted(World.id)
        #expect(await queue.jobStates().isEmpty)
        #expect(world.log.events.isEmpty)
        try setReadable(true, refused, in: world)
        #expect(try contents(world) == before)

        await world.desk.setAppActive(false)
        await world.desk.setAppActive(true)
        for id in [World.id, withoutJob, other] { try await queue.wait(for: .completed, id) }
        #expect(await world.library.saves.count == 3)
        // The saved job goes on from its last window; the two others are new.
        #expect(await world.engine.offsets.count == (refused == .result ? 6 : 7))
        #expect(world.jobFolders.isEmpty)
    }

    /// The first reading went well, and a file is refused when its job begins.
    @Test func aCheckpointThatIsRefusedLaterIsKept() async throws {
        let world = try await world(.halfDone)
        let queue = await world.launch(active: false)
        await queue.resumePending()
        let before = try contents(world)
        try setReadable(false, .window, in: world)
        await world.desk.setAppActive(true)
        try await eventually("it was looked at") { await queue.hasNoAccess }
        await world.desk.setAppActive(false)
        try setReadable(true, .window, in: world)
        #expect(try contents(world) == before)
        #expect(world.log.events.isEmpty)

        await world.desk.setAppActive(true)
        try await queue.wait(for: .completed)
        #expect(await world.engine.offsets.count == 1)
        #expect(await world.library.saves.count == 1)
    }
}
