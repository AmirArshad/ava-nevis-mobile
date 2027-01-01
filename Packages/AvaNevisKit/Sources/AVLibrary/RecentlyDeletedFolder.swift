import AVCore
import Foundation

/// One deleted recording: a folder of its own in `AppDirectories.recentlyDeleted`,
/// named by `token`. It holds the recording's files under their names and this record,
/// `.entry.json`:
///
/// | Key | Content |
/// |---|---|
/// | `schemaVersion` | 1 |
/// | `deletedAt` | when the user deleted it, UTC |
/// | `countedFrom` | see `RecentlyDeletedClock`; usually missing |
/// | `earlierSince` | see `RecentlyDeletedClock`; usually missing |
/// | `clockWasBehind` | see `RecentlyDeletedClock`; usually missing |
/// | `dueSince` | the first check that found it past its time; usually missing |
/// | `files` | list of `{name, size}` |
/// | `sharedFiles` | list of `{name, size}`: files that stayed too, because another recording uses them; the entry has a copy of each. An older entry has only names here, and no copies |
/// | `row` | its row of `meetings.json`, unchanged, also the fields this app does not know |
/// | `restore` | `{row, files: [{name, newName}], shared: [name]}` while a restore is under way. `shared`: a listed recording has the same file in place, so that this one goes at the end |
struct DeletedEntry: Hashable {
    struct File: Hashable {
        var name: String
        var size: Int64
    }

    struct Plan: Hashable {
        struct Move: Hashable {
            var name: String
            var newName: String
        }

        /// The row as the list gets it.
        var row: JSONObject
        var files: [Move]
        /// Files that are in place already. The restored recording shares them.
        var shared: [String] = []
        var id: String { RecordMapping.id(row) }
    }

    /// No file of a recording begins with a dot, so nothing can have the same name.
    static let recordName = ".entry.json"
    static let removingPrefix = ".removing-"

    var token: String
    var clock: RecentlyDeletedClock
    var row: JSONObject
    var files: [File]
    /// The size is below zero when it is not known.
    var sharedFiles: [File]
    var plan: Plan?

    /// Where the files go when nothing is in the way.
    var ownPlaces: [Plan.Move] { files.map { .init(name: $0.name, newName: $0.name) } }
    var sharedPlaces: [Plan.Move] { sharedFiles.map { .init(name: $0.name, newName: $0.name) } }

    func serialized(_ naming: DesktopNaming) -> Data {
        var object = JSONObject([
            ("schemaVersion", .int(1)),
            ("deletedAt", .string(naming.isoUTC(clock.deletedAt))),
        ])
        if let date = clock.countedFrom { object["countedFrom"] = .string(naming.isoUTC(date)) }
        if let date = clock.earlierSince { object["earlierSince"] = .string(naming.isoUTC(date)) }
        if clock.wasBehind { object["clockWasBehind"] = .bool(true) }
        if let date = clock.dueSince { object["dueSince"] = .string(naming.isoUTC(date)) }
        func list(_ files: [File]) -> JSONValue {
            .array(files.map { $0.size < 0 ? .string($0.name) : .object(JSONObject([("name", .string($0.name)), ("size", .int(Int($0.size)))])) })
        }
        object["files"] = list(files)
        object["sharedFiles"] = list(sharedFiles)
        object["row"] = .object(row)
        if let plan {
            object["restore"] = .object(JSONObject([
                ("row", .object(plan.row)),
                ("files", .array(plan.files.map {
                    .object(JSONObject([("name", .string($0.name)), ("newName", .string($0.newName))]))
                })),
                ("shared", .array(plan.shared.map(JSONValue.string))),
            ]))
        }
        return JSONValue.object(object).serialized()
    }

    /// `nil` for anything that is not wholly understood.
    init?(token: String, data: Data, naming: DesktopNaming) {
        /// A name must not lead out of the folder.
        func name(_ value: JSONValue?) -> String? {
            value?.stringValue.flatMap { !$0.hasPrefix(".") && DesktopNaming.fileName(inPath: $0) == $0 ? $0 : nil }
        }
        func date(_ value: JSONValue?) -> Date? { value?.stringValue.flatMap(naming.parse) }
        guard let object = (try? JSONValue.parse(data))?.value.objectValue, object["schemaVersion"]?.intValue == 1,
              let deletedAt = date(object["deletedAt"]), let row = object["row"]?.objectValue, !RecordMapping.id(row).isEmpty,
              let items = object["files"]?.arrayValue
        else { return nil }
        self.token = token
        self.row = row
        clock = RecentlyDeletedClock(
            deletedAt: deletedAt, wasBehind: object["clockWasBehind"]?.boolValue == true,
            countedFrom: date(object["countedFrom"]), earlierSince: date(object["earlierSince"]), dueSince: date(object["dueSince"])
        )
        sharedFiles = []
        for item in object["sharedFiles"]?.arrayValue ?? [] {
            guard let name = name(item.stringValue.map(JSONValue.string) ?? item.objectValue?["name"]) else { return nil }
            sharedFiles.append(File(name: name, size: item.objectValue?["size"]?.intValue.map(Int64.init) ?? -1))
        }
        files = []
        for item in items {
            guard let name = name(item.objectValue?["name"]), let size = item.objectValue?["size"]?.intValue else { return nil }
            files.append(File(name: name, size: Int64(size)))
        }
        guard let restore = object["restore"] else { return }
        guard let planned = restore.objectValue?["row"]?.objectValue, !RecordMapping.id(planned).isEmpty,
              let moves = restore.objectValue?["files"]?.arrayValue
        else { return nil }
        var plan = Plan(row: planned, files: [])
        for move in moves {
            guard let old = name(move.objectValue?["name"]), let new = name(move.objectValue?["newName"]) else { return nil }
            plan.files.append(.init(name: old, newName: new))
        }
        for item in restore.objectValue?["shared"]?.arrayValue ?? [] {
            guard let name = name(item) else { return nil }
            plan.shared.append(name)
        }
        self.plan = plan
    }

    init(token: String, clock: RecentlyDeletedClock, row: JSONObject, files: [File], sharedFiles: [File]) {
        self.token = token
        self.row = row
        self.files = files
        self.sharedFiles = sharedFiles
        self.clock = clock
    }
}

