import AVCore
import AVFAudio
import Foundation
import Synchronization
import Testing
@testable import AVEncoding

@Suite struct AudioExporterTests {
    let folder = try! TemporaryFolder()

    @Test(arguments: [1, 2])
    func wavExportIsSampleExact(channels: Int) async throws {
        let opus = folder.file("a.opus"), wav = folder.file("a.wav")
        try encode(Signal.sweep(frames: 200_001 * channels), to: opus, channels: channels)
        try await AudioExporter().export(opus, to: wav, as: .wav)
        #expect(try folder.names == ["a.opus", "a.wav"])
        #expect(try decode(wav) == (try decode(opus)))
        // And the system reads it the same way.
        let file = try AVAudioFile(forReading: wav)
        #expect(file.length == 200_001)
        #expect(Int(file.fileFormat.channelCount) == channels)
    }

    @Test(arguments: [1, 2])
    func m4aExportKeepsLengthAndSignal(channels: Int) async throws {
        let opus = folder.file("a.opus"), m4a = folder.file("a.m4a")
        let tone = Signal.sweep(frames: 200_001)
        try encode(channels == 1 ? tone : Signal.interleave(tone, tone), to: opus, channels: channels)
        try await AudioExporter().export(opus, to: m4a, as: .m4a)
        #expect(try folder.names == ["a.m4a", "a.opus"])

        let file = try AVAudioFile(forReading: m4a, commonFormat: .pcmFormatInt16, interleaved: false)
        #expect(file.fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatMPEG4AAC)
        #expect(abs(file.length - 200_001) < 1_024)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let first = UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: 190_000)
        #expect(correlation(first, tone.prefix(190_000)) > 0.98)
    }

    @Test func progressRunsFromZeroToOne() async throws {
        let opus = folder.file("a.opus")
        try encode(Signal.silence(frames: 480_000), to: opus)
        let seen = Mutex<[Double]>([])
        try await AudioExporter().export(opus, to: folder.file("a.wav"), as: .wav) { value in seen.withLock { $0.append(value) } }
        let values = seen.withLock { $0 }
        #expect(values.first == 0)
        #expect(values.last == 1)
        #expect(values == values.sorted())
        #expect(values.count > 5)
    }

    @Test(arguments: AudioExporter.Format.allCases)
    func cancellationLeavesNothing(format: AudioExporter.Format) async throws {
        let opus = folder.file("a.opus")
        try encode(Signal.silence(frames: 480_000), to: opus)
        let destination = folder.file("out")
        let reachedHalf = AsyncStream<Void>.makeStream()
        // A task of its own: cancelling the test's would end the test.
        let export = Task {
            try await AudioExporter().export(opus, to: destination, as: format) { value in
                guard value > 0.4 else { return }
                withUnsafeCurrentTask { $0?.cancel() }
                reachedHalf.continuation.yield()
            }
        }
        await #expect(throws: CancellationError.self) { try await export.value }
        reachedHalf.continuation.finish()
        #expect(await reachedHalf.stream.contains { _ in true }, "cancelled halfway, not before the start")
        #expect(try folder.names == ["a.opus"])
    }

    @Test(arguments: AudioExporter.Format.allCases)
    func failureLeavesNothing(format: AudioExporter.Format) async throws {
        /// Breaks after the first second.
        final class Broken: AudioFileReader {
            let format = PCMFormat.capture
            let frameCount: Int64 = 480_000
            var reads = 0
            func seek(toFrame frame: Int64) {}
            func close() {}
            func read(maxFrames: Int) throws -> [Int16] {
                reads += 1
                if reads > 1 { throw AudioFileError.readFailed(name: "broken", errno: EIO) }
                return Signal.silence(frames: 48_000)
            }
        }
        struct BrokenDecoder: AudioFileDecoding {
            func openReader(for url: URL) -> any AudioFileReader { Broken() }
        }
        await #expect(throws: AudioFileError.readFailed(name: "broken", errno: EIO)) {
            try await AudioExporter(decoder: BrokenDecoder()).export(folder.file("x"), to: folder.file("out"), as: format)
        }
        #expect(try folder.names.isEmpty)
    }

    @Test func existingFileIsReplacedOnlyWhenAsked() async throws {
        let opus = folder.file("a.opus"), wav = folder.file("a.wav")
        try encode(Signal.silence(frames: 4_800), to: opus)
        try Data("mine".utf8).write(to: wav)
        await #expect(throws: AudioFileError.alreadyExists(name: "a.wav")) {
            try await AudioExporter().export(opus, to: wav, as: .wav)
        }
        #expect(try Data(contentsOf: wav) == Data("mine".utf8))
        try await AudioExporter().export(opus, to: wav, as: .wav, replacingExisting: true)
        #expect(try decode(wav).count == 4_800)
        #expect(try folder.names == ["a.opus", "a.wav"])
    }

    @Test func tooLongForWAVIsRefused() {
        #expect(throws: AudioFileError.self) {
            try WAVHeader.make(format: PCMFormat(sampleRate: 48_000, channels: 2), frames: 1 << 30)
        }
    }

    @Test func pieceSizeDoesNotFollowTheSampleRate() async throws {
        final class Fast: AudioFileReader {
            let format = PCMFormat(sampleRate: 2_000_000_000, channels: 1)
            let frameCount: Int64 = 100_000
            var left = 100_000
            func seek(toFrame frame: Int64) {}
            func close() {}
            func read(maxFrames: Int) -> [Int16] {
                #expect(maxFrames <= 48_000)
                let count = min(left, maxFrames)
                left -= count
                return Signal.silence(frames: count)
            }
        }
        struct FastDecoder: AudioFileDecoding {
            func openReader(for url: URL) -> any AudioFileReader { Fast() }
        }
        try await AudioExporter(decoder: FastDecoder()).export(folder.file("x"), to: folder.file("a.wav"), as: .wav)
        #expect(try folder.names == ["a.wav"])
    }

    /// The file system allows 255 bytes.
    @Test(arguments: AudioExporter.Format.allCases)
    func longestFileNameCanBeExported(format: AudioExporter.Format) async throws {
        let opus = folder.file("a.opus")
        try encode(Signal.silence(frames: 4_800), to: opus)
        let name = String(repeating: "n", count: 251) + "." + format.fileExtension
        try await AudioExporter().export(opus, to: folder.file(name), as: format)
        #expect(try folder.names == ["a.opus", name])
    }

    /// The system reports a full disk in more than one way.
    @Test func fullDiskIsToldApartInM4AExport() {
        for status in [ENOSPC, -ENOSPC, -34] {
            #expect(AudioFileError(writingM4A: "a.m4a", status: status) == .writeFailed(name: "a.m4a", errno: ENOSPC))
        }
        #expect(AudioFileError(writingM4A: "a.m4a", status: -50) == .codecFailed("M4A writing failed (-50)"))
    }
}
