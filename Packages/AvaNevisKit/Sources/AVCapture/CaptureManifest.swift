import AVCore
import Foundation

/// `manifest.json` in a capture folder. See `CaptureRecorder` for the format as a
/// whole.
struct CaptureManifest: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    enum State: String, Codable, Sendable {
        /// Audio is being written, or was when the app died.
        case recording
        /// The encoded file is complete and on disk. Whether the library has it is
        /// not known; asking again is safe.
        case encoded
        /// The library has the recording. Only the folder is left to delete.
        case saved
        /// The user discarded it. Only the folder is left to delete.
        case discarded
    }

    struct Piece: Codable, Hashable, Sendable {
        enum State: String, Codable, Sendable {
            /// The file being written. It may hold more frames than committed.
            case open
            /// Finished, or given up after a failed write: exactly the committed
            /// frames count.
            case closed
        }

        var index: Int
        /// Frames known to be on disk. An open piece may hold more: the manifest is not
        /// written again for its count alone. See `CommittedCount`.
        var frames: Int64
        var state: State

        var fileName: String { Self.fileName(index) }

        static func fileName(_ index: Int) -> String {
            "piece-\(String(format: "%06d", index)).pcm"
        }

        /// The name of the note that only `frames` of this piece count.
        var countNoteName: String { "\(fileName.dropLast(4)).counts-\(frames)" }

        static func counted(byNote name: String) -> (index: Int, frames: Int64)? {
            let parts = name.components(separatedBy: ".counts-")
            guard parts.count == 2, let index = index(ofFile: parts[0] + ".pcm"),
                  let frames = Int64(parts[1]), frames >= 0
            else { return nil }
            return (index, frames)
        }

        static func index(ofFile name: String) -> Int? {
            guard name.hasPrefix("piece-"), name.hasSuffix(".pcm") else { return nil }
            let digits = name.dropFirst(6).dropLast(4)
            guard digits.count >= 6, digits.allSatisfy(\.isASCII), let index = Int(digits), index > 0,
                  fileName(index) == name
            else { return nil }
            return index
        }
    }

    struct Encoded: Codable, Hashable, Sendable {
        var fileName: String
        var frames: Int64
        var bytes: Int64
        /// SHA-256 of the file. `nil` in a capture from before it was noted.
        var sha256: String?
    }

    var schemaVersion = currentSchemaVersion
    var sessionID: CaptureSessionID
    var startedAt: Date
    var format = PCMFormat.capture
    /// "Record audio only", fixed at start.
    var audioOnly: Bool
    var transcription: TranscriptionRequest?
    /// The slug of the recording's tag. Can change while recording.
    var tag: String?
    var state = State.recording
    var pieces: [Piece] = []
    var gaps: [CaptureGap] = []
    /// Seconds into the captured audio.
    var markers: [TimeInterval] = []
    var input: AudioInputDescriptor?
    /// Set together with state `encoded`.
    var endReason: CaptureEndReason?
    /// Set together with state `encoded`.
    var encoded: Encoded?
    /// Set together with state `saved`.
    var recordingID: RecordingID?

    var frames: Int64 { pieces.reduce(0) { $0 + $1.frames } }
    var duration: TimeInterval { format.duration(ofFrames: frames) }

    /// Stands for "not known" in a rebuilt manifest.
    static let unknownStart = Date(timeIntervalSince1970: 0)

    /// `startedAt`, when it is one that can be true and shown.
    var statedStart: Date? { Self.stated(startedAt) }

    static func stated(_ date: Date) -> Date? {
        // Up to the year 9999.
        date > unknownStart && date.timeIntervalSince1970 < 253_402_300_800 ? date : nil
    }

    /// Positions can lie past the end when the last second never reached the disk.
    mutating func clampPositions() {
        let end = duration
        gaps = gaps.map { CaptureGap(position: min($0.position, end), duration: $0.duration, reason: $0.reason) }
        markers = markers.map { min($0, end) }
    }

    /// Removes a stretch of lost audio at `position` and moves everything after it.
    /// A length of 0 marks a loss whose length is not known.
    mutating func removeStretch(at position: TimeInterval, lasting length: TimeInterval) {
        func moved(_ value: TimeInterval) -> TimeInterval {
            value <= position ? value : max(position, value - length)
        }
        gaps = gaps.map { CaptureGap(position: moved($0.position), duration: $0.duration, reason: $0.reason) }
        markers = markers.map(moved)
        let gap = CaptureGap(position: position, duration: length, reason: .unknown)
        gaps.insert(gap, at: gaps.firstIndex { $0.position > position } ?? gaps.count)
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(self)
    }
}

/// What is left of a manifest after a crash or damage.
enum ManifestReading {
    case valid(CaptureManifest)
    /// Written by a newer version of the app. Hands off.
    case newer
    /// The text is damaged or a value is invalid. These fields could still be read.
    case damaged(Remains)

    struct Remains {
        var state: CaptureManifest.State?
        var startedAt: Date?
        var audioOnly: Bool?
        var tag: String?
        var transcription: TranscriptionRequest?
        var recordingID: RecordingID?
    }

    /// By itself, so that no other field stands in its way.
    private struct Asked: Decodable { var transcription: TranscriptionRequest? }

    private static func canAdd(_ counts: [Int64]) -> Bool {
        var total: Int64 = 0
        for count in counts {
            let (sum, isTooMuch) = total.addingReportingOverflow(count)
            if isTooMuch { return false }
            total = sum
        }
        return true
    }

    init(_ data: Data) {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let version = object?["schemaVersion"] as? Int, version > CaptureManifest.currentSchemaVersion {
            self = .newer
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let manifest = try? decoder.decode(CaptureManifest.self, from: data),
           manifest.format == .capture,
           manifest.pieces.allSatisfy({ $0.index > 0 && $0.frames >= 0 }),
           Set(manifest.pieces.map(\.index)).count == manifest.pieces.count,
           // Counts that no file can have. `frames` would trap on them, at every launch.
           Self.canAdd(manifest.pieces.map(\.frames)) {
            self = .valid(manifest)
            return
        }
        self = .damaged(Remains(
            state: (object?["state"] as? String).flatMap(CaptureManifest.State.init(rawValue:)),
            startedAt: (object?["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
            audioOnly: object?["audioOnly"] as? Bool,
            tag: object?["tag"] as? String,
            transcription: (try? decoder.decode(Asked.self, from: data))?.transcription,
            recordingID: (object?["recordingID"] as? String).map(RecordingID.init(rawValue:))
        ))
    }
}
