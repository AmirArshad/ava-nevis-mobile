import AVCore
import SwiftUI

/// The transcript as a reading column with gaps and marked moments in place.
/// While it plays, the current line is kept in view until the user scrolls;
/// then the reader leaves the page alone until asked to follow again.
struct TranscriptReader<Header: View, Footer: View>: View {
    let timeline: ReadingTimeline
    let player: PlayerModel
    /// From a search hit. Another hit in the same recording changes it.
    let openAt: TimeInterval?
    /// `false` where the player is at that place already.
    var seeksOnOpening: Bool
    /// Of a speaker who can be named, by `ReadingTimeline.voices`.
    var rename: (String) -> (() -> Void)?
    /// Changes when something above the lines comes or goes by itself.
    var news: AnyHashable?
    @State var place: ReadingPlace
    let header: Header
    let footer: Footer

    init(
        timeline: ReadingTimeline,
        player: PlayerModel,
        openAt: TimeInterval?,
        seeksOnOpening: Bool = true,
        rename: @escaping (String) -> (() -> Void)? = { _ in nil },
        news: AnyHashable? = nil,
        place: ReadingPlace = ReadingPlace(),
        @ViewBuilder header: () -> Header,
        @ViewBuilder footer: () -> Footer
    ) {
        self.timeline = timeline
        self.player = player
        self.openAt = openAt
        self.seeksOnOpening = seeksOnOpening
        self.rename = rename
        self.news = news
        _place = State(initialValue: place)
        self.header = header()
        self.footer = footer()
    }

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
                                               speakerColor: timeline.color(of: timeline.voices[index]),
                                               isUncertain: segment.speaker == nil && !timeline.speakers.isEmpty,
                                               rename: timeline.voices[index].flatMap(rename)) { jump(to: segment.start) }
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { place.frames[index] = $0 }
                                    .onDisappear { place.frames[index] = nil }
                            case .gap(_, let gap): GapMarker(gap: gap)
                            case .marker(_, let position): MomentMarker(position: position) { jump(to: position) }
                            }
                        }
                    }
                    footer
                }
                .frame(maxWidth: AvaTheme.readingWidth)
                .padding(.horizontal, AvaTheme.gap)
                .padding(.bottom, AvaTheme.section + (player.isPlaying && !isFollowing && player.cursor != nil ? AvaTheme.target + AvaTheme.inset : 0))
                .frame(maxWidth: .infinity)
            }
            // Between the bar and a line brought to the top.
            .contentMargins(.top, typeSize.isAccessibilitySize ? AvaTheme.gap : 0, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase in
                place.phaseChanged(to: phase)
                if phase == .tracking || phase == .interacting { isFollowing = false }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { place.height = $0 }
            .onAppear { open(on: page) }
            // A hit that was not reached yet is opened again on the return.
            .onDisappear {
                if place.isOpening { hasOpened = false }
                place.cancel()
                place.phaseChanged(to: .idle)
            }
            .onChange(of: player.cursor?.index) { _, index in
                // Only the numbers of the lines have changed, and not what is playing.
                if isFollowing, player.isPlaying, !place.isKept { show(index, on: page) }
            }
            .onChange(of: player.isPlaying) { _, isPlaying in
                guard isPlaying else { return }
                isFollowing = true
                // Starting at the top leaves the name and facts in view.
                if player.position > 0 { show(player.cursor?.index, on: page) }
            }
            .onChange(of: timeline.versioned) { old, new in keepPlace(from: old.timeline, to: new.timeline, on: page) }
            .onChange(of: news) { keepPlace(from: timeline, to: timeline, on: page) }
            .onChange(of: timeline.version, initial: true) { open(on: page) }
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
        place.cancel()
        withAnimation(reduceMotion ? nil : .smooth) {
            page.scrollTo(ReadingTimeline.Entry.lineID(index), anchor: lineAnchor)
        }
    }

    /// Once for each hit: goes to the line a search found and puts the player there.
    private func open(on page: ScrollViewProxy) {
        guard !hasOpened, let openAt, let index = timeline.lineIndex(startingNear: openAt) else { return }
        hasOpened = true
        if seeksOnOpening { player.seek(to: openAt) }
        scroll(toOpen: index, on: page)
    }

    private func scroll(toOpen index: Int, on page: ScrollViewProxy) {
        place.open { page.scrollTo(ReadingTimeline.Entry.lineID(index), anchor: lineAnchor) }
    }

    /// Speakers are found while the person reads. The passage at the top of the page stays
    /// where it is, also when its line is now two and when the header has grown.
    private func keepPlace(from old: ReadingTimeline, to new: ReadingTimeline, on page: ScrollViewProxy) {
        // A hit that is still being opened wins, at its place in the new lines.
        if place.isOpening {
            if let openAt, let index = new.lineIndex(startingNear: openAt) { scroll(toOpen: index, on: page) }
            return
        }
        guard !place.isKept, let (index, frame) = place.top, old.lines.indices.contains(index),
              let line = new.lineIndex(startingNear: old.lines[index].start) else { return }
        let room = place.height - frame.height
        let anchor = UnitPoint(x: 0.5, y: room == 0 ? 0 : frame.minY / room)
        place.keep { page.scrollTo(ReadingTimeline.Entry.lineID(line), anchor: anchor) }
    }
}

