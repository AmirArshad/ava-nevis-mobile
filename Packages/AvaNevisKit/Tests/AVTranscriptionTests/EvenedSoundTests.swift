import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// Quiet speech beside loud speech, brought nearer to it before a model listens.
@Suite(.timeLimit(.minutes(1))) struct EvenedSoundTests {
    private static let rate = 16_000

    /// A tone of 200 Hz, louder or quieter from one stretch to the next.
    private static func tone(_ stretches: [(seconds: Double, level: Float)]) -> [Float] {
        var samples: [Float] = []
        for (seconds, level) in stretches {
            for _ in 0..<Int(seconds * Double(rate)) { samples.append(level * Float(sin(2 * .pi * Double(samples.count % 80) / 80))) }
        }
        return samples
    }

    private static func noise(_ count: Int, level: Float, seed: UInt64 = 7) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return level * (Float(state >> 40) / Float(1 << 23) - 1)
        }
    }

    private static func even(_ samples: [Float]) -> [Float] {
        EvenedSound.evened(samples, startingAt: 0, giving: 0..<Int64(samples.count))
    }

    private static func peak(_ samples: [Float], _ seconds: ClosedRange<Double>) -> Float {
        samples[Int(seconds.lowerBound * Double(rate))..<Int(seconds.upperBound * Double(rate))].map(abs).max()!
    }

    // MARK: Level

    @Test func quietSoundComesNearLoudSoundWhereverItStands() {
        for stretches in [[(5.0, Float(0.9)), (6, 0.04), (5, 0.9)], [(6, 0.04), (5, 0.9)], [(5, 0.9), (6, 0.04)]] {
            let sound = Self.tone(stretches), result = Self.even(sound)
            var start = 0.0
            for (seconds, level) in stretches {
                let middle = (start + seconds / 2 - 0.2)...(start + seconds / 2 + 0.2)
                #expect(Self.peak(sound, middle) > level * 0.99)
                #expect((0.4...0.9001).contains(Self.peak(result, middle)), "\(level) in \(stretches)")
                start += seconds
            }
        }
    }

    @Test func theFirstAndTheLastWordsAreRaisedLikeAllOthers() {
        #expect(Self.peak(Self.even(Self.tone([(3.8, 0.04), (5, 0.9)])), 0...0.01) > 0.4)
        #expect(Self.peak(Self.even(Self.tone([(5, 0.9), (3.8, 0.04)])), 8.79...8.8) > 0.4)
    }

    /// Also where a shout comes out of a whisper.
    @Test(arguments: [0.001, 0.05, 1] as [Float]) func nothingGetsNearFullScale(level: Float) {
        var sound = Self.noise(20 * Self.rate, level: level)
        for index in [3, 40_001, 159_999, 160_000, 163_999, 164_000, 319_999] { sound[index] = index % 2 == 0 ? 1 : -1 }
        #expect(Self.even(sound).map(abs).max()! <= EvenedSound.target + 1e-6)
    }

    @Test func silenceStaysSilentAndNoiseGrowsOnlyToTheLimit() {
        #expect(Self.even([Float](repeating: 0, count: 5 * Self.rate)).allSatisfy { $0 == 0 })
        let noise = Self.noise(10 * Self.rate, level: 0.0005)
        for (before, after) in zip(noise, Self.even(noise)) { #expect(abs(after) <= abs(before) * EvenedSound.mostGain * 1.0001) }
    }

    /// A fan or far murmuring is no quiet speech: raised, it makes a model write words nobody said.
    @Test(arguments: [0.0005, 0.02] as [Float]) func steadySoundStaysAsQuietAsItIs(level: Float) {
        // Also with a last frame of a few samples, which says little about its level.
        let noise = Self.noise(20 * Self.rate + 3, level: level)
        #expect(Self.even(noise).map(abs).max()! < level * 1.1)
    }

    /// A gap of the microphone or a knock on the table is no pause and no loud speech.
    @Test(arguments: [160_000, 161_000]) func aShortGapOrAClickDoesNotRaiseSteadySound(at place: Int) {
        let steady = Self.tone([(20, 0.02)])
        var gap = steady, click = steady
        for index in place..<place + 4_000 { gap[index] = 0 }
        click[place] = 1
        #expect(Self.even(gap).map(abs).max()! < 0.022)
        var result = Self.even(click)
        #expect(result[place] > 0.5)
        result[place] = 0
        #expect(result.map(abs).max()! < 0.022)
    }

    /// "Yes" from the far end of the table, between two sentences of somebody near.
    @Test func aShortQuietAnswerBetweenLoudSentencesIsRaised() {
        let sentence: [(seconds: Double, level: Float)] = (0..<6).flatMap { _ in [(1.2, 0.6), (0.3, 0.001)] }
        let result = Self.even(Self.tone([(0.06, 0.001)] + sentence + [(0.75, 0.02)] + sentence))
        #expect(Self.peak(result, 9.4...9.5) > 0.02 * 5)
        #expect(result.map(abs).max()! <= EvenedSound.target + 1e-6)
    }

    @Test func quietSpeechWithPausesIsRaisedWithoutLoudSpeechNearIt() {
        let words = Self.tone((0..<20).flatMap { _ in [(0.7, Float(0.02)), (0.55, 0.0001)] })
        #expect(Self.peak(Self.even(words), 5...20) > 0.2)
    }

    @Test func theLevelChangesTooSlowlyToClick() {
        // Nothing but its level: what comes out is the gain.
        let sound = [Float](repeating: 0.8, count: 80_000) + [Float](repeating: 0.02, count: 80_000) + [Float](repeating: 0.8, count: 80_000)
        let gains = zip(Self.even(sound), sound).map { $0 / $1 }
        // Never from one end to the other in less than an eighth of a second.
        let steepest = zip(gains, gains.dropFirst()).map { abs($1 - $0) }.max()!
        #expect(steepest <= EvenedSound.mostGain / 2_000)
        #expect(gains.max()! > 11)
    }

    // MARK: Length and strange values

    @Test(arguments: [0, 1, 7, 3_999, 4_000, 4_001, 20_000]) func everyLengthWorks(count: Int) {
        let result = Self.even(Self.noise(count, level: 0.1))
        #expect(result.count == count)
        #expect(result.allSatisfy { $0.isFinite && abs($0) <= EvenedSound.target + 1e-6 })
    }

    @Test func aBrokenSampleBecomesSilenceAndSpoilsNothing() {
        var sound = Self.noise(40_000, level: 0.1)
        sound[10_000] = .nan
        sound[20_000] = .infinity
        sound[30_000] = -.infinity
        var clean = sound
        for index in [10_000, 20_000, 30_000] { clean[index] = 0 }
        #expect(Self.even(sound) == Self.even(clean))
    }

    // MARK: Where the sound is cut

    @Test func aPieceIsTheSameAsInTheWholeSound() {
        let sound = Self.noise(200_001, level: 0.02).enumerated().map { $1 * (($0 / 30_000) % 2 == 0 ? 1 : 40) }
        let whole = Self.even(sound), count = Int64(sound.count)
        for range in [0..<1, 0..<count, 1..<4_000, 3_999..<4_001, 77_777..<123_456, 100_000..<count, count - 1..<count] as [Range<Int64>] {
            let needed = EvenedSound.needed(for: range).clamped(to: 0..<count)
            let part = Array(sound[Int(needed.lowerBound)..<Int(needed.upperBound)])
            #expect(EvenedSound.evened(part, startingAt: needed.lowerBound, giving: range) == Array(whole[Int(range.lowerBound)..<Int(range.upperBound)]), "\(range)")
        }
    }
}

