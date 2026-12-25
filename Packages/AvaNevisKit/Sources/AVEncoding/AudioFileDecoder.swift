import AVCore
import AVFAudio
import Foundation

/// Opens saved recordings as raw audio: Ogg Opus, always at 48 kHz, and 16-bit
/// PCM WAV at its own sample rate. The content decides which, not the name.
public struct AudioFileDecoder: AudioFileDecoding {
    public init() {}

    public func openReader(for url: URL) throws -> any AudioFileReader {
        switch try AudioContainer(of: url) {
        case .oggOpus: try OpusFileReader(url: url)
        case .wav: try WAVFileReader(url: url)
        case .m4a: throw AudioFileError.unsupportedFormat("\(url.lastPathComponent) is an M4A file, which is only written for sharing")
        }
    }
}

/// The kinds of audio file the app writes.
public enum AudioContainer: String, Codable, Sendable {
    case oggOpus
    case wav
    case m4a

    /// Recognises a file by its first bytes.
    init(of url: URL) throws {
        let name = url.lastPathComponent
        let fd = try url.withPath { open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else {
            throw errno == ENOENT ? AudioFileError.notFound(name: name) : AudioFileError.cannotOpen(name: name, errno: errno)
        }
        defer { close(fd) }
        var start = [UInt8](repeating: 0, count: 8)
        _ = try start.withUnsafeMutableBytes { try readFully(fd, into: $0, at: 0, name: name) }
        if start.starts(with: Array("OggS".utf8)) {
            self = .oggOpus
        } else if start.starts(with: Array("RIFF".utf8)) {
            self = .wav
        } else if start[4...].starts(with: Array("ftyp".utf8)) {
            self = .m4a
        } else {
            throw AudioFileError.unsupportedFormat("\(name) is not an Ogg Opus, WAV or M4A file")
        }
    }
}

/// What a file holds, found without decoding it.
public struct AudioFileInfo: Hashable, Sendable {
    public var container: AudioContainer
    public var sampleRate: Int
    public var channels: Int
    /// Frames at `sampleRate`.
    public var frameCount: Int64

    public var duration: TimeInterval { Double(frameCount) / Double(sampleRate) }
}

extension AudioFileInfo {
    /// Probes an `.opus`, `.wav` or `.m4a` file.
    public init(probing url: URL) throws {
        let container = try AudioContainer(of: url)
        if container == .m4a {
            guard let file = try? AVAudioFile(forReading: url) else {
                throw AudioFileError.damaged(name: url.lastPathComponent, detail: "the M4A file cannot be opened")
            }
            try self.init(
                m4a: url.lastPathComponent,
                sampleRate: file.fileFormat.sampleRate,
                channels: file.fileFormat.channelCount,
                frameCount: file.length
            )
        } else {
            let reader = try AudioFileDecoder().openReader(for: url)
            defer { reader.close() }
            self.init(
                container: container,
                sampleRate: reader.format.sampleRate,
                channels: reader.format.channels,
                frameCount: reader.frameCount
            )
        }
    }

    /// What the system read from the header of the M4A file `name`, which is
    /// passed on as it stands there.
    init(m4a name: String, sampleRate: Double, channels: UInt32, frameCount: Int64) throws {
        guard let rate = Int(exactly: sampleRate.rounded()), AudioFileLimit.sampleRates.contains(rate),
              channels > 0, frameCount >= 0
        else {
            throw AudioFileError.damaged(name: name, detail: "the M4A header is invalid")
        }
        self.init(container: .m4a, sampleRate: rate, channels: Int(channels), frameCount: frameCount)
    }
}