extension TranscriptReader where Footer == EmptyView {
    init(
        timeline: ReadingTimeline,
        player: PlayerModel,
        openAt: TimeInterval?,
        seeksOnOpening: Bool = true,
        rename: @escaping (String) -> (() -> Void)? = { _ in nil },
        news: AnyHashable? = nil,
        place: ReadingPlace = ReadingPlace(),
        @ViewBuilder header: () -> Header
    ) {
        self.init(
            timeline: timeline,
            player: player,
            openAt: openAt,
            seeksOnOpening: seeksOnOpening,
            rename: rename,
            news: news,
            place: place,
            header: header,
            footer: { EmptyView() }
        )
    }
}

/// Where the lines on screen are, and the scroll that is on its way. Not observed: it
/// changes with every step of a scroll.
@MainActor
final class ReadingPlace {
    var frames: [Int: CGRect] = [:]
    var height: CGFloat = 0
    private enum Move { case opening, keeping }
    private var move: Move?
    private var task: Task<Void, Never>?

    /// A search hit is about to be scrolled to.
    var isOpening: Bool { move == .opening }
    /// The passage is being held where it is; playback does not move the page meanwhile.
    var isKept: Bool { move == .keeping }

    /// The person moves the page, also while it runs on after the finger has left.
    private var isMovedByHand = false

    /// A touch ends whatever scroll is on its way: the page is the person's now.
    func phaseChanged(to phase: ScrollPhase) {
        // A drag can end without running on, and is then idle at once.
        isMovedByHand = phase == .tracking || phase == .interacting || phase == .decelerating
        if phase == .tracking || phase == .interacting { cancel() }
    }

    /// Takes the place of whatever scroll is on its way.
    func open(_ scroll: @escaping @MainActor () -> Void) {
        // The lazy column has to exist before it can be scrolled.
        start(.opening, after: [50], scroll)
    }

    /// Nothing while another scroll is on its way, or while the person moves the page: it would
    /// be pulled from under the finger, and the passage to keep is no longer the one from before.
    func keep(_ scroll: @escaping @MainActor () -> Void) {
        // Once the new lines are there, and again when they have their heights.
        if move == nil, !isMovedByHand { start(.keeping, after: [0, 60, 120], scroll) }
    }

    func cancel() {
        task?.cancel()
        task = nil
        move = nil
    }

    private func start(_ move: Move, after waits: [Int], _ scroll: @escaping @MainActor () -> Void) {
        cancel()
        self.move = move
        task = Task {
            for wait in waits {
                try? await Task.sleep(for: .milliseconds(wait))
                // Cancelled: whoever did that says what goes on now.
                guard !Task.isCancelled else { return }
                scroll()
            }
            self.move = nil
        }
    }

    /// The line at the top edge. `nil` while the header is in view: there, what is new is
    /// meant to be seen.
    var top: (Int, CGRect)? {
        frames.filter { $0.value.minY <= 0 && $0.value.maxY > 0 }.min { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
}

extension ReadingTimeline {
    /// By the order they first speak. The name is always shown beside the colour.
    func color(of voice: String?) -> Color {
        guard let voice, let place = speakers.firstIndex(of: voice) else { return AvaTheme.speakers[0] }
        return AvaTheme.speakers[place % AvaTheme.speakers.count]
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
