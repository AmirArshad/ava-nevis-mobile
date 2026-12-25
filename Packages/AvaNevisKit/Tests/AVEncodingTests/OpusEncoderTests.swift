import AVCore
import Foundation
import Testing
@testable import AVEncoding

@Suite struct OpusEncoderTests {
    let folder = try! TemporaryFolder()

    @Test func monoRoundTripKeepsLengthAndSignal() throws {
        let sweep = Signal.sweep(frames: 96_000)
        // An odd length, so that the end falls inside a packet.
        let samples = sweep + Signal.silence(frames: 48_000) + Signal.noise(frames: 48_123)
        let file = try encode(samples, to: folder.file("a.opus"))
        #expect(file.frameCount == 192_123)
        #expect(file.duration == 192_123.0 / 48_000)
        #expect(file.byteCount == Int64(try Data(contentsOf: file.url).count))

        let decoded = try decode(file.url)
        #expect(decoded.count == samples.count)
        #expect(correlation(decoded[..<96_000], sweep) > 0.99)
        // Past the codec's overlap the pause is silent.
        #expect(rms(decoded[100_000..<140_000]) < 2)
        let noise = samples[145_000...], decodedNoise = decoded[145_000...]
        #expect(correlation(decodedNoise, noise) > 0.6)
        #expect(abs(rms(decodedNoise) / rms(noise) - 1) < 0.15)
    }

    @Test func stereoRoundTripKeepsTheChannelsApart() throws {
        let left = Signal.sweep(frames: 100_001)
        let right = Signal.sine(700, frames: 100_001)
        let file = try encode(Signal.interleave(left, right), to: folder.file("a.opus"), channels: 2)
        #expect(file.frameCount == 100_001)

        let reader = try AudioFileDecoder().openReader(for: file.url)
        #expect(reader.format == PCMFormat(sampleRate: 48_000, channels: 2))
        #expect(reader.frameCount == 100_001)
        let decoded = try readAll(reader)
        #expect(decoded.count == 200_002)
        #expect(correlation(Signal.channel(0, of: decoded), left) > 0.98)
        #expect(correlation(Signal.channel(1, of: decoded), right) > 0.98)
    }

    @Test(arguments: [0, 1, 647, 648, 649, 959, 960, 961, 95_999, 96_961, 120_000, 120_001])
    func everyLengthIsExact(frames: Int) throws {
        let file = try encode(Signal.sine(440, frames: frames), to: folder.file("a.opus"))
        #expect(file.frameCount == Int64(frames))
        #expect(try AudioFileInfo(probing: file.url).frameCount == Int64(frames))
        #expect(try decode(file.url).count == frames)
    }

    @Test func chunkSizeDoesNotChangeTheFile() throws {
        let samples = Signal.sweep(frames: 150_000) + Signal.noise(frames: 50_000)
        let factory = OpusFileEncoderFactory(bitratePerChannel: 64_000, serialNumber: 7)
        try encode(samples, to: folder.file("whole.opus"), factory: factory)
        let whole = try Data(contentsOf: folder.file("whole.opus"))
        for chunk in [1, 479, 48_001] {
            let url = folder.file("\(chunk).opus")
            try encode(samples, to: url, chunk: chunk, factory: factory)
            #expect(try Data(contentsOf: url) == whole, "in pieces of \(chunk)")
        }
    }

