import AVCore
import Foundation
import SwiftUI

/// What is being done with an item.
enum AttentionWork: Equatable {
    case idle
    /// The audio is encoded again and saved.
    case recovering
    /// A copy of the raw audio is being written.
    case exporting
    case deleting
    /// The last thing asked for did not happen, and why. The item is still here.
    case failed(RecordWording.Message)

    var isBusy: Bool { self == .recovering || self == .exporting || self == .deleting }
}

/// A kept capture and what is being done with it.
struct KeptCaptureItem: Identifiable, Equatable {
    var capture: KeptCapture
    var state = AttentionWork.idle
    var id: CaptureSessionID { capture.id }

    /// Its audio was never saved. The recovery sheet offers these and no others.
    var isUnsaved: Bool { capture.condition == .cutOff || capture.condition == .saveFailed }
}

/// One finding of the library. Entries of Recently Deleted that cannot be read are
/// decided one by one, so each is a finding of its own.
struct LibraryFinding: Identifiable, Equatable {
    var item: LibraryAttentionItem
    var id: String { unreadable.map { Self.id(of: $0.id) } ?? item.id }

    var unreadable: UnreadableDeletedEntry? {
        if case .unreadableDeletedRecordings(let entries) = item { entries.first } else { nil }
    }

    /// Something to know that never goes away and asks for nothing. It is not counted:
    /// a number that stays for good would hide the ones that matter.
    var isInformation: Bool {
        if case .earlierDamagedLists = item { true } else { false }
    }

    static func id(of entry: DeletedRecordingID) -> String { "unreadable-deleted-\(entry.rawValue)" }

    static func all(in found: LibraryAttention) -> [LibraryFinding] {
        found.items.flatMap { item in
            if case .unreadableDeletedRecordings(let entries) = item {
                entries.map { LibraryFinding(item: .unreadableDeletedRecordings([$0])) }
            } else {
                [LibraryFinding(item: item)]
            }
        }
    }
}

/// Why something is no longer under "Needs attention". Kept until the user dismisses
/// it or the app is closed.
struct AttentionNotice: Identifiable, Equatable {
    enum Subject: Equatable {
        case capture(KeptCapture)
        case library(LibraryFinding)

        /// Also names the item itself, so that a notice goes when its item is back.
        var key: String {
            switch self {
            case .capture(let capture): "capture-\(capture.id.rawValue)"
            case .library(let finding): finding.id
            }
        }
    }

    enum Outcome: Equatable {
        case recovered(StoppedRecording)
        case deleted
        case alreadySaved(RecordingID)
        /// It was saved, and the user deleted that recording.
        case recordingDeleted
        /// It held no audio.
        case empty
        case libraryReadable
        case audioIsBack(RecordingID)
        case movedToRecentlyDeleted
        /// An entry of Recently Deleted that could not be read was removed by the user.
        case entryRemoved
        /// It can be read, and Recently Deleted lists it.
        case entryReadable
        /// It is not in Recently Deleted any more, and not by this app's "Remove anyway".
        case entryGone
        /// No service gave a reason.
        case unexplained
    }

    let id: Int
    /// As it was last shown.
    let subject: Subject
    var outcome: Outcome
    /// The user asked to delete or remove it, and that is not why it is gone.
    var nothingWasDeleted = false
    /// The error of the action it left with, when there was one. Technical.
    var detail: String?

    var recordingID: RecordingID? {
        switch outcome {
        case .recovered(let recording): recording.recordingID
        case .alreadySaved(let id), .audioIsBack(let id): id
        default: nil
        }
    }
}

