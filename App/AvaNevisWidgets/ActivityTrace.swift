import AVCore
import AVIntents
import SwiftUI

/// The extension's copy of the trace's opacities in the app's `AvaTheme.Trace`: it cannot
/// see the app's code. Change both.
private enum TracePaint {
    static let axis = 0.16
    static let head = 0.98
    static let rail = 0.12
    static let railFill = 0.85
    static let past = Gradient(stops: [
        .init(color: Color(.accent).opacity(0.38), location: 0),
        .init(color: Color(.accent).opacity(0.70), location: 0.2),
        .init(color: Color(.accent).opacity(0.78), location: 0.8),
        .init(color: Color(.accent).opacity(0.90), location: 1),
    ])
    static let opaque = Gradient(colors: [Color(.accent)])
}

/// The level of the last few seconds, from real readings, drawn like the Record screen's
/// trace. Nothing in it moves by itself. With Reduce Motion one level stands in the place
/// of the bars, so that nothing jumps along when the next readings come.
struct LevelBars: View {
    /// Oldest first.
    let levels: [Double]
    @Environment(\.isLuminanceReduced) private var isDimmed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var isOpaque: Bool { contrast == .increased }

    var body: some View {
        GeometryReader { space in
            if reduceMotion { rail(space.size) } else { bars(space.size) }
        }
        // Newest at the right edge in every language, as on the Record screen.
        .environment(\.layoutDirection, .leftToRight)
        .opacity(isDimmed ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue(levels.contains { $0 > 0 } ? Text("Audio arriving") : Text("Silent"))
    }

    private func rail(_ size: CGSize) -> some View {
        let width = max(0, size.width - 12)
        let fill = width * LevelCurve.height(ofPeak: levels.last ?? 0)
        return ZStack(alignment: .leading) {
            Capsule().fill(Color(.accent).opacity(TracePaint.rail)).frame(width: width)
            if fill >= BarShape.lowest {
                Capsule().fill(Color(.accent).opacity(isOpaque ? 1 : TracePaint.railFill)).frame(width: fill)
            }
        }
        .frame(height: 4)
        .frame(width: size.width, height: size.height)
    }

    private func bars(_ size: CGSize) -> some View {
        let heights = levels.suffix(LevelHistory.barCount).map(LevelCurve.height)
        let past = BarShape(heights: Array(heights.dropLast()), after: 1)
        let head = BarShape(heights: Array(heights.suffix(1)), after: 0)
        return ZStack {
            Rectangle().fill(isOpaque ? Color(.accentDeep) : Color(.accent).opacity(TracePaint.axis)).frame(height: 1)
            if size.width > BarShape.margin {
                past.fill(LinearGradient(
                    gradient: isOpaque ? TracePaint.opaque : TracePaint.past,
                    startPoint: UnitPoint(x: past.oldest(in: size.width) / size.width, y: 0.5),
                    endPoint: UnitPoint(x: BarShape.head(in: size.width) / size.width, y: 0.5)
                ))
                head.fill(Color(.accent).opacity(isOpaque ? 1 : TracePaint.head))
            }
        }
    }
}

/// Bars around the middle, at the places the Record screen gives them, or closer together
/// where the room is small.
private struct BarShape: Shape {
    static let margin: CGFloat = 9
    static let lowest: CGFloat = 1.5

    /// Oldest first, in parts of the full height.
    let heights: [Double]
    /// How many newer bars follow.
    let after: Int

    static func head(in width: CGFloat) -> CGFloat { width - 7 }
    private static func pitch(in width: CGFloat) -> CGFloat {
        min(5, (width - margin) / CGFloat(LevelHistory.barCount - 1))
    }

    func oldest(in width: CGFloat) -> CGFloat {
        Self.head(in: width) - CGFloat(max(1, heights.count - 1 + after)) * Self.pitch(in: width)
    }

    func path(in space: CGRect) -> Path {
        let pitch = Self.pitch(in: space.width)
        let width = min(3, 0.6 * pitch)
        var path = Path()
        for (index, part) in heights.enumerated() {
            let height = part * max(0, space.height - 2)
            guard height >= Self.lowest, width > 0 else { continue }
            let x = Self.head(in: space.width) - CGFloat(heights.count - 1 - index + after) * pitch
            path.addRoundedRect(
                in: CGRect(x: x - width / 2, y: space.midY - height / 2, width: width, height: height),
                cornerSize: CGSize(width: width / 2, height: min(width, height) / 2)
            )
        }
        return path
    }
}
