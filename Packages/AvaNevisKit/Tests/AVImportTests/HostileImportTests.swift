import AVCore
import AVFAudio
@testable import AVImport
import Foundation
import Network
import Testing

/// Counts connections to an address on this machine.
private final class Listener: @unchecked Sendable {
    let connections = Locked(0)
    private let listener: NWListener
    var port: UInt16 { listener.port!.rawValue }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [connections] connection in
            connections.change { $0 += 1 }
            connection.cancel()
        }
        let (ready, continuation) = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { if case .ready = $0 { continuation.finish() } }
        listener.start(queue: DispatchQueue(label: "listener"))
        for await _ in ready {}
    }

    deinit { listener.cancel() }
}

/// No size, length, time stamp or address in a file may be believed.
@Suite struct HostileImportTests {
    let app = try! TestApp()

    private func movie(_ change: (inout Movie) -> Void) throws -> URL {
        var movie = Movie()
        change(&movie)
        try movie.write(to: app.picked("a.mov"))
        return app.picked("a.mov")
    }

    // MARK: References

    /// The other file is there and would play: the system opens it although it was told not to.
    @Test(arguments: [true, false]) func aReferenceToAnotherFileIsNotFollowed(absolute: Bool) async throws {
        let other = try app.pick(Made.pcm([Made.tone(seconds: 2, rate: Movie.rate)]), as: "secret.pcm")
        let file = try movie { $0.reference = .url(absolute ? other.absoluteString : "secret.pcm") }
        #expect(await app.failure(file) == .refersElsewhere)
    }

