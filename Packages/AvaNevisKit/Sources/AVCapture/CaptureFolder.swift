import AVCore
import Foundation

/// The file calls that can fail while recording. Tests replace them to fill the
/// disk or break a write.
struct CaptureFileOperations: Sendable {
    /// Writes some of the bytes and returns how many, like `write(2)`.
    var write: @Sendable (_ fd: Int32, _ bytes: UnsafeRawBufferPointer) throws -> Int
    var sync: @Sendable (_ fd: Int32) throws -> Void
    /// Cuts the file to this many bytes, like `ftruncate(2)`.
    var truncate: @Sendable (_ fd: Int32, _ length: Int64) throws -> Void
    var writeManifest: @Sendable (_ data: Data, _ url: URL) throws -> Void
    /// Replaces the start of the file, like `pwrite(2)` at offset 0. For `CommittedCount`.
    var overwrite: @Sendable (_ fd: Int32, _ bytes: UnsafeRawBufferPointer) throws -> Void
    var read: @Sendable (_ fd: Int32, _ bytes: UnsafeMutableRawBufferPointer) throws -> Int
    var remove: @Sendable (_ url: URL) throws -> Void
    /// What is at this place, like the `st_mode` of `lstat(2)`.
    var mode: @Sendable (_ url: URL) throws -> mode_t = { url in
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posixError() }
        return info.st_mode
    }
    /// SHA-256 of a whole file. For hours of audio that takes a while.
    var digest: @Sendable (_ url: URL) throws -> String = { try DurableFile.sha256(of: $0) }

    static let live = CaptureFileOperations(
        write: { fd, bytes in
            while true {
                let count = Darwin.write(fd, bytes.baseAddress, bytes.count)
                if count >= 0 { return count }
                if errno != EINTR { throw posixError() }
            }
        },
        sync: { fd in try DurableFile.sync(fileDescriptor: fd) },
        truncate: { fd, length in
            while ftruncate(fd, off_t(length)) != 0 {
                if errno != EINTR { throw posixError() }
            }
        },
        writeManifest: { data, url in try DurableFile.writeAtomically(data, to: url) },
        overwrite: { fd, bytes in
            while pwrite(fd, bytes.baseAddress, bytes.count, 0) < 0 {
                if errno != EINTR { throw posixError() }
            }
        },
        read: { fd, bytes in
            while true {
                let count = Darwin.read(fd, bytes.baseAddress, bytes.count)
                if count >= 0 { return count }
                if errno != EINTR { throw posixError() }
            }
        },
        remove: { url in try FileManager.default.removeItem(at: url) }
    )

    static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

/// One `<sessionID>.capture` folder.
struct CaptureFolder: Sendable {
    static let pathExtension = "capture"
    static let manifestName = "manifest.json"

    let url: URL
    let files: CaptureFileOperations

    init(url: URL, files: CaptureFileOperations) {
        self.url = url
        self.files = files
    }

    init(captures: URL, id: CaptureSessionID, files: CaptureFileOperations) {
        self.init(
            url: captures.appendingPathComponent("\(id.rawValue).\(Self.pathExtension)", isDirectory: true),
            files: files
        )
    }

    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    var id: CaptureSessionID { CaptureSessionID(rawValue: url.deletingPathExtension().lastPathComponent) }
    var manifestURL: URL { url.appendingPathComponent(Self.manifestName) }
    func pieceURL(_ index: Int) -> URL { url.appendingPathComponent(CaptureManifest.Piece.fileName(index)) }