/// A time that only goes up. A clock that is earlier for a moment does not lower it. One
/// that stays earlier for `RecentlyDeleted.graceTime` does: then the high time was wrong.
struct TimeMark: Hashable, Codable {
    var value: Date
    /// The first look that was before `value`, with no look at or after `value` since.
    var earlierSince: Date?

    /// Stored dates are rounded to microseconds, so a moment ago can seem to be ahead.
    static func isAhead(_ date: Date, of now: Date) -> Bool { date.timeIntervalSince(now) > 1 }

    mutating func look(_ now: Date) {
        guard Self.isAhead(value, of: now) else {
            earlierSince = nil
            return
        }
        guard let since = earlierSince, !Self.isAhead(since, of: now) else {
            earlierSince = now
            return
        }
        if now.timeIntervalSince(since) >= RecentlyDeleted.graceTime { self = TimeMark(value: now) }
    }
}

/// When an entry is removed for good. The device's clock can be wrong, now or when the
/// user deleted, and nothing here can ask for the right time. In between, a look with the
/// right time makes good what a wrong one did.
///
/// - The time runs from `deletedAt`. A clock set back only makes that later.
/// - When `deletedAt` is ahead of the clock, one of the two is wrong. The time then runs
///   from the look that saw it first, so the entry does not live for ever. `deletedAt`
///   is kept: when it was only the clock that stood too early for a while, `deletedAt`
///   counts again. Writing the early date over it would remove the entry soon after.
/// - That first look, `countedFrom`, is not lowered by a clock that is earlier for a
///   moment: see `TimeMark`.
/// - `wasBehind`: at the delete the clock stood before a time the library had seen. Then
///   `deletedAt` is that time, and the real one is later. The first look that is not
///   before it takes its place.
/// - The first check that finds an entry past its time only writes that down. A later
///   one removes it, at least `RecentlyDeleted.graceTime` after that and only when no look
///   in between, also of the list, found it not past its time.
///
/// The limit: without a trusted time a clock left wrong for more than a day, with no look
/// at the right time, cannot be told from real time. Nor can two different wrong clocks
/// with no look at the right time between them: deleted with the clock ahead, and the next
/// look with the clock much too early. The time then runs from that early look, and at the
/// right time the entry is past it: the second check, a day after the first, removes it.
struct RecentlyDeletedClock: Hashable {
    enum Verdict { case keep, remove }

    var deletedAt: Date
    var wasBehind = false
    var countedFrom: Date?
    var earlierSince: Date?
    var dueSince: Date?

    /// The date the time runs from.
    var start: Date { countedFrom ?? deletedAt }

    func isPastItsTime(_ now: Date) -> Bool { now.timeIntervalSince(start) >= RecentlyDeleted.keepingTime }

    /// One look at the entry. To be called before anything is asked about the time.
    mutating func settle(_ now: Date) {
        if TimeMark.isAhead(deletedAt, of: now) {
            var mark = TimeMark(value: countedFrom ?? now, earlierSince: earlierSince)
            mark.look(now)
            (countedFrom, earlierSince) = (mark.value, mark.earlierSince)
        } else {
            if wasBehind { (deletedAt, wasBehind) = (now, false) }
            (countedFrom, earlierSince) = (nil, nil)
        }
        if !isPastItsTime(now) { dueSince = nil }
    }

    /// One check of the purge.
    mutating func check(_ now: Date) -> Verdict {
        settle(now)
        guard isPastItsTime(now) else { return .keep }
        guard let seen = dueSince else {
            dueSince = now
            return .keep
        }
        if TimeMark.isAhead(seen, of: now) {
            dueSince = nil
            return .keep
        }
        return now.timeIntervalSince(seen) >= RecentlyDeleted.graceTime ? .remove : .keep
    }
}

/// Recently Deleted. `meetings.json` decides here too: a recording it lists is not
/// deleted, whatever is in this folder, and its one atomic write is the step that makes
/// a move or a restore real. The list never decides that anything is removed for good.
/// Only the user and the time do.
///
/// A file is renamed from one folder to the other and so is always in exactly one of
/// them. That is how an interrupted move is told from another recording that has taken
/// the same name. Only a file that another recording uses too is copied: it is needed in
/// both places.
extension FileRecordingLibrary {
    private var deletedFolder: LibraryFolder { LibraryFolder(url: directories.recentlyDeleted, hooks: folder.hooks) }

    private func entryFolder(_ token: String) -> LibraryFolder {
        LibraryFolder(url: directories.recentlyDeleted.appendingPathComponent(token, isDirectory: true), hooks: folder.hooks)
    }

    // MARK: Reading

    /// The names in the folder. None when there is no such folder yet.
    private func deletedNames() throws -> [String] {
        var info = stat()
        if lstat(directories.recentlyDeleted.path, &info) != 0, errno == ENOENT { return [] }
        return try deletedFolder.names()
    }

