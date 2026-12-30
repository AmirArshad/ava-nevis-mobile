import AVCore
import Accelerate
import CryptoKit
import Foundation

enum AudioSourceError: Error, Hashable, Sendable {
    case unreadable(String)
}

/// Where the recording is cut into windows.
///
/// A window owns about 30 seconds: long enough that a model has context and the
/// model is not restarted often, short enough that leaving the app loses little
/// work. The cut is put in the quietest moment of the last six seconds, so it
/// normally falls between words. When somebody talks straight through, the engine
/// still hears a second beyond each edge, and `PieceAssembly.join` settles the
/// words there. The position after each window is stored, so a resumed job cuts in
/// the same places.
enum WindowPlan {
    static let rate = AudioWindow.sampleRate
    static let owned = 30 * rate
    static let search = 6 * rate
    static let context = 1 * rate
    private static let hop = rate / 50
    private static let quietHops = 15

    /// The middle of the quietest 300 ms in the last six seconds of `samples`
    /// (a full owned range), as a sample index. The latest one wins a tie.
    static func cut(in samples: ArraySlice<Float>) -> Int {
        let start = samples.endIndex - search
        var energies: [Float] = []
        samples.withUnsafeBufferPointer { buffer in
            let base = start - samples.startIndex
            for index in 0..<(search / hop) {
                var energy: Float = 0
                vDSP_svesq(buffer.baseAddress! + base + index * hop, 1, &energy, vDSP_Length(hop))
                energies.append(energy)
            }
        }
        var best = Float.infinity
        var bestIndex = 0
        for index in 0...(energies.count - quietHops) {
            let sum = energies[index..<(index + quietHops)].reduce(0, +)
            if sum <= best {
                best = sum
                bestIndex = index
            }
        }
        return start + bestIndex * hop + quietHops * hop / 2 - samples.startIndex
    }
}

struct PlannedWindow: Sendable {
    /// Owned range, in 16 kHz samples of the whole recording.
    var start: Int64
    var end: Int64
    var audio: AudioWindow
}

/// Reads a recording window by window as 16 kHz mono. Holds one window in memory, and between
/// two windows the seconds that the next one needs again.
actor AudioWindowSource {
    /// Above anything that records sound. The rate comes from the file's header, and
    /// the memory for resampling grows with it.
    static let highestSampleRate = 768_000

    private let reader: any AudioFileReader
    private let resampler: Resampler
    /// Length in 16 kHz samples.
    let sampleCount: Int64
    let duration: TimeInterval
    /// The end of the last window, as `read` gave it, and the place of its first sample.
    private var kept: (start: Int64, samples: [Float]) = (0, [])

    init(url: URL, decoding: any AudioFileDecoding) throws {
        let reader: any AudioFileReader
        do { reader = try decoding.openReader(for: url) } catch {
            throw AudioSourceError.unreadable(String(describing: error))
        }
        guard (1...Self.highestSampleRate).contains(reader.format.sampleRate), reader.format.channels > 0, reader.frameCount >= 0 else {
            reader.close()
            throw AudioSourceError.unreadable("The audio format is not valid.")
        }
        self.reader = reader
        resampler = Resampler(from: reader.format.sampleRate, to: AudioWindow.sampleRate)
        duration = reader.format.duration(ofFrames: reader.frameCount)
        sampleCount = resampler.outputCount(forInput: reader.frameCount)
    }

    isolated deinit { reader.close() }

    /// The window that starts at `position`, or `nil` at the end.
    ///
    /// - Parameter evenedOut: with `EvenedSound`. It then also reads the seconds around the
    ///   window that decide its level. The window itself is the same: the cut is looked for in
    ///   the recording as it is.
    func window(from position: Int64, evenedOut: Bool = false) throws -> PlannedWindow? {
        guard position < sampleCount else { return nil }
        let first = max(0, position - Int64(WindowPlan.context))
        let last = min(sampleCount, position + Int64(WindowPlan.owned + WindowPlan.context))
        let around = evenedOut ? EvenedSound.needed(for: first..<last).clamped(to: 0..<sampleCount) : first..<last
        let sound = try read(around)
        let window = Int(first - around.lowerBound)..<Int(last - around.lowerBound)
        var length = window.count
        var end = sampleCount
        if sampleCount - position > Int64(WindowPlan.owned) {
            let lead = Int(position - first)
            let cut = WindowPlan.cut(in: sound[window][(window.lowerBound + lead)...].prefix(WindowPlan.owned))
            end = position + Int64(cut)
            length = min(length, lead + cut + WindowPlan.context)
        }
        let samples = evenedOut
            ? EvenedSound.evened(sound, startingAt: around.lowerBound, giving: first..<first + Int64(length))
            : around == first..<first + Int64(length) ? sound : Array(sound[window].prefix(length))
        // Where the next window begins to read.
        let next = max(0, end - Int64(WindowPlan.context))
        let again = max(around.lowerBound, evenedOut ? EvenedSound.needed(for: next..<next + 1).lowerBound : next)
        kept = end < sampleCount ? (again, Array(sound[Int(again - around.lowerBound)...])) : (0, [])
        return PlannedWindow(
            start: position,
            end: end,
            audio: AudioWindow(offset: Double(first) / Double(WindowPlan.rate), samples: samples, endsRecording: first + Int64(samples.count) >= sampleCount)
        )
    }

    /// Only what the window before did not read already. Each sample depends on its place alone,
    /// so it does not matter which of the two read it.
    private func read(_ range: Range<Int64>) throws -> [Float] {
        let end = kept.start + Int64(kept.samples.count)
        guard kept.start <= range.lowerBound, range.lowerBound < end else { return try decoded(range) }
        let known = kept.samples[Int(range.lowerBound - kept.start)..<Int(min(range.upperBound, end) - kept.start)]
        // The last window can have been read as a whole already.
        return range.upperBound <= end ? Array(known) : try known + decoded(end..<range.upperBound)
    }

    private func decoded(_ range: Range<Int64>) throws -> [Float] {
        let input = resampler.inputRange(for: range)
        let channels = reader.format.channels
        // Silence before the start and after the end of the file.
        var mono = [Float](repeating: 0, count: Int(input.count))
        let from = max(0, input.lowerBound)
        let to = min(reader.frameCount, input.upperBound)
        // One channel of one read, used again for the next.
        var values: [Float] = []
        do {
            if from < to { try reader.seek(toFrame: from) }
            var position = from
            while position < to {
                let chunk = try reader.read(maxFrames: Int(min(48_000, to - position)))
                let frames = chunk.count / channels
                if frames == 0 { break }
                let base = Int(position - input.lowerBound)
                let used = min(frames, Int(to - position))
                var scale = 1 / (32_768 * Float(channels))
                if values.count < used { values = [Float](repeating: 0, count: used) }
                mono.withUnsafeMutableBufferPointer { target in
                    for channel in 0..<channels {
                        chunk.withUnsafeBufferPointer {
                            vDSP_vflt16($0.baseAddress! + channel, channels, &values, 1, vDSP_Length(used))
                        }
                        vDSP_vsma(values, 1, &scale, target.baseAddress! + base, 1, target.baseAddress! + base, 1, vDSP_Length(used))
                    }
                }
                position += Int64(frames)
            }
            // A few missing frames at the end are padding; more is a damaged file,
            // and must not become a transcript that silently stops early.
            if to - position > Int64(reader.format.sampleRate) {
                throw AudioSourceError.unreadable("The audio ends before its stated length.")
            }
        } catch let error as AudioSourceError {
            throw error
        } catch {
            throw AudioSourceError.unreadable(String(describing: error))
        }
        return resampler.resample(mono, inputStart: input.lowerBound, output: range)
    }
}

