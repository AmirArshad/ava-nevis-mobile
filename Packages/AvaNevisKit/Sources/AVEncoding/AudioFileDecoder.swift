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
        let count = pread(fd, &start, start.count, 0)
        guard count >= 0 else { throw AudioFileError.readFailed(name: name, errno: errno) }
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

    /// Probes an `.opus`, `.wav` or `.m4a` file.
    public init(probing url: URL) throws {
        container = try AudioContainer(of: url)
        if container == .m4a {
            do {
                let file = try AVAudioFile(forReading: url)
                sampleRate = Int(file.fileFormat.sampleRate)
                channels = Int(file.fileFormat.channelCount)
                frameCount = file.length
            } catch {
                throw AudioFileError.damaged(name: url.lastPathComponent, detail: "the M4A file cannot be opened")
            }
        } else {
            let reader = try AudioFileDecoder().openReader(for: url)
            defer { reader.close() }
            sampleRate = reader.format.sampleRate
            channels = reader.format.channels
            frameCount = reader.frameCount
        }
    }
}