    @Test func pagesAndHeadersFollowTheStandard() throws {
        let frames = 48_000 * 5 + 17
        for channels in [1, 2] {
            let url = folder.file("\(channels).opus")
            try encode(Signal.noise(frames: frames * channels), to: url, channels: channels)
            // Reading checks every page's checksum.
            let ogg = try OggFile(try Data(contentsOf: url))
            #expect(ogg.pages.map(\.sequence) == Array(0..<UInt32(ogg.pages.count)))
            #expect(Set(ogg.pages.map(\.serial)).count == 1)
            #expect(ogg.pages.map(\.isFirst) == ogg.pages.indices.map { $0 == 0 })
            #expect(ogg.pages.map(\.isLast) == ogg.pages.indices.map { $0 == ogg.pages.count - 1 })
            #expect(ogg.pages.map(\.granule) == ogg.pages.map(\.granule).sorted())

            let packets = try ogg.packets().packets
            let head = packets[0]
            #expect(head.count == 19)
            #expect(head.starts(with: Array("OpusHead".utf8)))
            #expect(head[8] == 1, "version")
            #expect(head[9] == UInt8(channels), "channels")
            let preSkip = Int64(head[10]) | Int64(head[11]) << 8
            #expect(preSkip == 312)
            #expect(OggFile.integer(head, 12) as UInt32 == 48_000, "input rate")
            #expect(head[16] == 0 && head[17] == 0, "gain")
            #expect(head[18] == 0, "mapping family")
            #expect(ogg.pages.last!.granule == Int64(frames) + preSkip)

            let tags = String(decoding: packets[1], as: UTF8.self)
            #expect(tags.hasPrefix("OpusTags"))
            #expect(tags.contains("libopus 1.6.1, libopusenc 0.3"))
            #expect(tags.contains("ENCODER=AvaNevis (libopusenc 0.3)"))
        }
    }

    @Test func eachFileHasItsOwnSerialNumber() throws {
        let serials = try (0..<4).map { index in
            let url = folder.file("\(index).opus")
            try encode(Signal.silence(frames: 960), to: url)
            return try OggFile(try Data(contentsOf: url)).pages[0].serial
        }
        #expect(Set(serials).count == 4)
    }

    @Test func endedEncodersAnswerWithDefinedErrors() throws {
        let url = folder.file("a.opus")
        let encoder = try OpusFileEncoderFactory().makeEncoder(at: url, format: .capture)
        let samples = Signal.sine(440, frames: 4_800)
        try samples.withUnsafeBufferPointer { try encoder.append($0) }
        _ = try encoder.finish()
        #expect(throws: AudioFileError.alreadyFinished) { try encoder.finish() }
        #expect(throws: AudioFileError.alreadyFinished) { try samples.withUnsafeBufferPointer { try encoder.append($0) } }
        encoder.abandon()
        #expect(try decode(url).count == 4_800, "abandon after finish keeps the file")
    }

    @Test func abandonDeletesTheUnfinishedFile() throws {
        let url = folder.file("a.opus")
        let encoder = try OpusFileEncoderFactory().makeEncoder(at: url, format: .capture)
        try Signal.noise(frames: 200_000).withUnsafeBufferPointer { try encoder.append($0) }
        #expect(try folder.names == ["a.opus"])
        encoder.abandon()
        encoder.abandon()
        #expect(try folder.names.isEmpty)
        #expect(throws: AudioFileError.abandoned) { try encoder.finish() }
        #expect(throws: AudioFileError.abandoned) { try [Int16(0)].withUnsafeBufferPointer { try encoder.append($0) } }
    }

    @Test func droppedEncoderLeavesNoFile() throws {
        do {
            let encoder = try OpusFileEncoderFactory().makeEncoder(at: folder.file("a.opus"), format: .capture)
            try Signal.noise(frames: 960).withUnsafeBufferPointer { try encoder.append($0) }
        }
        #expect(try folder.names.isEmpty)
    }

    @Test func existingFileIsLeftAlone() throws {
        let url = folder.file("a.opus")
        try Data("mine".utf8).write(to: url)
        #expect(throws: AudioFileError.alreadyExists(name: "a.opus")) {
            try OpusFileEncoderFactory().makeEncoder(at: url, format: .capture)
        }
        #expect(try Data(contentsOf: url) == Data("mine".utf8))
    }

    /// The nearest thing to a full disk that needs no disk image: the encoder's
    /// descriptor is swapped for one that cannot be written.
    @Test func writeFailureIsReportedAndCleansUp() throws {
        let url = folder.file("a.opus")
        let encoder = try OpusFileEncoderFactory().makeEncoder(at: url, format: .capture)
        let inode = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? UInt64)
        let descriptor = try #require((3..<Int32(getdtablesize())).first { fd in
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_ino == inode
        })
        let readOnly = open(url.path, O_RDONLY)
        #expect(dup2(readOnly, descriptor) == descriptor)
        close(readOnly)

        let expected = AudioFileError.writeFailed(name: "a.opus", errno: EBADF)
        let samples = Signal.noise(frames: 480_000)
        #expect(throws: expected) { try samples.withUnsafeBufferPointer { try encoder.append($0) } }
        #expect(throws: expected) { try samples.withUnsafeBufferPointer { try encoder.append($0) } }
        #expect(throws: expected) { try encoder.finish() }
        encoder.abandon()
        #expect(try folder.names.isEmpty)
    }

    @Test func badInputIsRefused() throws {
        for format in [PCMFormat(sampleRate: 44_100, channels: 1), PCMFormat(sampleRate: 48_000, channels: 3), PCMFormat(sampleRate: 48_000, channels: 0)] {
            #expect(throws: AudioFileError.self) { try OpusFileEncoderFactory().makeEncoder(at: folder.file("a.opus"), format: format) }
        }
        #expect(throws: AudioFileError.cannotOpen(name: "a.opus", errno: ENOENT)) {
            try OpusFileEncoderFactory().makeEncoder(at: folder.file("missing/a.opus"), format: .capture)
        }
        #expect(try folder.names.isEmpty)

        let encoder = try OpusFileEncoderFactory().makeEncoder(at: folder.file("b.opus"), format: PCMFormat(sampleRate: 48_000, channels: 2))
        #expect(throws: AudioFileError.incompleteFrame) { try [Int16(0)].withUnsafeBufferPointer { try encoder.append($0) } }
    }
}

