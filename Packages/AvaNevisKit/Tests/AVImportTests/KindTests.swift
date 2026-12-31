import AVCore
import AVFAudio
@testable import AVImport
import Foundation
import Testing

/// Kinds that macOS opens and iOS 27.3 in the simulator does not. A real device has not been asked.
let unknownToTheSimulator: [String] = {
    #if targetEnvironment(simulator)
    ["vorbis.ogg", "speech.amr", "stream.ts"]
    #else
    []
    #endif
}()

private let highestRate = unknownToTheSimulator.isEmpty ? 384_000 : 192_000

/// Which files are taken, whatever they are called.
@Suite struct KindTests {
    let app = try! TestApp()

    private func check(_ file: URL, kind: ImportSourceKind = .audio, seconds: Double, claimed: Bool = true, tolerance: Double = 0.2) async throws {
        let before = try Data(contentsOf: file)
        let importer = app.importer()
        let candidate = try await importer.inspect(file)
        #expect(candidate.kind == kind)
        #expect((candidate.duration != nil) == claimed)
        if let duration = candidate.duration { #expect(abs(duration - seconds) < tolerance) }
        let result = try await app.run(file, with: importer)
        #expect(abs(result.duration - seconds) < tolerance)
        #expect(!result.isSilent)
        let sound = try await app.sound(result.recordingID)
        #expect(abs(Double(sound.count) / 48_000 - result.duration) < 0.001)
        let whole = 0.2..<seconds - 0.2
        #expect(amplitude(of: 440, in: sound, whole) > 0.8 * level(sound, whole) * 2.0.squareRoot(), "the tone, and nothing but the tone")
        #expect(app.staged == [])
        #expect(try Data(contentsOf: file) == before)
    }

    @Test(arguments: [
        ("a.m4a", kAudioFormatMPEG4AAC), ("alac.m4a", kAudioFormatAppleLossless), ("a.aiff", kAudioFormatLinearPCM), ("a.caf", kAudioFormatLinearPCM),
        ("a.flac", kAudioFormatFLAC), ("a.wav", kAudioFormatLinearPCM),
    ] as [(String, AudioFormatID)], [nil, "sound.mp3", "sound"])
    func soundThatTheSystemWrites(_ made: (String, AudioFormatID), named name: String?) async throws {
        let original = app.picked(made.0)
        try Made.write([Made.tone(seconds: 2, rate: 44_100)], rate: 44_100, as: made.1, to: original)
        let file = name.map(app.picked) ?? original
        if name != nil { try FileManager.default.moveItem(at: original, to: file) }
        try await check(file, seconds: 2)
    }

    @Test(arguments: [
        ("xing.mp3", 3.1, true), ("plain.mp3", 3.1, false), ("vorbis.ogg", 1, false), ("speech.amr", 3, false), ("stream.ts", 1, true),
    ].filter { !unknownToTheSimulator.contains($0.0) }, [nil, "movie.mp4", "sound"])
    func soundInCommittedFiles(_ fixture: (String, Double, Bool), named name: String?) async throws {
        try await check(try app.pick(fixture: fixture.0, as: name), seconds: fixture.1, claimed: fixture.2)
    }

    @Test(arguments: unknownToTheSimulator) func whatTheSystemCannotOpenIsNotCalledDamaged(_ fixture: String) async throws {
        #expect(await app.failure(try app.pick(fixture: fixture)) == .unsupported)
    }

    @Test(arguments: [nil, "sound.mp3"]) func rawAACAndAU(named name: String?) async throws {
        for (made, type, isClaimed) in [("a.aac", kAudioFormatMPEG4AAC, false), ("a.au", kAudioFormatLinearPCM, true)] {
            let original = app.picked(made)
            try Made.write([Made.tone(seconds: 2)], as: type, to: original)
            #expect(try RecognizedFile(FileBytes(original))?.reader == .system(mimeType: made == "a.au" ? "audio/basic" : "audio/aac"))
            let file = name.map(app.picked) ?? original
            if name != nil { try? FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: original, to: file) }
            try await check(file, seconds: 2, claimed: isClaimed)
        }
    }

    @Test(arguments: [nil, "sound.mp3", "film"]) func theSoundOfAVideo(named name: String?) async throws {
        try await check(try app.pick(fixture: "video.mp4", as: name), kind: .video, seconds: 1)
    }

    @Test(arguments: ["qt  ", "isom", nil]) func quickTimeFilesWithAndWithoutABrand(_ brand: String?) async throws {
        let file = app.picked("old.wav")
        try Movie(sound: Made.tone(seconds: 2, rate: Movie.rate), brand: brand).write(to: file)
        try await check(file, seconds: 2)
    }