    /// Makes the folder that holds all captures, forces it to disk, and keeps it out
    /// of device backups whatever the user chose for recordings: raw captures are
    /// large and gone soon, and one restored on another device would be offered there
    /// again.
    ///
    /// Apple ("Optimizing Your App's Data for iCloud Backup", and `isExcludedFromBackup`)
    /// names a directory with this flag as the way to leave a group of files out, calls
    /// the flag guidance and not a guarantee, and warns that some file operations reset
    /// it. So it is set again at every start of the recorder and of a recording. A
    /// failure is no reason not to record.
    static func prepare(_ captures: URL) throws {
        try DurableFile.createDirectory(captures)
        allowWritingWhileLocked(captures)
        var url = URL(fileURLWithPath: captures.path, isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Makes the folder and forces it to disk.
    func create() throws {
        let captures = url.deletingLastPathComponent()
        try Self.prepare(captures)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        Self.allowWritingWhileLocked(url)
        try DurableFile.syncDirectory(captures)
    }

    func write(_ manifest: CaptureManifest) throws {
        try files.writeManifest(manifest.data(), manifestURL)
        // The atomic write made a new file.
        Self.allowWritingWhileLocked(manifestURL)
    }

    /// Notes beside a piece that its frames after the counted ones are repeated in the
    /// next piece. The manifest says so too; this is for a recovery without it.
    ///
    /// The caller has forced the next piece to disk before. Otherwise these frames could
    /// be the only copy, and leaving them out would lose audio. The name says it all, so
    /// the note cannot be half written. Without it audio is found twice, never lost, so a
    /// failure is no error.
    func noteRepeatedEnd(of piece: CaptureManifest.Piece) {
        let note = url.appendingPathComponent(piece.countNoteName)
        let fd = open(note.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        close(fd)
        Self.allowWritingWhileLocked(note)
        try? DurableFile.syncDirectory(url)
    }

    /// Deletes the folder so that a crash halfway never leaves audio without its
    /// manifest: such a folder would look like a recoverable capture. Audio goes
    /// first and is forced out, the manifest goes last, together with the lock file and
    /// the committed count, which belongs to the manifest's counts.
    func delete() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
        for name in names where ![Self.manifestName, CaptureLocks.captureFileName, CommittedCount.fileName].contains(name) {
            try files.remove(url.appendingPathComponent(name))
        }
        try DurableFile.syncDirectory(url)
        try files.remove(url)
        try? DurableFile.syncDirectory(url.deletingLastPathComponent())
    }

    /// Protection class "complete until first user authentication": readable and
    /// writable while the device is locked, once it has been unlocked after a
    /// restart. It is the system's default for app files (Apple, "Encrypting Your
    /// App's Files"); it is set here so that a stricter default in the app's
    /// entitlements cannot stop a recording when the screen locks.
    ///
    /// A failure is not an error: the file then has the default class, and losing
    /// audio over it would be worse.
    static func allowWritingWhileLocked(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

/// Writes raw audio into the pieces of one capture and keeps its manifest.
///
/// Not thread safe; the recorder owns it.
final class CaptureWriter {
    let folder: CaptureFolder
    var manifest: CaptureManifest
    /// The manifest as it was last written. `nil` after a failed write: then nobody knows
    /// which one is on disk, and the next commit writes it again.
    private var written: CaptureManifest?
    /// A piece on disk may hold audio that was not counted and will be written again.
    /// Only a manifest that calls the piece closed keeps recovery from counting both.
    private var needsManifestBeforeAudio = false
    /// That piece, with the frames that count, until its audio is in the next piece.
    private var uncutPiece: CaptureManifest.Piece?

    private let framesPerPiece: Int64
    private var fd: Int32 = -1
    private var nextIndex = 1
    /// The file of the committed count, once it is open.
    private var countFD: Int32 = -1

    init(folder: CaptureFolder, manifest: CaptureManifest, pieceDuration: TimeInterval) {
        self.folder = folder
        self.manifest = manifest
        framesPerPiece = max(1, manifest.format.frames(in: pieceDuration))
    }

    deinit {
        if fd >= 0 { close(fd) }
        if countFD >= 0 { close(countFD) }
    }

    /// Writes, forces to disk, then counts. When it throws, nothing was counted and
    /// the piece is closed for good; the next call starts a new one.
    ///
    /// The manifest is not written here: the frames are safe without it, because
    /// recovery reads whatever whole frames the last piece holds. The one exception is
    /// a failed piece that could not be cut back; see `abandonPiece`. The caller goes on
    /// with `writeManifestIfNeeded`.
    func append(_ samples: [Int16]) throws {
        if needsManifestBeforeAudio { try writeManifest() }
        let isNewPiece = fd < 0
        do {
            if isNewPiece { try openPiece() }
            try samples.withUnsafeBytes { bytes in
                // Every Apple platform is little-endian, as the format asks.
                var rest = bytes[...]
                while !rest.isEmpty {
                    let count = try folder.files.write(fd, UnsafeRawBufferPointer(rebasing: rest))
                    guard count > 0 else { throw POSIXError(.EIO) }
                    rest = rest.dropFirst(count)
                }
            }
            try folder.files.sync(fd)
            if isNewPiece { try DurableFile.syncDirectory(folder.url) }
        } catch {
            abandonPiece()
            throw error
        }
        if isNewPiece {
            manifest.pieces.append(.init(index: nextIndex - 1, frames: 0, state: .open))
        }
        manifest.pieces[manifest.pieces.count - 1].frames += Int64(samples.count / manifest.format.channels)
        if let piece = uncutPiece {
            uncutPiece = nil
            folder.noteRepeatedEnd(of: piece)
        }
        noteCommittedCount()
    }

    /// See `CommittedCount`. Not forced to disk. A failure is no error: the note is then
    /// older or missing, and the next commit tries again.
    private func noteCommittedCount() {
        guard let last = manifest.pieces.last else { return }
        if countFD < 0 {
            countFD = open(folder.committedCountURL.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o644)
            guard countFD >= 0 else { return }
            CaptureFolder.allowWritingWhileLocked(folder.committedCountURL)
        }
        try? CommittedCount(piece: last.index, frames: last.frames).record.withUnsafeBytes {
            try folder.files.overwrite(countFD, $0)
        }
    }

    func writeManifest() throws {
        written = nil
        try Signposts.interval("capture.writeManifest") { try folder.write(manifest) }
        written = manifest
        needsManifestBeforeAudio = false
    }

    /// Writes a changed tag and nothing else that is new. When it throws, everything is as
    /// it was: the next commit does not have to write the manifest because of it.
    /// For what the person can still change while it records: the tag and the language.
    func change<Value>(_ part: WritableKeyPath<CaptureManifest, Value>, to value: Value) throws {
        let (known, before) = (written, manifest[keyPath: part])
        manifest[keyPath: part] = value
        do { try writeManifest() } catch {
            let onDisk = try? Data(contentsOf: folder.manifestURL)
            if let onDisk, onDisk == (try? manifest.data()) {
                // In place, and only its flush failed. A power cut can take back this change alone.
                CaptureFolder.allowWritingWhileLocked(folder.manifestURL)
                if known != nil { written = manifest }
                return
            }
            manifest[keyPath: part] = before
            // Also when the file cannot be read now: at worst it has what was wanted.
            written = known
            throw error
        }
    }

    /// Writes the manifest after a commit, unless the one on disk differs only in the
    /// count of the piece being written, and that piece goes on. Recovery does not need
    /// that count: it takes every whole frame an open piece holds. Replacing the manifest
    /// costs two more flushes, so it is not done every second for the count alone;
    /// `CommittedCount` keeps that.
    ///
    /// It compares everything, so that no fact can be forgotten here: a new piece, a
    /// marker, a gap, another input, the start.
    func writeManifestIfNeeded() throws {
        guard var known = written, let last = manifest.pieces.last, last.state == .open, last.frames < framesPerPiece,
              known.pieces.count == manifest.pieces.count
        else { return try writeManifest() }
        known.pieces[known.pieces.count - 1].frames = last.frames
        if known != manifest { try writeManifest() }
    }

    /// The manifest on disk counts less audio than there is. Not after a failed write:
    /// the next commit repeats that one.
    var manifestLacksFrames: Bool { written.map { $0.frames != manifest.frames } ?? false }

    /// Starts a new piece at the next append when this one is long enough. Only
    /// with an up-to-date manifest: recovery trusts the manifest's count for every
    /// piece but the last.
    func rollIfNeeded() {
        guard let last = manifest.pieces.last, last.state == .open, last.frames >= framesPerPiece, written == manifest else { return }
        closePiece()
    }

    func closePiece() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
        if let last = manifest.pieces.indices.last { manifest.pieces[last].state = .closed }
    }

    private func openPiece() throws {
        let url = folder.pieceURL(nextIndex)
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CaptureFileOperations.posixError() }
        nextIndex += 1
        CaptureFolder.allowWritingWhileLocked(url)
    }

    /// Cuts a failed piece back to what was committed, so that audio written again
    /// into the next piece is not found twice. The cut counts only once it is on disk.
    /// When that fails, the next audio waits for the manifest that closes this piece,
    /// and once the audio is in the next piece, a note beside this one says so too.
    private func abandonPiece() {
        guard fd >= 0 else { return }
        let index = nextIndex - 1
        let isCounted = manifest.pieces.last?.index == index
        let frames = isCounted ? manifest.pieces[manifest.pieces.count - 1].frames : 0
        var isCut = true
        do {
            try folder.files.truncate(fd, frames * Int64(manifest.format.bytesPerFrame))
            try folder.files.sync(fd)
        } catch {
            isCut = false
        }
        if isCounted {
            closePiece()
        } else {
            close(fd)
            fd = -1
            if (try? folder.files.remove(folder.pieceURL(index))) != nil {
                // The number is used again: a hole in the numbering means lost audio.
                nextIndex = index
                // A failure does no harm: the old file could only come back under the
                // name of the piece that repeats its audio, never beside it.
                try? DurableFile.syncDirectory(folder.url)
                return
            }
            // It stays, so the manifest has to say that nothing in it counts.
            manifest.pieces.append(.init(index: index, frames: 0, state: .closed))
        }
        if !isCut {
            needsManifestBeforeAudio = true
            uncutPiece = .init(index: index, frames: frames, state: .closed)
        }
    }
}
