import AVCore
import Foundation

/// A capture that holds something but cannot be offered for recovery. It is
/// never deleted by itself: only the user can discard it.
public struct DamagedCapture: Hashable, Identifiable, Sendable {
    public enum Reason: String, Hashable, Sendable {
        /// The folder or a file in it cannot be read now, for example before the
        /// device was unlocked for the first time after a restart.
        case unreadable
        /// The manifest is damaged and there is no raw audio to rebuild it from.
        case noAudioFound
        /// Written by a newer version of the app.
        case newerVersion
        /// The capture may have been saved, but the library could not be asked whether
        /// it has the recording. Perhaps it does, so the capture is
        /// not offered as unsaved. The next look asks again.
        case libraryUnavailable
    }

    public var id: CaptureSessionID
    public var reason: Reason

    public init(id: CaptureSessionID, reason: Reason) {
        self.id = id
        self.reason = reason
    }
}

/// What a capture folder on disk turned out to be.
///
/// `mayBeSaved`: the library may have the recording, or may have had it, so it has to
/// be asked before the capture is offered or removed. False only when the manifest
/// says `recording`: state `encoded` is on disk before any commit begins. A manifest
/// that cannot be read or understood does not say so.
enum CaptureFinding {
    /// Marked saved, and no audio is left in it: only to be deleted. While there is some, the
    /// library is asked first whether its own is still whole, as for any other capture.
    case saved(RecordingID?)
    /// Marked discarded: the library forgets its unfinished copy, then it is deleted.
    case discarded
    /// No audio was ever committed: only to be deleted.
    case empty
    /// Holds audio. The manifest is corrected to what is really there. With
    /// `encodedFile` the finished file is complete and needs no new encoding.
    case recoverable(CaptureManifest, encodedFile: EncodedAudioFile?, mayBeSaved: Bool)
    case damaged(DamagedCapture.Reason, mayBeSaved: Bool)
}

/// One look at a capture folder: what it is, and what it says about itself.
struct CaptureExamination {
    /// The raw pieces as recovery reads them, also when a finished file is there.
    struct RawAudio {
        /// Corrected or rebuilt, in memory only.
        var manifest: CaptureManifest
        /// Pieces that are gone or hold less than was committed, by number.
        var incomplete: Set<Int> = []
        /// Without a manifest only the numbering tells how many are gone.
        var holes = 0
    }

    var finding: CaptureFinding
    /// `nil` when the capture does not say.
    var startedAt: Date?
    var audioOnly: Bool?
    /// `nil` when there is none that this version can read.
    var raw: RawAudio?
    /// What is noted about the finished audio. `nil` when nothing is.
    var note: FinishedAudioNote?
}

extension CaptureFolder {
    static let temporaryManifestPrefix = ".\(manifestName).tmp-"

    /// What one look at the captures folder found.
    struct Listing {
        var folders: [CaptureFolder] = []
        /// `false` when the folder or something in it could not be looked at: then a capture
        /// that is not in `folders` may still exist.
        var isComplete = true
    }

    /// All capture folders, whatever state they are in.
    static func list(_ captures: URL, files: CaptureFileOperations) -> Listing {
        var info = stat()
        // A folder that does not exist holds nothing.
        if lstat(captures.path, &info) != 0, errno == ENOENT { return Listing() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: captures.path) else { return Listing(isComplete: false) }
        var listing = Listing()
        for name in names.sorted() {
            let url = captures.appendingPathComponent(name, isDirectory: true)
            guard url.pathExtension == pathExtension else { continue }
            do {
                // A link is not followed: cleaning up would empty the folder it points to.
                if try files.mode(url) & S_IFMT == S_IFDIR { listing.folders.append(CaptureFolder(url: url, files: files)) }
            } catch {
                // Removed since the names were read, or not to be looked at now.
                if underlyingErrno(error) != ENOENT { listing.isComplete = false }
            }
        }
        return listing
    }