    @Test func aReferenceToTheWebIsNotFollowed() async throws {
        let listener = try await Listener()
        let address = "http://127.0.0.1:\(listener.port)/sound.pcm"
        #expect(await app.failure(try movie { $0.reference = .url(address) }) == .refersElsewhere)
        #expect(await app.failure(try movie { $0.unusedReference = address }) == .refersElsewhere)
        let playlist = Data("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\n\(address)\n#EXT-X-ENDLIST\n".utf8)
        for name in ["a.mp4", "a.m3u8", "a.mp3"] { #expect(await app.failure(try app.pick(playlist, as: name)) == .unsupported) }
        // It would come a moment later.
        try await Task.sleep(for: .milliseconds(300))
        #expect(listener.connections.value == 0)

        // The listener does see who comes.
        _ = try? await URLSession.shared.data(from: URL(string: address)!)
        #expect(listener.connections.value > 0)
    }

    // MARK: Lengths

    @Test func aLengthThatTheFileCannotHoldIsNotBelieved() async throws {
        let file = try movie { $0.claimed = 2 * 86_400 }
        #expect(try await app.importer().inspect(file).duration == nil)
        #expect(abs(try await app.run(file).duration - 2) < 0.1)
    }

    @Test func anMP3ThatClaimsDays() async throws {
        var data = try Data(contentsOf: app.pick(fixture: "xing.mp3"))
        let tag = try #require(data.range(of: Data("Info".utf8)) ?? data.range(of: Data("Xing".utf8)))
        data.replaceSubrange(tag.upperBound + 4..<tag.upperBound + 8, with: UInt32(10_000_000).big)
        let file = try app.pick(data, as: "a.mp3")
        #expect(try await app.importer().inspect(file).duration == nil)
        let duration = try await app.run(file).duration
        #expect(abs(duration - 3.1) < 0.2, "\(duration)")
    }

    @Test func aLateStartIsSilence() async throws {
        let file = try movie { $0.start = 3 }
        let result = try await app.run(file)
        #expect(abs(result.duration - 5) < 0.1)
        let sound = try await app.sound(result.recordingID)
        #expect(level(sound, 0..<2.9) < 0.001)
        #expect(level(sound, 3.1..<4.9) > 0.3)
    }

    /// Two days of silence for a file of 5 KB.
    @Test func aTimeStampCannotAskForDays() async throws {
        let file = try movie {
            $0.sound = Made.tone(seconds: 0.1, rate: Movie.rate)
            $0.start = 2 * 86_400
        }
        let importer = app.importer(encoders: CountingEncoders())
        #expect(await app.failure(file, with: importer) == .damaged)
    }

    @Test func longerThanAWeek() async throws {
        #expect(ImportLimits.maxDuration == 7 * 86_400)
        let file = try app.pick(Data("x".utf8), as: "a.wav")
        let claims = app.importer { $0.open = { _ in .made(pieces: 1, duration: ImportLimits.maxDuration + 1) } }
        await #expect(throws: ImportError.tooLong) { try await claims.inspect(file) }
        // One that says nothing of its length, or less than it has. A shorter week, to save time.
        let endless = app.importer {
            $0.maxDuration = 5
            $0.open = { _ in .made(pieces: 100, duration: 4) }
        }
        #expect(await app.failure(file, with: endless) == .tooLong)
    }

    // MARK: Cut short

    /// Three seconds of which the last two fifths are missing.
    @Test(arguments: ["m4a", "caf", "aiff", "flac", "wav"]) func aFileCutShortIsNeverSaved(_ kind: String) async throws {
        let type = ["m4a": kAudioFormatMPEG4AAC, "flac": kAudioFormatFLAC][kind] ?? kAudioFormatLinearPCM
        let file = app.picked("a.\(kind)")
        try Made.write([Made.tone(seconds: 3)], as: type, to: file)
        let data = try Data(contentsOf: file)
        #expect(await app.failure(try app.pick(data.prefix(data.count * 3 / 5), as: "cut.\(kind)")) == .damaged)
    }

    /// The system's reader takes some of these for whole, and sometimes never returns from one.
    /// So they are refused when they are looked at.
    @Test(arguments: [kAudioFormatMPEG4AAC, kAudioFormatAppleLossless, kAudioFormatLinearPCM])
    func aCAFThatLostItsEndIsNeverRead(as type: AudioFormatID) async throws {
        let file = app.picked("a.caf")
        try Made.write([Made.tone(seconds: 20)], as: type, to: file)
        #expect(try RecognizedFile(FileBytes(file))?.isCutShort == false)
        let data = try Data(contentsOf: file)
        for missing in [1, 100, data.count / 50, data.count / 10, data.count / 2] {
            let cut = try app.pick(data.dropLast(missing), as: "cut.caf")
            await #expect(throws: ImportError.damaged, "\(missing) bytes missing") { try await app.importer().inspect(cut) }
        }
    }

    /// Its audio has no size while a program writes it: it goes to the end of the file.
    @Test func aCAFWithoutASizeIsNotCutShort() throws {
        let header = Data("caff".utf8) + UInt16(1).big + UInt16(0).big
        func isCutShort(_ name: String, _ size: Int64) throws -> Bool? {
            try RecognizedFile(FileBytes(app.pick(header + Data(name.utf8) + size.big + Data(count: 50), as: "a.caf")))?.isCutShort
        }
        #expect(try isCutShort("data", -1) == false)
        #expect(try isCutShort("data", 50) == false)
        #expect(try isCutShort("free", 51) == true)
        #expect(try isCutShort("free", -1) == true)
        for size in [-2, .min, .max] as [Int64] { #expect(try isCutShort("data", size) == true) }
    }

    /// One wrong byte in the table of packets, and the last one ends after the audio. The
    /// system's reader never returned from such a file.
    @Test(arguments: [kAudioFormatMPEG4AAC, kAudioFormatAppleLossless, kAudioFormatOpus])
    func aCAFWithAPacketThatEndsAfterItsAudioIsNeverRead(as type: AudioFormatID) async throws {
        let file = app.picked("a.caf")
        try Made.write([Made.tone(seconds: 1)], as: type, to: file)
        #expect(try RecognizedFile(FileBytes(file))?.isCutShort == false)
        var data = try Data(contentsOf: file)
        let name = try #require(data.range(of: Data("pakt".utf8)))
        let size = data[name.upperBound..<name.upperBound + 8].reduce(0) { $0 << 8 | Int($1) }
        let last = name.upperBound + 8 + size - 1
        try #require(data[last] < 0x7F)
        data[last] += 1
        let damaged = try app.pick(data, as: "damaged.caf")
        await #expect(throws: ImportError.damaged) { try await app.importer().inspect(damaged) }
    }

    /// What the system reads although the table and the audio differ is not refused.
    @Test func onlyAPacketAcrossTheEndOfTheAudioIsCutShort() throws {
        func isCutShort(
            _ entries: [UInt8], count: Int64, frames: UInt32 = 1_024, bytes: UInt32 = 0, audio: Int = 300, size: Int64? = nil, tableIsLast: Bool = false,
            others: Int = 0
        ) throws -> Bool? {
            func chunk(_ name: String, _ body: Data, size: Int64? = nil) -> Data { Data(name.utf8) + (size ?? Int64(body.count)).big + body }
            let description = Data(count: 16) + bytes.big + frames.big + Data(count: 8)
            let others = (0..<others).reduce(into: Data()) { data, _ in data += chunk("uuid", Data(count: 16)) }
            let table = chunk("pakt", count.big + Data(count: 16) + Data(entries)), sound = chunk("data", Data(count: 4 + audio), size: size)
            let file = Data("caff".utf8) + UInt16(1).big + UInt16(0).big + chunk("desc", description) + (tableIsLast ? sound + table : table + others + sound)
            return try RecognizedFile(FileBytes(app.pick(file, as: "a.caf")))?.isCutShort
        }
        // 200 is 0x81 0x48.
        #expect(try isCutShort([100, 0x81, 0x48], count: 2) == false)
        #expect(try isCutShort([101, 0x81, 0x48], count: 2) == true)
        #expect(try isCutShort([101, 0x81, 0x48], count: 2, size: -1) == true)
        #expect(try isCutShort([101, 0x81, 0x48], count: 2, tableIsLast: true) == true)
        #expect(try isCutShort([100, 0x81, 0x48], count: 2, size: -1) == false)
        // More audio than packets, an entry that no packet has, one that is not counted, spare room.
        #expect(try isCutShort([100, 100], count: 2) == false)
        #expect(try isCutShort([100, 0x81, 0x48, 5], count: 3) == false)
        #expect(try isCutShort([100, 100, 0x7F], count: 2) == false)
        #expect(try isCutShort([100, 0x81, 0x48] + [UInt8](repeating: 0, count: 70_000), count: 2) == false)
        #expect(try isCutShort([], count: 0) == false)
        // A size whose two bytes are read in two parts of a long table.
        let long = [UInt8](repeating: 1, count: 65_535) + [0x81, 0x48]
        #expect(try isCutShort(long, count: 65_536, audio: 65_735) == false)
        #expect(try isCutShort(long, count: 65_536, audio: 65_734) == true)
        // The audio is found behind thousands of other chunks.
        #expect(try isCutShort([101, 0x81, 0x48], count: 2, others: 5_000) == true)
        #expect(try isCutShort([100, 0x81, 0x48], count: 2, others: 5_000) == false)
        // Frames after each size, frames alone, and a size that no number holds.
        #expect(try isCutShort([100, 0xFF, 0x7F, 0x81, 0x48, 0x7F], count: 2, frames: 0) == false)
        #expect(try isCutShort([101, 1, 0x81, 0x48, 1], count: 2, frames: 0) == true)
        #expect(try isCutShort([0xFF, 0x7F], count: 1, frames: 0, bytes: 100) == false)
        #expect(try isCutShort([UInt8](repeating: 0xFF, count: 30) + [0x7F], count: 1) == true)
    }

    /// The system's reader can end the whole app on such a file, so this test never reads it.
    @Test func anOpusCAFWithFlagsIsNeverRead() throws {
        for (type, isRefused) in [(kAudioFormatOpus, true), (kAudioFormatMPEG4AAC, false)] {
            let file = app.picked("a.caf")
            try Made.write([Made.tone(seconds: 1)], as: type, to: file)
            #expect(try RecognizedFile(FileBytes(file))?.isCutShort == false)
            var data = try Data(contentsOf: file)
            // The flags end 16 bytes into the description, which begins at byte 20.
            data[35] = 2
            #expect(try RecognizedFile(FileBytes(app.pick(data, as: "flags.caf")))?.isCutShort == isRefused)
        }
    }

    /// Some programs write a zero after a chunk of an odd size, which the specification does not
    /// know. The system reads such a file.
    @Test func aCAFWithAZeroAfterAnOddChunkIsNotCutShort() async throws {
        func chunk(_ name: String, _ body: Data) -> Data { Data(name.utf8) + Int64(body.count).big + body }
        let file = app.picked("a.caf")
        try Made.write([Made.tone(seconds: 1)], as: kAudioFormatLinearPCM, to: file)
        let whole = try Data(contentsOf: file), information = chunk("info", UInt32(1).big + Data("a\0bc\0".utf8)) + [0]
        // Also with a few bytes at the end that hold no chunk.
        for end in [Data(), chunk("ID3 ", Data(count: 32)), Data("abcd".utf8)] {
            let duration = try await app.run(app.pick(whole + information + end, as: "padded.caf")).duration
            #expect(abs(duration - 1) < 0.1)
        }
        let cut = try app.pick(whole + information + chunk("ID3 ", Data(count: 32)).dropLast(), as: "cut.caf")
        await #expect(throws: ImportError.damaged) { try await app.importer().inspect(cut) }

        // A table of packets after such a zero is found, and one that is missing or cut short too.
        let start = Data("caff".utf8) + UInt16(1).big + UInt16(0).big
            + chunk("desc", Data(count: 16) + UInt32(0).big + UInt32(1_024).big + Data(count: 8)) + chunk("data", Data(count: 104)) + information
        func isCutShort(_ end: Data) throws -> Bool? { try RecognizedFile(FileBytes(app.pick(start + end, as: "b.caf")))?.isCutShort }
        func table(_ sizes: [UInt8]) -> Data { chunk("pakt", Int64(sizes.count).big + Data(count: 16) + Data(sizes)) }
        #expect(try isCutShort(table([50, 50])) == false)
        #expect(try isCutShort(table([50, 51])) == true)
        #expect(try isCutShort(table([50, 50]).dropLast()) == true)
        #expect(try isCutShort(Data()) == true)
        #expect(try isCutShort(Data("pakt".utf8)) == true)
    }

    @Test(arguments: ["xing.mp3", "vorbis.ogg", "video.mp4"]) func aCommittedFileCutShortIsNeverSaved(_ fixture: String) async throws {
        let data = try Data(contentsOf: app.pick(fixture: fixture))
        #expect(await app.failure(try app.pick(data.prefix(data.count * 3 / 5), as: "cut")) == .damaged)
    }

    @Test func opusCutShortIsNeverSaved() async throws {
        let first = try await app.run(app.pick(Made.wav([Made.tone(seconds: 3)]), as: "a.wav"))
        let data = try Data(contentsOf: try await app.library().audioURL(for: first.recordingID))
        let cut = try TestApp()
        #expect(await cut.failure(try cut.pick(data.prefix(data.count * 3 / 5), as: "cut.opus")) == .damaged)
    }

    /// These say nowhere how long they are. Written down here, so that a change is noticed.
    @Test(arguments: ["plain.mp3", "stream.ts", "speech.amr"].filter { !unknownToTheSimulator.contains($0) }) func aStreamCutShortCannotBeTold(_ fixture: String) async throws {
        let data = try Data(contentsOf: app.pick(fixture: fixture))
        let result = try await app.run(app.pick(data.prefix(data.count * 3 / 5), as: "cut"))
        #expect(result.duration > 0.2)
    }

    @Test(arguments: [0, UInt32.max, 1_000_000]) func aWAVWithAnotherSizeThanItHas(claiming: UInt32) async throws {
        let file = try app.pick(Made.wav([Made.tone(seconds: 2)], claiming: claiming), as: "a.wav")
        #expect(await app.failure(file) == .damaged)
    }

    @Test(arguments: [0x8000_0000_0000_0000, 0xFFFF_FFFF_FFFF_FFFF, 0x7FFF_FFFF_FFFF_FFFF] as [UInt64])
    func aLongWAVWithAnImpossibleSize(_ size: UInt64) async throws {
        #expect(await app.failure(try app.pick(Made.longWAV(Made.tone(seconds: 2), claiming: size), as: "a.wav")) == .damaged)
    }

    /// Any bytes may come, and none of them may crash the app or be saved as nothing.
    /// Other bytes each time. What fails names its seed; put that in `seeds` to have it again.
    @Test func damagedBytesNeverCrash() async throws {
        let committed = try ["xing.mp3", "vorbis.ogg", "video.mp4", "stream.ts", "speech.amr"].map { ($0, try Data(contentsOf: app.pick(fixture: $0))) }
        let sound = Made.tone(seconds: 1), caf = app.picked("whole.caf")
        try Made.write([sound], as: kAudioFormatMPEG4AAC, to: caf)
        let made = [("wav", Made.wav([sound])), ("long wav", Made.longWAV(sound, claiming: UInt64(sound.count * 2))), ("caf", try Data(contentsOf: caf))]
        // A reader that never returns is a finding, and need not hold up the run for long.
        let importer = app.importer { $0.patience.limit = 6 }
        for (name, original) in committed + made {
            let seeds = (0..<6).map { _ in UInt64.random(in: 0...(.max)) }
            for (round, seed) in seeds.enumerated() {
                var data = original, random = Seeded(state: seed)
                for _ in 0..<20 { data[Int.random(in: 0..<(round < 3 ? 64 : data.count), using: &random)] = .random(in: 0...255, using: &random) }
                let file = try app.pick(data, as: "damaged"), about = "\(name), round \(round), seed \(seed)"
                do {
                    let result = try await app.run(file, with: importer)
                    #expect(result.duration > 0 && result.duration < 400, "\(about)")
                } catch ImportError.stalled {
                    Issue.record("The reader never returned: \(about)")
                } catch {}
                #expect(app.staged == [], "\(about)")
            }
        }
    }

    /// SplitMix64.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    // MARK: Large files

    /// A recording of the screen: endless pictures, and the description at the very end. Two
    /// terabytes, all but the sound a hole, would take many minutes to read.
    @Test(.timeLimit(.minutes(1))) func aHugeVideoIsNotReadAsAWhole() async throws {
        let file = try movie { $0.hole = 2_000_000_000_000 }
        let importer = app.importer()
        let candidate = try await importer.inspect(file)
        #expect(candidate.identity.byteCount > 2_000_000_000_000)
        #expect(candidate.duration == 2)
        #expect(abs(try await app.run(file, with: importer).duration - 2) < 0.1)
    }

    /// Ten minutes of stereo from the system's reader, 115 MB of it and twice that as it is
    /// read. Other tests run in the same process, so the lowest use early on is compared with
    /// the lowest use later.
    @Test func memoryStaysFlat() async throws {
        let file = app.picked("a.wav")
        let minutes = ProcessInfo.processInfo.environment["AVANEVIS_IMPORT_MINUTES"].flatMap(Int.init) ?? 10
        let frames = minutes * 60 * 48_000
        let header = Made.wav([[0], [0]], claiming: UInt32(frames * 4)).prefix(44)
        FileManager.default.createFile(atPath: file.path, contents: header)
        #expect(truncate(file.path, off_t(44 + frames * 4)) == 0)
        let uses = Locked<[Int]>([])
        let importer = app.importer(encoders: CountingEncoders()) {
            $0.reached = { step in
                if case .pieceEncoded = step { uses.change { $0.append(footprint()) } }
            }
        }
        let candidate = try await importer.inspect(file)
        // The encoder counts and writes nothing, so the library has nothing to take.
        await #expect(throws: ImportError.self) { try await importer.run(candidate, as: ImportID(), options: .init()) { _ in } }
        let third = uses.value.count / 3
        #expect(third >= minutes * 18)
        let growth = (uses.value.suffix(third).min()! - uses.value.prefix(third).min()!) / 1_000_000
        #expect(growth < 60, "\(growth) MB")
    }
}

private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

/// Encoding hours of sound would only take time.
struct CountingEncoders: AudioEncoderFactory {
    var failure: (any Error & Sendable)?
    var failsAt = Int.max
    var fileExtension: String { "opus" }

    func makeEncoder(at url: URL, format: PCMFormat) throws -> any IncrementalAudioEncoder {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return Encoder(url: url, factory: self)
    }

    private final class Encoder: IncrementalAudioEncoder {
        let url: URL, factory: CountingEncoders
        var frames: Int64 = 0, calls = 0
        init(url: URL, factory: CountingEncoders) { (self.url, self.factory) = (url, factory) }
        func append(_ samples: UnsafeBufferPointer<Int16>) throws {
            calls += 1
            if calls >= factory.failsAt, let failure = factory.failure { throw failure }
            frames += Int64(samples.count)
        }
        func finish() -> EncodedAudioFile { EncodedAudioFile(url: url, frameCount: frames, duration: Double(frames) / 48_000, byteCount: 0) }
        func abandon() { try? FileManager.default.removeItem(at: url) }
    }
}
