#if DEBUG
import AVCore
import Foundation

/// Items for "Needs attention", made for looking at them.
@MainActor
struct AttentionFixture {
    enum Kept {
        case nothing, one, unsaved, everything, lastOnes, leftovers
        /// Items that were shown and have left.
        case leaving
        /// Real folders, read by the real recorder and the real library: one capture that
        /// was cut off, one entry of Recently Deleted that cannot be read, or all that can
        /// be made without a fault of the system.
        case realCapture, realEntry, realMix

        var isReal: Bool { self == .realCapture || self == .realEntry || self == .realMix }
    }

    /// What must be there before the services look for the first time.
    static func leaveCaptures(_ kept: Kept, in directories: AppDirectories) async throws {
        guard kept == .realCapture || kept == .realMix else { return }
        try await RecordDebugStage.leaveCapture(in: directories)
        guard kept == .realMix else { return }
        try write("?", to: directories.captures.appending(path: "damaged.capture/manifest.json"))
        try write("{\"schemaVersion\": 99}", to: directories.captures.appending(path: "newer.capture/manifest.json"))
        try write("x", to: directories.recordings.appending(path: "notes.bin"))
        try write("[", to: directories.recordings.appending(path: "meetings.corrupt.20261220T101500Z.json"))
    }

    /// Spoils two of the library's recordings.
    static func spoil(_ kept: Kept, _ library: any RecordingLibrary, in directories: AppDirectories, deleting: RecordingID, missing: RecordingID) async throws {
        guard kept == .realEntry || kept == .realMix else { return }
        try await library.delete(deleting)
        if let entry = try await library.recentlyDeleted().first {
            try write("[1", to: directories.recentlyDeleted.appending(path: "\(entry.id)/.entry.json"))
        }
        if kept == .realMix { try FileManager.default.removeItem(at: await library.audioURL(for: missing)) }
    }

    private static func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    let recorder: PreviewRecorder
    let library: PreviewLibrary
    let model: NeedsAttentionModel
    /// A recording that is in the library.
    let saved: RecordingID

    func show(_ kept: Kept) async throws {
        switch kept {
        case .nothing, .realCapture, .realEntry, .realMix: break
        case .one: await recorder.set(kept: KeptCaptures(captures: [cutOff]))
        case .unsaved:
            await recorder.set(kept: KeptCaptures(captures: [cutOff, saveFailed, noAudio]))
            await library.set(found: LibraryAttention(items: [.unreadableDeletedRecordings([entry])]))
        case .everything:
            await recorder.set(kept: KeptCaptures(captures: [cutOff, saveFailed, unreadable, noAudio, newer, unknown]))
            await library.set(found: LibraryAttention(
                items: [.listDamaged(problem: "Unexpected end of file at line 214.", backupName: nil, recordingsKept: 2)] + findings,
                importedAtStart: [saved]
            ))
        case .lastOnes:
            await library.set(found: LibraryAttention(items: [
                .libraryUnreadable(reason: "The file “meetings.json” couldn’t be opened."),
                .listDamaged(problem: "Unexpected end of file at line 214.", backupName: "meetings.damaged-20261225-140312.json", recordingsKept: 1),
            ] + findings))
        case .leftovers:
            await library.set(found: LibraryAttention(items: Array(findings.dropFirst())))
        case .leaving:
            await recorder.set(kept: KeptCaptures(captures: [cutOff, saveFailed, noAudio, unknown]))
            await library.set(found: LibraryAttention(items: [.unreadableDeletedRecordings([entry])]))
        }
        await model.load()
        guard kept == .leaving else { return }
        await recorder.set(kept: KeptCaptures(captures: [], settled: [
            SettledCapture(id: cutOff.id, outcome: .saved(saved)), SettledCapture(id: saveFailed.id, outcome: .discarded),
            SettledCapture(id: noAudio.id, outcome: .empty),
        ]))
        await model.load()
        await model.removeUnreadable(entry)
    }

    private var findings: [LibraryAttentionItem] {
        let missing = Recording(id: RecordingID("missing"), title: "Choir rehearsal", date: ago(hours: 200), duration: 2_712, transcription: .completed)
        return [
            .audioMissing(missing), .filesKeptInDoubt(count: 3, byteCount: 48_200_000),
            .unreadableDeletedRecordings([entry, UnreadableDeletedEntry(id: DeletedRecordingID("other"))]),
            .unfinishedWork(["remove-20261224_181500: meeting_20261224_181500.opus is in use"]),
            .earlierDamagedLists(count: 2, byteCount: 41_000),
        ]
    }

    private var entry: UnreadableDeletedEntry {
        UnreadableDeletedEntry(id: DeletedRecordingID("entry"), byteCount: 12_400_000, lastChanged: ago(hours: 420))
    }
    private var cutOff: KeptCapture {
        capture("a1", .cutOff, hours: 3, seconds: 731, bytes: 70_400_000, recover: true, export: true)
    }
    private var saveFailed: KeptCapture {
        capture("b2", .saveFailed, hours: 2, seconds: 5_640, bytes: 541_000_000, audioOnly: true, recover: true, export: true)
    }
    private var unreadable: KeptCapture { capture("c3", .unreadable) }
    private var noAudio: KeptCapture { capture("d4", .noAudioFound, hours: 60, bytes: 3_100) }
    private var newer: KeptCapture { capture("e5", .newerVersion, bytes: 22_000_000) }
    private var unknown: KeptCapture {
        capture("f6", .libraryUnavailable, hours: 1, seconds: 95, bytes: 9_100_000, export: true, deletion: .libraryUnavailable)
    }

    private func ago(hours: Double) -> Date { .now.addingTimeInterval(-hours * 3600) }

    private func capture(
        _ id: String, _ condition: KeptCapture.Condition, hours: Double? = nil, seconds: Double? = nil, bytes: Int64? = nil,
        audioOnly: Bool? = nil, recover: Bool = false, export: Bool = false, deletion: KeptCapture.Deletion = .allowed
    ) -> KeptCapture {
        KeptCapture(
            id: CaptureSessionID(rawValue: id), condition: condition, startedAt: hours.map { ago(hours: $0) }, audioDuration: seconds,
            byteCount: bytes, audioOnly: audioOnly, canRecover: recover, canExportRawAudio: export, deletion: deletion,
            location: "captures/\(id).capture"
        )
    }
}
#endif