/// What is on the device and is not an ordinary listed recording. One for the whole
/// app: the section in History, the number on its tab and the recovery sheet all read
/// this, so they cannot disagree.
///
/// The recorder and the library own the facts. This only repeats their last answer,
/// remembers what the user started, and says why something is gone.
@MainActor
@Observable
final class NeedsAttentionModel {
    private(set) var captures: [KeptCaptureItem] = []
    private(set) var library = LibraryAttention()
    private(set) var findings: [LibraryFinding] = []
    /// Entries of Recently Deleted the user wants removed.
    private var removals: [DeletedRecordingID: AttentionWork] = [:]
    /// Newest first.
    private(set) var notices: [AttentionNotice] = []
    private(set) var isChecking = false
    /// When the user last asked for another look.
    private(set) var checkedAt: Date?
    private var dismissedImports: Set<RecordingID> = []

    let device: String
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private var subscriptions: [Task<Void, Never>] = []
    @ObservationIgnored private var lastNotice = 0
    /// Answers can overtake each other, and one asked for before an action must not
    /// undo it: only an answer asked for after the last one that counted is used.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var answered = 0
    /// The library's findings as last known. While the library cannot be read it
    /// cannot repeat them, and that does not mean that they are settled.
    @ObservationIgnored private var knownFindings: [LibraryFinding] = []

    init(
        services: AppServices,
        device: String? = nil,
        announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) {
        self.services = services
        self.device = device ?? RecordWording.device
        self.announce = announce
    }

    isolated deinit { for task in subscriptions { task.cancel() } }

    // MARK: - What is shown

    /// The number on the tab and in the header. Notices and mere information need nothing.
    var count: Int { captures.count + findings.count { !$0.isInformation } }

    var unsaved: [KeptCaptureItem] { captures.filter(\.isUnsaved) }

    /// Recordings added at this launch from files, until the user has dismissed the note.
    var importedCount: Int { Set(library.importedAtStart).subtracting(dismissedImports).count }

    var isEmpty: Bool { captures.isEmpty && findings.isEmpty && notices.isEmpty && importedCount == 0 }

    /// The newest notice. A later one has a higher number.
    var newestNotice: Int { lastNotice }

    func dismiss(_ notice: AttentionNotice) { notices.removeAll { $0.id == notice.id } }
    func dismissImported() { dismissedImports.formUnion(library.importedAtStart) }

    // MARK: - Following the services

    var isFollowing: Bool { !subscriptions.isEmpty }

    /// Reads everything and keeps it current from now on.
    func follow() {
        guard !isFollowing else { return }
        let (recorder, library) = (services.recorder, services.library)
        subscriptions = [
            Task { [weak self] in
                // Subscribed before the first read, so that nothing falls in between. The first
                // value only says to read everything.
                let changes = await library.changes().dropFirst()
                await self?.load()
                for await _ in changes { await self?.load() }
            },
            Task { [weak self] in
                var wasOpen = false
                for await status in await recorder.statusStream() {
                    if wasOpen, status.phase == .idle { await self?.load() }
                    wasOpen = status.phase != .idle
                }
            },
            Task { [weak self] in
                for await event in await recorder.eventStream() {
                    switch event {
                    case .endedEarly, .endedEarlyUnsaved: await self?.load()
                    case .interrupted, .resumedAfterInterruption, .interruptionEndedByPause, .discarded: break
                    }
                }
            },
        ]
    }

    /// The user asked for another look.
    func checkAgain() async {
        guard !isChecking else { return }
        isChecking = true
        await load()
        isChecking = false
        checkedAt = .now
    }

    func load() async {
        asked += 1
        let turn = asked
        async let kept = services.recorder.keptCaptures()
        async let found = services.library.attention()
        let (captures, library) = await (kept, withoutPaths(found))
        let outcomes = await outcomes(captures, library)
        guard turn > answered else { return }
        answered = turn
        show(captures, library, outcomes)
    }