    /// Throws when it cannot be told. Only "not found" means that there is none.
    private static func isFolder(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info.st_mode & S_IFMT == S_IFDIR }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }

    private func entryTokens() throws -> [String] {
        try deletedNames().filter { try !$0.hasPrefix(".") && Self.isFolder(entryFolder($0).url) }
    }

    /// Every entry whose record can be read, as it is on disk. Changes nothing.
    func storedEntries() -> [DeletedEntry] {
        ((try? entryTokens()) ?? []).compactMap { token in
            (try? entryFolder(token).contents(DeletedEntry.recordName)).flatMap { DeletedEntry(token: token, data: $0, naming: naming) }
        }
    }

    /// Whether the audio in the entry is what was noted. Without a digest the ID decides.
    func holds(_ sha256: String?, _ entry: DeletedEntry) -> Bool {
        guard let sha256 else { return true }
        guard let audio = RecordMapping.fileName(entry.row, "audioPath") else { return false }
        return (try? DurableFile.sha256(of: entryFolder(entry.token)[audio])) == sha256
    }

    private func write(_ entry: DeletedEntry) throws {
        try entryFolder(entry.token).write(entry.serialized(naming), to: DeletedEntry.recordName)
    }

    // MARK: The note about files on their way
    //
    // `.recently-deleted-<token>.json` in the recordings folder, a list of file names. It is
    // there while files of an entry move in or out. When the entry then cannot be read, it
    // still tells which files of the recordings folder belong to it, so that the scan leaves
    // those alone and goes on importing all others.

    private static let moveNotePrefix = ".recently-deleted-"
    private static func moveNote(_ token: String) -> String { "\(moveNotePrefix)\(token).json" }

    private func writeMoveNote(_ token: String, _ names: [String]) throws {
        try folder.write(JSONValue.array(names.map(JSONValue.string)).serialized(), to: Self.moveNote(token))
    }

    /// `nil` when there is a note and it cannot be read now. One that is damaged as well
    /// says nothing, now or later.
    private func namesOnTheirWay(_ token: String) -> [String]? {
        do throws(POSIXError) {
            let data = try folder.contents(Self.moveNote(token))
            return (try? JSONValue.parse(data))?.value.arrayValue?.compactMap(\.stringValue) ?? []
        } catch {
            return error.code == .ENOENT ? [] : nil
        }
    }

    // MARK: Settling

    private struct Settled {
        /// Wholly in Recently Deleted.
        var deleted: [DeletedEntry] = []
        /// A move or restore was cut off, and it could not be finished or undone now.
        var stuck: [DeletedEntry] = []
        /// The recording is listed and has back what it could get. The rest stays here,
        /// because other files have the names.
        var conflicting: [DeletedEntry] = []
        /// Their record cannot be read or understood. They are kept.
        var unreadable: [String] = []
        /// Files of the recordings folder that can belong to an unreadable entry.
        var held: Set<String> = []
        /// Which files those are cannot be known just now.
        var isUnsure = false
        var restoredFiles: [String] = []
        var problems: [String] = []
        /// Those of `problems` that are about `unreadable`.
        var unreadableProblems: Set<String> = []
    }

    /// Some files could not go back, because others have their names.
    private struct NamesTaken: LocalizedError {
        var names: [String]
        var errorDescription: String? { "Other files have these names: \(names.joined(separator: ", "))." }
    }

    /// Brings every entry in line with the list. All use of Recently Deleted starts here,
    /// so that nothing of a listed recording can be shown as deleted or be removed.
    private func settleEntries(_ rows: [JSONObject]) throws -> Settled {
        var settled = Settled()
        // For all entries: nothing below changes the rows, and it holds only the names in them.
        lazy var references = FileReferences(rows)
        func keepUnread(_ token: String, _ problem: String) {
            settled.unreadable.append(token)
            settled.problems.append("An entry of Recently Deleted \(problem)")
            settled.unreadableProblems.insert("An entry of Recently Deleted \(problem)")
            // Its other files carry the name of the recording.
            settled.held.formUnion((try? entryFolder(token).names()) ?? [])
            if let names = namesOnTheirWay(token) { settled.held.formUnion(names) } else { settled.isUnsure = true }
        }
        for token in try entryTokens() {
            let place = entryFolder(token)
            let data: Data
            do throws(POSIXError) { data = try place.contents(DeletedEntry.recordName) } catch {
                // Only "not found" is certain. Without access nothing is known.
                guard error.code == .ENOENT else {
                    keepUnread(token, "could not be read and was kept: \(token): \(ErrorReason.text(error))")
                    continue
                }
                // The record is written first and removed last. Without one the folder is empty.
                do { try removeEmptyEntry(place) } catch { keepUnread(token, "has no record and was kept: \(token)") }
                continue
            }
            guard let entry = DeletedEntry(token: token, data: data, naming: naming) else {
                keepUnread(token, "could not be understood and was kept: \(token)")
                continue
            }
            do {
                guard let deleted = try settle(entry, rows, references, &settled) else { continue }
                settled.deleted.append(deleted)
                let missing = (deleted.files + deleted.sharedFiles.filter { $0.size >= 0 }).filter { !place.exists($0.name) }.map(\.name)
                if !missing.isEmpty {
                    settled.problems.append("An entry of Recently Deleted is not complete and was kept: \(token): \(missing.joined(separator: ", "))")
                }
            } catch {
                if error is NamesTaken { settled.conflicting.append(entry) } else { settled.stuck.append(entry) }
                settled.problems.append("An entry of Recently Deleted could not be settled: \(token): \(ErrorReason.text(error))")
            }
        }
        entryState.stuck = Set(settled.stuck.map(\.token))
        entryState.problems = settled.problems.filter { !settled.unreadableProblems.contains($0) }
        // A note stays only while its entry may still have files on their way.
        let open = Set(settled.unreadable + settled.stuck.map(\.token)).map(Self.moveNote)
        for name in try folder.names() where name.hasPrefix(Self.moveNotePrefix) && !LibraryFolder.isOwnTemporary(name) && !open.contains(name) {
            try? folder.remove(name)
        }
        return settled
    }

    /// `nil` when the entry belongs to a listed recording. Its files are then back with it.
    private func settle(
        _ entry: DeletedEntry, _ rows: [JSONObject], _ references: FileReferences, _ settled: inout Settled
    ) throws -> DeletedEntry? {
        var entry = entry
        let place = entryFolder(entry.token)
        if let plan = entry.plan {
            if try isListed(plan.row, plan.files, in: place, rows) {
                // The restore became real.
                try finishReturn(plan.files + plan.shared.map { .init(name: $0, newName: $0) }, from: place, &settled)
                return nil
            }
            // It did not. A file that is there and missing here is the one that was moved.
            try takeBack(plan.files.filter { !references.contains($0.newName) }, into: place)
            entry.plan = nil
            // When this fails the old plan stays, and there is nothing left to undo by it.
            try? write(entry)
        }
        if try isListed(entry.row, entry.ownPlaces, in: place, rows) {
            // The move never became real, or an older list is back.
            try finishReturn(entry.ownPlaces + entry.sharedPlaces, from: place, &settled)
            return nil
        }
        // The move was cut off, and then the list was lost. The rest belongs here too, and
        // must not be imported as a new recording.
        let sizes = Dictionary(entry.files.map { ($0.name, $0.size) }, uniquingKeysWith: { first, _ in first })
        try takeBack(entry.ownPlaces.filter { !references.contains($0.name) && folder.info($0.name)?.size == sizes[$0.name] }, into: place)
        // The same for a shared file that was not copied yet. When there is no room for it
        // now, the file is still where it was, and the next look tries again.
        for file in entry.sharedFiles where !place.exists(file.name) {
            guard let size = folder.info(file.name)?.size, file.size < 0 || file.size == size else { continue }
            if (try? folder.copy(file.name, to: place)) != nil { try? place.sync() }
        }
        return entry
    }

    /// Whether the list has this very recording, and not another one that took its ID.
    /// Then its audio would be in both folders, with other bytes. The same bytes are its own
    /// audio, which the entry of a recording that shared it has put back first. `files` are
    /// those that were moved: a copy of a shared file says nothing. Throws when the bytes
    /// cannot be compared.
    private func isListed(_ row: JSONObject, _ files: [DeletedEntry.Plan.Move], in place: LibraryFolder, _ rows: [JSONObject]) throws -> Bool {
        let audio = RecordMapping.fileName(row, "audioPath")?.lowercased()
        guard rows.contains(where: {
            RecordMapping.id($0) == RecordMapping.id(row) && RecordMapping.commitSource($0) == RecordMapping.commitSource(row)
                && RecordMapping.fileName($0, "audioPath")?.lowercased() == audio
        }) else { return false }
        func isAnother(_ file: DeletedEntry.Plan.Move) throws -> Bool {
            try place.exists(file.name) && folder.exists(file.newName) && !place.hasSameBytes(file.name, as: file.newName, in: folder)
        }
        if let audio = files.first(where: { $0.newName.lowercased() == audio }) { return try !isAnother(audio) }
        return try !files.contains(where: isAnother)
    }

    /// Files that are in the recordings folder and missing in the entry go into the entry.
    private func takeBack(_ files: [DeletedEntry.Plan.Move], into place: LibraryFolder) throws {
        let moved = files.filter { !place.exists($0.name) && folder.info($0.newName) != nil }
        guard !moved.isEmpty else { return }
        for file in moved { try folder.move(file.newName, to: place, as: file.name) }
        try place.sync()
        try folder.sync()
    }

    /// Puts the files of a listed recording back, never over an existing file, and drops the
    /// entry. One file that cannot go back does not keep the others away.
    private func finishReturn(_ files: [DeletedEntry.Plan.Move], from place: LibraryFolder, _ settled: inout Settled) throws {
        var taken: [String] = []
        var failure: (any Error)?
        var copies: [DeletedEntry.Plan.Move] = []
        for file in files where place.exists(file.name) {
            do {
                if !folder.exists(file.newName) {
                    try place.move(file.name, to: folder, as: file.newName)
                    settled.restoredFiles.append(file.newName)
                } else if try place.hasSameBytes(file.name, as: file.newName, in: folder) {
                    copies.append(file)
                } else {
                    taken.append(file.newName)
                }
            } catch {
                failure = failure ?? error
            }
        }
        // Also when an earlier run moved them: it may have ended before this.
        try folder.sync()
        for file in copies { try place.remove(file.name) }
        try place.sync()
        if let failure { throw failure }
        guard taken.isEmpty else { throw NamesTaken(names: taken) }
        try removeEmptyEntry(place)
    }

    /// Removes the folder of an entry that has no files any more, the record last.
    private func removeEmptyEntry(_ place: LibraryFolder) throws {
        let names = try place.names()
        guard names.allSatisfy({ $0 == DeletedEntry.recordName || LibraryFolder.isOwnTemporary($0) }) else {
            throw POSIXError(.ENOTEMPTY)
        }
        for name in names where name != DeletedEntry.recordName { try place.remove(name) }
        try place.remove(DeletedEntry.recordName)
        guard rmdir(place.url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try? deletedFolder.sync()
    }

    /// Returns the names in the recordings folder that belong to entries which could not be
    /// settled. `nil`: they cannot be known now.
    func settleRecentlyDeletedAtStart(_ rows: [JSONObject], _ report: inout LibraryStartupReport) -> Set<String>? {
        do {
            finishRemovals()
            let settled = try settleEntries(rows)
            report.restoredFiles += settled.restoredFiles
            report.problems += settled.problems
            entryState.problemsAtStart = Set(settled.problems)
            guard !settled.isUnsure else { return nil }
            return settled.held.union(settled.stuck.flatMap { $0.files.map(\.name) + ($0.plan?.files.map(\.newName) ?? []) })
        } catch {
            report.problems.append("Recently Deleted could not be read: \(ErrorReason.text(error))")
            return nil
        }
    }

    /// Gives a listed recording back what an entry still holds of it. `false`: some of it
    /// could not come back now.
    func settleRecentlyDeleted(for row: JSONObject) throws -> Bool {
        do {
            let id = RecordMapping.id(row)
            return try !settleEntries(try load()).stuck.contains { RecordMapping.id($0.row) == id || $0.plan?.id == id }
        } catch {
            throw error as? LibraryError ?? .writeFailed("Recently Deleted could not be read: \(ErrorReason.text(error))")
        }
    }

    // MARK: Moving in

    public func delete(_ id: RecordingID) throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        func failure(_ error: any Error) -> LibraryError {
            error as? LibraryError ?? .writeFailed("The recording could not be deleted: \(ErrorReason.text(error))")
        }
        // Some of its files can still be in an entry that an earlier try could not undo. What
        // only finds its name taken does not come back by waiting: that entry then stays one of
        // its own.
        do {
            let stuck = try settleEntries(rows).stuck
            guard !stuck.contains(where: { RecordMapping.id($0.row) == id.rawValue || $0.plan?.id == id.rawValue }) else {
                throw LibraryError.writeFailed("An earlier change to this recording could not be finished yet.")
            }
        } catch { throw failure(error) }

        let row = rows.remove(at: index)
        let session = RecordMapping.sessionID(row)
        let source = RecordMapping.commitSource(row)
        let leftovers = settleEarlierDeletes(try load())
        let earlierNote = try? folder.contents(DeletionNote.name)
        var isNoteReplaced = false
        let token = UUID().uuidString.lowercased()
        let place = entryFolder(token)
        var moved: [String] = []
        var copied: [String] = []
        func putBack() {
            // What cannot be put back now stays in the entry for the next start.
            for name in moved.reversed() { try? place.move(name, to: folder, as: name) }
            for name in copied where folder.exists(name) { try? place.remove(name) }
            if isNoteReplaced {
                // The list is the one that the earlier note is about.
                if let earlierNote { try? folder.write(earlierNote, to: DeletionNote.name) } else { try? folder.remove(DeletionNote.name) }
            }
            if (try? folder.sync()) != nil, (try? Self.isFolder(place.url)) == true { try? removeEmptyEntry(place) }
            if moved.allSatisfy(folder.exists) { try? folder.remove(Self.moveNote(token)) }
            if let session { forgetDeletedCapture(session) }
        }
        /// Undone when it fails. A test's cut comes after it, like a crash.
        func attempt(_ step: () throws -> Void) throws {
            do { try step() } catch {
                putBack()
                throw failure(error)
            }
        }

        // A leftover capture of this recording must never bring it back.
        try attempt { if let session { try rememberDeletedCapture(session) } }
        try folder.hooks.cut(.deletionNoted)

        var names: [String] = []
        var shared: [String] = []
        try attempt {
            names = try ownedFiles(of: row, others: rows)
            let (named, others) = (FileReferences([row]), FileReferences(rows))
            shared = try folder.names().filter {
                !$0.hasPrefix(".") && !Self.isLibraryFile($0) && named.contains($0) && others.contains($0) && folder.info($0) != nil
            }
            func files(_ names: [String]) -> [DeletedEntry.File] { names.map { .init(name: $0, size: folder.info($0)?.size ?? 0) } }
            // The library may have seen a later time than the clock has now.
            let now = self.now(), latest = noteTime(now)
            let isBehind = TimeMark.isAhead(latest, of: now)
            let entry = DeletedEntry(
                token: token, clock: .init(deletedAt: isBehind ? latest : now, wasBehind: isBehind), row: row,
                files: files(names), sharedFiles: files(shared)
            )
            guard canBeReadBack(entry) else { throw LibraryError.writeFailed("Couldn’t move the recording to Recently Deleted. Nothing was changed. Try again.") }
            try makeFolder(directories.recentlyDeleted)
            repeatBackupChoice(directories.recentlyDeleted)
            try writeMoveNote(token, names)
            try makeFolder(place.url)
            try write(entry)
        }
        try folder.hooks.cut(.entryWritten)
        // The recordings that stay go on changing and removing these files.
        for (index, name) in shared.enumerated() {
            try attempt { try folder.copy(name, to: place) }
            copied.append(name)
            try folder.hooks.cut(.fileCopied(index + 1))
        }
        for (index, name) in names.enumerated() {
            try attempt { try folder.move(name, to: place, as: name) }
            moved.append(name)
            try folder.hooks.cut(.fileMoved(index + 1))
        }
        try attempt {
            // The new place first: a file must never be in neither.
            try place.sync()
            try folder.sync()
            if !leftovers.isEmpty {
                let note = DeletionNote(libraryHash: DeletionNote.hash(LibraryContents.serialize(rows)), files: leftovers.sorted())
                isNoteReplaced = true
                try folder.write(JSONEncoder().encode(note), to: DeletionNote.name)
            }
        }
        try folder.hooks.cut(.filesSetAside)
        do throws(SaveFailure) {
            try save(rows)
        } catch {
            // In doubt the list that is there now decides. The change may be real.
            if case .notSaved = error { putBack() } else { announceDoubt() }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)
        try? folder.remove(Self.moveNote(token))
        if let source {
            try? folder.remove(CommitIntent.fileName(sessionID: source))
            deletedSources.insert(source)
        }
        do { try openIndex().remove(id.rawValue) } catch { discardIndex() }
        releaseCaches()
        repeatBackupChoice(directories.recentlyDeleted)
        broadcaster.send(.deleted(id))
        broadcaster.send(.recentlyDeletedChanged)
    }

    /// Whether the record of a new entry says the same after it was written and read.
    private func canBeReadBack(_ entry: DeletedEntry) -> Bool {
        guard canBeStored(entry.clock.deletedAt),
              let read = DeletedEntry(token: entry.token, data: entry.serialized(naming), naming: naming)
        else { return false }
        return read.row == entry.row && read.files == entry.files && read.sharedFiles == entry.sharedFiles
    }

    /// Whether a record can hold this date. It has four digits for the year.
    private func canBeStored(_ date: Date) -> Bool {
        // Far outside of the calendar, also not finite: such a number cannot even be written.
        guard abs(date.timeIntervalSince1970) < 1e12, let read = naming.parse(naming.isoUTC(date)) else { return false }
        return abs(read.timeIntervalSince(date)) < 1
    }

    /// A save failed after its rename. Screens read again what is true.
    private func announceDoubt() {
        broadcaster.send(.reloaded)
        broadcaster.send(.recentlyDeletedChanged)
    }

    // MARK: The latest time
    //
    // `library-clock.json` in the private root: the latest time this library has seen. It is
    // only asked when the user deletes, for a clock that stands too early at that moment. When
    // it was a wrong clock that made it late, the entry's date is ahead of the right time, and
    // the time runs from the first look, as for a delete with that wrong clock.

    private var clockFile: (folder: LibraryFolder, name: String) {
        (LibraryFolder(url: directories.root, hooks: folder.hooks), "library-clock.json")
    }

    /// Notes one look at the clock and returns the latest time seen. A file that cannot be
    /// read or written costs nothing but this knowledge, and so does a time in it that no
    /// record can hold.
    @discardableResult
    func noteTime(_ now: Date) -> Date {
        let (folder, name) = clockFile
        let known = latestTime ?? (try? folder.contents(name)).flatMap { try? JSONDecoder().decode(TimeMark.self, from: $0) }
        let stored = known.flatMap { canBeStored($0.value) && $0.earlierSince.map(canBeStored) ?? true ? $0 : nil }
        var mark = stored ?? TimeMark(value: now)
        mark.look(now)
        mark.value = max(mark.value, now)
        // Once an hour is enough: a delete counts the difference in from its first look.
        let written = latestTime == nil ? stored : writtenTime
        if written.map({ $0.earlierSince != mark.earlierSince || abs(mark.value.timeIntervalSince($0.value)) >= 3_600 }) ?? true,
           let data = try? JSONEncoder().encode(mark), (try? folder.write(data, to: name)) != nil {
            writtenTime = mark
        } else {
            writtenTime = written
        }
        latestTime = mark
        return mark.value
    }

    // MARK: Showing

    public func recentlyDeleted() throws -> [DeletedRecording] {
        try start()
        let now = self.now()
        noteTime(now)
        return shown(try settleEntries(try load()), now)
    }

    /// `async` although it never waits: see `attention()`.
    public func recentlyDeletedSummary() async throws -> RecentlyDeletedSummary {
        try start()
        let now = self.now()
        noteTime(now)
        let rows = try load()
        let settled = try settleEntries(rows)
        // The storage last: the entries can be written before.
        return RecentlyDeletedSummary(
            entries: shown(settled, now), unreadable: try unreadableEntries(rows, settled).entries, byteCount: try? recentlyDeletedByteCount()
        )
    }

    private func shown(_ settled: Settled, _ now: Date) -> [DeletedRecording] {
        let entries = settled.deleted.compactMap { stored -> DeletedRecording? in
            var entry = stored
            entry.clock.settle(now)
            // When this fails the date shown is right all the same, and is written the next time.
            if entry != stored { try? write(entry) }
            let place = entryFolder(entry.token)
            let files = entry.files + entry.sharedFiles
            let sizes = files.compactMap { place.info($0.name)?.size }
            // Nothing of it is left to restore.
            guard files.isEmpty || !sizes.isEmpty else { return nil }
            return DeletedRecording(
                id: DeletedRecordingID(entry.token),
                recording: recording(entry.row, in: place),
                deletedAt: entry.clock.start,
                removalDate: entry.clock.start.addingTimeInterval(RecentlyDeleted.keepingTime),
                isDue: entry.clock.isPastItsTime(now),
                byteCount: sizes.reduce(0, +)
            )
        }
        return Self.newestFirst(entries, date: \.deletedAt)
    }

    /// Also an entry whose interrupted move cannot be undone now, unless its recording is
    /// listed: that one is not missed here.
    public func recentlyDeletedUnreadableCount() throws -> Int {
        try start()
        let rows = try load()
        let settled = try settleEntries(rows)
        let listed = Set(rows.map(RecordMapping.id))
        return settled.unreadable.count
            + settled.stuck.count { !listed.contains(RecordMapping.id($0.row)) && !listed.contains($0.plan?.id ?? "") }
    }

    public func recentlyDeletedByteCount() throws -> Int64 {
        try start()
        return try deletedNames().reduce(0) { try $0 + deletedFolder.byteCount($1) }
    }

    struct Unreadable {
        var entries: [UnreadableDeletedEntry] = []
        /// The names that files of these entries can have in the recordings folder. `nil`:
        /// they cannot be known now.
        var held: Set<String>? = []
        /// Folders whose removal for good was decided and has not ended.
        var beingRemoved = 0
    }

    public func unreadableRecentlyDeleted() async throws -> [UnreadableDeletedEntry] {
        try start()
        let rows = try load()
        return try unreadableEntries(rows, settleEntries(rows)).entries
    }

    /// After a look that settled. No other entry can be one of these: it was read, and is not stuck.
    private func unreadableEntries(_ rows: [JSONObject], _ settled: Settled) throws -> Unreadable {
        try unreadableEntries(rows, among: (settled.unreadable + settled.stuck.map(\.token)).sorted())
    }

    /// Finds what `recentlyDeletedUnreadableCount` counts, without settling anything.
    ///
    /// - Parameter tokens: the entries to look at. `nil`: all.
    func unreadableEntries(_ rows: [JSONObject], among tokens: [String]? = nil) throws -> Unreadable {
        var found = Unreadable()
        found.beingRemoved = try deletedNames().count { $0.hasPrefix(DeletedEntry.removingPrefix) }
        let listed = Set(rows.map(RecordMapping.id))
        for token in try tokens ?? entryTokens() {
            let place = entryFolder(token)
            let names = try? place.names()
            let entry = (try? place.contents(DeletedEntry.recordName)).flatMap { DeletedEntry(token: token, data: $0, naming: naming) }
            if let entry {
                guard entryState.stuck.contains(token) else { continue }
                found.held?.formUnion(entry.files.map(\.name) + (entry.plan?.files.map(\.newName) ?? []))
                if listed.contains(RecordMapping.id(entry.row)) || listed.contains(entry.plan?.id ?? "") { continue }
            } else {
                // An entry without a record and without files is only a folder to tidy up.
                if let names, names.allSatisfy(LibraryFolder.isOwnTemporary) { continue }
                found.held?.formUnion(names ?? [])
                if let onTheirWay = namesOnTheirWay(token) { found.held?.formUnion(onTheirWay) } else { found.held = nil }
            }
            var info = stat()
            let isKnown = lstat(place.url.path, &info) == 0
            found.entries.append(UnreadableDeletedEntry(
                id: DeletedRecordingID(token),
                byteCount: try? deletedFolder.byteCount(token),
                lastChanged: isKnown ? Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)) : nil
            ))
        }
        return found
    }

    /// An entry that is wholly in Recently Deleted.
    private func entry(_ id: DeletedRecordingID, _ rows: [JSONObject]) throws -> DeletedEntry {
        let settled = try settleEntries(rows)
        if let entry = settled.deleted.first(where: { $0.token == id.rawValue }) { return entry }
        guard !settled.stuck.contains(where: { $0.token == id.rawValue }) else {
            throw LibraryError.writeFailed("An earlier change to this recording could not be finished yet.")
        }
        throw LibraryError.notInRecentlyDeleted(id)
    }

    // MARK: Restoring

    @discardableResult
    public func restore(_ id: DeletedRecordingID) throws -> RecordingID {
        try start()
        let rows = try load()
        var entry = try self.entry(id, rows)
        let place = entryFolder(entry.token)
        let source = RecordMapping.commitSource(entry.row)
        var moved: [DeletedEntry.Plan.Move] = []
        func putBack() {
            for file in moved.reversed() { try? folder.move(file.newName, to: place, as: file.name) }
            // While a file is missing here, the plan says where it is.
            if (try? place.sync()) != nil, moved.allSatisfy({ place.exists($0.name) }) {
                try? folder.sync()
                entry.plan = nil
                try? write(entry)
                try? folder.remove(Self.moveNote(entry.token))
            }
        }
        func attempt(_ step: () throws -> Void) throws {
            do { try step() } catch {
                putBack()
                throw error as? LibraryError ?? .writeFailed("The recording could not be restored: \(ErrorReason.text(error))")
            }
        }

        var plan = DeletedEntry.Plan(row: entry.row, files: [])
        try attempt {
            // An intent that outlived the recording would call the audio a discarded copy.
            if let source { try folder.remove(CommitIntent.fileName(sessionID: source)) }
            plan = try restorePlan(for: entry, rows)
            entry.plan = plan
            try writeMoveNote(entry.token, plan.files.map(\.newName))
            try write(entry)
        }
        try folder.hooks.cut(.restorePlanned)
        for (index, file) in plan.files.enumerated() {
            try attempt { try place.move(file.name, to: folder, as: file.newName) }
            moved.append(file)
            try folder.hooks.cut(.fileRestored(index + 1))
        }
        try attempt {
            try folder.sync()
            try place.sync()
        }
        try folder.hooks.cut(.filesRestored)
        // Where a list with the newest first has it.
        let date = mapping.date(plan.row)
        var restored = rows
        restored.insert(plan.row, at: rows.firstIndex { mapping.date($0) <= date } ?? rows.count)
        do throws(SaveFailure) {
            try save(restored)
        } catch {
            if case .notSaved = error { putBack() } else { announceDoubt() }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)
        // It is listed now. What fails from here on is done by the next look.
        for (index, name) in plan.shared.enumerated() {
            try? place.remove(name)
            try folder.hooks.cut(.copyDropped(index + 1))
        }
        try? removeEmptyEntry(place)
        try? folder.remove(Self.moveNote(entry.token))
        try? pruneDeletedCaptures(restored)
        repeatBackupChoice(directories.recentlyDeleted)
        let newID = RecordingID(plan.id)
        broadcaster.send(.added(newID))
        broadcaster.send(.recentlyDeletedChanged)
        return newID
    }

    /// Everything as it was, or all of it under a new ID when any part of it is taken.
    private func restorePlan(for entry: DeletedEntry, _ rows: [JSONObject]) throws -> DeletedEntry.Plan {
        let id = RecordMapping.id(entry.row)
        let place = entryFolder(entry.token)
        let own = entry.ownPlaces.filter { place.exists($0.name) }
        let copies = entry.sharedPlaces.filter { place.exists($0.name) }
        let ids = Set(rows.map(RecordMapping.id))
        let references = FileReferences(rows)
        // A listed recording has the very same file in place, as before the delete.
        let inPlace = Set((own + copies).map(\.name).filter {
            references.contains($0) && (try? place.hasSameBytes($0, as: $0, in: folder)) == true
        })
        func isTaken(_ file: DeletedEntry.Plan.Move) -> Bool {
            !inPlace.contains(file.name) && (folder.exists(file.newName) || references.contains(file.newName))
        }
        guard ids.contains(id) || (own + copies).contains(where: isTaken) else {
            return .init(row: entry.row, files: (own + copies).filter { !inPlace.contains($0.name) }, shared: inPlace.sorted())
        }
        // Under a new ID its own files get new names. What it shared it goes on sharing.
        let shared = Set(copies.map(\.name)).intersection(inPlace)
        let files = (own + copies).filter { !shared.contains($0.name) }

        let base = naming.date(fromID: id) == nil ? id : id.split(separator: "_").prefix(2).joined(separator: "_")
        let newID = try freeID(base, taken: ids)
        // `freeID` makes sure that no file begins like this.
        let newStem = "meeting_\(newID)"
        let oldStems = [RecordMapping.fileName(entry.row, "audioPath").map(DesktopNaming.stem), "meeting_\(id)"].compactMap(\.self)
        func renamed(_ name: String) -> String {
            for stem in oldStems where name.lowercased().hasPrefix(stem.lowercased() + ".") { return newStem + name.dropFirst(stem.count) }
            return "\(newStem).\(name)"
        }
        var newNames: [String: String] = [:]
        var used: Set<String> = []
        let moves = files.map { file in
            var new = renamed(file.name)
            // Two names that differed only in what was replaced.
            if used.contains(new.lowercased()) { new = "\(newStem).\(file.name)" }
            used.insert(new.lowercased())
            newNames[file.name.lowercased()] = new
            return DeletedEntry.Plan.Move(name: file.name, newName: new)
        }
        // Also a file that was shared and has no copy here.
        let kept = Set(entry.sharedFiles.map { $0.name.lowercased() })
        guard case .object(var row) = Self.replacingFileNames(in: .object(entry.row), { name in
            // A missing file gets its new name too. The old one is another recording's now.
            newNames[name.lowercased()] ?? (kept.contains(name.lowercased()) ? name : renamed(name))
        }) else { throw LibraryError.writeFailed("The recording could not be given another name.") }
        row["id"] = .string(newID)
        return .init(row: row, files: moves, shared: shared.sorted())
    }

    /// Changes the last component of every path, found as `FileReferences` finds them.
    private static func replacingFileNames(in value: JSONValue, _ newName: (String) -> String) -> JSONValue {
        switch value {
        case .object(var object):
            for entry in object.entries {
                if entry.key.hasSuffix("Path"), var path = entry.value.stringValue, let name = DesktopNaming.fileName(inPath: path),
                   let range = path.range(of: name, options: [.backwards, .literal]) {
                    path.replaceSubrange(range, with: newName(name))
                    object[entry.key] = .string(path)
                } else {
                    object[entry.key] = replacingFileNames(in: entry.value, newName)
                }
            }
            return .object(object)
        case .array(let items): return .array(items.map { replacingFileNames(in: $0, newName) })
        default: return value
        }
    }

    // MARK: Removing for good

    public func deletePermanently(_ id: DeletedRecordingID) throws {
        try start()
        let rows = try load()
        try removeForGood(entry(id, rows), rows)
        broadcaster.send(.recentlyDeletedChanged)
    }

    public func deletePermanently(_ ids: [DeletedRecordingID]) throws {
        try start()
        let rows = try load()
        finishRemovals()
        let deleted = Dictionary(try settleEntries(rows).deleted.map { ($0.token, $0) }, uniquingKeysWith: { first, _ in first })
        var (removed, failed) = (0, 0)
        defer { if removed > 0 { broadcaster.send(.recentlyDeletedChanged) } }
        for token in Set(ids.map(\.rawValue)).sorted() {
            guard let entry = deleted[token] else {
                // Gone is what was asked for. An entry that is still there is kept, because
                // nobody can tell whether it is deleted.
                if DesktopNaming.fileName(inPath: token) != token || (try? Self.isFolder(entryFolder(token).url)) != false { failed += 1 }
                continue
            }
            do {
                try removeForGood(entry, rows)
                removed += 1
            } catch is LibraryError {
                failed += 1
            }
        }
        guard failed == 0 else {
            throw LibraryError.writeFailed("\(failed) of \(failed + removed) deleted recordings could not be removed.")
        }
    }

    /// The rules are at `RecentlyDeletedClock`. An entry that cannot be written or removed
    /// now is left for the next check and does not stop the others.
    @discardableResult
    public func purgeExpiredRecentlyDeleted() throws -> Int {
        try start()
        let rows = try load()
        finishRemovals()
        let now = self.now()
        noteTime(now)
        var removed = 0
        var isChanged = false
        defer { if removed > 0 || isChanged { broadcaster.send(.recentlyDeletedChanged) } }
        for stored in try settleEntries(rows).deleted {
            var entry = stored
            do {
                switch entry.clock.check(now) {
                case .remove:
                    try removeForGood(entry, rows)
                    removed += 1
                case .keep:
                    guard entry != stored else { continue }
                    do { try write(entry) } catch { continue }
                    if entry.clock.start != stored.clock.start { isChanged = true }
                    try folder.hooks.cut(.removalNoted)
                }
            } catch is LibraryError {}
        }
        return removed
    }

    /// "Remove anyway". Takes the entry's folder and nothing else.
    ///
    /// An interrupted move can have left files of the entry in the recordings folder. They
    /// stay there. Without the entry nothing says any more that they belong to it, so the
    /// next start treats them like every other file: audio that no recording lists is added
    /// as a recording. That loses nothing, and the user can delete it again.
    ///
    /// The other way round, the entry can hold the only copy of a file of a listed
    /// recording, after a delete that was cut off before it became real. Then the entry is
    /// not removed: once its record can be read, that recording gets the file back.
    public func removeUnreadableDeleted(_ id: DeletedRecordingID) async throws {
        try start()
        let rows = try load()
        let settled: Settled
        do { settled = try settleEntries(rows) } catch {
            throw error as? LibraryError ?? .writeFailed("Recently Deleted could not be read: \(ErrorReason.text(error))")
        }
        // The token comes from the folder, so what was passed in is never used as a path.
        guard let token = settled.unreadable.first(where: { $0 == id.rawValue }) else {
            guard !settled.stuck.contains(where: { $0.token == id.rawValue }) else {
                throw LibraryError.writeFailed("An earlier change to this recording could not be finished yet.")
            }
            throw LibraryError.notInRecentlyDeleted(id)
        }
        let place = entryFolder(token)
        var isPassing = !isLibraryReadable()
        var record: Data?
        do throws(POSIXError) { record = try place.contents(DeletedEntry.recordName) } catch { isPassing = isPassing || Self.passes(error.code) }
        // What kept it from being read has passed since.
        if let record, DeletedEntry(token: token, data: record, naming: naming) != nil { throw LibraryError.notInRecentlyDeleted(id) }
        guard !isPassing else {
            throw LibraryError.writeFailed("This entry could not be checked right now, so it was not removed.")
        }
        let names: [String]
        do { names = try place.names() } catch {
            throw LibraryError.writeFailed("The entry cannot be opened, so it was not removed: \(ErrorReason.text(error))")
        }
        guard !rows.contains(where: { misses(names, $0) }) else {
            throw LibraryError.writeFailed("Not removed. A recording in the library needs its files.")
        }
        try removeForGood(token)
        broadcaster.send(.recentlyDeletedChanged)
    }

    /// Whether an entry with these files has one that belongs to this listed recording and
    /// is not in place, or not whole.
    ///
    /// Its record may name the file or not: a delete takes along all that has the name of
    /// the audio. Two recordings can share their audio, and then such a file was perhaps the
    /// other one's. A delete copies shared audio into the entry before it moves anything, so
    /// audio that is in both places says that the entry is about the other recording.
    private func misses(_ names: [String], _ row: JSONObject) -> Bool {
        let audio = RecordMapping.fileName(row, "audioPath")
        let named = FileReferences([row], withImplied: false), implied = FileReferences([row])
        let isAudioInPlace = hasWholeAudio(row)
        let isAnothers = isAudioInPlace && names.contains { $0.lowercased() == audio?.lowercased() }
        return names.contains { name in
            guard !name.hasPrefix(".") else { return false }
            if name.lowercased() == audio?.lowercased() { return !isAudioInPlace }
            let belongs = named.contains(name)
                || !isAnothers && (implied.contains(name) || audio.map { Self.isNamed(name, afterAudio: $0) } ?? false)
            return belongs && folder.info(name) == nil
        }
    }

    private func removeForGood(_ entry: DeletedEntry, _ rows: [JSONObject]) throws {
        // The entry itself will no longer say that a leftover capture is deleted.
        if let session = RecordMapping.sessionID(entry.row), !rows.contains(where: { RecordMapping.sessionID($0) == session }) {
            do { try rememberDeletedCapture(session) } catch {
                throw LibraryError.writeFailed("The recording could not be removed: \(ErrorReason.text(error))")
            }
        }
        try removeForGood(entry.token)
    }

    /// The rename is the one decisive step. Before it nothing has changed. After it no part
    /// of the entry is looked at again except to be removed.
    private func removeForGood(_ token: String) throws {
        let removing = DeletedEntry.removingPrefix + token
        do {
            try deletedFolder.move(token, to: deletedFolder, as: removing)
            do { try deletedFolder.sync() } catch {
                // Not known to be on disk. Removing files now could leave half an entry.
                try? deletedFolder.rename(removing, to: token)
                throw error
            }
        } catch {
            throw LibraryError.writeFailed("The recording could not be removed: \(ErrorReason.text(error))")
        }
        try folder.hooks.cut(.removalDecided)
        try removeContents(removing)
        repeatBackupChoice(directories.recentlyDeleted)
    }

    /// What cannot be removed now is tried again at the next start and the next check.
    private func removeContents(_ removing: String) throws {
        let place = entryFolder(removing)
        // Decided is decided: a closed folder must not keep it here for ever.
        if (try? Self.isFolder(place.url)) == true { chmod(place.url.path, 0o700) }
        for (index, name) in ((try? place.names()) ?? []).enumerated() {
            try? place.removeAll(name)
            try folder.hooks.cut(.fileRemoved(index + 1))
        }
        if rmdir(place.url.path) == 0 { try? deletedFolder.sync() }
    }

    private func finishRemovals() {
        let removing = ((try? deletedNames()) ?? []).filter { $0.hasPrefix(DeletedEntry.removingPrefix) }
        // The run that renamed them may have ended before the new names were on disk.
        guard !removing.isEmpty, (try? deletedFolder.sync()) != nil else { return }
        for name in removing { try? removeContents(name) }
    }
}
