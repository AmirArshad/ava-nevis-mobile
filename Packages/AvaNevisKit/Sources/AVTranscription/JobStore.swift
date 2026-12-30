import AVCore
import Foundation

/// A job as it is on disk (`job.json`).
struct JobRecord: Hashable, Codable, Sendable {
    enum Outcome: Hashable, Codable, Sendable {
        case failed(code: String, message: String?)
    }

    var id: UUID
    var recordingID: RecordingID
    var request: TranscriptionRequest
    /// Order in the queue.
    var sequence: Int
    /// Set before the library is told, so a crash in between is finished at the
    /// next launch and the job does not run again.
    var outcome: Outcome?
    /// How often the app started on this job without finishing a window or
    /// pausing, and at which window. See `TranscriptionQueue.maximumStarts`.
    var starts = 0
    var startedAtWindow = 0
}

/// What a checkpoint was made from. A checkpoint is continued only when all of
/// it is the same.
struct CheckpointBinding: Hashable, Codable, Sendable {
    var audio: String
    var engine: EngineID
    var identity: EngineModelIdentity
    /// Raised when the window or stitching rules change, or what an engine is given to hear
    /// (`TranscriptionEngine.hearsEvenedSound`).
    var layout = 2
}

/// One finished window (`window-000012.json`). Windows are separate files, so a
/// checkpoint late in a three-hour recording costs as little as the first.
struct WindowRecord: Hashable, Codable, Sendable {
    var index: Int
    /// Owned range in 16 kHz samples.
    var start: Int64
    var end: Int64
    /// What this window adds to the transcript, in recording time.
    var pieces: [TimedPiece]
    /// What it heard beyond its end, for joining the next window.
    var lookahead: [TimedPiece]
    var binding: CheckpointBinding
    var compute: EngineCompute
}

struct Checkpoint: Sendable {
    private(set) var windows: [WindowRecord] = []
    /// The last pieces so far, as many as joining the next window looks at.
    private(set) var tail: [TimedPiece] = []
    var position: Int64 { windows.last?.end ?? 0 }
    /// Everything so far. Put together anew each time, so not for every window.
    var pieces: [TimedPiece] { windows.flatMap(\.pieces) }

    mutating func append(_ window: WindowRecord) {
        windows.append(window)
        tail = Array((tail + window.pieces.suffix(PieceAssembly.seamPieces)).suffix(PieceAssembly.seamPieces))
    }
}

/// Something is there and cannot be read now: protected before the first unlock, refused, or a
/// disk error. It says nothing about what is in it, so nothing may be deleted, made anew or
/// started because of it.
struct NoAccess: Error {
    var path: String
    var reason: any Error
}

/// A job as it was read, with what else its folder holds.
struct SavedJob: Sendable {
    var record: JobRecord
    /// The finished transcript, until the library has it.
    var result: Transcript?
    /// Whether a part of the recording has been transcribed already.
    var hasStarted: Bool
}

/// The queue's folder: one folder per job.
///
/// Every read has three answers: it is not there, it makes no sense (read in full), or there is
/// no access (`NoAccess`).
///
///     <root>/<job>/job.json            the job; without it the folder is garbage
///     <root>/<job>/window-000000.json  finished windows, in order
///     <root>/<job>/result.json         the finished transcript, until the library has it
struct JobStore: Sendable {
    let root: URL

    private static let windowPrefix = "window-"

    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func job(_ id: UUID) -> URL { folder(id).appendingPathComponent("job.json") }
    private func result(_ id: UUID) -> URL { folder(id).appendingPathComponent("result.json") }
    private func window(_ id: UUID, _ index: Int) -> URL {
        folder(id).appendingPathComponent(Self.windowPrefix + String(format: "%06d.json", index))
    }

    func create(_ record: JobRecord) throws {
        try FileManager.default.createDirectory(at: folder(record.id), withIntermediateDirectories: true)
        try save(record)
        try DurableFile.syncDirectory(root)
    }