    /// What became of everything that was shown and is missing in the new answers.
    private func outcomes(_ kept: KeptCaptures, _ found: LibraryAttention) async -> [String: AttentionNotice.Outcome] {
        var outcomes: [String: AttentionNotice.Outcome] = [:]
        let present = Set(kept.captures.map(\.id))
        let settled = Dictionary(kept.settled.map { ($0.id, $0.outcome) }, uniquingKeysWith: { _, last in last })
        for item in captures where !present.contains(item.id) {
            outcomes[AttentionNotice.Subject.capture(item.capture).key] = switch settled[item.id] {
            case .saved(let id): .alreadySaved(id)
            case .recordingDeleted: .recordingDeleted
            case .discarded: .deleted
            case .empty: .empty
            // The recorder does not say. The library may know.
            case nil:
                switch try? await services.library.recordingID(forCapture: item.id) {
                case .saved(let id): .alreadySaved(id)
                case .deleted: .recordingDeleted
                case .notSaved, .audioLost, nil: .unexplained
                }
            }
        }
        for finding in departed(in: found) { outcomes[finding.id] = await outcome(of: finding) }
        return outcomes
    }

    private func departed(in found: LibraryAttention) -> [LibraryFinding] {
        guard !found.isUnreadable else { return [] }
        let present = Set(LibraryFinding.all(in: found).map(\.id))
        return knownFindings.filter { !present.contains($0.id) }
    }

    private func outcome(of finding: LibraryFinding) async -> AttentionNotice.Outcome {
        if let entry = finding.unreadable { return await outcome(of: entry.id) ?? .unexplained }
        switch finding.item {
        case .libraryUnreadable:
            return .libraryReadable
        case .audioMissing(let recording):
            // It is listed, and the library no longer misses its audio.
            if let listed = try? await services.library.recording(recording.id) { return .audioIsBack(listed.id) }
            let deleted = try? await services.library.recentlyDeleted()
            return deleted?.contains { $0.recording.id == recording.id } == true ? .movedToRecentlyDeleted : .unexplained
        default:
            return .unexplained
        }
    }

    /// `nil` while the entry is still there unread, and when that cannot be told.
    private func outcome(of entry: DeletedRecordingID) async -> AttentionNotice.Outcome? {
        guard let unreadable = try? await services.library.unreadableRecentlyDeleted(),
              let readable = try? await services.library.recentlyDeleted(),
              !unreadable.contains(where: { $0.id == entry })
        else { return nil }
        return readable.contains { $0.id == entry } ? .entryReadable : .entryGone
    }

    private func show(_ kept: KeptCaptures, _ found: LibraryAttention, _ outcomes: [String: AttentionNotice.Outcome]) {
        let shown = captures
        let present = Set(kept.captures.map(\.id))
        var items = kept.captures.map { capture in
            var item = KeptCaptureItem(capture: capture)
            // What the user is told about an action stays, unless the capture is another one now.
            if let old = shown.first(where: { $0.id == capture.id }), old.state.isBusy || old.capture == capture {
                item.state = old.state
            }
            return item
        }
        for item in shown where !present.contains(item.id) {
            let outcome = outcomes["capture-\(item.id.rawValue)"] ?? .unexplained
            // The recorder does not list a capture it is working on. And when it could not look at
            // everything, one that nobody accounts for may still be there.
            if item.state.isBusy || (outcome == .unexplained && !kept.isComplete) { items.append(item) } else { add(.capture(item.capture), outcome) }
        }
        captures = items.sorted {
            ($0.capture.startedAt ?? .distantFuture, $0.id.rawValue) < ($1.capture.startedAt ?? .distantFuture, $1.id.rawValue)
        }

        for finding in departed(in: found) { add(.library(finding), outcomes[finding.id] ?? .unexplained) }
        let new = LibraryFinding.all(in: found)
        let current = Set(new.map(\.id))
        knownFindings = found.isUnreadable ? knownFindings.filter { !current.contains($0.id) } + new : new
        library = found
        findings = new

        // What is back has not left.
        let keys = Set(captures.map { AttentionNotice.Subject.capture($0.capture).key }).union(current)
        notices.removeAll { keys.contains($0.subject.key) }
    }

