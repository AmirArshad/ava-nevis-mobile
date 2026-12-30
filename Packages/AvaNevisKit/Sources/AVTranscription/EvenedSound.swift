import Accelerate
import Foundation

/// Brings quiet speech nearer to the loud speech around it, for a model that leaves quiet
/// speech out when it stands beside loud speech. Only what the model hears: nothing here
/// reaches a file.
///
/// The recording is divided into frames of an eighth of a second, counted from its start.
/// The loudest sample of a frame says how much the frame could grow. How much it may grow
/// depends on how far apart loud and quiet are in the seconds around it: speech has pauses
/// and changes, while a fan or far murmuring is steady, and a model writes words that nobody
/// said when it hears that louder. Loud and quiet each have to last a second in all, so a
/// click or a gap in the sound changes nothing.
///
/// Each border between two frames gets the smallest of these gains around it, averaged with
/// the borders beside it, and the gain of a sample lies on the line between its two borders.
/// So it changes slowly, and no sample ever gets more than its own frame allows.
///
/// What it does not do: quiet speech under noise nearly as loud as itself stays almost as
/// quiet as it was. So does a quiet word of half a second or less between loud ones, and a
/// quiet answer of under a second where the seconds around it have no pause.
///
/// The gain of a sample depends on nothing but its place and the sound within
/// `reach` frames of it. Whoever gives that much sound around a piece (`needed`) gets the
/// same result however the recording was cut.
enum EvenedSound {
    /// How far the loudest sample of a frame may come up, or has to come down. Below full scale.
    static let target: Float = 0.9
    /// 21.6 dB. Without a limit, silence would become noise and noise a storm.
    /// Measured and left out: also keeping the background below a peak of 0.03. No sure gain, and Parakeet lost words.
    static let mostGain: Float = 12
    static let frame = AudioWindow.sampleRate / 8
    /// How many borders on each side are averaged.
    private static let smoothing = 1
    /// The frames on each side that say how far apart loud and quiet are: 5 s.
    private static let around = 40
    /// How many of them have to be as loud, or as quiet: a second.
    private static let lasting = 8
    /// How far apart loud and quiet may be, as a factor, without anything being raised.
    private static let steady: Float = 2
    /// How many frames before and after its own have a say in the gain of a sample.
    static let reach = 2 * smoothing + 1 + around
    /// A bell curve over the borders, 1 in sum.
    private static let weights: [Float] = {
        let spread = Double(2 * smoothing + 1) / 6
        let curve = (-smoothing...smoothing).map { exp(-pow(Double($0) / spread, 2) / 2) }
        return curve.map { Float($0 / curve.reduce(0, +)) }
    }()

    /// How far each sample of a frame is on the way from its first border to the next.
    private static let along = (0..<frame).map { Float($0) / Float(frame) }

    /// The part of the recording that `evened` has to see to give `range`. It may reach over
    /// both ends of the recording; there is nothing to give there.
    static func needed(for range: Range<Int64>) -> Range<Int64> {
        guard !range.isEmpty else { return range }
        let size = Int64(frame), reach = Int64(reach)
        return ((range.lowerBound / size - reach) * size)..<(((range.upperBound - 1) / size + 1 + reach) * size)
    }

    /// The samples of `range`, evened out.
    ///
    /// - Parameters:
    ///   - sound: 16 kHz mono, at least what `needed` asks for, but for what lies outside the recording.
    ///   - first: the place of its first sample in the recording.
    ///   - range: places in the recording, within `sound`.
    static func evened(_ sound: [Float], startingAt first: Int64, giving range: Range<Int64>) -> [Float] {
        guard !range.isEmpty else { return [] }
        let size = Int64(frame)
        let frames = Int(range.lowerBound / size)...Int((range.upperBound - 1) / size)
        return sound.withUnsafeBufferPointer { sound in
            // The loudest sample of each frame, from `reach` before the first one.
            let places = (frames.lowerBound - reach...frames.upperBound + reach).map { Int64($0) * size - first }
            let peaks = places.map { start -> Float in
                let inside = Int(max(0, start))..<Int(max(0, start, min(Int64(sound.count), start + size)))
                return inside.isEmpty ? 0 : peak(of: UnsafeBufferPointer(rebasing: sound[inside]))
            }
            // What each frame allows, from `around` further in.
            let allowed = (around..<peaks.count - around).map { index -> Float in
                // Outside the recording: nothing there holds back the words at its ends.
                guard places[index] + size > 0, places[index] < Int64(sound.count) else { return mostGain }
                // A frame that the end of the recording cuts off says too little.
                let near = (index - around...index + around)
                    .filter { places[$0] >= 0 && places[$0] + size <= Int64(sound.count) }.map { peaks[$0] }.sorted()
                // Too short to tell, or silent: as it is.
                guard near.count >= lasting, near[near.count - lasting] > 0 else { return min(1, target / peaks[index]) }
                let most = min(mostGain, max(1, near[near.count - lasting] / near[lasting - 1] / steady))
                return peaks[index] * most > target ? target / peaks[index] : most
            }
            // Border n is the start of frame n. The smallest gain of the frames whose own
            // borders are averaged with this one.
            let near = (0...allowed.count - 2 * (smoothing + 1)).map { allowed[$0..<$0 + 2 * (smoothing + 1)].min()! }
            let gains = (0...frames.count).map { border in
                zip(weights, near[border...]).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            }
            var result = [Float](repeating: 0, count: range.count)
            var ramp = [Float](repeating: 0, count: frame)
            result.withUnsafeMutableBufferPointer { result in
                ramp.withUnsafeMutableBufferPointer { ramp in
                    for (border, index) in frames.enumerated() {
                        // Always the whole frame, so that a sample gets the same gain in every piece.
                        var from = gains[border], rise = gains[border + 1] - gains[border]
                        vDSP_vsmsa(along, 1, &rise, &from, ramp.baseAddress!, 1, vDSP_Length(frame))
                        let start = Int64(index) * size
                        let part = max(start, range.lowerBound)..<min(start + size, range.upperBound)
                        vDSP_vmul(
                            sound.baseAddress! + Int(part.lowerBound - first), 1, ramp.baseAddress! + Int(part.lowerBound - start), 1,
                            result.baseAddress! + Int(part.lowerBound - range.lowerBound), 1, vDSP_Length(part.count)
                        )
                    }
                }
                // A broken sample is silence.
                if !isWhole(UnsafeBufferPointer(result)) { for index in result.indices where !result[index].isFinite { result[index] = 0 } }
            }
            return result
        }
    }

    /// Without broken samples: one of them would make the sum broken too.
    private static func isWhole(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        var sum: Float = 0
        vDSP_svesq(samples.baseAddress!, 1, &sum, vDSP_Length(samples.count))
        return sum.isFinite
    }

    private static func peak(of samples: UnsafeBufferPointer<Float>) -> Float {
        guard isWhole(samples) else { return samples.reduce(0) { $1.isFinite ? max($0, abs($1)) : $0 } }
        var peak: Float = 0
        vDSP_maxmgv(samples.baseAddress!, 1, &peak, vDSP_Length(samples.count))
        return peak
    }
}