@Suite struct LongRecordingTests {
    #if os(macOS)
    /// In a process of its own: the footprint is that of the whole process, and
    /// the other tests allocate at the same time.
    @Test func longRecordingStaysWithinBoundedMemory() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let growth = try LongRecordingTests.memoryGrowthOfALongRecording()
            #expect(growth < 10)
        }
        // The speeds, which the other process would keep to itself.
        for line in String(decoding: result?.standardOutputContent ?? [], as: UTF8.self).split(separator: "\n")
        where line.hasPrefix("Long recording:") { print(line) }
    }
    #else
    /// iOS cannot start a process for a test, so the tests that run at the same
    /// time count too (about 50 MB).
    @Test func longRecordingStaysWithinBoundedMemory() throws {
        let growth = try Self.memoryGrowthOfALongRecording()
        #expect(growth < 110)
    }
    #endif

    /// Encodes and decodes half an hour. Returns the growth in megabytes.
    private static func memoryGrowthOfALongRecording() throws -> Double {
        let folder = try TemporaryFolder()
        let url = folder.file("long.opus")
        let minutes = 30
        // One second of audio, made louder and quieter from second to second:
        // 173 MB of raw audio that never exists at once.
        let second = zip(Signal.sweep(frames: 48_000), Signal.noise(frames: 48_000)).map { $0 / 2 + $1 / 4 }
        let levels = (0..<5).map { shift in second.map { $0 >> shift } }
        let encoder = try OpusFileEncoderFactory().makeEncoder(at: url, format: .capture)
        let before = try memoryFootprint()
        var peak = before
        var clock = ContinuousClock().now
        for index in 0..<minutes * 60 {
            try levels[index % levels.count].withUnsafeBufferPointer { try encoder.append($0) }
            if index.isMultiple(of: 30) { peak = max(peak, try memoryFootprint()) }
        }
        let file = try encoder.finish()
        let encoding = ContinuousClock().now - clock
        #expect(file.frameCount == Int64(minutes) * 60 * 48_000)

        clock = ContinuousClock().now
        let reader = try AudioFileDecoder().openReader(for: url)
        var frames = 0
        while case let samples = try reader.read(maxFrames: 48_000), !samples.isEmpty {
            frames += samples.count
            if frames.isMultiple(of: 30 * 48_000) { peak = max(peak, try memoryFootprint()) }
        }
        let decoding = ContinuousClock().now - clock
        #expect(Int64(frames) == file.frameCount)

        let growth = Double(peak - before) / 1_048_576
        let seconds = Double(minutes * 60)
        print("Long recording: \(minutes) min, \(file.byteCount) bytes, encode \(Int(seconds / (encoding / .seconds(1))))x real time, decode \(Int(seconds / (decoding / .seconds(1))))x, memory +\(growth) MB")
        #expect(encoding < .seconds(120))
        return growth
    }

    private static func memoryFootprint() throws -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        // Zero would pass for "no growth".
        try #require(status == KERN_SUCCESS)
        return Int64(info.phys_footprint)
    }
}