    private func add(
        _ subject: AttentionNotice.Subject, _ outcome: AttentionNotice.Outcome, nothingWasDeleted: Bool = false, detail: String? = nil
    ) {
        lastNotice += 1
        let notice = AttentionNotice(
            id: lastNotice, subject: subject, outcome: outcome, nothingWasDeleted: nothingWasDeleted, detail: detail
        )
        notices.removeAll { $0.subject.key == subject.key }
        notices.insert(notice, at: 0)
        // Without what it is about: the app may be locked.
        announce(AttentionWording.text(for: notice))
    }

    // MARK: - Actions

    func recover(_ id: CaptureSessionID) async {
        guard let item = item(id), item.capture.canRecover, begin(.recovering, id) else { return }
        do {
            let recording = try await services.recorder.recover(id)
            settle(id, .recovered(recording))
            // The engine chosen when it was recorded, if there was one.
            _ = await TranscriptionHandoff(library: services.library, transcription: services.transcription)
                .run(recording.recordingID, origin: .person)
            await load()
        } catch {
            await failed(id, error, during: .recover)
        }
    }

    /// Deletes a capture for good. The user has confirmed.
    /// - Parameter asked: the capture as the question described it.
    func delete(_ asked: KeptCapture) async {
        let id = asked.id
        guard item(id) != nil, begin(.deleting, id) else { return }
        // The facts can have changed since they were shown.
        if let refusal = AttentionWording.refusal(asked: asked, now: await services.recorder.keptCaptures().captures.first { $0.id == id }) {
            return await stay(id, refusal, asked: asked)
        }
        do {
            try await services.recorder.discardRecoverable(id)
            settle(id, .deleted)
            await load()
        } catch {
            await failed(id, error, during: .discardRecovered)
        }
    }

    /// Writes a copy of the raw audio into `folder`. The capture stays as it is.
    func exportRawAudio(of id: CaptureSessionID, to folder: URL) async throws(RawAudioExportError) -> RawAudioExport {
        guard let item = item(id) else { throw .notFound }
        guard item.capture.canExportRawAudio, begin(.exporting, id) else { throw .inUse }
        let result: Result<RawAudioExport, RawAudioExportError>
        do { result = .success(try await services.recorder.exportRawAudio(of: id, to: folder)) } catch { result = .failure(error) }
        set(.idle, id)
        await load()
        return try result.get()
    }

    func work(on entry: DeletedRecordingID) -> AttentionWork { removals[entry] ?? .idle }

    /// "Remove anyway": removes for good an entry of Recently Deleted that cannot be
    /// read. The user has confirmed. The library refuses when it can be read by now.
    func removeUnreadable(_ entry: UnreadableDeletedEntry) async {
        guard !work(on: entry.id).isBusy else { return }
        removals[entry.id] = .deleting
        var refused = false
        var detail: String?
        do {
            try await services.library.removeUnreadableDeleted(entry.id)
            leave(entry, .entryRemoved)
            return await load()
        } catch LibraryError.notInRecentlyDeleted {
            refused = true
        } catch {
            detail = withoutPaths(HistoryText.message(for: error))
        }
        if let outcome = await outcome(of: entry.id) {
            leave(entry, outcome, nothingWasDeleted: refused, detail: detail)
        } else {
            let message = AttentionWording.notRemoved(detail)
            removals[entry.id] = .failed(message)
            announce("\(message.title). \(message.detail)")
        }
        await load()
    }

    private func leave(
        _ entry: UnreadableDeletedEntry, _ outcome: AttentionNotice.Outcome, nothingWasDeleted: Bool = false, detail: String? = nil
    ) {
        let finding = LibraryFinding(item: .unreadableDeletedRecordings([entry]))
        removals[entry.id] = nil
        findings.removeAll { $0.id == finding.id }
        knownFindings.removeAll { $0.id == finding.id }
        answered = asked
        add(.library(finding), outcome, nothingWasDeleted: nothingWasDeleted, detail: detail)
    }

