import AVCapture
import AVCore
import SwiftUI

/// The try-out page around the shared recorder: which recording is its own, and what it shows.
@MainActor
@Observable
final class TryOutModel {
    enum Phase: Equatable {
        case idle
        /// A recording of this page is open. Nothing leads away from it.
        case recording
        /// One that was started somewhere else.
        case elsewhere
        case saved(RecordingID)
    }

    let record: RecordModel
    /// Nothing but the setup can record until it is done.
    private let isFirstSetup: Bool
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let link: TryOutLink
    /// Record was tapped here, and nothing has come of it yet.
    private var isAsked = false
    /// This page's recording, until it is known to be saved.
    private var session: CaptureSessionID?
    /// Known before the link has found it in the library.
    private var savedID: RecordingID?
    /// "Record again": the earlier result stays in the library and makes room.
    private var isAgain = false
    /// The earlier recording hidden by "Record again", so a delayed `settle()` cannot restore it.
    private var dismissedRecording: RecordingID?

    init(record: RecordModel, preferences: AppPreferences, services: AppServices, isFirstSetup: Bool) {
        self.record = record
        self.preferences = preferences
        self.isFirstSetup = isFirstSetup
        link = TryOutLink(preferences: preferences, library: services.library, directories: services.directories)
    }

    var phase: Phase {
        if record.display.controls != .start { return isOwn ? .recording : .elsewhere }
        if let fresh { return .saved(fresh.id) }
        if !isAgain, let id = savedID ?? preferences.tryOutRecording { return .saved(id) }
        return .idle
    }

    /// The recorder has said that this page's recording is in the library.
    private var fresh: RecordNotice.Saved? {
        guard session != nil, case .saved(let saved)? = record.notice else { return nil }
        return saved
    }

    private var isOwn: Bool {
        if isFirstSetup || isAsked { return true }
        guard let open = record.shownStatus.sessionID else { return false }
        return open == session || open.rawValue == preferences.tryOutSession
    }

    /// The recorder would refuse to start. An unknown amount is no reason.
    var isStorageLow: Bool {
        record.display.controls == .start
            && record.idleStorage.map { $0.remainingRecordingTime < CaptureConfiguration().minimumRecordingTime } == true
    }

    /// What `follow()` depends on.
    struct Moment: Equatable {
        var session: CaptureSessionID?
        var controls: RecordDisplay.Controls
        var isDeciding: Bool
        /// This window's recorder is asked to start, and what it started last.
        var isStarting: Bool
        var started: CaptureSessionID?
        var fresh: RecordingID?
    }

    var moment: Moment {
        Moment(
            session: record.shownStatus.sessionID, controls: record.display.controls,
            isDeciding: record.startStep != nil || record.isAskingForMicrophone,
            isStarting: record.isStarting, started: record.startedSession, fresh: fresh?.id
        )
    }

    /// Whether this try-out starts audio-only because the user chose "Record without transcription".
    var recordWithoutTranscription: Bool {
        isFirstSetup && preferences.setupRecordWithoutTranscription
    }

    /// Record was tapped on the page.
    func start() async {
        guard record.display.controls == .start else { return }
        isAsked = true
        await record.startTapped(audioOnly: recordWithoutTranscription ? true : nil)
        follow()
    }

    /// Call at each change of `moment`.
    func follow() {
        let now = moment
        switch now.controls {
        case .session:
            guard let open = now.session else { return }
            // Not one that another window began first, or while the reminder was being read.
            if isAsked, now.started == open {
                session = open
                link.started(open)
                // Consumed once the requested recording actually starts, so a later retry does not
                // stay stuck in audio-only mode.
                if isFirstSetup, preferences.setupRecordWithoutTranscription {
                    preferences.setupRecordWithoutTranscription = false
                }
            } else if open.rawValue == preferences.tryOutSession {
                session = open
            }
            // The status can come before the answer to this window's own start.
            if !now.isStarting || now.started == open { isAsked = false }
        case .start:
            if !now.isDeciding { isAsked = false }
            guard let id = now.fresh else { return }
            (session, savedID, isAgain, dismissedRecording) = (nil, id, false, nil)
            Task { await link.settle() }
        case .starting, .finishing:
            break
        }
    }

    /// The link has found a try-out, also one that was stopped elsewhere, or it is gone.
    func resultChanged() {
        savedID = nil
        if let id = preferences.tryOutRecording {
            if id != dismissedRecording {
                (session, isAgain, dismissedRecording) = (nil, false, nil)
            }
        } else {
            dismissedRecording = nil
        }
    }

    func recordAgain() {
        dismissedRecording = savedID ?? preferences.tryOutRecording
        isAgain = true
        record.dismissNotice()
    }

    /// It was deleted.
    func forget(_ id: RecordingID) async {
        if savedID == id { savedID = nil }
        if case .saved(let saved)? = record.notice, saved.id == id { record.dismissNotice() }
        await link.settle()
    }
}

