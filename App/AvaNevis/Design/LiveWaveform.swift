import AVCore
import SwiftUI

struct LiveWaveform: View {
    enum State: Equatable {
        case idle, live, paused, interrupted, noAudio

        init(status: RecorderStatus) {
            switch status.phase {
            case .paused: self = .paused
            case .interrupted: self = .interrupted
            case .recording:
                self = status.audioArriving && !status.warnings.contains(.noAudioArriving) ? .live : .noAudio
            default: self = .idle
            }
        }

        var symbol: String? {
            switch self {
            case .paused: "pause.fill"
            case .interrupted: "phone.down.fill"
            case .noAudio: "mic.slash"
            default: nil
            }
        }
    }

    let buffer: WaveformBuffer
    let state: State
    /// Not behind the app lock, which covers a screen that is still there.
    var isSeen = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale
    /// Written while drawing, which must not ask for another drawing.
    @SwiftUI.State private var pace = Pace()

    private final class Pace { var pacer = TracePacer() }

    private var description: String {
        switch state {
        case .idle: "Inactive"
        case .paused: "Paused"
        case .interrupted: "Interrupted"
        case .noAudio: "No audio arriving"
        case .live: buffer[0] == 0 ? "Silent" : "Audio arriving"
        }
    }

    var body: some View {
        let color = state == .interrupted || state == .noAudio ? AvaTheme.warning : AvaTheme.secondary
        // Asks for pictures only while audio arrives and can be seen to move.
        TimelineView(.animation(minimumInterval: 1 / 60, paused: state != .live || !isSeen || reduceMotion)) { timeline in
            picture(color: color, time: timeline.date.timeIntervalSinceReferenceDate)
        }
        .overlay {
            if let symbol = state.symbol {
                Image(systemName: symbol).font(.title2).foregroundStyle(color)
                    .padding().background(AvaTheme.background, in: .circle)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue(description)
        .accessibilityAddTraits([.isImage, .updatesFrequently])
    }

    private func picture(color: Color, time: TimeInterval) -> some View {
        Canvas { context, size in
            if state == .live {
                let lag = reduceMotion ? 0 : pace.pacer.lag(at: time, readings: buffer.trace.readings)
                let drawing = TraceDrawing(trace: buffer.trace, lag: lag, isStill: reduceMotion, isOpaque: contrast == .increased)
                drawing.draw(in: &context, size: size, hairline: 1 / scale)
            } else {
                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: size.height / 2))
                axis.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                let shading: GraphicsContext.Shading = state == .idle && contrast != .increased
                    ? .linearGradient(AvaTheme.Trace.rest, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
                    : .color(color)
                context.stroke(axis, with: shading,
                               style: StrokeStyle(lineWidth: 1, dash: state == .interrupted ? [6, 5] : []))
            }
        }
    }
}

/// The trace while audio arrives: older bars fade to the left of a head that stays in its
/// place, in a thin frame. The same trace and lag always give the same picture.
private struct TraceDrawing {
    let trace: LevelTrace
    /// How many readings the picture is behind the trace.
    let lag: Double
    /// With Reduce Motion: a level that grows sideways, and nothing that travels.
    let isStill: Bool
    /// With Increase Contrast.
    let isOpaque: Bool

    private static let barWidth: CGFloat = 3
    private static let lowestBar: CGFloat = 1.5
    /// From the right edge to the middle of the head.
    private static let headInset: CGFloat = 7

    func draw(in context: inout GraphicsContext, size: CGSize, hairline: CGFloat) {
        let bounds = CGRect(origin: .zero, size: size)
        guard bounds.width > 2 * hairline, bounds.height > 2 * hairline else { return }
        context.stroke(
            Path(roundedRect: bounds.insetBy(dx: hairline / 2, dy: hairline / 2), cornerRadius: AvaTheme.Trace.frameRadius),
            with: .color(AvaTheme.softHairline), lineWidth: hairline
        )
        let inside = bounds.insetBy(dx: hairline, dy: hairline)
        if isStill { drawLevel(in: context, inside) } else { drawTrace(in: context, inside) }
    }

    private func drawLevel(in context: GraphicsContext, _ inside: CGRect) {
        let rail = CGRect(x: inside.minX + 6, y: inside.midY - 2, width: max(0, inside.width - 12), height: 4)
        guard rail.width > 0 else { return }
        context.fill(Path(roundedRect: rail, cornerRadius: 2), with: .color(AvaTheme.accent.opacity(AvaTheme.Trace.rail)))
        var fill = rail
        fill.size.width *= trace.latest
        guard fill.width >= Self.lowestBar else { return }
        context.fill(Path(roundedRect: fill, cornerRadius: min(2, fill.width / 2)), with: .color(paint(AvaTheme.Trace.railFill)))
    }

    private func drawTrace(in context: GraphicsContext, _ inside: CGRect) {
        let axis = CGRect(x: inside.minX, y: inside.midY - 0.5, width: inside.width, height: 1)
        context.fill(Path(axis), with: .color(isOpaque ? AvaTheme.deep : AvaTheme.accent.opacity(AvaTheme.Trace.axis)))

        let head = inside.maxX - Self.headInset
        guard head > inside.minX else { return }
        let past: GraphicsContext.Shading = isOpaque
            ? .color(AvaTheme.accent)
            : .linearGradient(AvaTheme.Trace.past, startPoint: CGPoint(x: inside.minX, y: 0), endPoint: CGPoint(x: head, y: 0))

        var bars = Path()
        for age in 0..<min(trace.barCount, LevelTrace.capacity(width: inside.width) + Int(lag)) {
            let distance = trace.distance(ofBar: age, lag: lag)
            let x = head - distance
            // Nearer than its own width a bar is still behind the head.
            guard distance >= Self.barWidth, x + Self.barWidth / 2 >= inside.minX,
                  let bar = bar(at: x, height: trace.bar(age), in: inside) else { continue }
            if distance >= LevelTrace.pitch {
                // Into the one path of all bars: a path of its own for each would be made 60 times a second.
                bars.addRoundedRect(in: bar.rect, cornerSize: CGSize(width: bar.radius, height: bar.radius))
            } else {
                var emerging = context
                emerging.opacity = (distance - Self.barWidth) / (LevelTrace.pitch - Self.barWidth)
                emerging.fill(Path(roundedRect: bar.rect, cornerRadius: bar.radius), with: past)
            }
        }
        if !bars.isEmpty { context.fill(bars, with: past) }
        if let bar = bar(at: head, height: trace.envelope(lag: lag), in: inside) {
            context.fill(Path(roundedRect: bar.rect, cornerRadius: bar.radius), with: .color(paint(AvaTheme.Trace.head)))
        }
    }

    /// `nil` when it would be too low to be seen as anything but noise.
    private func bar(at x: CGFloat, height: Double, in inside: CGRect) -> (rect: CGRect, radius: CGFloat)? {
        let height = height * max(0, inside.height)
        guard height >= Self.lowestBar else { return nil }
        return (
            CGRect(x: x - Self.barWidth / 2, y: inside.midY - height / 2, width: Self.barWidth, height: height),
            min(Self.barWidth, height) / 2
        )
    }

    private func paint(_ opacity: Double) -> Color { isOpaque ? AvaTheme.accent : AvaTheme.accent.opacity(opacity) }
}
