import Foundation

/// How tall a level is drawn: the desktop app's curve. Speech fills most of the height
/// and quiet speech is still seen, while the noise of a quiet room stays flat.
///
/// Only for drawing. Whether audio arrives, and whether it is silent, is decided from
/// the reading itself.
public enum LevelCurve {
    /// Peaks and the height each one reaches, in parts of `full`. Between two of them the
    /// height grows with the logarithm of the peak.
    private static let anchors: [(peak: Double, height: Double)] = [
        (0.016, 0), (0.030, 7), (0.080, 12), (0.220, 20.5), (0.350, 24), (0.750, full),
    ]
    private static let full = 26.0

    /// 0...1 for any peak. What is no number counts as silence.
    public static func height(ofPeak peak: Double) -> Double {
        guard peak.isFinite, peak > anchors[0].peak else { return 0 }
        guard let next = anchors.firstIndex(where: { peak < $0.peak }) else { return 1 }
        let (low, high) = (anchors[next - 1], anchors[next])
        let way = log(peak / low.peak) / log(high.peak / low.peak)
        return (low.height + (high.height - low.height) * way) / full
    }
}
