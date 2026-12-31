import AVCore
import Foundation

/// Where an import is. The model changes it, and `ImportDisplay` says what it looks like.
struct ImportState: Equatable {
    /// Where a file has to come from before it can be read.
    enum Source: Equatable, Sendable { case iCloud, photos, elsewhere }

    enum Stage: Equatable {
        case idle
        /// `fraction` is `nil` while the system does not say how far it is.
        case fetching(Source, fraction: Double?)
        case checking
        /// The user decides.
        case confirming
        case importing(ImportProgress)
    }

    var stage = Stage.idle
    /// The file's name without its ending, as soon as it is known.
    var name: String?
    var candidate: ImportCandidate?
    /// How much of the sound is done. It stays while the import waits for a recording.
    var fraction: Double?
    var isCancelling = false
    /// The recorder is anything but idle. It always goes first.
    var recorderIsBusy = false
}

/// What the Import tab shows, and nothing else decides it.
struct ImportDisplay: Equatable {
    struct Status: Equatable {
        enum Indicator: Equatable {
            /// Something moves, and nobody knows for how long.
            case spinner
            case bar(Double)
            /// It stands still, with how far it got.
            case waiting(Double?)
        }

        var text: String
        var indicator: Indicator
    }

    struct Note: Equatable {
        var text: String
        var tone: StatusLine.Tone
        var symbol: String?
        var leadsToSettings = false
    }

    struct Start: Equatable {
        var title: String
        var isEnabled: Bool
    }

    enum Cancel: Equatable {
        case shown
        case disabled
        /// Too late for it. Its room stays, so that nothing moves.
        case roomOnly
    }

    /// The two buttons, and below them why they cannot be used or what is not set up.
    var showsSources = false
    var canChoose = false
    var idleNote: Note?

    /// The choices for the file.
    var showsChoices = false
    var spaceNote: Note?
    var languageNote: Note?
    /// Why the import cannot be started, when it is not the space.
    var startNote: Note?
    var start: Start?

    var status: Status?
    var cancel: Cancel?

    /// - Parameter plan: what will happen to the recording with the chosen language.
    ///   `nil` until that was found out.
    init(_ state: ImportState, plan: AfterStopPlan?, audioOnly: Bool, device: String) {
        let recording = Note(text: ImportWording.recordingFirst, tone: .neutral, symbol: "mic")
        status = Self.status(of: state)
        switch state.stage {
        case .idle:
            showsSources = true
            canChoose = !state.recorderIsBusy
            idleNote = state.recorderIsBusy ? recording : plan.flatMap { ImportWording.setup($0, device: device) }
        case .confirming:
            showsChoices = true
            cancel = .shown
            let fits = state.candidate?.fits ?? false
            if let candidate = state.candidate, !fits {
                spaceNote = Note(text: ImportWording.noRoom(candidate, device: device), tone: .warning)
            }
            if state.recorderIsBusy { startNote = recording }
            if !audioOnly, let plan { languageNote = ImportWording.choice(plan, device: device) }
            start = Start(title: ImportWording.start(audioOnly: audioOnly, plan: plan), isEnabled: fits && !state.recorderIsBusy)
        case .fetching, .checking:
            cancel = .shown
        case .importing(.saving):
            cancel = .roomOnly
        case .importing:
            cancel = state.isCancelling ? .disabled : .shown
        }
    }

    static func status(of state: ImportState) -> Status? {
        if state.isCancelling { return Status(text: ImportWording.cancelling, indicator: .spinner) }
        return switch state.stage {
        case .idle, .confirming: nil
        case .fetching(let source, let fraction):
            Status(text: ImportWording.fetching(source), indicator: fraction.map { .bar($0) } ?? .spinner)
        case .checking: Status(text: ImportWording.checking, indicator: .spinner)
        case .importing(.converting): Status(text: ImportWording.importing, indicator: state.fraction.map { .bar($0) } ?? .spinner)
        case .importing(.waitingForRecording): Status(text: ImportWording.waiting, indicator: .waiting(state.fraction))
        case .importing(.saving): Status(text: ImportWording.saving, indicator: .spinner)
        }
    }

    /// `nil` when the length is not known, or what is known makes no sense.
    static func fraction(_ seconds: TimeInterval, of total: TimeInterval?) -> Double? {
        guard let total, total > 0, total.isFinite, seconds.isFinite else { return nil }
        return min(1, max(0, seconds / total))
    }
}

/// What the last import came to, until it is dismissed or the next file is chosen.
enum ImportResult: Equatable {
    struct Saved: Equatable {
        var recording: ImportedRecording
        /// What it asked for when it was saved, or was given since.
        var request: TranscriptionRequest?
        /// `nil` while it is being found out.
        var transcription: TranscriptionOutcome?
    }

    case saved(Saved)
    /// One sentence. Nothing was saved.
    case refused(String)
    /// The titles of imports that an earlier run of the app did not finish.
    case unfinished([String])
}