/// Windowed-sinc resampling where each output sample depends only on its absolute
/// position, so a window read after a resume is identical to one read before.
struct Resampler: Sendable {
    /// Every usual rate needs at most 640 positions between two input samples. Odd
    /// ones would need up to 16,000; they use the nearest earlier of these, which is
    /// off by less than half a thousandth of an input sample.
    private static let mostPhases = 2_048

    private let up: Int64
    private let down: Int64
    private let half: Int
    private let kernels: [[Float]]

    init(from input: Int, to output: Int) {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let divisor = gcd(input, output)
        up = Int64(output / divisor)
        down = Int64(input / divisor)
        guard input != output else {
            half = 0
            kernels = [[1]]
            return
        }
        // Cut off a little below the lower Nyquist frequency.
        let cutoff = 0.94 * min(1, Double(output) / Double(input))
        half = Int((16 / cutoff).rounded(.up))
        let width = Double(half)
        let phases = min(Int(up), Self.mostPhases)
        let half = half
        kernels = (0..<phases).map { phase in
            var kernel = (-half + 1...half).map { tap -> Double in
                let x = Double(tap) - Double(phase) / Double(phases)
                let sinc = x == 0 ? 1 : sin(.pi * cutoff * x) / (.pi * cutoff * x)
                let window = abs(x) >= width ? 0 : 0.5 + 0.5 * cos(.pi * x / width)
                return sinc * window
            }
            let sum = kernel.reduce(0, +)
            for index in kernel.indices { kernel[index] /= sum }
            return kernel.map(Float.init)
        }
    }

    var kernelCount: Int { kernels.count }

    func outputCount(forInput frames: Int64) -> Int64 { (frames * up + down - 1) / down }

    func inputRange(for output: Range<Int64>) -> Range<Int64> {
        guard half > 0 else { return output }
        return (output.lowerBound * down / up - Int64(half))..<((output.upperBound - 1) * down / up + Int64(half) + 1)
    }

    func resample(_ input: [Float], inputStart: Int64, output: Range<Int64>) -> [Float] {
        guard half > 0 else { return input }
        let taps = vDSP_Length(2 * half)
        let phases = Int64(kernels.count)
        return input.withUnsafeBufferPointer { source in
            output.map { index in
                let position = index * down
                let first = Int(position / up - inputStart) - half + 1
                var value: Float = 0
                vDSP_dotpr(source.baseAddress! + first, 1, kernels[Int(position % up * phases / up)], 1, &value, taps)
                return value
            }
        }
    }
}

/// A cheap identity for a file: its size and a hash of its start, middle and end.
///
/// It is asked for each time a job goes on, also after every short look at another
/// app, so it does not read the whole recording, which can be gigabytes as WAV. The
/// library never changes a recording's audio in place, so what this has to notice is
/// another file, not a few changed bytes in the same one.
enum FileIdentity {
    static func of(_ url: URL) throws -> String {
        let block: UInt64 = 65_536
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            var hash = SHA256()
            for offset in [0, size / 2, size > block ? size - block : 0] {
                try handle.seek(toOffset: offset)
                hash.update(data: try handle.read(upToCount: Int(block)) ?? Data())
            }
            return "\(size)-" + hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            throw AudioSourceError.unreadable(String(describing: error))
        }
    }
}
