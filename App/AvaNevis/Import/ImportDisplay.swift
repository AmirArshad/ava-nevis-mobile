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
    var engineNote: Note?
    var languageNote: Note?
    /// Why the import cannot be started, when it is not the space.
    var startNote: Note?
    var start: Start?

    var status: Status?
    var cancel: Cancel?

    /// - Parameter plan: what will happen to the recording with the chosen engine and
    ///   language. `nil` until that was found out.
    init(_ state: ImportState, plan: AfterStopPlan?, audioOnly: Bool, device: String) {
        let recording = Note(text: ImportWording.recordingFirst, tone: .neutral, symbol: "mic")
        status = Self.status(of: state)
        switch state.stage {
        case .idle:
            showsSources = true
            canChoose = !state.recorderIsBusy
            idleNote = state.recorderIsBusy ? recording : plan.flatMap { ImportWording.setup($0) }
        case .confirming:
            showsChoices = true
            cancel = .shown
            let fits = state.candidate?.fits ?? false
            if let candidate = state.candidate, !fits {
                spaceNote = Note(text: ImportWording.noRoom(candidate, device: device), tone: .warning)
            }
            if state.recorderIsBusy { startNote = recording }
            if !audioOnly, let plan { (engineNote, languageNote) = ImportWording.choice(plan) }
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
    init(_ result: ImportResult, device: String, canOpenHistory: Bool) {
        switch result {
        case .saved(let saved):
            self.init(
                place: .banner, tone: saved.recording.isSilent ? .warning : .success, title: ImportWording.saved,
                detail: saved.recording.isSilent ? ImportWording.silent : nil,
                outcome: saved.transcription.map { Outcome($0, device: device) },
                actions: canOpenHistory ? [.openInHistory, .dismiss] : [.dismiss]
            )
        case .refused(let sentence):
            self.init(place: .card, tone: .error, title: ImportWording.refused, detail: sentence, actions: [.dismiss])
        case .unfinished(let titles):
            self.init(place: .card, tone: .warning, title: ImportWording.unfinished(titles),
                      detail: ImportWording.chooseAgain(count: titles.count), actions: [.dismiss])
        }
    }
}
