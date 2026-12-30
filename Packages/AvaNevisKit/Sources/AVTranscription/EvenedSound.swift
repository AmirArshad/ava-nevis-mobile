import Foundation

/// Brings quiet speech nearer to the loud speech around it, for a model that leaves quiet
/// speech out when it stands beside loud speech. Only what the model hears: nothing here
/// reaches a file.
///
/// The recording is divided into frames of a quarter of a second, counted from its start.
/// The loudest sample of a frame says how much the frame could grow. It never grows by more
/// than the loudest frame within a few seconds is above the quietest: speech has pauses and
/// changes, while a fan or far murmuring is steady, and a model writes words that nobody said
/// when it hears that louder.
///
/// Each border between two frames gets the smallest of these gains around it, averaged with
/// the borders beside it, and the gain of a sample lies on the line between its two borders.
/// So it changes slowly, and no sample ever gets more than its own frame allows.
///
/// The gain of a sample depends on nothing but its place and the sound within
/// `reach` frames of it. Whoever gives that much sound around a piece (`needed`) gets the
/// same result however the recording was cut.
enum EvenedSound {
    /// How far the loudest sample of a frame may come up, or has to come down. Below full scale.
    static let target: Float = 0.9
    /// 21.6 dB. Without a limit, silence would become noise and noise a storm.
    static let mostGain: Float = 12
    static let frame = AudioWindow.sampleRate / 4
    /// How many borders on each side are averaged.
    private static let smoothing = 5
    /// The frames on each side among which the loudest and the quietest are looked for: 5 s.
    private static let around = 20
    /// How many frames before and after its own have a say in the gain of a sample.
    static let reach = 2 * smoothing + 1 + around
    /// A bell curve over the borders, 1 in sum.
    private static let weights: [Float] = {
        let spread = Double(2 * smoothing + 1) / 6
        let curve = (-smoothing...smoothing).map { exp(-pow(Double($0) / spread, 2) / 2) }
        return curve.map { Float($0 / curve.reduce(0, +)) }
    }()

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
            // The loudest sample of each frame, from `reach` before the first one, and the same for
            // the quietest frame: one outside the recording is none, and one that is cut off by its
            // end says too little.
            let places = (frames.lowerBound - reach...frames.upperBound + reach).map { Int64($0) * size - first }
            let peaks = places.map { start -> Float in
                var peak: Float = 0
                for place in Int(max(0, start))..<Int(max(0, start, min(Int64(sound.count), start + size))) {
                    let level = abs(sound[place])
                    if level > peak, level.isFinite { peak = level }
                }
                return peak
            }
            let floors = zip(places, peaks).map { $0 >= 0 && $0 + size <= Int64(sound.count) ? $1 : .infinity }
            // What each frame allows, from `around` further in.
            let allowed = (around..<peaks.count - around).map { index -> Float in
                // Outside the recording: nothing there holds back the words at its ends.
                guard places[index] + size > 0, places[index] < Int64(sound.count) else { return mostGain }
                let near = index - around...index + around
                let loudest = peaks[near].max()!, quietest = floors[near].min()!
                let most = loudest == 0 ? 1 : min(mostGain, max(1, loudest / quietest))
                return peaks[index] * most > target ? target / peaks[index] : most
            }
            // Border n is the start of frame n. The smallest gain of the frames whose own
            // borders are averaged with this one.
            let near = (0...allowed.count - 2 * (smoothing + 1)).map { allowed[$0..<$0 + 2 * (smoothing + 1)].min()! }
            let gains = (0...frames.count).map { border in
                zip(weights, near[border...]).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            }
            return range.map { place in
                let index = Int(place / size), along = Float(place % size) / Float(size)
                let gain = gains[index - frames.lowerBound] * (1 - along) + gains[index - frames.lowerBound + 1] * along
                let sample = sound[Int(place - first)]
                return sample.isFinite ? sample * gain : 0
            }
        }
    }
}
