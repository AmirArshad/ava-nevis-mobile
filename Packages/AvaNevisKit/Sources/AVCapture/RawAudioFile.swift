import AVCore
import Foundation
import os

/// The raw pieces of a capture as one WAV file somewhere else.
extension CaptureFolder {
    static let waveHeaderSize: Int64 = 44
    private static let unfinishedPrefix = ".raw-audio.tmp-"

    /// How large the file gets, or `nil` when the format cannot hold so much: its sizes
    /// have 32 bits.
    static func waveSize(frames: Int64, format: PCMFormat) -> Int64? {
        let (data, overflow) = frames.multipliedReportingOverflow(by: Int64(format.bytesPerFrame))
        return overflow || data > Int64(UInt32.max) - (waveHeaderSize - 8) ? nil : data + waveHeaderSize
    }

    /// The header of 16-bit PCM. AVEncoding has one of its own; the two modules do not
    /// depend on each other.
    private static func waveHeader(frames: Int64, format: PCMFormat) -> Data {
        var header = Data()
        func text(_ value: String) { header.append(contentsOf: value.utf8) }
        func number<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        let bytes = UInt32(frames) * UInt32(format.bytesPerFrame)
        text("RIFF"); number(bytes + UInt32(waveHeaderSize - 8)); text("WAVE")
        text("fmt "); number(UInt32(16)); number(UInt16(1)); number(UInt16(format.channels))
        number(UInt32(format.sampleRate)); number(UInt32(format.sampleRate * format.bytesPerFrame))
        number(UInt16(format.bytesPerFrame)); number(UInt16(16))
        text("data"); number(bytes)
        return header
    }

    /// The folder itself, or the first one above it that is there.
    static func nearestExisting(_ folder: URL) -> URL {
        var url = folder.standardizedFileURL
        while url.path != "/", !FileManager.default.fileExists(atPath: url.path) { url.deleteLastPathComponent() }
        return url
    }

    /// Whether `directory`, there or not, is `folder` or somewhere below it. Compares the
    /// folders themselves and not their names, so a link or another spelling does not hide it.
    static func isInside(_ directory: URL, _ folder: URL) -> Bool {
        func number(_ path: String) -> [UInt64]? {
            var info = stat()
            return stat(path, &info) == 0 ? [UInt64(bitPattern: Int64(info.st_dev)), UInt64(info.st_ino)] : nil
        }
        guard let wanted = number(folder.path), let resolved = realpath(nearestExisting(directory).path, nil) else { return false }
        defer { free(resolved) }
        var path = String(cString: resolved)
        while number(path) != wanted {
            if path == "/" { return false }
            path = (path as NSString).deletingLastPathComponent
        }
        return true
    }

    /// Only while no export into this folder is running.
    static func removeUnfinishedExports(in directory: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(unfinishedPrefix) && UUID(uuidString: String(name.dropFirst(unfinishedPrefix.count))) != nil {
            unlink(directory.appendingPathComponent(name).path)
        }
    }

    static func rawAudioName(startedAt: Date?, id: CaptureSessionID) -> String {
        var name = String(id.rawValue.prefix(8))
        if let startedAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = "yyyy-MM-dd HH.mm"
            name = formatter.string(from: startedAt)
        }
        return "AvaNevis raw audio \(name)"
    }

    /// Writes the file under a temporary name, forces it to disk and gives it `name`, or
    /// `name` with a number. Only reads in the capture folder. On any error nothing is
    /// left in `directory`.
    func writeWave(
        _ raw: CaptureExamination.RawAudio, to directory: URL, name: String, isCancelled: () -> Bool
    ) throws -> RawAudioExport {
        let format = raw.manifest.format
        try DurableFile.createDirectory(directory)
        let temporary = directory.appendingPathComponent("\(Self.unfinishedPrefix)\(UUID().uuidString)")
        let fd = open(temporary.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CaptureFileOperations.posixError() }
        var isOpen = true
        do {
            defer { if isOpen { close(fd) } }
            Self.allowWritingWhileLocked(temporary)
            func write(_ bytes: UnsafeRawBufferPointer) throws {
                var rest = bytes[...]
                while !rest.isEmpty {
                    let count = try files.write(fd, UnsafeRawBufferPointer(rebasing: rest))
                    guard count > 0 else { throw POSIXError(.EIO) }
                    rest = rest.dropFirst(count)
                }
            }
            try Data(count: Int(Self.waveHeaderSize)).withUnsafeBytes(write)
            var frames: Int64 = 0
            var incomplete = raw.incomplete
            for piece in raw.manifest.pieces {
                // One closed piece must not keep the others from the user: nothing is
                // removed here, so leaving it out loses nothing.
                let found = try read(piece, format: format, skipping: [ENOENT, EIO, EACCES, EPERM]) { samples in
                    if isCancelled() { throw CancellationError() }
                    try write(UnsafeRawBufferPointer(samples))
                }
                frames += found
                if found < piece.frames { incomplete.insert(piece.index) }
            }
            guard frames > 0 else { throw EncodingProblem.noReadableAudio }
            guard let size = Self.waveSize(frames: frames, format: format) else { throw RawAudioExportError.tooLong }
            // Only now is it known how much could be read.
            guard lseek(fd, 0, SEEK_SET) == 0 else { throw CaptureFileOperations.posixError() }
            try Self.waveHeader(frames: frames, format: format).withUnsafeBytes(write)
            try files.sync(fd)
            isOpen = false
            guard close(fd) == 0 else { throw CaptureFileOperations.posixError() }
            if isCancelled() { throw CancellationError() }

            let file = try Self.giveName(name, to: temporary, in: directory)
            do { try DurableFile.syncDirectory(directory) } catch {
                unlink(file.path)
                throw error
            }
            return RawAudioExport(
                file: file, duration: format.duration(ofFrames: frames), byteCount: size,
                unreadablePieces: incomplete.count + raw.holes
            )
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    /// Never over an existing file.
    private static func giveName(_ name: String, to temporary: URL, in directory: URL) throws -> URL {
        var number = 1
        while true {
            let file = directory.appendingPathComponent(number == 1 ? "\(name).wav" : "\(name) \(number).wav")
            if renamex_np(temporary.path, file.path, UInt32(RENAME_EXCL)) == 0 { return file }
            guard errno == EEXIST else { throw CaptureFileOperations.posixError() }
            number += 1
        }
    }
}

/// Set from the task that waits, read where the work is done.
final class CancellationFlag: Sendable {
    private let isSet = OSAllocatedUnfairLock(initialState: false)
    var value: Bool { isSet.withLock { $0 } }
    func set() { isSet.withLock { $0 = true } }
}
