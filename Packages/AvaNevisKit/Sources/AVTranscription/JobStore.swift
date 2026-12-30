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

/// The queue's folder: one folder per job.
///
///     <root>/<job>/job.json            the job; without it the folder is garbage
///     <root>/<job>/window-000000.json  finished windows, in order
///     <root>/<job>/result.json         the finished transcript, until the library has it
struct JobStore: Sendable {
    let root: URL

    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func job(_ id: UUID) -> URL { folder(id).appendingPathComponent("job.json") }
    private func result(_ id: UUID) -> URL { folder(id).appendingPathComponent("result.json") }
    private func window(_ id: UUID, _ index: Int) -> URL {
        folder(id).appendingPathComponent(String(format: "window-%06d.json", index))
    }

    func create(_ record: JobRecord) throws {
        try FileManager.default.createDirectory(at: folder(record.id), withIntermediateDirectories: true)
        try save(record)
        try DurableFile.syncDirectory(root)
    }

    func save(_ record: JobRecord) throws {
        try DurableFile.writeAtomically(JSONEncoder().encode(record), to: job(record.id))
    }

    /// Every job, in order. Folders without a readable job are deleted: the
    /// library still knows what is pending.
    func loadAll() -> [JobRecord] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var records: [JobRecord] = []
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            if let data = try? Data(contentsOf: job(id)),
               let record = try? JSONDecoder().decode(JobRecord.self, from: data), record.id == id {
                records.append(record)
            } else {
                remove(id)
            }
        }
        return records.sorted { $0.sequence < $1.sequence }
    }

    /// `job.json` goes first, so a crash half way leaves garbage and not a job.
    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: job(id))
        try? DurableFile.syncDirectory(folder(id))
        try? FileManager.default.removeItem(at: folder(id))
        try? DurableFile.syncDirectory(root)
    }

    /// The finished windows made from `binding`. Any other checkpoint is deleted.
    func checkpoint(_ id: UUID, binding: CheckpointBinding) -> Checkpoint {
        var checkpoint = Checkpoint()
        while let data = try? Data(contentsOf: window(id, checkpoint.windows.count)) {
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
    func hasWindows(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: window(id, 0).path) }

    private func clearCheckpoint(_ id: UUID) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("window-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func saveResult(_ transcript: Transcript, for id: UUID) throws {
        try DurableFile.writeAtomically(JSONEncoder().encode(transcript), to: result(id))
    }

    func result(for id: UUID) -> Transcript? {
        (try? Data(contentsOf: result(id))).flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
    }
}