    func removeTemporaryFiles() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        where name.hasPrefix(Self.temporaryManifestPrefix) {
            try? files.remove(url.appendingPathComponent(name))
        }
    }

    /// Looks at the folder and changes nothing. The caller holds its lock.
    func inspect() -> CaptureFinding { examine().finding }

    /// The same look, with everything the capture says.
    ///
    /// - Parameter checksEncodedFile: reads the whole encoded file beside complete raw audio,
    ///   to know that it can be saved as it is. To be asked when it is about to be. Otherwise
    ///   `encodedFile` is `nil` there, and nothing else in the answer is different.
    func examine(checksEncodedFile: Bool = false) -> CaptureExamination {
        let names: [String]
        var framesOnDisk: [Int: Int64] = [:]
        // Something else under the name of a piece, a link for example. It counts as a missing
        // piece, but the folder is not empty.
        var hasFalsePiece = false
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            for name in names {
                guard let index = CaptureManifest.Piece.index(ofFile: name) else { continue }
                guard let size = try size(ofPlainFile: name) else {
                    hasFalsePiece = true
                    continue
                }
                framesOnDisk[index] = size / Int64(PCMFormat.capture.bytesPerFrame)
            }
        } catch {
            return .init(finding: .damaged(.unreadable, mayBeSaved: true))
        }
        let hasAudio = framesOnDisk.values.contains { $0 > 0 }

        /// The audio is there and its manifest is not.
        func rebuilt(_ remains: ManifestReading.Remains, mayBeSaved: Bool) -> CaptureExamination {
            let manifest = rebuild(from: framesOnDisk, names: names, remains: remains)
            return .init(
                finding: .recoverable(manifest, encodedFile: nil, mayBeSaved: mayBeSaved),
                startedAt: manifest.statedStart, audioOnly: remains.audioOnly,
                raw: .init(manifest: manifest, holes: (framesOnDisk.keys.max() ?? 0) - framesOnDisk.count)
            )
        }

        guard names.contains(Self.manifestName) else {
            // The app died before the first manifest was written, or it was lost.
            if hasAudio { return rebuilt(.init(), mayBeSaved: true) }
            let known = !hasFalsePiece && names.allSatisfy {
                $0.hasPrefix(Self.temporaryManifestPrefix) || $0 == CaptureLocks.captureFileName || $0 == CommittedCount.fileName
                    || CaptureManifest.Piece.index(ofFile: $0) != nil
            }
            return .init(finding: known ? .empty : .damaged(.noAudioFound, mayBeSaved: true))
        }

        // A file that cannot be read is not the same as a file with bad content:
        // the content may be fine once the device is unlocked.
        guard let data = try? Data(contentsOf: manifestURL) else {
            return .init(finding: .damaged(.unreadable, mayBeSaved: true))
        }

        switch ManifestReading(data) {
        case .newer:
            return .init(finding: .damaged(.newerVersion, mayBeSaved: true))
        case .damaged(let remains):
            if remains.state == .discarded { return .init(finding: .discarded) }
            let note = remains.state == .saved ? remains.recordingID.map { FinishedAudioNote(recordingID: $0) } : nil
            let mayBeSaved = remains.state != .recording
            if hasAudio {
                var seen = rebuilt(remains, mayBeSaved: mayBeSaved)
                seen.note = note
                return seen
            }
            if remains.state == .saved, holdsNothingElse(names), !hasFalsePiece { return .init(finding: .saved(remains.recordingID)) }
            return .init(
                finding: .damaged(.noAudioFound, mayBeSaved: mayBeSaved),
                startedAt: remains.startedAt.flatMap(CaptureManifest.stated), audioOnly: remains.audioOnly, note: note
            )
        case .valid(let manifest):
            if manifest.state == .discarded { return .init(finding: .discarded) }
            if manifest.state == .saved, !hasAudio, !hasFalsePiece, holdsNothingElse(names) { return .init(finding: .saved(manifest.recordingID)) }
            let mayBeSaved = manifest.state != .recording
            let committed = committedFrames(manifest)
            let corrected = correct(manifest, committed: committed, framesOnDisk: framesOnDisk)
            let hasWholeRawAudio = corrected.frames > 0 && corrected.frames >= manifest.frames
            // With exactly the audio that was encoded, the file decides only about the work to do.
            let needsNoFile = !checksEncodedFile && hasWholeRawAudio && corrected.frames == manifest.frames
            let finding: CaptureFinding = if !needsNoFile, let file = completeEncodedFile(of: manifest, hasWholeRawAudio: hasWholeRawAudio) {
                .recoverable(manifest, encodedFile: file, mayBeSaved: mayBeSaved)
            } else if needsNoFile {
                .recoverable(manifest, encodedFile: nil, mayBeSaved: mayBeSaved)
            } else if corrected.frames > 0 {
                .recoverable(corrected, encodedFile: nil, mayBeSaved: mayBeSaved)
            } else {
                manifest.frames == 0 && !hasFalsePiece ? .empty : .damaged(.noAudioFound, mayBeSaved: mayBeSaved)
            }
            let found = Dictionary(uniqueKeysWithValues: corrected.pieces.map { ($0.index, $0.frames) })
            return .init(
                finding: finding, startedAt: manifest.statedStart, audioOnly: manifest.audioOnly,
                raw: corrected.frames == 0 ? nil : .init(
                    manifest: corrected,
                    incomplete: Set(committed.filter { $0.value > found[$0.key, default: 0] }.keys)
                ),
                note: mayBeSaved ? .init(recordingID: manifest.recordingID, sha256: manifest.encoded?.sha256, byteCount: manifest.encoded?.bytes) : nil
            )
        }
    }

    /// Besides pieces there are only the capture's own small files.
    private func holdsNothingElse(_ names: [String]) -> Bool {
        names.allSatisfy {
            $0 == Self.manifestName || $0.hasPrefix(Self.temporaryManifestPrefix) || $0 == CaptureLocks.captureFileName
                || $0 == CommittedCount.fileName || CaptureManifest.Piece.index(ofFile: $0) != nil
                || CaptureManifest.Piece.counted(byNote: $0) != nil
        }
    }

    /// Whether a piece with audio can be opened now. Its bytes may still be unreadable.
    func canRead(_ raw: CaptureExamination.RawAudio) -> Bool {
        raw.manifest.pieces.contains { piece in
            guard let fd = try? openPiece(piece.index) else { return false }
            close(fd)
            return piece.frames > 0
        }
    }

    /// `nil` for anything but a plain file: a link is not followed, and a pipe is not waited for.
    private func openPiece(_ index: Int) throws -> Int32? {
        let fd = open(pieceURL(index).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ELOOP { return nil }
            throw CaptureFileOperations.posixError()
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = CaptureFileOperations.posixError()
            close(fd)
            throw error
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Everything in the folder, links not followed. `nil` when some of it cannot be measured.
    func byteCount() -> Int64? {
        var isWhole = true
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, errorHandler: { _, _ in
            isWhole = false
            return true
        }) else { return nil }
        var total: Int64 = 0
        for case let file as URL in files {
            var info = stat()
            guard lstat(file.path, &info) == 0 else { return nil }
            if info.st_mode & S_IFMT == S_IFREG { total += Int64(info.st_size) }
        }
        return isWhole ? total : nil
    }

    /// The encoded file, when the manifest vouches for it and it is unchanged. Only a plain
    /// file in the folder itself: a damaged manifest must not name a folder, and a link
    /// is not followed.
    ///
    /// The raw audio is removed after this file is saved, so while all of it is there, the bytes
    /// must be the ones that were written. Without it, or with only a part, the file usually
    /// holds the most, also when it is damaged: see `isBetterThanFile`.
    private func completeEncodedFile(of manifest: CaptureManifest, hasWholeRawAudio: Bool) -> EncodedAudioFile? {
        guard manifest.state == .encoded || manifest.state == .saved, let encoded = manifest.encoded, encoded.bytes > 0,
              !["", ".", ".."].contains(encoded.fileName), !encoded.fileName.contains("/"),
              (try? size(ofPlainFile: encoded.fileName)) == encoded.bytes
        else { return nil }
        if hasWholeRawAudio {
            guard let digest = encoded.sha256, (try? files.digest(url.appendingPathComponent(encoded.fileName))) == digest else { return nil }
        }
        return EncodedAudioFile(
            url: url.appendingPathComponent(encoded.fileName),
            frameCount: encoded.frames,
            duration: manifest.format.duration(ofFrames: encoded.frames),
            byteCount: encoded.bytes
        )
    }

    /// Whether what is left of the raw audio holds more than an encoded file that is not what was
    /// written. Reads the whole file, so it takes a while.
    func isBetterThanFile(_ raw: CaptureExamination.RawAudio, _ encoded: EncodedAudioFile, noted: String?, encoders: any AudioEncoderFactory) -> Bool {
        guard let noted, canRead(raw) else { return false }
        do {
            guard try files.digest(encoded.url) != noted, let readable = try encoders.readableFrames(in: encoded.url) else { return false }
            return readable < raw.manifest.frames
        } catch {
            // Defective storage. Anything else may pass, and then the file counts.
            return underlyingErrno(error) == EIO
        }
    }

    /// What each piece held for certain, by number: the manifest's counts, and for the piece
    /// that was being written the newer one of `CommittedCount`.
    ///
    /// Only while recording. Afterwards the manifest has every count, and one that a
    /// recovery wrote has left out what is gone and marked it already.
    private func committedFrames(_ manifest: CaptureManifest) -> [Int: Int64] {
        var frames = Dictionary(uniqueKeysWithValues: manifest.pieces.map { ($0.index, $0.frames) })
        if manifest.state == .recording, let note = committedCount(),
           manifest.pieces.first(where: { $0.index == note.piece })?.state != .closed {
            frames[note.piece] = max(frames[note.piece, default: 0], note.frames)
        }
        return frames
    }

    /// Brings the manifest in line with the files.
    ///
    /// - The last piece, while open, counts with every whole frame it holds, also
    ///   beyond the count, which is not kept up to date. The file is only ever appended to by one
    ///   writer, so those bytes are audio in the right order, and when only the
    ///   app died they are all good. After a power cut the last second may be
    ///   incomplete, which is better than leaving it out.
    /// - So does an earlier piece that the manifest still calls open: the manifest
    ///   could not be written for a while. A failed write was cut off the file, or no
    ///   later piece was begun before a manifest had closed this one. So what it holds
    ///   beyond the old count is in no other piece.
    /// - A closed piece counts with the committed frames only.
    /// - Audio that was committed and is gone becomes a gap at its place. No crash and no
    ///   power cut takes any, but damage can. `committed` comes from `committedFrames` and
    ///   decides on nothing else.
    private func correct(
        _ manifest: CaptureManifest, committed: [Int: Int64], framesOnDisk: [Int: Int64]
    ) -> CaptureManifest {
        var result = manifest
        result.state = .recording
        result.encoded = nil
        result.pieces = []
        let closed = Set(manifest.pieces.filter { $0.state == .closed }.map(\.index))
        let indices = Set(committed.keys).union(framesOnDisk.keys).sorted()
        var position: Int64 = 0
        for index in indices {
            let onDisk = framesOnDisk[index] ?? 0
            let expected = committed[index] ?? onDisk
            let used = closed.contains(index) ? min(expected, onDisk) : onDisk
            if used > 0 { result.pieces.append(.init(index: index, frames: used, state: .closed)) }
            position += used
            if expected > used {
                result.removeStretch(
                    at: result.format.duration(ofFrames: position),
                    lasting: result.format.duration(ofFrames: expected - used)
                )
            }
        }
        result.clampPositions()
        return result
    }

    /// Without a manifest, only the numbers of the pieces tell that one is missing.
    /// Such a hole becomes a gap of length 0, "length not known".
    ///
    /// A piece counts with every whole frame, unless a note says that its end is
    /// repeated in the next piece and that piece is there and long enough to hold it.
    private func rebuild(from framesOnDisk: [Int: Int64], names: [String], remains: ManifestReading.Remains) -> CaptureManifest {
        let created = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
        var manifest = CaptureManifest(
            sessionID: id,
            startedAt: remains.startedAt ?? created ?? CaptureManifest.unknownStart,
            audioOnly: remains.audioOnly ?? false,
            transcription: remains.transcription,
            tag: remains.tag
        )
        let counted = Dictionary(
            names.compactMap(CaptureManifest.Piece.counted(byNote:)).map { ($0.index, $0.frames) }, uniquingKeysWith: max
        )
        var next = 1
        for (index, onDisk) in framesOnDisk.sorted(by: { $0.key < $1.key }) {
            var frames = onDisk
            if let count = counted[index], count < onDisk, framesOnDisk[index + 1, default: 0] >= onDisk - count { frames = count }
            if index > next { manifest.removeStretch(at: manifest.duration, lasting: 0) }
            next = index + 1
            if frames > 0 { manifest.pieces.append(.init(index: index, frames: frames, state: .closed)) }
        }
        return manifest
    }

    /// `nil` for anything but a plain file in the folder itself. Links are not followed.
    private func size(ofPlainFile name: String) throws -> Int64? {
        var info = stat()
        guard lstat(url.appendingPathComponent(name).path, &info) == 0 else { throw CaptureFileOperations.posixError() }
        return info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : nil
    }

    // MARK: Encoding from the raw pieces

    func encodedURL(_ factory: any AudioEncoderFactory) -> URL {
        url.appendingPathComponent("recording.\(factory.fileExtension)")
    }

    /// Encodes the whole capture from its raw pieces into a new file and returns it
    /// with the manifest of what went in. A piece the device cannot read any more
    /// is left out and becomes a gap, so it does not cost the rest.
    func encode(
        _ manifest: CaptureManifest, with factory: any AudioEncoderFactory
    ) throws -> (EncodedAudioFile, CaptureManifest) {
        let target = encodedURL(factory)
        if FileManager.default.fileExists(atPath: target.path) { try files.remove(target) }
        let encoder = try factory.makeEncoder(at: target, format: manifest.format)
        do {
            Self.allowWritingWhileLocked(target)
            var result = manifest
            result.pieces = []
            var position: Int64 = 0
            for var piece in manifest.pieces {
                let expected = piece.frames
                // Gone or defective costs this piece. Anything else (the device is still
                // locked, too many open files) may pass, so the capture has to stay.
                piece.frames = try read(piece, format: manifest.format, skipping: [ENOENT, EIO], to: encoder.append)
                position += piece.frames
                if piece.frames > 0 { result.pieces.append(piece) }
                if piece.frames < expected {
                    result.removeStretch(
                        at: manifest.format.duration(ofFrames: position),
                        lasting: manifest.format.duration(ofFrames: expected - piece.frames)
                    )
                }
            }
            guard position > 0 else { throw EncodingProblem.noReadableAudio }
            result.clampPositions()
            return (try Self.finish(encoder, expecting: position), result)
        } catch {
            encoder.abandon()
            throw error
        }
    }

    /// Closes the encoder and checks its answer before the raw audio may go.
    static func finish(_ encoder: any IncrementalAudioEncoder, expecting frames: Int64) throws -> EncodedAudioFile {
        let file = try encoder.finish()
        let bytes = (try FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard file.frameCount >= frames, bytes > 0 else {
            throw EncodingProblem.incomplete(expected: frames, encoded: file.frameCount)
        }
        var checked = file
        checked.byteCount = bytes
        return checked
    }

    enum EncodingProblem: Error {
        case noReadableAudio
        case incomplete(expected: Int64, encoded: Int64)
    }

    /// Hands over the frames of a piece in order and returns how many could be read.
    /// - Parameter skipping: errors of the open that mean "no frames". Others are thrown.
    func read(
        _ piece: CaptureManifest.Piece, format: PCMFormat, skipping: Set<Int32>,
        to take: (UnsafeBufferPointer<Int16>) throws -> Void
    ) throws -> Int64 {
        let opened: Int32?
        do { opened = try openPiece(piece.index) } catch {
            if let code = underlyingErrno(error), skipping.contains(code) { return 0 }
            throw error
        }
        guard let fd = opened else { return 0 }
        defer { close(fd) }
        var block = [Int16](repeating: 0, count: format.sampleRate * format.channels)
        var done: Int64 = 0
        while done < piece.frames {
            let wanted = min(block.count / format.channels, Int(piece.frames - done)) * format.bytesPerFrame
            var filled = 0
            try block.withUnsafeMutableBytes { bytes in
                while filled < wanted {
                    let count: Int
                    do {
                        count = try files.read(fd, UnsafeMutableRawBufferPointer(rebasing: bytes[filled..<wanted]))
                    } catch where underlyingErrno(error) == EIO {
                        break
                    }
                    if count == 0 { break }
                    filled += count
                }
            }
            let frames = filled / format.bytesPerFrame
            if frames > 0 {
                try block.withUnsafeBufferPointer { samples in
                    try take(UnsafeBufferPointer(rebasing: samples[..<(frames * format.channels)]))
                }
                done += Int64(frames)
            }
            if filled < wanted { break }
        }
        return done
    }
}
