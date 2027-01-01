import AVCore
import COpusKit
import Foundation

/// Reads an Ogg Opus file through opusfile. The audio is always 48 kHz.
final class OpusFileReader: AudioFileReader {
    let format: PCMFormat
    let frameCount: Int64

    private let name: String
    private var file: OpaquePointer?
    /// The frame the next `read` returns first.
    private var position: Int64 = 0
    /// Decoded frames not handed out yet: `scratch[scratchStart..<scratchEnd]`, in frames.
    private var scratch: [Int16]
    private var scratchStart = 0
    private var scratchEnd = 0
    /// Frames missing from a damaged file before the ones in `scratch`.
    private var missingFrames: Int64 = 0
    /// All of them so far, when the file is read through.
    private(set) var allMissingFrames: Int64 = 0
    /// Set when the decoder's position does not match `position`.
    private var needsSeek = false

    /// The longest Opus packet, 120 ms.
    private static let maxPacketFrames = 5_760

    /// Audio decoded and thrown away before a seek target. A packet builds on the
    /// ones before it. opusfile's own 80 ms only bring the decoder close, with
    /// an error that is still audible in the first samples. After half a second
    /// the samples were the same as when reading through, in the tests' signals.
    private static let seekRunUp: Int64 = 24_000

    /// A week. The file size alone would let a forged file of some megabytes
    /// stand for many days of silence.
    private static let maxFrames: Int64 = 7 * 86_400 * 48_000

    /// The most audio a file of this many bytes can hold: a packet takes at least
    /// one byte and one more in the page's table.
    static func maxFrames(inFileOf byteCount: Int64) -> Int64 {
        min(max(byteCount, 0) / 2, maxFrames / Int64(maxPacketFrames)) * Int64(maxPacketFrames)
    }

    init(url: URL) throws {
        name = url.lastPathComponent
        var error: Int32 = 0
        // opusfile without its URL part: this opens local paths only.
        guard let file = try url.withPath({ op_open_file($0, &error) }) else {
            // Nothing was opened, so the reason is the system's.
            throw error == OP_EFAULT ? AudioFileError.cannotOpen(name: name, errno: errno) : Self.error(error, name: name)
        }
        // Total by the position stamps in the file, which are exact to the frame.
        let total = op_pcm_total(file, -1)
        guard total >= 0 else {
            op_free(file)
            throw Self.error(Int32(clamping: total), name: name)
        }
        // The stamps are whatever the file says. A gap between them is read as
        // silence, so a few bytes could otherwise ask for years of it.
        guard total <= Self.maxFrames(inFileOf: op_raw_total(file, -1)) else {
            op_free(file)
            throw AudioFileError.damaged(name: name, detail: "it claims to be longer than it can be")
        }
        // Without dither the same file always gives the same samples.
        op_set_dither_enabled(file, 0)
        // Every link of a chained file must be mono for the file to be mono.
        // Anything else is read as stereo, which also folds down surround.
        let isMono = (0..<op_link_count(file)).allSatisfy { op_channel_count(file, $0) == 1 }
        self.file = file
        format = PCMFormat(sampleRate: 48_000, channels: isMono ? 1 : 2)
        frameCount = total
        scratch = [Int16](repeating: 0, count: Self.maxPacketFrames * format.channels)
    }

    deinit { close() }

    func close() {
        if let file { op_free(file) }
        file = nil
    }

    func seek(toFrame frame: Int64) throws {
        guard file != nil else { throw AudioFileError.closed }
        guard (0...frameCount).contains(frame) else { throw AudioFileError.invalidSeek(frame: frame) }
        guard frame != position else { return }
        position = frame
        needsSeek = true
    }

    func read(maxFrames: Int) throws -> [Int16] {
        guard let file else { throw AudioFileError.closed }
        let wanted = Int(min(Int64(max(maxFrames, 0)), frameCount - position, AudioFileLimit.framesPerRead))
        guard wanted > 0 else { return [] }
        if needsSeek {
            try moveDecoder(file)
            needsSeek = false
        }

        let channels = format.channels
        var output: [Int16] = []
        output.reserveCapacity(wanted * channels)
        while output.count < wanted * channels {
            let room = wanted - output.count / channels
            if missingFrames > 0 {
                let count = min(room, Int(clamping: missingFrames))
                output.append(contentsOf: repeatElement(0, count: count * channels))
                missingFrames -= Int64(count)
            } else if scratchStart < scratchEnd {
                let count = min(room, scratchEnd - scratchStart)
                output.append(contentsOf: scratch[scratchStart * channels..<(scratchStart + count) * channels])
                scratchStart += count
            } else {
                let decodedUpTo = position + Int64(output.count / channels)
                guard try decodePacket(file, expectedAt: decodedUpTo) else { break }
            }
        }
        position += Int64(output.count / channels)
        return output
    }

    /// Seeks so that the next decoded frame is the one at `position`.
    private func moveDecoder(_ file: OpaquePointer) throws {
        scratchStart = 0
        scratchEnd = 0
        missingFrames = 0
        var current = max(0, position - Self.seekRunUp)
        let code = op_pcm_seek(file, current)
        guard code == 0 else { throw Self.error(code, name: name) }
        while current < position, try decodePacket(file, expectedAt: current) {
            let missing = min(missingFrames, position - current)
            missingFrames -= missing
            current += missing
            let skipped = min(Int64(scratchEnd - scratchStart), position - current)
            scratchStart += Int(skipped)
            current += skipped
        }
    }

    /// Fills `scratch`. Returns false at the end of the file.
    private func decodePacket(_ file: OpaquePointer, expectedAt expected: Int64) throws -> Bool {
        while true {
            let frames = scratch.withUnsafeMutableBufferPointer { buffer in
                format.channels == 1
                    ? op_read(file, buffer.baseAddress, Int32(buffer.count), nil)
                    : op_read_stereo(file, buffer.baseAddress, Int32(buffer.count))
            }
            // Pages are missing or damaged. The next packets still decode, and
            // their position tells how much is gone.
            if frames == OP_HOLE { continue }
            guard frames >= 0 else {
                // Whatever this `read` had collected is lost with the error, so
                // the next one must go back for it.
                needsSeek = true
                throw Self.error(frames, name: name)
            }
            guard frames > 0 else { return false }
            scratchStart = 0
            scratchEnd = Int(frames)
            // A gap reads as silence, so that positions stay true.
            missingFrames = max(0, op_pcm_tell(file) - Int64(frames) - expected)
            allMissingFrames += missingFrames
            return true
        }
    }

    private static func error(_ code: Int32, name: String) -> AudioFileError {
        switch code {
        case OP_EREAD: .readFailed(name: name, errno: EIO)
        case OP_EFAULT: .codecFailed("opusfile ran out of memory")
        case OP_ENOTFORMAT: .unsupportedFormat("\(name) is not an Ogg Opus file")
        case OP_EVERSION, OP_EIMPL: .unsupportedFormat("\(name) uses an Opus feature that is not supported")
        case OP_EBADHEADER: .damaged(name: name, detail: "the header is invalid")
        case OP_EBADPACKET: .damaged(name: name, detail: "a packet cannot be decoded")
        case OP_EBADLINK, OP_EBADTIMESTAMP: .damaged(name: name, detail: "the positions in the file are invalid")
        default: .codecFailed("opusfile error \(code)")
        }
    }
}
