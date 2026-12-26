import AVCore
import SwiftUI

/// Playback, pinned under the transcript.
struct PlayerBar: View {
    let player: PlayerModel
    let markers: [TimeInterval]
    /// Where the thumb is while a finger is on it.
    @State private var scrubbing: TimeInterval?
    @State private var steps = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?

    static let skip: TimeInterval = 15

    private var shown: TimeInterval { scrubbing ?? player.position }

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            VStack(spacing: AvaTheme.small) {
                if let problem = player.problem {
                    StatusLine(text: HistoryText.playback(problem), tone: .warning)
                        .font(AvaTheme.metadata)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                scrubber
                controls
            }
            // As wide as the words above.
            .frame(maxWidth: AvaTheme.readingWidth - 2 * AvaTheme.gap)
            .padding(.horizontal, AvaTheme.inset)
            .padding(.vertical, AvaTheme.gap)
        }
        .frame(maxWidth: .infinity)
        .background(AvaTheme.surface)
        .disabled(!player.isReady)
        .sensoryFeedback(.selection, trigger: steps)
        // Every player has this bar. What was playing on goes silent when the lock closes: behind
        // its cover nobody could stop it.
        .onChange(of: settings?.appLock.isLocked) { _, isLocked in
            guard isLocked == true else { return }
            player.endExcerpt()
            player.pause()
        }
    }

    private var scrubber: some View {
        VStack(spacing: 0) {
            Slider(value: Binding { shown } set: { scrubbing = $0 }, in: 0...max(player.duration, 0.1)) {
                Text("Playback position")
            } onEditingChanged: { isEditing in
                if isEditing {
                    scrubbing = player.position
                } else if let target = scrubbing {
                    player.seek(to: target)
                    scrubbing = nil
                }
            }
            .tint(AvaTheme.accent)
            .accessibilityValue("\(DurationText.spoken(shown)) of \(DurationText.spoken(player.duration))")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: player.skip(Self.skip)
                case .decrement: player.skip(-Self.skip)
                @unknown default: break
                }
            }
            HStack {
                DurationText(seconds: shown).accessibilityLabel("Elapsed: \(DurationText.spoken(shown))")
                Spacer()
                Text(verbatim: "−" + formatTranscriptTimestamp(remaining))
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityLabel("Remaining: \(DurationText.spoken(remaining))")
            }
            .font(AvaTheme.playerTime)
            .foregroundStyle(AvaTheme.secondary)
        }
    }

    /// Rounded so that elapsed and remaining always add up to the length shown.
    private var remaining: TimeInterval { max(0, player.duration.rounded(.down) - shown.rounded(.down)) }

    private var controls: some View {
        // Capped: at the largest text sizes the symbols would push each other out.
        HStack(spacing: 0) {
            speed.frame(maxWidth: .infinity, alignment: .leading)
            step("Back 15 seconds", symbol: "gobackward.15", by: -Self.skip, key: .leftArrow)
            Button(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                player.togglePlayback()
            }
            .labelStyle(.iconOnly)
            .contentTransition(.symbolEffect(.replace))
            .buttonStyle(.glass)
            .controlSize(.large)
            .keyboardShortcut(.space, modifiers: [])
            .padding(.horizontal, AvaTheme.gap)
            step("Forward 15 seconds", symbol: "goforward.15", by: Self.skip, key: .rightArrow)
            moments.frame(maxWidth: .infinity, alignment: .trailing)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .foregroundStyle(AvaTheme.ink)
    }

    private func step(_ label: LocalizedStringKey, symbol: String, by seconds: TimeInterval, key: KeyEquivalent) -> some View {
        Button {
            steps += 1
            player.skip(seconds)
        } label: {
            Label(label, systemImage: symbol)
                .labelStyle(.iconOnly).font(.title2)
                .frame(width: AvaTheme.target + 8, height: AvaTheme.target)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: .command)
    }

    private var speed: some View {
        Menu {
            Picker("Playback speed", selection: Binding { player.rate } set: { player.setRate($0) }) {
                ForEach(PlaybackRate.choices, id: \.self) { Text(verbatim: Self.label($0)).tag($0) }
            }
        } label: {
            Text(verbatim: Self.label(player.rate))
                .font(.headline.monospacedDigit())
                .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
                .contentShape(.rect)
        }
        .accessibilityLabel("Playback speed")
        .accessibilityValue(Self.label(player.rate))
    }

    static func label(_ rate: Double) -> String { rate.formatted(.number.precision(.fractionLength(0...2))) + "×" }

    @ViewBuilder private var moments: some View {
        if markers.isEmpty {
            Color.clear.frame(width: AvaTheme.target, height: AvaTheme.target).accessibilityHidden(true)
        } else {
            Menu {
                Section("Marked moments") {
                    ForEach(Array(markers.enumerated()), id: \.offset) { _, position in
                        Button { player.seek(to: position) } label: {
                            Label(formatTranscriptTimestamp(position), systemImage: "flag")
                        }
                        .accessibilityLabel("Jump to \(DurationText.spoken(position))")
                    }
                }
            } label: {
                Label("Marked moments", systemImage: "flag")
                    .labelStyle(.iconOnly).font(.title3)
                    .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
                    .contentShape(.rect)
            }
        }
    }
}