/// Honest backup disclosure shown before recording on the try-out page. Pure.
enum TryOutBackupCopy {
    static func text(choice: Bool?) -> String {
        switch choice {
        case nil: String(localized: "Saved in Library. With iCloud Backup on, recordings are included by default.")
        case true: String(localized: "Saved in Library. With iCloud Backup on, recordings are included.")
        case false: String(localized: "Saved in Library. Recordings are excluded from device backups.")
        }
    }
}

/// Whether Screen 3 offers the quiet shortcut to the Import tab. Pure.
enum TryOutImportOffer {
    /// True when the Import action is visible and interactive.
    /// Mic denied and low storage both stay in `.idle`, so Import remains available there too.
    static func isShown(isFirstSetup: Bool, phase: TryOutModel.Phase) -> Bool {
        isFirstSetup && phase == .idle
    }

    /// True when `SetupFrame` keeps the Import button in its footer.
    /// During `.recording`, `SetupFrame`'s `isLocked` hides it while preserving footer height.
    static func reservesSlot(isFirstSetup: Bool, phase: TryOutModel.Phase) -> Bool {
        isFirstSetup && (phase == .idle || phase == .recording)
    }
}

/// Stationary guidance below `RecordFacts` before recording. Pure.
enum TryOutGuidance: Equatable {
    case none
    case audioOnly
    /// Speech download is waiting, downloading, or verifying.
    case downloadPending
    /// Speech download failed.
    case downloadFailed
    case chooseLanguage
    case setUp(label: String)
    case unsupported(label: String)

    var text: String? {
        switch self {
        case .audioOnly: String(localized: "Audio only. You can transcribe later in Library.")
        case .downloadPending: String(localized: "You can record now. Your text comes later.")
        case .downloadFailed: String(localized: "You can record now. The transcription download failed.")
        case .none, .chooseLanguage, .setUp, .unsupported: nil
        }
    }

    var showsDownloadsButton: Bool {
        switch self {
        case .downloadPending, .downloadFailed: true
        default: false
        }
    }

    init(
        phase: TryOutModel.Phase,
        isRecordingBlocked: Bool,
        isAudioOnly: Bool,
        speechState: TextState?,
        device: String
    ) {
        guard phase == .idle, !isRecordingBlocked else {
            self = .none
            return
        }
        if isAudioOnly {
            self = .audioOnly
            return
        }
        switch speechState {
        case .waitingForDownload, .downloading, .checkingDownload:
            self = .downloadPending
        case .downloadFailed:
            self = .downloadFailed
        case .chooseLanguage:
            self = .chooseLanguage
        case .setUp:
            self = .setUp(label: speechState!.line(device: device))
        case .unsupported:
            self = .unsupported(label: speechState!.line(device: device))
        case .checkingLanguage, .audioOnly, .notStarted, .waiting, .preparing, .transcribing, .failed, .ready, .noSpeech, nil:
            self = .none
        }
    }
}

/// What the page says and offers about a saved try-out. Pure.
struct TryOutContent: Equatable {
    enum Action: Equatable {
        case chooseLanguage, chooseAnotherLanguage, setUp, transcribe, tryAgain, recordAgain, downloads
    }

    var heading: String?
    var detail: String?
    /// Override for the status line text when `showsLine` is true.
    var line: String?
    var action: Action?
    /// Whether the status line is shown.
    var showsLine = true
    var isError = false
    /// Its text comes by itself. Only then is the notification offer shown.
    var isPending = false
    /// "Set up transcription to get the text."
    var needsSetup = false
    /// Meaningful VoiceOver announcement for outcome transitions (never progress ticks).
    var announcement: String?

    init(_ state: TextState, device: String) {
        switch state {
        case .audioOnly:
            heading = String(localized: "Audio only")
            detail = String(localized: "You can transcribe later in Library.")
            showsLine = false
        case .notStarted:
            action = .transcribe
        case .chooseLanguage:
            action = .chooseLanguage
            showsLine = false
            needsSetup = true
        case .setUp:
            action = .setUp
            showsLine = false
            needsSetup = true
        case .unsupported:
            action = .chooseAnotherLanguage
        case .waitingForDownload(let reason, _):
            heading = String(localized: "Transcript pending")
            detail = switch reason {
            case .waitingForWiFi: String(localized: "Waiting for Wi-Fi.")
            case .waitingForConnection: String(localized: "Waiting for a connection.")
            }
            action = .downloads
            showsLine = false
            isPending = true
        case .downloading:
            heading = String(localized: "Transcript pending")
            detail = String(localized: "Waiting for the download.")
            action = .downloads
            showsLine = false
            isPending = true
        case .checkingDownload:
            heading = String(localized: "Transcript pending")
            detail = String(localized: "Checking download.")
            action = .downloads
            showsLine = false
            isPending = true
        case .downloadFailed:
            line = QueueWording.downloadFailed
            detail = String(localized: "Try again in Downloads.")
            action = .downloads
            showsLine = true
            isError = true
            announcement = QueueWording.downloadFailed
        case .waiting(let reason):
            heading = String(localized: "Transcript pending")
            detail = state.line(device: device)
            showsLine = false
            isPending = reason != .paused
        case .preparing:
            heading = String(localized: "Transcript pending")
            detail = state.line(device: device)
            showsLine = false
            isPending = true
        case .transcribing:
            heading = String(localized: "Transcript pending")
            detail = QueueWording.running(.transcription)
            showsLine = false
            isPending = true
        case .failed:
            action = .tryAgain
            isError = true
            announcement = String(localized: "Couldn’t transcribe")
        case .noSpeech:
            action = .recordAgain
            announcement = String(localized: "No speech found")
        case .ready:
            showsLine = false
            announcement = String(localized: "Transcript ready")
        case .checkingLanguage:
            break
        }
    }
}

