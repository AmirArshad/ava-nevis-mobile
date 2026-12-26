#if DEBUG
import AVCore
import Foundation

/// Waiting files that exist only in memory. For the debug host and the tests.
actor ScriptedShelf: SharedFileShelf {
    struct Unreadable: Error {}

    private var waiting: [SharedFile]
    private var isReadable: Bool
    private var canRemove: Bool
    private let broadcaster = Broadcaster<Void>()

    private(set) var shown: Set<ImportID> = []
    private(set) var removed: [ImportID] = []
    private(set) var timesTidied = 0

    init(_ waiting: [SharedFile] = [], isReadable: Bool = true, canRemove: Bool = true) {
        self.waiting = waiting
        self.isReadable = isReadable
        self.canRemove = canRemove
    }

    static func sample(
        _ name: String = "Planning call.mov", id: String = "11111111-1111-1111-1111-111111111111", byteCount: Int64 = 412_000_000,
        receivedAt: Date = Date(timeIntervalSince1970: 1_798_300_000), isNew: Bool = true
    ) -> SharedFile {
        SharedFile(
            id: ImportID(rawValue: id), file: URL(filePath: "/dev/null/shared/\(id)/\(name)"), byteCount: byteCount,
            receivedAt: receivedAt, isNew: isNew
        )
    }

    /// Another app shares a file.
    func arrive(_ file: SharedFile) {
        waiting.append(file)
        broadcaster.send(())
    }

    func set(isReadable: Bool? = nil, canRemove: Bool? = nil) {
        if let isReadable { self.isReadable = isReadable }
        if let canRemove { self.canRemove = canRemove }
        broadcaster.send(())
    }

    func files() throws -> [SharedFile] {
        guard isReadable else { throw Unreadable() }
        return waiting.sorted { $0.receivedAt > $1.receivedAt }
    }

    func changes() -> AsyncStream<Void> { broadcaster.stream() }

    func markShown(_ ids: Set<ImportID>) {
        shown.formUnion(ids)
        for index in waiting.indices where ids.contains(waiting[index].id) { waiting[index].isNew = false }
    }

    func remove(_ id: ImportID) throws {
        guard canRemove else { throw Unreadable() }
        waiting.removeAll { $0.id == id }
        removed.append(id)
        broadcaster.send(())
    }

    func removeUnfinished() { timesTidied += 1 }
}
#endif
