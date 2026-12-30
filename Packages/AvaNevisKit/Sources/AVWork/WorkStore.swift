import AVCore
import Foundation

/// A job of the order as it is on disk (`<job id>.json`).
///
/// For a transcription it holds only its place, whether it is paused and, at the end, why it
/// failed: its own `job.json` stays the truth.
struct WorkEntry: Hashable, Sendable {
    var id: WorkJobID
    var recordingID: RecordingID
    var kind: WorkKind
    var origin: WorkOrigin
    var position: Int
    var isPaused = false
    /// Whole seconds, as in the file.
    var asked: Date
    /// How often a model was loaded for it without a saved piece or an orderly stop.
    var starts = 0
    var request = WorkRequest()
    var failure: WorkFailure?

    var place: WorkPlace { WorkPlace(position: position, kind: kind, asked: asked) }
    var ticket: WorkTicket { WorkTicket(id: id, recordingID: recordingID, kind: kind, origin: origin, request: request) }

    /// The same order after every start, also for two jobs at one place.
    static func inOrder(_ a: WorkEntry, _ b: WorkEntry) -> Bool {
        a.place == b.place ? a.id.rawValue.uuidString < b.id.rawValue.uuidString : a.place < b.place
    }
}

extension WorkEntry: Codable {
    static let version = 1

    private enum Key: String, CodingKey {
        case version, id, recording, kind, origin, position, paused, asked, starts, request, failure
    }

    private static let names: [WorkKind: String] = [.transcription: "transcription", .speakers: "speakers", .summary: "summary"]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        let name = try values.decode(String.self, forKey: .kind)
        guard let kind = Self.names.first(where: { $0.value == name })?.key else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: name)
        }
        self.kind = kind
        id = try values.decode(WorkJobID.self, forKey: .id)
        recordingID = try values.decode(RecordingID.self, forKey: .recording)
        origin = try values.decode(WorkOrigin.self, forKey: .origin)
        position = try values.decode(Int.self, forKey: .position)
        isPaused = try values.decode(Bool.self, forKey: .paused)
        asked = try values.decode(Date.self, forKey: .asked)
        starts = try values.decode(Int.self, forKey: .starts)
        request = try values.decode(WorkRequest.self, forKey: .request)
        failure = try values.decode(WorkFailure?.self, forKey: .failure)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(Self.version, forKey: .version)
        try values.encode(id, forKey: .id)
        try values.encode(recordingID, forKey: .recording)
        try values.encode(Self.names[kind], forKey: .kind)
        try values.encode(origin, forKey: .origin)
        try values.encode(position, forKey: .position)
        try values.encode(isPaused, forKey: .paused)
        try values.encode(asked, forKey: .asked)
        try values.encode(starts, forKey: .starts)
        try values.encode(request, forKey: .request)
        try values.encode(failure, forKey: .failure)
    }
}

/// The order's folder, one file for each job. The only writer of these files.
///
/// Used by `WorkQueue` alone and without waiting, so that a change in memory and on disk is one
/// step for everybody else.
struct WorkStore: Sendable {
    struct Contents: Sendable {
        var entries: [WorkEntry] = []
        /// Read in full, and no sense in it.
        var damaged: [WorkJobID] = []
        /// Written by a later version of the app. Never touched.
        var newer: [WorkJobID] = []
        /// The jobs with finished pieces.
        var pieces: [WorkJobID] = []
        /// Files that were being written when the app ended. Nothing reads them, and there is a
        /// transcript's text in those of pieces.
        var halfWritten: [String] = []
    }

