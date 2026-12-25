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
/// | `dueSince` | the first check that found it past its time; usually missing |
/// | `files` | list of `{name, size}` |
/// | `sharedFiles` | files its row names that stayed, because another recording uses them |
/// | `row` | its row of `meetings.json`, unchanged, also the fields this app does not know |
/// | `restore` | `{row, files: [{name, newName}]}` while a restore is under way |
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
        var id: String { RecordMapping.id(row) }
    }

    /// No file of a recording begins with a dot, so nothing can have the same name.
    static let recordName = ".entry.json"
    static let removingPrefix = ".removing-"

    var token: String
    var clock: RecentlyDeletedClock
    var row: JSONObject
    var files: [File]
    var sharedFiles: [String]
    var plan: Plan?

    /// Where the files go when nothing is in the way.
    var ownPlaces: [Plan.Move] { files.map { .init(name: $0.name, newName: $0.name) } }

    func serialized(_ naming: DesktopNaming) -> Data {
        var object = JSONObject([
            ("schemaVersion", .int(1)),
            ("deletedAt", .string(naming.isoUTC(clock.deletedAt))),
        ])
        if let date = clock.countedFrom { object["countedFrom"] = .string(naming.isoUTC(date)) }
        if let date = clock.dueSince { object["dueSince"] = .string(naming.isoUTC(date)) }
        object["files"] = .array(files.map { .object(JSONObject([("name", .string($0.name)), ("size", .int(Int($0.size)))])) })
        object["sharedFiles"] = .array(sharedFiles.map(JSONValue.string))
        object["row"] = .object(row)
        if let plan {
            object["restore"] = .object(JSONObject([
                ("row", .object(plan.row)),
                ("files", .array(plan.files.map {
                    .object(JSONObject([("name", .string($0.name)), ("newName", .string($0.newName))]))
                })),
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
        clock = RecentlyDeletedClock(deletedAt: deletedAt, countedFrom: date(object["countedFrom"]), dueSince: date(object["dueSince"]))
        sharedFiles = object["sharedFiles"]?.arrayValue?.compactMap(\.stringValue) ?? []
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
        self.plan = plan
    }

    init(token: String, deletedAt: Date, row: JSONObject, files: [File], sharedFiles: [String]) {
        self.token = token
        self.row = row
        self.files = files
        self.sharedFiles = sharedFiles
        clock = RecentlyDeletedClock(deletedAt: deletedAt)
    }
}

/// When an entry is removed for good. The device's clock can be wrong, now or when the
/// user deleted, and nothing here can ask for the right time.
///
/// - The time runs from `deletedAt`. A clock set back only makes that later.
/// - When `deletedAt` is ahead of the clock, one of the two is wrong. The time then runs
///   from the check that saw it first, so the entry does not live for ever. `deletedAt`
///   is kept: when it was only the clock that stood too early for a while, `deletedAt`
///   counts again. Writing the early date over it would remove the entry soon after.
/// - The first check that finds an entry past its time only writes that down. A later
///   one removes it, at least `RecentlyDeleted.graceTime` after that and only when the
///   entry is still past its time. So a clock that was too late, and is put right within a
///   day, destroys nothing.
///
/// The limit: without a trusted time a clock left wrong for more than a day cannot be
/// told from real time. The same goes for one that stood far too early at the delete.
struct RecentlyDeletedClock: Hashable {
    enum Verdict { case keep, remove }

    var deletedAt: Date
    var countedFrom: Date?
    var dueSince: Date?

    /// Stored dates are rounded to microseconds, so a moment ago can seem to be ahead.
    private static func isAhead(_ date: Date, of now: Date) -> Bool { date.timeIntervalSince(now) > 1 }

    /// The date the time runs from.
    var start: Date { countedFrom ?? deletedAt }

    func isPastItsTime(_ now: Date) -> Bool { now.timeIntervalSince(start) >= RecentlyDeleted.keepingTime }

    /// To be called before anything is asked about the time.
    mutating func settle(_ now: Date) {
        if !Self.isAhead(deletedAt, of: now) {
            countedFrom = nil
        } else if countedFrom.map({ Self.isAhead($0, of: now) }) ?? true {
            countedFrom = now
        }
    }

    /// One check of the purge.
    mutating func check(_ now: Date) -> Verdict {
        settle(now)
        guard isPastItsTime(now) else {
            dueSince = nil
            return .keep
        }
        guard let seen = dueSince else {
            dueSince = now
            return .keep
        }
        if Self.isAhead(seen, of: now) {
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
/// the same name.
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

    private static func isFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private func entryTokens() throws -> [String] {
        try deletedNames().filter { !$0.hasPrefix(".") && Self.isFolder(entryFolder($0).url) }
    }

    /// Every entry whose record can be read, as it is on disk. Changes nothing.
    func storedEntries() -> [DeletedEntry] {
        ((try? entryTokens()) ?? []).compactMap { token in
            (try? entryFolder(token).contents(DeletedEntry.recordName)).flatMap { DeletedEntry(token: token, data: $0, naming: naming) }
        }
    }

    private func write(_ entry: DeletedEntry) throws {
        try entryFolder(entry.token).write(entry.serialized(naming), to: DeletedEntry.recordName)
    }

    // MARK: Settling

    private struct Settled {
        /// Wholly in Recently Deleted.
        var deleted: [DeletedEntry] = []
        /// A move or restore was cut off, and it could not be finished or undone now.
        var stuck: [DeletedEntry] = []
        /// Their record cannot be read or understood. They are kept.
        var unreadable = 0
        /// A record is there and could not be read just now.
        var isUnsure = false
        var restoredFiles: [String] = []
        var problems: [String] = []
    }

    /// Brings every entry in line with the list. All use of Recently Deleted starts here,
    /// so that nothing of a listed recording can be shown as deleted or be removed.
    private func settleEntries(_ rows: [JSONObject]) throws -> Settled {
        var settled = Settled()
        for token in try entryTokens() {
            let place = entryFolder(token)
            guard place.exists(DeletedEntry.recordName) else {
                // The record is written first and removed last. Without one the folder is empty.
                do { try removeEmptyEntry(place) } catch {
                    settled.unreadable += 1
                    settled.problems.append("An entry of Recently Deleted has no record and was kept: \(token)")
                }
                continue
            }
            let data: Data
            do { data = try place.contents(DeletedEntry.recordName) } catch {
                settled.unreadable += 1
                settled.isUnsure = true
                settled.problems.append("An entry of Recently Deleted could not be read and was kept: \(token): \(error.localizedDescription)")
                continue
            }
            guard let entry = DeletedEntry(token: token, data: data, naming: naming) else {
                settled.unreadable += 1
                settled.problems.append("An entry of Recently Deleted could not be understood and was kept: \(token)")
                continue
            }
            do {
                guard let deleted = try settle(entry, rows, &settled) else { continue }
                settled.deleted.append(deleted)
                let missing = deleted.files.filter { !place.exists($0.name) }.map(\.name)
                if !missing.isEmpty {
                    settled.problems.append("An entry of Recently Deleted is not complete and was kept: \(token): \(missing.joined(separator: ", "))")
                }
            } catch {
                settled.stuck.append(entry)
                settled.problems.append("An entry of Recently Deleted could not be settled: \(token): \(error.localizedDescription)")
            }
        }
        return settled
    }

    /// `nil` when the entry belongs to a listed recording. Its files are then back with it.
    private func settle(_ entry: DeletedEntry, _ rows: [JSONObject], _ settled: inout Settled) throws -> DeletedEntry? {
        var entry = entry
        let place = entryFolder(entry.token)
        let references = FileReferences(rows)
        if let plan = entry.plan {
            if isListed(plan.row, plan.files, in: place, rows) {
                // The restore became real.
                try finishReturn(plan.files, from: place, &settled)
                return nil
            }
            // It did not. A file that is there and missing here is the one that was moved.
            try takeBack(plan.files.filter { !references.contains($0.newName) }, into: place)
            entry.plan = nil
            // When this fails the old plan stays, and there is nothing left to undo by it.
            try? write(entry)
        }
        if isListed(entry.row, entry.ownPlaces, in: place, rows) {
            // The move never became real, or an older list is back.
            try finishReturn(entry.ownPlaces, from: place, &settled)
            return nil
        }
        // The move was cut off, and then the list was lost. The rest belongs here too, and
        // must not be imported as a new recording.
        let sizes = Dictionary(entry.files.map { ($0.name, $0.size) }, uniquingKeysWith: { first, _ in first })
        try takeBack(entry.ownPlaces.filter { !references.contains($0.name) && folder.info($0.name)?.size == sizes[$0.name] }, into: place)
        return entry
    }

    /// Whether the list has this very recording, and not another one that took its ID.
    /// Then its audio would be in both folders.
    private func isListed(_ row: JSONObject, _ files: [DeletedEntry.Plan.Move], in place: LibraryFolder, _ rows: [JSONObject]) -> Bool {
        let audio = RecordMapping.fileName(row, "audioPath")?.lowercased()
        guard rows.contains(where: {
            RecordMapping.id($0) == RecordMapping.id(row) && RecordMapping.sessionID($0) == RecordMapping.sessionID(row)
                && RecordMapping.fileName($0, "audioPath")?.lowercased() == audio
        }) else { return false }
        func isInBoth(_ file: DeletedEntry.Plan.Move) -> Bool { place.exists(file.name) && folder.exists(file.newName) }
        if let audio = files.first(where: { $0.newName.lowercased() == audio }) { return !isInBoth(audio) }
        return !files.contains(where: isInBoth)
    }

    /// Files that are in the recordings folder and missing in the entry go into the entry.
    private func takeBack(_ files: [DeletedEntry.Plan.Move], into place: LibraryFolder) throws {
        let moved = files.filter { !place.exists($0.name) && folder.info($0.newName) != nil }
        guard !moved.isEmpty else { return }
        for file in moved { try folder.move(file.newName, to: place, as: file.name) }
        try place.sync()
        try folder.sync()
    }

    /// Puts the files of a listed recording back, never over an existing file, and drops the entry.
    private func finishReturn(_ files: [DeletedEntry.Plan.Move], from place: LibraryFolder, _ settled: inout Settled) throws {
        for file in files where place.exists(file.name) {
            try place.move(file.name, to: folder, as: file.newName)
            settled.restoredFiles.append(file.newName)
        }
        // Also when an earlier run moved them: it may have ended before this.
        try folder.sync()
        try place.sync()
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
            guard !settled.isUnsure else { return nil }
            return Set(settled.stuck.flatMap { $0.files.map(\.name) + ($0.plan?.files.map(\.newName) ?? []) })
        } catch {
            report.problems.append("Recently Deleted could not be read: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Moving in

    public func delete(_ id: RecordingID) throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        func failure(_ error: any Error) -> LibraryError {
            error as? LibraryError ?? .writeFailed("The recording could not be deleted: \(error.localizedDescription)")
        }
        // Some of its files can still be in an entry that an earlier try could not undo.
        do {
            let stuck = try settleEntries(rows).stuck
            guard !stuck.contains(where: { RecordMapping.id($0.row) == id.rawValue || $0.plan?.id == id.rawValue }) else {
                throw LibraryError.writeFailed("An earlier change to this recording could not be finished yet.")
            }
        } catch { throw failure(error) }

        let row = rows.remove(at: index)
        let session = RecordMapping.sessionID(row)
        let leftovers = settleEarlierDeletes(try load())
        let earlierNote = try? folder.contents(DeletionNote.name)
        var isNoteReplaced = false
        let token = UUID().uuidString.lowercased()
        let place = entryFolder(token)
        var moved: [String] = []
        func putBack() {
            // What cannot be put back now stays in the entry for the next start.
            for name in moved.reversed() { try? place.move(name, to: folder, as: name) }
            if isNoteReplaced {
                // The list is the one that the earlier note is about.
                if let earlierNote { try? folder.write(earlierNote, to: DeletionNote.name) } else { try? folder.remove(DeletionNote.name) }
            }
            if (try? folder.sync()) != nil, Self.isFolder(place.url) { try? removeEmptyEntry(place) }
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
        try attempt {
            names = try ownedFiles(of: row, others: rows)
            let (named, others) = (FileReferences([row]), FileReferences(rows))
            let entry = DeletedEntry(
                token: token, deletedAt: now(), row: row,
                files: names.map { .init(name: $0, size: folder.info($0)?.size ?? 0) },
                sharedFiles: try folder.names().filter { named.contains($0) && others.contains($0) }
            )
            try makeFolder(directories.recentlyDeleted)
            repeatBackupChoice(directories.recentlyDeleted)
            try makeFolder(place.url)
            try write(entry)
        }
        try folder.hooks.cut(.entryWritten)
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
            // In doubt the next start decides by what the library says then.
            if case .notSaved = error { putBack() }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)
        if let session { try? folder.remove(CommitIntent.fileName(sessionID: session)) }
        do { try openIndex().remove(id.rawValue) } catch { discardIndex() }
        repeatBackupChoice(directories.recentlyDeleted)
        broadcaster.send(.deleted(id))
        broadcaster.send(.recentlyDeletedChanged)
    }

    // MARK: Showing

    public func recentlyDeleted() throws -> [DeletedRecording] {
        try start()
        let now = self.now()
        let entries = try settleEntries(try load()).deleted.compactMap { stored -> DeletedRecording? in
            var entry = stored
            entry.clock.settle(now)
            // When this fails the date shown is right all the same, and is written the next time.
            if entry != stored { try? write(entry) }
            let place = entryFolder(entry.token)
            let sizes = entry.files.compactMap { place.info($0.name)?.size }
            // Nothing of it is left to restore.
            guard entry.files.isEmpty || !sizes.isEmpty else { return nil }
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

    public func recentlyDeletedByteCount() throws -> Int64 {
        try start()
        return try deletedNames().reduce(0) { total, name in
            let place = entryFolder(name)
            guard Self.isFolder(place.url) else { return total + (deletedFolder.info(name)?.size ?? 0) }
            return try place.names().reduce(total) { $0 + (place.info($1)?.size ?? 0) }
        }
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
        let session = RecordMapping.sessionID(entry.row)
        var moved: [DeletedEntry.Plan.Move] = []
        func putBack() {
            for file in moved.reversed() { try? folder.move(file.newName, to: place, as: file.name) }
            // While a file is missing here, the plan says where it is.
            if (try? place.sync()) != nil, moved.allSatisfy({ place.exists($0.name) }) {
                try? folder.sync()
                entry.plan = nil
                try? write(entry)
            }
        }
        func attempt(_ step: () throws -> Void) throws {
            do { try step() } catch {
                putBack()
                throw error as? LibraryError ?? .writeFailed("The recording could not be restored: \(error.localizedDescription)")
            }
        }

        var plan = DeletedEntry.Plan(row: entry.row, files: [])
        try attempt {
            // An intent that outlived the recording would call the audio a discarded copy.
            if let session { try folder.remove(CommitIntent.fileName(sessionID: session)) }
            plan = try restorePlan(for: entry, rows)
            entry.plan = plan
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
            if case .notSaved = error { putBack() }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)
        // It is listed now. What fails from here on is done by the next start.
        try? removeEmptyEntry(place)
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
        let files = entry.ownPlaces.filter { place.exists($0.name) }
        let ids = Set(rows.map(RecordMapping.id))
        let references = FileReferences(rows)
        guard ids.contains(id) || files.contains(where: { folder.exists($0.newName) || references.contains($0.newName) }) else {
            return .init(row: entry.row, files: files)
        }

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
        let shared = Set(entry.sharedFiles.map { $0.lowercased() })
        guard case .object(var row) = Self.replacingFileNames(in: .object(entry.row), { name in
            // A missing file gets its new name too. The old one is another recording's now.
            shared.contains(name.lowercased()) ? name : newNames[name.lowercased()] ?? renamed(name)
        }) else { return .init(row: entry.row, files: files) }
        row["id"] = .string(newID)
        return .init(row: row, files: moves)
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

    public func deleteAllRecentlyDeleted() throws {
        try start()
        let rows = try load()
        finishRemovals()
        let settled = try settleEntries(rows)
        // Kept, because nobody can tell whether they are deleted.
        var failed = settled.stuck.count + settled.unreadable
        var removed = 0
        defer { if removed > 0 { broadcaster.send(.recentlyDeletedChanged) } }
        for entry in settled.deleted {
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

    /// The rename is the one decisive step. Before it nothing has changed. After it no part
    /// of the entry is looked at again except to be removed.
    private func removeForGood(_ entry: DeletedEntry, _ rows: [JSONObject]) throws {
        let removing = DeletedEntry.removingPrefix + entry.token
        do {
            // The entry itself will no longer say that a leftover capture is deleted.
            if let session = RecordMapping.sessionID(entry.row), !rows.contains(where: { RecordMapping.sessionID($0) == session }) {
                try rememberDeletedCapture(session)
            }
            try deletedFolder.move(entry.token, to: deletedFolder, as: removing)
            do { try deletedFolder.sync() } catch {
                // Not known to be on disk. Removing files now could leave half an entry.
                try? deletedFolder.rename(removing, to: entry.token)
                throw error
            }
        } catch {
            throw LibraryError.writeFailed("The recording could not be removed: \(error.localizedDescription)")
        }
        try folder.hooks.cut(.removalDecided)
        try removeContents(removing)
        repeatBackupChoice(directories.recentlyDeleted)
    }

    /// What cannot be removed now is tried again at the next start and the next check.
    private func removeContents(_ removing: String) throws {
        let place = entryFolder(removing)
        for (index, name) in ((try? place.names()) ?? []).enumerated() {
            try? place.remove(name)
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
