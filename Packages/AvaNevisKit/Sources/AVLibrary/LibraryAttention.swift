import AVCore
import Foundation

/// See `FileRecordingLibrary.entryState`.
struct EntryState {
    /// Entries whose interrupted move could neither be finished nor undone.
    var stuck: Set<String> = []
    /// Without those about entries that cannot be read: these are counted.
    var problems: [String] = []
    /// All that the start report has about entries. `problems` is newer.
    var problemsAtStart: Set<String> = []
}

/// "Needs attention": what is on disk and is not an ordinary listed recording.
///
/// | In the recordings folder | Reported as |
/// |---|---|
/// | files set aside (`.<name>.deleting.<n>`) that stay | `filesKeptInDoubt` |
/// | a copy of a capture that is gone, never listed | `filesKeptInDoubt`; it goes once the list can be trusted |
/// | files that no recording lists, that carry no listed name and cannot be imported | `filesKeptInDoubt` |
/// | audio that is never imported because a listed transcript has its name | `filesKeptInDoubt` |
/// | `meetings.corrupt.*.json` of an earlier start | `earlierDamagedLists` |
/// | a copy of a capture that is still there | by the recorder, with its capture |
/// | files of an entry that cannot be read | with the entry, `unreadableDeletedRecordings` |
/// | notes of this library (names begin with a dot) | nothing: they hold no audio and no text |
///
/// An importable audio file that nothing lists is added at the next start.
extension FileRecordingLibrary {
    /// Changes nothing on disk, except that it opens the library when nothing else has.
    ///
    /// `async` although it never waits: otherwise a caller that has this very type would get
    /// the default of the protocol, which says that all is well.
    public func attention() async -> LibraryAttention {
        var result = LibraryAttention(
            recordingsLocation: directories.recordings.lastPathComponent,
            recentlyDeletedLocation: directories.recentlyDeleted.lastPathComponent
        )
        let report: LibraryStartupReport
        let rows: [JSONObject]
        let damage: LibraryStartupReport.Damage?
        let names: [String]
        do {
            report = try start()
            (rows, damage) = try peek()
            names = try folder.names()
        } catch {
            result.items = [.libraryUnreadable(reason: Self.text(error))]
            return result
        }
        let listed = Set(rows.map(RecordMapping.id))
        result.importedAtStart = report.imported.filter { listed.contains($0.rawValue) }

        if let damage {
            result.items.append(.listDamaged(problem: damage.problem, backupName: damage.backupName, recordingsKept: damage.recordingsKept))
        }
        // The same test that tells the recorder whether a capture is still needed.
        result.items += rows.filter { !hasWholeAudio($0) }.map { .audioMissing(recording($0)) }

        var problems = report.problems.filter { !entryState.problemsAtStart.contains($0) } + entryState.problems
        var held: Set<String>? = nil
        do {
            let unreadable = try unreadableEntries(rows)
            held = unreadable.held
            if !unreadable.entries.isEmpty { result.items.append(.unreadableDeletedRecordings(unreadable.entries)) }
            if unreadable.beingRemoved > 0 {
                problems.append("Files of \(unreadable.beingRemoved) recordings removed for good could not be removed yet.")
            }
        } catch {
            let problem = "Recently Deleted could not be read: \(Self.text(error))"
            if !problems.contains(problem) { problems.append(problem) }
        }

        let kept = leftoversKept(rows, isDamaged: damage != nil) + strayFiles(names, rows, held: held)
        if !kept.isEmpty {
            result.items.append(.filesKeptInDoubt(count: kept.count, byteCount: byteCount(kept)))
        }
        let earlier = names.filter { Self.isLibraryFile($0) && $0 != LibraryFolder.libraryName && $0 != damage?.backupName && folder.info($0) != nil }
        if !earlier.isEmpty { result.items.append(.earlierDamagedLists(count: earlier.count, byteCount: byteCount(earlier))) }
        if !problems.isEmpty { result.items.append(.unfinishedWork(problems)) }
        return result
    }

    private func byteCount(_ names: [String]) -> Int64 { names.reduce(0) { $0 + (folder.info($1)?.size ?? 0) } }

    /// Files that hold something and that nothing on disk explains. While `held` is not
    /// known none is named: each could belong to an entry of Recently Deleted.
    private func strayFiles(_ names: [String], _ rows: [JSONObject], held: Set<String>?) -> [String] {
        guard let held else { return [] }
        let references = FileReferences(rows)
        let copies = unfinishedCopies(rows)
        // The next start adds these, with what carries their name.
        let coming = Set(names.filter { isImportable($0) && !copies.abandoned.contains($0) && !isNoteBlocked($0) }.map { DesktopNaming.stem($0).lowercased() })
            .subtracting(Self.listedStems(rows))
        return names.filter { name in
            guard !name.hasPrefix("."), !Self.isLibraryFile(name), let size = folder.info(name)?.size, size > 0,
                  !references.contains(name), !isAttachedToListedAudio(name, rows),
                  !held.contains(name), !copies.ofCaptures.contains(name)
            else { return false }
            return copies.abandoned.contains(name) || !coming.contains { name.lowercased().hasPrefix("\($0).") }
        }
    }

    /// Something that is no file has the name of its note, so the import leaves it out.
    private func isNoteBlocked(_ audio: String) -> Bool {
        let note = "\(DesktopNaming.stem(audio)).md"
        return folder.exists(note) && folder.info(note) == nil
    }

    /// For people, and without the path that the description of a system error has.
    static func text(_ error: any Error) -> String {
        switch error {
        case LibraryError.damaged(let reason), LibraryError.writeFailed(let reason): reason
        case let error as LibraryError: "\(error)"
        default: error.localizedDescription
        }
    }
}