    let root: URL
    /// For tests: a full disk, and a kill after any write.
    var writeFile: @Sendable (Data, URL) throws -> Void = { try DurableFile.writeAtomically($0, to: $1) }
    /// Also when it is gone already.
    var removeFile: @Sendable (URL) throws -> Void = { file in
        guard unlink(file.path) == 0 || errno == ENOENT || errno == ENOTDIR else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func file(_ id: WorkJobID) -> URL { root.appendingPathComponent("\(id.rawValue.uuidString).json") }

    private static let piecesEnding = ".pieces.json"
    private func piecesFile(_ id: WorkJobID) -> URL { root.appendingPathComponent(id.rawValue.uuidString + Self.piecesEnding) }

    /// Exactly a name that this gives to a file.
    private static func isOurs(_ name: String) -> Bool {
        [piecesEnding, ".json"].contains { ending in
            guard name.hasSuffix(ending) else { return false }
            let id = String(name.dropLast(ending.count))
            return UUID(uuidString: id)?.uuidString == id
        }
    }

    /// Everything, or nothing when one file cannot be read. Changes nothing.
    func read() throws(NoAccess) -> Contents {
        var contents = Contents()
        for name in try DurableFile.names(in: root) ?? [] {
            if let target = DurableFile.target(ofTemporary: name), Self.isOurs(target) {
                contents.halfWritten.append(name)
                continue
            }
            if name.hasSuffix(Self.piecesEnding), let id = UUID(uuidString: String(name.dropLast(Self.piecesEnding.count))) {
                contents.pieces.append(WorkJobID(rawValue: id))
                continue
            }
            guard name.hasSuffix(".json"), let raw = UUID(uuidString: String(name.dropLast(5))) else { continue }
            let id = WorkJobID(rawValue: raw)
            guard let data = try DurableFile.contents(of: root.appendingPathComponent(name)) else { continue }
            struct Version: Decodable { var version: Int }
            let version = try? JSONDecoder().decode(Version.self, from: data).version
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let version, version > WorkEntry.version {
                contents.newer.append(id)
            } else if version == WorkEntry.version, let entry = try? decoder.decode(WorkEntry.self, from: data), entry.id == id {
                contents.entries.append(entry)
            } else {
                contents.damaged.append(id)
            }
        }
        return contents
    }

    func write(_ entry: WorkEntry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        try DurableFile.createDirectory(root)
        try writeFile(encoder.encode(entry), file(entry.id))
    }

    /// The pieces go after the job: without their job they are removed at the next start, and a job
    /// that could not be removed still has them.
    func remove(_ id: WorkJobID) throws {
        try removeFile(file(id))
        try? removePieces(of: id)
        // It is gone for this launch in any case. Only a power cut could bring it back.
        try? DurableFile.syncDirectory(root)
    }

    /// Only their service knows whether they make sense.
    func pieces(of id: WorkJobID) -> Data? { try? DurableFile.contents(of: piecesFile(id)) }

    /// How much of the job they are, as their service wrote it with them.
    func savedFraction(of id: WorkJobID) -> Double? {
        struct Progress: Decodable { var fraction: Double }
        guard let data = pieces(of: id), let read = try? JSONDecoder().decode(Progress.self, from: data) else { return nil }
        return (0...1).contains(read.fraction) ? read.fraction : nil
    }

    func write(pieces: Data, of id: WorkJobID) throws {
        try DurableFile.createDirectory(root)
        try writeFile(pieces, piecesFile(id))
    }

    func removePieces(of id: WorkJobID) throws {
        let file = piecesFile(id)
        // Most jobs have none.
        guard access(file.path, F_OK) == 0 else { return }
        try removeFile(file)
    }

    func removeHalfWritten(_ name: String) throws { try removeFile(root.appendingPathComponent(name)) }

    private var damaged: URL { root.appendingPathComponent("damaged", isDirectory: true) }

    /// Keeps a damaged file for whoever looks into it, where nobody reads it again.
    func setAside(_ id: WorkJobID) throws {
        try DurableFile.createDirectory(damaged)
        try move(file(id), to: damaged.appendingPathComponent(file(id).lastPathComponent))
        // What is left of the job is of no use to anybody.
        try? removePieces(of: id)
        try DurableFile.syncDirectory(damaged)
        try DurableFile.syncDirectory(root)
    }

    /// Files set aside that nobody has been told of. The name says it, so a restart changes nothing.
    var hasSetAside: Bool { !newlySetAside.isEmpty }
    private var newlySetAside: [URL] {
        ((try? DurableFile.names(in: damaged)) ?? []).filter { $0.hasSuffix(".json") }.map(damaged.appendingPathComponent)
    }

    func setAsideWasSeen() throws {
        for file in newlySetAside { try move(file, to: file.appendingPathExtension("seen")) }
        try DurableFile.syncDirectory(damaged)
    }

    private func move(_ file: URL, to target: URL) throws {
        guard rename(file.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