/// The same through the windows a job reads.
@Suite(.timeLimit(.minutes(1))) struct EvenedWindowTests {
    private static let url = URL(fileURLWithPath: "/dev/null")

    /// Speech-like in level only: loud and quiet stretches of uneven length, with short pauses.
    private final class Talk: AudioFileDecoding {
        let format: PCMFormat
        let samples: [Int16]
        /// The most frames read between two seeks.
        let reads = Reads()

        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int] = []
            var most: Int { lock.withLock { values.max() ?? 0 } }
            var all: Int { lock.withLock { values.reduce(0, +) } }
            func begin() { lock.withLock { values.append(0) } }
            func add(_ count: Int) { lock.withLock { values[values.count - 1] += count } }
        }

        init(seconds: Double, rate: Int = 16_000) {
            format = PCMFormat(sampleRate: rate, channels: 1)
            samples = (0..<Int(seconds * Double(rate))).map { index in
                let time = Double(index) / Double(rate)
                let level = time.truncatingRemainder(dividingBy: 3.7) < 0.3 ? 20.0 : time.truncatingRemainder(dividingBy: 11) < 6 ? 15_000 : 500
                return Int16(level * sin(2 * .pi * 220 * time))
            }
        }

        func openReader(for url: URL) -> any AudioFileReader { Reader(self) }

        final class Reader: AudioFileReader {
            let talk: Talk
            var position = 0
            init(_ talk: Talk) { self.talk = talk }
            var format: PCMFormat { talk.format }
            var frameCount: Int64 { Int64(talk.samples.count) }
            func seek(toFrame frame: Int64) {
                talk.reads.begin()
                position = Int(frame)
            }
            func read(maxFrames: Int) -> [Int16] {
                let end = min(position + maxFrames, talk.samples.count)
                defer { position = end }
                talk.reads.add(end - position)
                return Array(talk.samples[position..<end])
            }
            func close() {}
        }
    }

    private static func windows(_ source: AudioWindowSource, evenedOut: Bool, from: Int64 = 0) async throws -> [PlannedWindow] {
        var position = from, windows: [PlannedWindow] = []
        while let window = try await source.window(from: position, evenedOut: evenedOut) {
            windows.append(window)
            position = window.end
        }
        return windows
    }

    @Test func aJobResumedAtAnyWindowHearsTheSame() async throws {
        let talk = Talk(seconds: 130, rate: 48_000)
        let through = try await Self.windows(AudioWindowSource(url: Self.url, decoding: talk), evenedOut: true)
        #expect(through.count > 4)
        for (index, window) in through.enumerated() {
            let resumed = try await Self.windows(AudioWindowSource(url: Self.url, decoding: talk), evenedOut: true, from: window.start)
            #expect(resumed.map(\.audio) == through[index...].map(\.audio))
        }
    }

    @Test func everyWindowIsAPieceOfTheWholeRecordingEvenedOut() async throws {
        let talk = Talk(seconds: 130)
        let source = try AudioWindowSource(url: Self.url, decoding: talk)
        let sound = talk.samples.map { Float($0) / 32_768 }
        let whole = EvenedSound.evened(sound, startingAt: 0, giving: 0..<Int64(sound.count))
        #expect(whole != sound)
        for window in try await Self.windows(source, evenedOut: true) {
            let first = Int(window.audio.offset * 16_000)
            #expect(window.audio.samples == Array(whole[first..<first + window.audio.samples.count]))
        }
    }

    /// The cuts fall into the pauses of the recording as it is, so a word is neither cut nor doubled there.
    @Test func theWindowsStayWhereTheyWere() async throws {
        let source = try AudioWindowSource(url: Self.url, decoding: Talk(seconds: 130))
        let plain = try await Self.windows(source, evenedOut: false), evened = try await Self.windows(source, evenedOut: true)
        #expect(plain.map(\.start) == evened.map(\.start) && plain.map(\.end) == evened.map(\.end))
        #expect(plain.map(\.audio.offset) == evened.map(\.audio.offset))
        #expect(plain.map(\.audio.samples.count) == evened.map(\.audio.samples.count))
        #expect(plain.map(\.audio.endsRecording) == evened.map(\.audio.endsRecording))
    }

    @Test func aWindowReadsLittleMoreThanItself() async throws {
        let talk = Talk(seconds: 130)
        _ = try await Self.windows(AudioWindowSource(url: Self.url, decoding: talk), evenedOut: true)
        #expect(talk.reads.most <= 48 * 16_000)
    }

    /// But for a few samples at each edge, that the resampling needs on both sides.
    @Test(arguments: [16_000, 48_000], [false, true]) func nothingIsReadTwice(rate: Int, evenedOut: Bool) async throws {
        let talk = Talk(seconds: 130, rate: rate)
        let windows = try await Self.windows(AudioWindowSource(url: Self.url, decoding: talk), evenedOut: evenedOut)
        #expect(windows.count > 4)
        #expect(talk.reads.all >= talk.samples.count)
        #expect(talk.reads.all <= talk.samples.count + windows.count * 200)
    }

    /// What the first window reads around itself can reach the end already.
    @Test(arguments: [30.01, 31, 35, 40]) func theEndIsNotReadTwice(seconds: Double) async throws {
        let talk = Talk(seconds: seconds)
        let windows = try await Self.windows(AudioWindowSource(url: Self.url, decoding: talk), evenedOut: true)
        #expect(windows.count == 2)
        #expect(talk.reads.all == talk.samples.count)
        let last = try await AudioWindowSource(url: Self.url, decoding: talk).window(from: windows[1].start, evenedOut: true)
        #expect(last?.audio == windows[1].audio)
    }

    /// The same window again, and one further back: from the file, with the same sound.
    @Test func aSourceCanGoBack() async throws {
        let source = try AudioWindowSource(url: Self.url, decoding: Talk(seconds: 130, rate: 48_000))
        let windows = try await Self.windows(source, evenedOut: true)
        for index in [2, 2, 1, 3] {
            #expect(try await source.window(from: windows[index].start, evenedOut: true)?.audio == windows[index].audio)
        }
    }

    @Test(arguments: [0, 0.0001, 0.2, 29.99, 30, 30.01, 31]) func anyLengthIsCoveredOnce(seconds: Double) async throws {
        let talk = Talk(seconds: seconds)
        let windows = try await Self.windows(AudioWindowSource(url: Self.url, decoding: talk), evenedOut: true)
        #expect((windows.last?.end ?? 0) == Int64(talk.samples.count))
        #expect(windows.allSatisfy { $0.audio.samples.allSatisfy(\.isFinite) })
        #expect(windows.last?.audio.endsRecording ?? true)
    }
}
