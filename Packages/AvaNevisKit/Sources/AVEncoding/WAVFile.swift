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
        let wanted = Int(min(Int64(max(maxFrames, 0)), frameCount - position, AudioFileLimit.framesPerRead))
        guard wanted > 0 else { return [] }
        let offset = dataOffset + position * Int64(format.bytesPerFrame)
        // WAV is little-endian, and so is every device this runs on.
        let samples = try [Int16](unsafeUninitializedCapacity: wanted * format.channels) { buffer, count in
            let bytes = UnsafeMutableRawBufferPointer(buffer)
            let read = try readFully(fd, into: bytes, at: offset, name: name)
            count = read / format.bytesPerFrame * format.channels
        }
        position += Int64(samples.count / format.channels)
        return samples
    }

    /// Far more chunks than any program writes ahead of the audio. Without a limit
    /// a file of empty chunks costs one system call for every eight bytes.
    private static let maxChunks = 1_000

    /// The GUID of plain PCM in the extensible format.
    private static let pcmGUID: [UInt8] = [1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71]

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
        for _ in 0..<maxChunks where offset + 8 <= fileSize {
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
        // The extensible form names the real format in a GUID.
        let isPCM = switch uint16(fmt, 0) {
        case 1: true
        case 0xFFFE: fmt.count >= 40 && Array(fmt[24..<40]) == pcmGUID
        default: false
        }
        let format = PCMFormat(sampleRate: Int(uint32(fmt, 4)), channels: Int(uint16(fmt, 2)))
        guard isPCM, uint16(fmt, 14) == 16, (1...2).contains(format.channels),
              Int(uint16(fmt, 12)) == format.bytesPerFrame
        else {
            throw AudioFileError.unsupportedFormat("\(name) is not 16-bit PCM in mono or stereo")
        }
        guard AudioFileLimit.sampleRates.contains(format.sampleRate) else {
            throw AudioFileError.unsupportedFormat("\(name) has an impossible sample rate, \(format.sampleRate) Hz")
        }
        return format
    }

    private static func bytes(_ fd: Int32, count: Int, at offset: Int64, name: String) throws -> [UInt8] {
        try [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
            filled = try readFully(fd, into: UnsafeMutableRawBufferPointer(buffer), at: offset, name: name)
        }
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
        guard let channels = UInt16(exactly: format.channels), channels > 0,
              let bytesPerFrame = UInt16(exactly: Int(channels) * 2),
              let sampleRate = UInt32(exactly: format.sampleRate), sampleRate > 0,
              let bytesPerSecond = UInt32(exactly: Int64(sampleRate) * Int64(bytesPerFrame)),
              frames >= 0
        else {
            throw AudioFileError.unsupportedFormat("a WAV file cannot hold \(frames) frames at \(format.sampleRate) Hz with \(format.channels) channels")
        }
        let (dataSize, overflow) = frames.multipliedReportingOverflow(by: Int64(bytesPerFrame))
        guard !overflow, dataSize <= Int64(UInt32.max) - 36 else {
            throw AudioFileError.unsupportedFormat("the recording is too long for a WAV file, which holds at most 4 GB")
        }
        var header = Data()
        func append(_ text: String) { header.append(contentsOf: text.utf8) }
        func append<Integer: FixedWidthInteger>(_ value: Integer) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        append("RIFF")
        append(UInt32(dataSize + 36))
        append("WAVEfmt ")
        append(UInt32(16))
        append(UInt16(1))
        append(channels)
        append(sampleRate)
        append(bytesPerSecond)
        append(bytesPerFrame)
        append(UInt16(16))
        append("data")
        append(UInt32(dataSize))
        return header
    }
}
