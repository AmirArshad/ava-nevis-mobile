import Foundation

/// How many frames of the piece being written were committed. Written beside the pieces
/// after every commit, over the one before, and never forced to disk.
///
/// Recovery takes every whole frame of an open piece and needs no count for that. With it,
/// it also notices when committed audio is gone from the file, and says how much. The
/// manifest has a count for this too, but an old one.
///
/// It is written only after the flush of the frames it names, and a piece is never cut to
/// less than its committed frames. So a valid note never promises more than was on disk,
/// however old it is. A piece whose number is used again never had a commit, so no note
/// names it. When the app dies, the system keeps the last note. A power cut can take it, or
/// leave an older one: then a loss may be reported too short, or not at all.
struct CommittedCount: Hashable, Sendable {
    static let fileName = "committed.count"

    var piece: Int
    var frames: Int64

    /// "AVNcnt" and the version of the record.
    private static let mark: UInt64 = 0x4156_4E63_6E74_0001
    static let recordSize = 32

    /// Mark, piece, frames and a check value over them, 8 bytes each, little-endian.
    var record: [UInt8] {
        let fields = [Self.mark, UInt64(bitPattern: Int64(piece)), UInt64(bitPattern: frames)]
        let bytes = fields.flatMap { field in withUnsafeBytes(of: field.littleEndian, Array.init) }
        return bytes + withUnsafeBytes(of: Self.check(bytes).littleEndian, Array.init)
    }

    init(piece: Int, frames: Int64) {
        self.piece = piece
        self.frames = frames
    }

    /// `nil` for anything but a whole record: zeros, a half-written one, another version.
    init?(record: [UInt8]) {
        guard record.count == Self.recordSize else { return nil }
        func field(_ index: Int) -> UInt64 {
            record[(index * 8)..<(index * 8 + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        guard field(0) == Self.mark, field(3) == Self.check(record[..<24]),
              let piece = Int(exactly: field(1)), let frames = Int64(exactly: field(2)), piece > 0, frames > 0
        else { return nil }
        self.init(piece: piece, frames: frames)
    }

    /// FNV-1a, 64 bits.
    private static func check(_ bytes: some Sequence<UInt8>) -> UInt64 {
        bytes.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
    }
}

extension CaptureFolder {
    var committedCountURL: URL { url.appendingPathComponent(CommittedCount.fileName) }

    /// Whatever keeps the note from being read is the same as no note.
    func committedCount() -> CommittedCount? {
        let fd = open(committedCountURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // One byte more, so that a longer file is not taken for a record.
        var bytes = [UInt8](repeating: 0, count: CommittedCount.recordSize + 1)
        let count = pread(fd, &bytes, bytes.count, 0)
        return count < 0 ? nil : CommittedCount(record: Array(bytes[..<count]))
    }
}
