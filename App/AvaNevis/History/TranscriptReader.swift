import AVCore
import SwiftUI

/// The transcript as a reading column with gaps and marked moments in place.
/// While it plays, the current line is kept in view until the user scrolls;
/// then the reader leaves the page alone until asked to follow again.
struct TranscriptReader<Header: View>: View {
    let timeline: ReadingTimeline
    let player: PlayerModel
    /// From a search hit. Another hit in the same recording changes it.
    let openAt: TimeInterval?
    /// `false` where the player is at that place already.
    var seeksOnOpening = true
    @ViewBuilder let header: Header

    @State private var isFollowing = true
    @State private var hasOpened = false
    @State private var jumps = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Where a line is brought to. At the largest sizes a line can be taller than the page,
    /// and only its top keeps its timestamp in view.
    private var lineAnchor: UnitPoint {
        typeSize.isAccessibilitySize ? .top : UnitPoint(x: 0.5, y: 0.3)
    }

    var body: some View {
        ScrollViewReader { page in
            ScrollView {
                VStack(alignment: .leading, spacing: AvaTheme.inset) {
                    // Outside the lazy column, so that it exists while scrolled away.
                    header
                    // Each line brings its own room, for its background while it plays.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(timeline.entries) { entry in
                            switch entry {
                            case .line(let index, let segment, let isRightToLeft):
                                TranscriptLine(segment: segment, isRightToLeft: isRightToLeft,
                                               state: LineCursor.state(ofLine: index, at: player.cursor),
                                               speakerColor: color(of: segment.speaker)) { jump(to: segment.start) }
                            case .gap(_, let gap): GapMarker(gap: gap)
                            case .marker(_, let position): MomentMarker(position: position) { jump(to: position) }
                            }
                        }
                    }
                }
                .frame(maxWidth: AvaTheme.readingWidth)
                .padding(.horizontal, AvaTheme.gap)
                .padding(.bottom, AvaTheme.section)
                .frame(maxWidth: .infinity)
            }
            // Between the bar and a line brought to the top.
            .contentMargins(.top, typeSize.isAccessibilitySize ? AvaTheme.gap : 0, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting { isFollowing = false }
            }
            .onChange(of: player.cursor?.index) { _, index in
                if isFollowing, player.isPlaying { show(index, on: page) }
            }
            .onChange(of: player.isPlaying) { _, isPlaying in
                guard isPlaying else { return }
                isFollowing = true
                // Starting at the top leaves the name and facts in view.
                if player.position > 0 { show(player.cursor?.index, on: page) }
            }
            .onChange(of: timeline, initial: true) { open(on: page) }
            .onChange(of: openAt) {
                hasOpened = false
                open(on: page)
            }
            .overlay(alignment: .bottom) {
                if player.isPlaying, !isFollowing, player.cursor != nil {
                    Button("Follow playback", systemImage: "arrow.down.to.line") {
                        isFollowing = true
                        show(player.cursor?.index, on: page)
                    }
                    .buttonStyle(.glass).controlSize(.large).padding(.bottom, AvaTheme.gap)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: jumps)
    }

    private func jump(to position: TimeInterval) {
        jumps += 1
        isFollowing = true
        player.seek(to: position)
    }

    private func show(_ index: Int?, on page: ScrollViewProxy) {
        guard let index else { return }
        withAnimation(reduceMotion ? nil : .smooth) {
            page.scrollTo(ReadingTimeline.Entry.lineID(index), anchor: lineAnchor)
        }
    }

    /// Once for each hit: goes to the line a search found and puts the player there.
    private func open(on page: ScrollViewProxy) {
        guard !hasOpened, let openAt, let index = timeline.lineIndex(startingNear: openAt) else { return }
        hasOpened = true
        if seeksOnOpening { player.seek(to: openAt) }
        Task {
            // The lazy column has to exist before it can be scrolled.
            try? await Task.sleep(for: .milliseconds(50))
            page.scrollTo(ReadingTimeline.Entry.lineID(index), anchor: lineAnchor)
        }
    }

    /// Speakers in the order they first speak. Names are always shown beside the colour.
    private func color(of speaker: String?) -> Color {
        let colors = [AvaTheme.companion, AvaTheme.success, AvaTheme.strong]
        guard let speaker, let place = timeline.speakers.firstIndex(of: speaker) else { return colors[0] }
        return colors[place % colors.count]
    }
}

/// "Mark this moment", where it was pressed.
struct MomentMarker: View {
    let position: TimeInterval
    let seek: () -> Void

    var body: some View {
        Button(action: seek) {
            Label { Text("Marked moment · \(formatTranscriptTimestamp(position))") } icon: { Image(systemName: "flag.fill") }
                .font(AvaTheme.metadata)
                .foregroundStyle(AvaTheme.secondary)
                .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .labelStyle(RowLabelStyle())
        .padding(.horizontal, AvaTheme.gap)
        .accessibilityLabel("Jump to marked moment at \(DurationText.spoken(position))")
    }
}
