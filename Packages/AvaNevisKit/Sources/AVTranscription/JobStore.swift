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

/// What the finished windows come to. Only what is still asked for: the model is in memory beside it.
struct Checkpoint: Sendable {
    /// How many windows are finished.
    private(set) var count = 0
    private(set) var position: Int64 = 0
    /// Everything so far.
    private(set) var pieces: [TimedPiece] = []
    /// What the last window heard beyond its end.
    private(set) var lookahead: [TimedPiece] = []
    private(set) var computes: Set<EngineCompute> = []
    /// The last pieces so far, as many as joining the next window looks at.
    var tail: [TimedPiece] { Array(pieces[max(0, pieces.count - PieceAssembly.seamPieces)...]) }

    mutating func append(_ window: WindowRecord) {
        count += 1
        position = window.end
        pieces += window.pieces
        lookahead = window.lookahead
        computes.insert(window.compute)
    }
}

/// A job as it was read, with what else its folder holds.
struct SavedJob: Sendable {
    var record: JobRecord
    /// The finished transcript, until the library has it.
    var result: Transcript?
    /// Whether a part of the recording has been transcribed already.
    var hasStarted: Bool
    /// How much of the recording the finished windows cover.
    var savedSeconds = 0.0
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

    /// - Parameter old: The job whose finished transcript this one takes over. That one keeps it too.
    func create(_ record: JobRecord, withResultOf old: UUID? = nil) throws {
        try FileManager.default.createDirectory(at: folder(record.id), withIntermediateDirectories: true)
        if let old {
            // Before `job.json`, so that a crash leaves garbage and the old job. A copy on the same
            // volume takes no space, which is what was missing.
            try FileManager.default.copyItem(at: result(old), to: result(record.id))
            try DurableFile.sync(result(record.id))
        }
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
        for name in try DurableFile.names(in: root) ?? [] {
            guard let id = UUID(uuidString: name) else { continue }
            let windows = (try DurableFile.names(in: folder(id)) ?? []).filter { $0.hasPrefix(Self.windowPrefix) }
            var last: Data?
            for window in windows.sorted() { last = try DurableFile.contents(of: folder(id).appendingPathComponent(window)) }
            let end = last.flatMap { try? JSONDecoder().decode(WindowRecord.self, from: $0) }?.end ?? 0
            let result = try result(for: id)
            if let record = try decoded(JobRecord.self, at: job(id)), record.id == id {
                let hasWindows = windows.contains(window(id, 0).lastPathComponent)
                jobs.append(SavedJob(record: record, result: result, hasStarted: hasWindows || result != nil, savedSeconds: Double(end) / Double(AudioWindow.sampleRate)))
            } else {
                garbage.append(id)
            }
        }
        return (jobs.sorted { $0.record.sequence < $1.record.sequence }, garbage)
    }

    /// `nil`: there is no such file, or it makes no sense.
    private func decoded<Value: Decodable>(_ type: Value.Type, at url: URL) throws(NoAccess) -> Value? {
        try DurableFile.contents(of: url).flatMap { try? JSONDecoder().decode(type, from: $0) }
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
        while let data = try DurableFile.contents(of: window(id, checkpoint.count)) {
            guard let record = try? JSONDecoder().decode(WindowRecord.self, from: data),
                  record.index == checkpoint.count,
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
    func hasWindows(_ id: UUID) throws(NoAccess) -> Bool { try DurableFile.contents(of: window(id, 0)) != nil }

    private func clearCheckpoint(_ id: UUID) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(Self.windowPrefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func saveResult(_ transcript: Transcript, for id: UUID) throws {
        try DurableFile.writeAtomically(JSONEncoder().encode(transcript), to: result(id))
    }

    func removeResult(_ id: UUID) { try? FileManager.default.removeItem(at: result(id)) }

    func result(for id: UUID) throws(NoAccess) -> Transcript? { try decoded(Transcript.self, at: result(id)) }
}
