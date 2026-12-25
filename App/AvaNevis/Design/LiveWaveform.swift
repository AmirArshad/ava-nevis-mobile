import AVCore
import SwiftUI

/// Reset for each session. Only append levels of the recorder, never from a timer.
struct WaveformBuffer {
    private var levels = Array(repeating: Float.zero, count: 100)
    private var next = 0

    mutating func append(_ level: AudioLevel) {
        levels[next] = level.peak.isFinite ? min(1, max(0, level.peak)) : 0
        next = (next + 1) % levels.count
    }

    var count: Int { levels.count }
    subscript(age: Int) -> Float {
        levels[(next + count - 1 - age) % count]
    }
}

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
            case .noAudio: "mic.slash.fill"
            default: nil
            }
        }
    }

    let buffer: WaveformBuffer
    let state: State
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        Canvas { context, size in
            let mid = size.height / 2
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: mid))
            axis.addLine(to: CGPoint(x: size.width, y: mid))
            context.stroke(axis, with: .color(state == .live ? AvaTheme.deep : color),
                           style: StrokeStyle(lineWidth: 1, dash: state == .interrupted ? [6, 5] : []))
            guard state == .live, size.width > 0 else { return }
            // With Reduce Motion show a stationary vertical level meter.
            let count = reduceMotion ? 1 : max(1, min(buffer.count, Int(size.width / 4)))
            let step = size.width / CGFloat(count)
            var bars = Path()
            for age in 0..<count where buffer[age] > 0 {
                let height = CGFloat(buffer[age]).squareRoot() * mid * 0.95
                let x = size.width - (CGFloat(age) + 0.5) * step
                bars.move(to: CGPoint(x: x, y: mid - height))
                bars.addLine(to: CGPoint(x: x, y: mid + height))
            }
            context.stroke(bars, with: .color(AvaTheme.accent),
                           style: StrokeStyle(lineWidth: min(6, step * 0.62), lineCap: .round))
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
}
