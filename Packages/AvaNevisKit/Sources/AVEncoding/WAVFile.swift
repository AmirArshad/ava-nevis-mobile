import AVCore
import Foundation

/// Reads a 16-bit PCM WAV file at its own sample rate.
final class WAVFileReader: AudioFileReader {
    let format: PCMFormat
    let frameCount: Int64

    private let name: String
    private var fd: Int32
    private let dataOffset: Int64
    private var position: Int64 = 0

    init(url: URL) throws {
        let name = url.lastPathComponent
        let fd = try url.withPath { open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { throw AudioFileError.cannotOpen(name: name, errno: errno) }
        do {
            let layout = try Self.parseHeader(fd, name: name)
            format = layout.format
            dataOffset = layout.dataOffset
            frameCount = layout.dataSize / Int64(layout.format.bytesPerFrame)
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.name = name
        self.fd = fd
    }

    deinit { close() }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    func seek(toFrame frame: Int64) throws {
        guard fd >= 0 else { throw AudioFileError.closed }
        guard (0...frameCount).contains(frame) else { throw AudioFileError.invalidSeek(frame: frame) }
        position = frame
    }

    func read(maxFrames: Int) throws -> [Int16] {
        guard fd >= 0 else { throw AudioFileError.closed }
        let wanted = Int(min(Int64(max(maxFrames, 0)), frameCount - position))
        guard wanted > 0 else { return [] }
        let offset = dataOffset + position * Int64(format.bytesPerFrame)
        // WAV is little-endian, and so is every device this runs on.
        let samples = try [Int16](unsafeUninitializedCapacity: wanted * format.channels) { buffer, count in
            let bytes = UnsafeMutableRawBufferPointer(buffer)
            let read = try Self.read(fd, into: bytes, at: offset, name: name)
            count = read / format.bytesPerFrame * format.channels
        }
        position += Int64(samples.count / format.channels)
        return samples
    }

    private struct Layout {
        var format: PCMFormat
        var dataOffset: Int64
        var dataSize: Int64
    }

    private static func parseHeader(_ fd: Int32, name: String) throws -> Layout {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AudioFileError.readFailed(name: name, errno: errno) }
        let fileSize = Int64(info.st_size)

        let riff = try bytes(fd, count: 12, at: 0, name: name)
        guard riff.count == 12, riff.starts(with: Array("RIFF".utf8)), riff[8...].starts(with: Array("WAVE".utf8)) else {
            throw AudioFileError.unsupportedFormat("\(name) is not a WAV file")
        }
        var format: PCMFormat?
        var offset: Int64 = 12
        while offset + 8 <= fileSize {
            let header = try bytes(fd, count: 8, at: offset, name: name)
            guard header.count == 8 else { break }
            let size = Int64(uint32(header, 4))
            let body = offset + 8
            if header.starts(with: Array("fmt ".utf8)) {
                format = try parseFormat(try bytes(fd, count: Int(min(size, 40)), at: body, name: name), name: name)
            } else if header.starts(with: Array("data".utf8)) {
                guard let format else { break }
                // A file cut short, or written by a program that never came back
                // to fill in the size, promises more than there is.
                return Layout(format: format, dataOffset: body, dataSize: min(size, fileSize - body))
            }
            offset = body + size + (size & 1)
        }
        throw AudioFileError.damaged(name: name, detail: "the WAV header is incomplete")
    }

    private static func parseFormat(_ fmt: [UInt8], name: String) throws -> PCMFormat {
        guard fmt.count >= 16 else { throw AudioFileError.damaged(name: name, detail: "the WAV header is incomplete") }
        var tag = uint16(fmt, 0)
        // The extensible form carries the real tag at the start of its GUID.
        if tag == 0xFFFE, fmt.count >= 26 { tag = uint16(fmt, 24) }
        let format = PCMFormat(sampleRate: Int(uint32(fmt, 4)), channels: Int(uint16(fmt, 2)))
        guard tag == 1, uint16(fmt, 14) == 16, (1...2).contains(format.channels), format.sampleRate > 0,
              Int(uint16(fmt, 12)) == format.bytesPerFrame
        else {
            throw AudioFileError.unsupportedFormat("\(name) is not 16-bit PCM in mono or stereo")
        }
        return format
    }

    private static func bytes(_ fd: Int32, count: Int, at offset: Int64, name: String) throws -> [UInt8] {
        try [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
            filled = try read(fd, into: UnsafeMutableRawBufferPointer(buffer), at: offset, name: name)
        }
    }

    /// Reads until `bytes` is full or the file ends.
    private static func read(_ fd: Int32, into bytes: UnsafeMutableRawBufferPointer, at offset: Int64, name: String) throws -> Int {
        var done = 0
        while done < bytes.count {
            let count = pread(fd, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
            if count < 0 {
                if errno == EINTR { continue }
                throw AudioFileError.readFailed(name: name, errno: errno)
            }
            if count == 0 { break }
            done += count
        }
        return done
    }

    private static func uint16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }

    private static func uint32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(uint16(bytes, at)) | UInt32(uint16(bytes, at + 2)) << 16
    }
}

/// The 44-byte header of a 16-bit PCM WAV file.
enum WAVHeader {
    static let size = 44

    static func make(format: PCMFormat, frames: Int64) throws -> Data {
        let dataSize = frames * Int64(format.bytesPerFrame)
        guard let size = UInt32(exactly: dataSize + 36) else {
            throw AudioFileError.unsupportedFormat("the recording is too long for a WAV file, which holds at most 4 GB")
        }
        var header = Data()
        func append(_ text: String) { header.append(contentsOf: text.utf8) }
        func append<Integer: FixedWidthInteger>(_ value: Integer) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        append("RIFF")
        append(size)
        append("WAVEfmt ")
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(format.channels))
        append(UInt32(format.sampleRate))
        append(UInt32(format.sampleRate * format.bytesPerFrame))
        append(UInt16(format.bytesPerFrame))
        append(UInt16(16))
        append("data")
        append(UInt32(dataSize))
        return header
    }
}