/// Resolves what the saved try-out screen should display for its transcript. Pure.
enum TryOutTranscriptResolution: Equatable {
    case loadFailed(String)
    case loading
    case unreadable(String)
    case ready(TranscriptSegment)
    case status(TextState)

    init(
        phase: RecordingDetailModel.Phase,
        state: TextState?,
        recordingTranscription: TranscriptionStatus?,
        transcript: Transcript?,
        problem: String?
    ) {
        if case .failed(let message) = phase {
            self = .loadFailed(message)
            return
        }
        guard phase == .ready, let state else {
            self = .loading
            return
        }
        if state == .ready {
            if let problem {
                self = .unreadable(problem)
            } else if let transcript {
                if let first = transcript.segments.first {
                    self = .ready(first)
                } else {
                    self = .status(.noSpeech)
                }
            } else if recordingTranscription == .completed {
                self = .unreadable(String(localized: "The transcript file is missing."))
            } else {
                // Job reported .completed before library reload updated the recording and transcript.
                self = .loading
            }
            return
        }
        self = .status(state)
    }
}

/// Deduplicates terminal VoiceOver announcements while allowing re-announcements after retry. Pure.
struct TryOutAnnouncer {
    private var hasBaseline = false
    private var lastAnnouncement: String?

    mutating func observe(_ resolution: TryOutTranscriptResolution, device: String) -> String? {
        let message = Self.announcement(for: resolution, device: device)
        guard hasBaseline else {
            hasBaseline = true
            lastAnnouncement = message
            return nil
        }
        if Self.isPending(resolution) {
            lastAnnouncement = nil
            return nil
        }
        guard let message else {
            lastAnnouncement = nil
            return nil
        }
        guard message != lastAnnouncement else { return nil }
        lastAnnouncement = message
        return message
    }

    private static func isPending(_ resolution: TryOutTranscriptResolution) -> Bool {
        switch resolution {
        case .loading:
            true
        case .status(let state):
            switch state {
            case .waitingForDownload, .downloading, .checkingDownload, .waiting, .preparing, .transcribing, .checkingLanguage:
                true
            default:
                false
            }
        case .loadFailed, .unreadable, .ready:
            false
        }
    }

    private static func announcement(for resolution: TryOutTranscriptResolution, device: String) -> String? {
        switch resolution {
        case .ready:
            TryOutContent(.ready, device: device).announcement
        case .unreadable:
            String(localized: "Transcript could not be read")
        case .status(let state):
            switch state {
            case .failed, .downloadFailed, .noSpeech:
                TryOutContent(state, device: device).announcement
            default:
                nil
            }
        case .loadFailed, .loading:
            nil
        }
    }
}

/// Where tapping the try-out transcript preview navigates. Pure.
enum TryOutTranscriptDestination: Equatable {
    case finishToLibrary(HistorySelection)
    case openSheet(TryOutOpening)

    static func resolve(
        id: RecordingID,
        start: TimeInterval,
        isFirstSetup: Bool
    ) -> TryOutTranscriptDestination {
        if isFirstSetup {
            return .finishToLibrary(HistorySelection(id, at: start))
        }
        return .openSheet(TryOutOpening(id: id, position: start))
    }
}

/// The question whether to be told when the text is there. Only a tap asks the system.
@MainActor
@Observable
final class TextNoticeOffer {
    enum State { case none, offer, on, off }

    private(set) var state = State.none
    @ObservationIgnored private let system: RecordEnvironment
    @ObservationIgnored private var wasAsked = false

    init(system: RecordEnvironment) { self.system = system }

    /// When the offer comes up, and after a visit to the Settings app.
    func look() async {
        guard await !system.canAskForNotifications() else { return state = .offer }
        // Already answered: the system says what was chosen and shows nothing.
        let isAllowed = await system.requestNotifications()
        // Who allowed it before needs no word about it.
        state = isAllowed ? (wasAsked ? .on : .none) : .off
    }

    func ask() async {
        guard state == .offer else { return }
        wasAsked = true
        state = await system.requestNotifications() ? .on : .off
    }
}
