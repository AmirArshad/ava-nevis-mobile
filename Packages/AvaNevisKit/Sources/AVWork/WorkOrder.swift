import AVCore
import Foundation

/// Where a job stands: by position, then by kind, then by when it was asked for.
///
/// Each command changes the place of one job only, so it is one file on disk and is either
/// done or not done.
public struct WorkPlace: Hashable, Comparable, Sendable {
    public var position: Int
    public var kind: WorkKind
    public var asked: Date

    public init(position: Int, kind: WorkKind, asked: Date) {
        self.position = position
        self.kind = kind
        self.asked = asked
    }

    public static func < (a: WorkPlace, b: WorkPlace) -> Bool {
        (a.position, a.kind.rawValue, a.asked) < (b.position, b.kind.rawValue, b.asked)
    }

    /// The position of a job that joins at the end.
    public static func end(of places: some Sequence<WorkPlace>) -> Int {
        (places.map(\.position).max() ?? -1) + 1
    }

    /// The position of a job that is to run before all others.
    public static func front(of places: some Sequence<WorkPlace>) -> Int {
        (places.map(\.position).min() ?? 1) - 1
    }
}
