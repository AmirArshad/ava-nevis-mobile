// Runs only where other Opus programs are installed: a Mac, never the simulator.
#if os(macOS)
import AVCore
import Foundation
import Testing
@testable import AVEncoding

/// Other programs against our files. None of these is the desktop app: that is
/// tried with real files on a device.
@Suite struct OtherReadersTests {
    let folder = try! TemporaryFolder()

    private static let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    private static let systemReadsOggOpus: Bool = {
        guard let formats = try? run("/usr/bin/afconvert", ["-hf"]) else { return false }
        return formats.output.contains("Oggf")
    }()

    private static func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    @Test(.enabled(if: systemReadsOggOpus), arguments: [1, 2])
    func systemToolsReadOurFile(channels: Int) throws {
        let opus = folder.file("a.opus"), wav = folder.file("a.wav")
        try encode(Signal.sweep(frames: 200_001 * channels), to: opus, channels: channels)
        let info = try Self.run("/usr/bin/afinfo", [opus.path])
        #expect(info.status == 0, "\(info.output)")
        let conversion = try Self.run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@48000", opus.path, wav.path])
        #expect(conversion.status == 0, "\(conversion.output)")
        let ours = try decode(opus), theirs = try decode(wav)
        #expect(theirs.count == ours.count)
        #expect(correlation(ours, theirs) > 0.999)
    }

    /// The desktop verifies its own recordings with this command.
    @Test(.enabled(if: ffmpeg != nil), arguments: [1, 2])
    func ffmpegReadsOurFile(channels: Int) throws {
        let opus = folder.file("a.opus"), wav = folder.file("a.wav")
        try encode(Signal.sweep(frames: 200_001 * channels), to: opus, channels: channels)
        let result = try Self.run(Self.ffmpeg!, ["-v", "error", "-xerror", "-i", opus.path, "-c:a", "pcm_s16le", wav.path])
        #expect(result.status == 0 && result.output.isEmpty, "\(result.output)")
        let ours = try decode(opus), theirs = try decode(wav)
        #expect(theirs.count == ours.count)
        #expect(correlation(ours, theirs) > 0.999)
    }

    /// A file from ffmpeg with the arguments the desktop passes. Not a file the
    /// desktop made: its bundled ffmpeg may be another version.
    @Test(.enabled(if: ffmpeg != nil))
    func weReadFilesMadeWithTheDesktopsArguments() async throws {
        let ours = folder.file("a.opus"), wav = folder.file("a.wav"), theirs = folder.file("b.opus")
        let left = Signal.sweep(frames: 200_001), right = Signal.sine(700, frames: 200_001)
        try encode(Signal.interleave(left, right), to: ours, channels: 2)
        try await AudioExporter().export(ours, to: wav, as: .wav)
        let result = try Self.run(Self.ffmpeg!, [
            "-i", wav.path, "-c:a", "libopus", "-b:a", "128k", "-vbr", "on", "-compression_level", "7",
            "-application", "audio", "-ar", "48000", "-y", "-loglevel", "error", theirs.path,
        ])
        try #require(result.status == 0, "\(result.output)")
        let reader = try AudioFileDecoder().openReader(for: theirs)
        #expect(reader.format == PCMFormat(sampleRate: 48_000, channels: 2))
        #expect(reader.frameCount == 200_001)
        let decoded = try readAll(reader)
        #expect(decoded.count == 400_002)
        #expect(correlation(Signal.channel(0, of: decoded), left) > 0.98)
        #expect(correlation(Signal.channel(1, of: decoded), right) > 0.98)
    }
}
#endif
