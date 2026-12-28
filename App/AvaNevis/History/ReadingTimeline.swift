import AVCore
import Foundation

/// The line at a playback position.
struct LineCursor: Hashable, Sendable {
    /// The last line that has started.
    var index: Int
    /// False in the silence after the line.
    var isInside: Bool

    /// `segments` in time order. `nil` before the first line.
    init?(at position: TimeInterval, in segments: [TranscriptSegment]) {
        var low = 0
        var high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if segments[middle].start <= position { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        index = low - 1
        isInside = position < segments[index].end
    }

    static func state(ofLine index: Int, at cursor: LineCursor?) -> TimestampChip.State {
        guard let cursor, index <= cursor.index else { return .upcoming }
        return index == cursor.index && cursor.isInside ? .active : .played
    }
}

/// What the reader shows from top to bottom: lines, with gaps and marked
/// moments where they happened.
struct ReadingTimeline: Hashable, Sendable {
    enum Entry: Hashable, Identifiable, Sendable {
        /// With the direction of its text, `nil` where it has none.
        case line(Int, TranscriptSegment, isRightToLeft: Bool?)
        case gap(Int, CaptureGap)
        case marker(Int, TimeInterval)

        var id: String {
            switch self {
            case .line(let index, _, _): Self.lineID(index)
            case .gap(let index, _): "gap-\(index)"
            case .marker(let index, _): "marker-\(index)"
            }
        }

        static func lineID(_ index: Int) -> String { "line-\(index)" }

        fileprivate var position: TimeInterval {
            switch self {
            case .line(_, let segment, _): segment.start
            case .gap(_, let gap): gap.position
            case .marker(_, let position): position
            }
        }
    }

    let lines: [TranscriptSegment]
    let markers: [TimeInterval]
    let entries: [Entry]
    /// Who speaks each line: the label in the file, which tells two people with the same
    /// name apart, or the name where the labels are not known.
    let voices: [String?]
    /// The same, each once, in the order they first speak.
    let speakers: [String]

    /// - Parameter labels: of the segments, in their order. Ignored when they are of another transcript.
    init(segments: [TranscriptSegment], gaps: [CaptureGap], markers: [TimeInterval], labels: [String?] = []) {
        let inOrder = segments.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
        lines = inOrder.map(\.element)
        voices = inOrder.map { labels.count == segments.count ? labels[$0.offset] : $0.element.speaker }
        var heard = Set<String>()
        speakers = voices.compactMap(\.self).filter { heard.insert($0).inserted }
        self.markers = markers.sorted()
        // At the same position a gap comes first, then a mark, then what was said after it.
        let ranked = gaps.sorted { $0.position < $1.position }.enumerated().map { (0, Entry.gap($0.offset, $0.element)) }
            + self.markers.enumerated().map { (1, Entry.marker($0.offset, $0.element)) }
            + lines.enumerated().map { (2, Entry.line($0.offset, $0.element, isRightToLeft: $0.element.text.isRightToLeft)) }
        entries = ranked.enumerated()
            .sorted { ($0.element.1.position, $0.element.0, $0.offset) < ($1.element.1.position, $1.element.0, $1.offset) }
            .map(\.element.1)
    }

    /// Made off the main actor, for hours of text.
    @concurrent static func made(segments: [TranscriptSegment], gaps: [CaptureGap], markers: [TimeInterval]) async -> ReadingTimeline {
        ReadingTimeline(segments: segments, gaps: gaps, markers: markers)
    }

    /// The line a search hit at `position` points to.
    func lineIndex(startingNear position: TimeInterval) -> Int? {
        LineCursor(at: position + 0.001, in: lines)?.index
    }
}