    /// The headers of a whole file can count more time than there is sound.
    @Test func aTrackThatIsLongerThanItsSound() async throws {
        let file = app.picked("Edited.mov")
        try Movie(sound: Made.tone(seconds: 2, rate: Movie.rate), emptyEnd: 5).write(to: file)
        let result = try await app.run(file)
        #expect(result.duration > 1.9 && result.duration < 7.1)
        #expect(!result.isSilent)
    }

    @Test func aLongWAV() async throws {
        let sound = Made.tone(seconds: 2)
        try await check(try app.pick(Made.longWAV(sound, claiming: UInt64(sound.count * 2)), as: "a.wav"), seconds: 2)
    }

    @Test func oggOpusGoesThroughTheAppsOwnDecoder() async throws {
        let first = try await app.run(app.pick(Made.wav([Made.tone(seconds: 2)]), as: "a.wav"))
        let opus = try await app.library().audioURL(for: first.recordingID)
        let file = try app.pick(Data(contentsOf: opus), as: "Voice message.m4a")
        try await check(file, seconds: 2)
        #expect(try RecognizedFile(FileBytes(file))?.reader == .ownDecoder)
    }

    /// Junk, a cover picture that looks like sound, and tags.
    @Test func whatStandsBeforeTheSoundOfAnMP3IsSkipped() async throws {
        let sound = try Data(contentsOf: app.pick(fixture: "plain.mp3"))
        let picture = Data(repeating: 0xFF, count: 300_000)
        let size = Data([21, 14, 7, 0].map { UInt8(picture.count >> $0 & 0x7F) })
        for (name, start) in [("zeros", Data(count: 3_000)), ("junk", sound.dropFirst(40).prefix(60)), ("tag", Data("ID3\u{3}\0\0".utf8) + size + picture)] {
            try await check(try app.pick(start + sound, as: name), seconds: 3.1, claimed: false)
        }
    }

    @Test(arguments: ["sound.mkv", "sound.webm", "sound.avi"], ["sound.mp4", nil]) func containersTheSystemDoesNotKnow(_ fixture: String, as name: String?) async throws {
        #expect(await app.failure(try app.pick(fixture: fixture, as: name)) == .unsupported)
    }

    @Test(arguments: [
        "Hello, this is a text and no sound.\n", "", "ID3", "#EXTM3U\n#EXTINF:3,\nhttp://127.0.0.1:9/a.ts\n#EXT-X-ENDLIST\n",
        "[playlist]\nFile1=http://127.0.0.1:9/a.mp3\n", "RTSPtext\nrtsp://127.0.0.1:9/a\n", "<html></html>",
    ], ["a.mp3", "a.mp4", "a.m3u8"])
    func textIsRefused(_ text: String, as name: String) async throws {
        #expect(await app.failure(try app.pick(Data(text.utf8), as: name)) == .unsupported)
    }

    @Test func aFolderIsRefused() async throws {
        try FileManager.default.createDirectory(at: app.picked("a.mp3"), withIntermediateDirectories: true)
        #expect(await app.failure(app.picked("a.mp3")) == .unsupported)
    }

    @Test func aVideoWithoutSound() async throws {
        #expect(await app.failure(try app.pick(fixture: "silent.mp4")) == .noSound)
    }

    @Test func protectedSound() async throws {
        let file = app.picked("a.m4p")
        try Movie(codec: "drms", brand: "M4A ").write(to: file)
        #expect(await app.failure(file) == .protected)
    }

    @Test func aCodecNobodyKnows() async throws {
        let file = app.picked("a.mov")
        try Movie(codec: "zzzz").write(to: file)
        #expect(await app.failure(file) == .unsupported)
    }

    @Test func theFirstOfTwoTracksIsTaken() async throws {
        let file = try app.pick(fixture: "two-tracks.mov")
        #expect(try await app.importer().inspect(file).audioTrackCount == 2)
        let sound = try await app.sound(app.run(file).recordingID)
        #expect(amplitude(of: 440, in: sound, 0.2..<0.8) > 0.05)
        #expect(amplitude(of: 2_000, in: sound, 0.2..<0.8) < 0.003)
    }