extension RecordNoticeContent {
    init(_ result: ImportResult, text: TextState? = nil, device: String, canOpenHistory: Bool) {
        switch result {
        case .saved(let saved):
            self = .saved(
                title: ImportWording.saved,
                caution: saved.recording.isSilent ? (line: ImportWording.silent, detail: ImportWording.silent) : nil,
                outcome: saved.transcription, text: text, device: device, canOpenHistory: canOpenHistory
            )
        case .refused(let sentence):
            self = .card(.error, title: ImportWording.refused, detail: sentence, actions: [.dismiss])
        case .unfinished(let titles):
            self = .card(.warning, title: ImportWording.unfinished(titles),
                         detail: ImportWording.chooseAgain(count: titles.count), actions: [.dismiss])
        }
    }
}

/// What the Import tab and its badge show for files shared from other apps.
struct WaitingFilesDisplay: Equatable {
    /// Files shown in the list, in the order received from `WaitingFilesModel` (newest first).
    let files: [SharedFile]
    /// The folder could not be read. `files` holds any last-known rows.
    let isUnreadable: Bool
    /// Files currently being removed.
    let removing: Set<ImportID>
    /// The title of a file whose removal failed, until dismissed.
    let notRemoved: String?
    /// Saved already, only the copy could not be removed.
    let alreadySaved: Set<ImportID>
    /// The library could not say whether these were imported.
    let unchecked: Set<ImportID>
    /// Whether the app lock currently hides waiting files and counts.
    let isLocked: Bool
    /// The ID of a waiting file currently open in the import flow, if any.
    let excludedID: ImportID?
    /// Whether the Import tab can currently start a new import (false while recording).
    let canImport: Bool

    init(
        files: [SharedFile],
        isUnreadable: Bool = false,
        removing: Set<ImportID> = [],
        notRemoved: String? = nil,
        alreadySaved: Set<ImportID> = [],
        unchecked: Set<ImportID> = [],
        isLocked: Bool = false,
        excluding excludedID: ImportID? = nil,
        canImport: Bool = true
    ) {
        self.files = files
        self.isUnreadable = isUnreadable
        self.removing = removing
        self.notRemoved = notRemoved
        self.alreadySaved = alreadySaved
        self.unchecked = unchecked
        self.isLocked = isLocked
        self.excludedID = excludedID
        self.canImport = canImport
    }

    /// Still to be imported.
    var waitingFiles: [SharedFile] { files.filter { !alreadySaved.contains($0.id) } }

    /// Imported already. Only the copies are left, and they do not wait for anything.
    var importedFiles: [SharedFile] { files.filter { alreadySaved.contains($0.id) } }

    /// Without the file that is open in the import now.
    var otherFiles: [SharedFile] { waitingFiles.filter { $0.id != excludedID } }

    /// Shown on the Import tab. `0` hides the badge, also while the number is not known.
    var badgeCount: Int { isLocked || isUnreadable ? 0 : otherFiles.count }

    /// The line shown below choices or progress on the file page. `nil` when 0 or locked.
    var otherWaitingText: String? {
        ImportWording.otherWaiting(count: badgeCount)
    }

    /// Hidden while locked, and omitted when empty and readable with no removal error.
    var showsSection: Bool {
        guard !isLocked else { return false }
        return isUnreadable || !files.isEmpty || notRemoved != nil
    }

    /// Suppresses the count when the folder is unreadable so an unverified number is never shown.
    var heading: String {
        ImportWording.waitingHeading(count: isUnreadable ? nil : waitingFiles.count)
    }

    /// Not above copies that were all imported already.
    var showsWaitingHeading: Bool { isUnreadable || !waitingFiles.isEmpty || importedFiles.isEmpty }

    /// Something went wrong. At the largest text these come before the buttons, where they are seen.
    var hasError: Bool { !isLocked && (isUnreadable || notRemoved != nil || isLibraryUnknown) }

    /// Whether the "Last known files" metadata label appears above preserved rows.
    var showsLastKnownLabel: Bool { isUnreadable && !files.isEmpty }

    /// Whether `Import` is enabled for `file`.
    func canImport(_ file: SharedFile) -> Bool {
        canImport && !removing.contains(file.id) && !alreadySaved.contains(file.id) && !unchecked.contains(file.id)
    }

    /// Said once above the rows: it is the library and not a file.
    var isLibraryUnknown: Bool { !unchecked.isEmpty }

    /// Whether `Remove` is enabled for `file`. Stays enabled while recording is busy.
    func canRemove(_ file: SharedFile) -> Bool {
        !removing.contains(file.id)
    }

    /// Chooses the row to receive VoiceOver focus after a removal succeeds.
    /// Returns `nil` when the list is empty and focus should return to the waiting heading.
    static func nextFocusRow(
        afterRemoving id: ImportID,
        from before: [SharedFile],
        remaining: [SharedFile]
    ) -> ImportID? {
        guard !remaining.isEmpty else { return nil }
        if let index = before.firstIndex(where: { $0.id == id }) {
            if index + 1 < before.count {
                let next = before[index + 1].id
                if remaining.contains(where: { $0.id == next }) { return next }
            }
            if index > 0 {
                let previous = before[index - 1].id
                if remaining.contains(where: { $0.id == previous }) { return previous }
            }
        }
        return remaining.first?.id
    }
}