    func save(_ record: JobRecord) throws {
        try DurableFile.writeAtomically(JSONEncoder().encode(record), to: job(record.id))
    }

    /// Every job, in order, and the folders without a job that makes sense: the library still
    /// knows what is pending. Changes nothing. Every file is read to its end first, so that one
    /// that cannot be read stops everything.
    func read() throws(NoAccess) -> (jobs: [SavedJob], garbage: [UUID]) {
        var jobs: [SavedJob] = [], garbage: [UUID] = []
        for name in try names(in: root) ?? [] {
            guard let id = UUID(uuidString: name) else { continue }
            let windows = (try names(in: folder(id)) ?? []).filter { $0.hasPrefix(Self.windowPrefix) }
            for window in windows { _ = try data(at: folder(id).appendingPathComponent(window)) }
            let result = try result(for: id)
            if let record = try decoded(JobRecord.self, at: job(id)), record.id == id {
                let hasWindows = windows.contains(window(id, 0).lastPathComponent)
                jobs.append(SavedJob(record: record, result: result, hasStarted: hasWindows || result != nil))
            } else {
                garbage.append(id)
            }
        }
        return (jobs.sorted { $0.record.sequence < $1.record.sequence }, garbage)
    }

    /// `nil`: there is no such file.
    private func data(at url: URL) throws(NoAccess) -> Data? {
        do { return try Data(contentsOf: url) } catch {
            if isAbsent(url) { return nil }
            throw NoAccess(path: url.lastPathComponent, reason: error)
        }
    }

    /// Asked of the file system itself: how Foundation wraps the reason differs from call to call.
    private func isAbsent(_ url: URL) -> Bool {
        var info = stat()
        // A file where a folder belongs is no folder.
        guard lstat(url.path, &info) != 0 else { return url.hasDirectoryPath && info.st_mode & S_IFMT == S_IFREG }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// `nil`: there is no such file, or it makes no sense.
    private func decoded<Value: Decodable>(_ type: Value.Type, at url: URL) throws(NoAccess) -> Value? {
        try data(at: url).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    /// `nil`: there is no such folder.
    private func names(in folder: URL) throws(NoAccess) -> [String]? {
        do { return try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            if isAbsent(folder) { return nil }
            throw NoAccess(path: folder.lastPathComponent, reason: error)
        }
    }

    /// `job.json` goes first, so a crash half way leaves garbage and not a job.
    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: job(id))
        try? DurableFile.syncDirectory(folder(id))
        try? FileManager.default.removeItem(at: folder(id))
        try? DurableFile.syncDirectory(root)
    }

    /// The finished windows made from `binding`. Any other checkpoint is deleted.
    func checkpoint(_ id: UUID, binding: CheckpointBinding) throws(NoAccess) -> Checkpoint {
        var checkpoint = Checkpoint()
        while let data = try data(at: window(id, checkpoint.windows.count)) {
            guard let record = try? JSONDecoder().decode(WindowRecord.self, from: data),
                  record.index == checkpoint.windows.count,
                  record.start == checkpoint.position, record.end > record.start,
                  record.binding == binding
            else {
                clearCheckpoint(id)
                return Checkpoint()
            }
            checkpoint.append(record)
        }
        return checkpoint
    }

    func save(_ record: WindowRecord, for id: UUID) throws {
        try DurableFile.writeAtomically(JSONEncoder().encode(record), to: window(id, record.index))
    }

    /// Whether a part of the recording has been transcribed already.
    func hasWindows(_ id: UUID) throws(NoAccess) -> Bool { try data(at: window(id, 0)) != nil }

    private func clearCheckpoint(_ id: UUID) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(Self.windowPrefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func saveResult(_ transcript: Transcript, for id: UUID) throws {
        try DurableFile.writeAtomically(JSONEncoder().encode(transcript), to: result(id))
    }

    func result(for id: UUID) throws(NoAccess) -> Transcript? { try decoded(Transcript.self, at: result(id)) }
}