    private func item(_ id: CaptureSessionID) -> KeptCaptureItem? { captures.first { $0.id == id } }

    private func begin(_ state: AttentionWork, _ id: CaptureSessionID) -> Bool {
        guard let item = item(id), !item.state.isBusy else { return false }
        set(state, id)
        return true
    }

    private func set(_ state: AttentionWork, _ id: CaptureSessionID) {
        guard let index = captures.firstIndex(where: { $0.id == id }) else { return }
        captures[index].state = state
    }

    /// An action has taken the capture away.
    private func settle(_ id: CaptureSessionID, _ outcome: AttentionNotice.Outcome) {
        guard let item = item(id) else { return }
        captures.removeAll { $0.id == id }
        answered = asked
        add(.capture(item.capture), outcome)
    }

    private func failed(_ id: CaptureSessionID, _ error: RecorderError, during action: RecordWording.Action) async {
        var message = RecordWording.message(for: error, during: action, device: device)
            // The recorder says "superseded" for a capture that is saved, and for one that is in use.
            ?? AttentionWording.inUse(deleting: action == .discardRecovered)
        message.detail = withoutPaths(message.detail)
        var detail: String?
        if case .saveFailed(let reason) = error { detail = withoutPaths(reason.text) }
        await stay(id, message, asked: action == .discardRecovered ? item(id)?.capture : nil, detail: detail)
    }

    /// Nothing happened, as far as the action goes. What is on the disk decides whether
    /// the capture is still here to say so.
    /// - Parameter asked: the capture as it was, when the action was a delete.
    private func stay(_ id: CaptureSessionID, _ message: RecordWording.Message, asked before: KeptCapture?, detail: String? = nil) async {
        set(.idle, id)
        answered = asked
        await load()
        if let now = item(id)?.capture {
            // A second look can have found what the first did not. That says more than the error.
            let message = before.flatMap { AttentionWording.refusal(asked: $0, now: now) } ?? message
            set(.failed(message), id)
            announce("\(message.title). \(message.detail)")
        } else if let index = notices.firstIndex(where: { $0.subject.key == "capture-\(id.rawValue)" }) {
            switch notices[index].outcome {
            case .alreadySaved: notices[index].nothingWasDeleted = before != nil
            case .deleted, .unexplained: notices[index].detail = detail
            default: break
            }
        }
    }

    // MARK: - Paths

    /// The services' own words can name a file. Only its place below the app's storage
    /// is of any use to the user.
    private func withoutPaths(_ text: String) -> String {
        [services.directories.root, FileManager.default.temporaryDirectory].reduce(text) { text, folder in
            let path = folder.path(percentEncoded: false)
            let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
            let encoded = folder.path(percentEncoded: true)
            let trimmedEncoded = encoded.count > 1 && encoded.hasSuffix("/") ? String(encoded.dropLast()) : encoded
            return ["file://\(trimmedEncoded)/", "file:///private\(trimmedEncoded)/", "/private\(trimmed)/", "\(trimmed)/",
                    "/private\(trimmed)", trimmed].reduce(text) { $0.replacingOccurrences(of: $1, with: "") }
        }
    }

    private func withoutPaths(_ found: LibraryAttention) -> LibraryAttention {
        var found = found
        found.items = found.items.map { item in
            switch item {
            case .libraryUnreadable(let reason): .libraryUnreadable(reason: withoutPaths(reason))
            case .listDamaged(let problem, let backup, let kept):
                .listDamaged(problem: withoutPaths(problem), backupName: backup, recordingsKept: kept)
            case .unfinishedWork(let texts): .unfinishedWork(texts.map { withoutPaths($0) })
            default: item
            }
        }
        return found
    }
}

private extension LibraryAttention {
    var isUnreadable: Bool {
        items.contains { if case .libraryUnreadable = $0 { true } else { false } }
    }
}
