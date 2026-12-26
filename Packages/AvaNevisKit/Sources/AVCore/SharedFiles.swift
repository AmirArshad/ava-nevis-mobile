import Foundation

// Files that another app shared with AvaNevis and that wait to be imported.
//
// They lie in a folder of their own: never in `captures`, whose contents are offered for
// recovery, and never in `importStaging`, which is emptied at launch. Each is a copy of
// AvaNevis's own. The file it was made from belongs to another app and is only read.
//
// Only two things take a waiting file away: its recording is in the library, or the person
// removes it. A refusal, a cancel, another file and a restart leave it where it is.

/// A whole copy that waits. One that is still being made, or was cut off, is not one.
public struct SharedFile: Identifiable, Hashable, Sendable {
    /// The import that is made of this file gets the same ID. So a file whose recording was
    /// saved just before the app stopped is recognised and not imported twice.
    public var id: ImportID
    /// The copy, under the name the file had, made safe to use as a file name.
    public var file: URL
    /// What the copy takes on this device.
    public var byteCount: Int64
    public var receivedAt: Date
    /// The app has not shown it yet.
    public var isNew: Bool

    public init(id: ImportID, file: URL, byteCount: Int64, receivedAt: Date, isNew: Bool) {
        self.id = id
        self.file = file
        self.byteCount = byteCount
        self.receivedAt = receivedAt
        self.isNew = isNew
    }

    /// The title a recording made of it gets, as for a picked file.
    public var title: String { file.deletingPathExtension().lastPathComponent }
}

/// The waiting files as the app sees them.
public protocol SharedFileShelf: Sendable {
    /// Every waiting file, the latest first. Throws when the folder cannot be read now, which
    /// never means that nothing waits.
    func files() async throws -> [SharedFile]

    /// A value whenever something may have changed, also when another process put a file there
    /// while the app is open. A new stream for each caller, without a first value.
    func changes() async -> AsyncStream<Void>

    /// The app has shown these. Kept across launches.
    func markShown(_ ids: Set<ImportID>) async

    /// Removes the waiting copy, forced to disk, and nothing else. Does nothing when it is gone.
    /// Throws when it is still there afterwards.
    func remove(_ id: ImportID) async throws

    /// Removes the remains of copies that were never finished, but not one that is still being
    /// made. Called at launch.
    func removeUnfinished() async
}