    @Test(arguments: [(500, false), (999, false), (1_000, true), (192_000, true), (highestRate, true), (384_001, false), (500_000, false), (0, false)])
    func sampleRates(rate: Int, isTaken: Bool) async throws {
        let file = try app.pick(Made.wav([Made.tone(100, seconds: 1, rate: max(rate, 500))], rate: rate), as: "a.wav")
        if isTaken {
            #expect(abs(try await app.run(file).duration - 1) < 0.1)
        } else {
            #expect(await app.failure(file) == .sampleRate)
        }
    }

    // MARK: Channels

    @Test func identicalLeftAndRightKeepTheirLevel() async throws {
        let tone = Made.tone(seconds: 1.5)
        let sound = try await app.sound(app.run(app.pick(Made.wav([tone, tone]), as: "a.wav")).recordingID)
        #expect(abs(amplitude(of: 440, in: sound, 0.2..<1.2) - 0.5) < 0.02)
    }

    /// What the system's converter may drop.
    @Test func theSecondChannelIsHeard() async throws {
        let sound = try await app.sound(app.run(app.pick(Made.wav([Made.silence(seconds: 1.5), Made.tone(seconds: 1.5)]), as: "a.wav")).recordingID)
        #expect(abs(amplitude(of: 440, in: sound, 0.2..<1.2) - 0.25) < 0.02)
    }

    /// 5.1 in the order of a WAV file, and as AAC, which begins with the centre.
    @Test(arguments: [true, false]) func speechInTheCentreOfSurroundSound(isWAV: Bool) async throws {
        let quiet = Made.silence(seconds: 1.5), tone = Made.tone(seconds: 1.5)
        let file: URL
        if isWAV {
            file = try app.pick(Made.wav([quiet, quiet, tone, quiet, quiet, quiet], mask: 0x3F), as: "a.wav")
        } else {
            file = app.picked("a.m4a")
            // The system takes the channels in the order of the layout: centre first.
            try Made.write([tone, quiet, quiet, quiet, quiet, quiet], as: kAudioFormatMPEG4AAC, to: file, layout: kAudioChannelLayoutTag_MPEG_5_1_D)
        }
        let sound = try await app.sound(app.run(file).recordingID)
        #expect(amplitude(of: 440, in: sound, 0.2..<1.2) > 0.22, "at most 7 dB less")
    }

    @Test func fullChannelsDoNotClip() async throws {
        let loud = Made.tone(seconds: 1.5, amplitude: 0.99)
        let sound = try await app.sound(app.run(app.pick(Made.wav(Array(repeating: loud, count: 6), mask: 0x3F), as: "a.wav")).recordingID)
        let tone = amplitude(of: 440, in: sound, 0.2..<1.2)
        #expect(tone > 0.95 && tone < 1)
        #expect(abs(level(sound, 0.2..<1.2) * 2.0.squareRoot() - tone) < 0.01, "a clipped tone has more in it than the tone")
    }

    @Test(arguments: [2, 3, 6]) func theEvenMixIsExactToTheSample(channels: Int) {
        var random = HostileImportTests.Seeded(state: UInt64(channels))
        let ends = [Int16](repeating: .min, count: channels) + [Int16](repeating: .max, count: channels) + [-1] + [Int16](repeating: 0, count: channels - 1)
        let samples = ends + (0..<4_801 * channels - 1).map { _ in Int16.random(in: .min ... .max, using: &random) }
        let expected = stride(from: 0, to: samples.count - channels + 1, by: channels).map { frame in
            Int16(samples[frame..<frame + channels].reduce(0) { $0 + Int($1) } / channels)
        }
        #expect(Downmix.evenMix(samples, channels: channels) == expected)
        #expect(Downmix.evenMix([], channels: channels) == [])
    }

    @Test func theWeightsAlwaysAddUpToOne() {
        for channels in 1...24 {
            #expect(abs(Downmix.weights(channels: channels, layout: nil).reduce(0, +) - 1) < 1e-5)
        }
        for tag in [kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_MPEG_7_1_C, kAudioChannelLayoutTag_Quadraphonic, kAudioChannelLayoutTag_DiscreteInOrder | 6] {
            var layout = AudioChannelLayout(mChannelLayoutTag: tag, mChannelBitmap: [], mNumberChannelDescriptions: 0, mChannelDescriptions: .init())
            let weights = Downmix.weights(channels: Int(tag & 0xFFFF), layout: &layout)
            #expect(weights.count == Int(tag & 0xFFFF) && abs(weights.reduce(0, +) - 1) < 1e-5)
            #expect((Set(weights).count == 1) == [kAudioChannelLayoutTag_DiscreteInOrder | 6].contains(tag), "\(weights)")
        }
    }
}
