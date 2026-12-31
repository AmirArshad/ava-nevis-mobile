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

    /// Record was tapped on the page.
    func start() async {
        guard record.display.controls == .start else { return }
        isAsked = true
        await record.startTapped()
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
            } else if open.rawValue == preferences.tryOutSession {
                session = open
            }
            // The status can come before the answer to this window's own start.
            if !now.isStarting || now.started == open { isAsked = false }
        case .start:
            if !now.isDeciding { isAsked = false }
            guard let id = now.fresh else { return }
            (session, savedID, isAgain) = (nil, id, false)
            Task { await link.settle() }
        case .starting, .finishing:
            break
        }
    }

    /// The link has found a try-out, also one that was stopped elsewhere, or it is gone.
    func resultChanged() {
        savedID = nil
        if preferences.tryOutRecording != nil { (session, isAgain) = (nil, false) }
    }

    func recordAgain() {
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

/// What the page says and offers about a saved try-out. Pure.
struct TryOutContent: Equatable {
    enum Action: Equatable { case chooseLanguage, chooseAnotherLanguage, setUp, transcribe, tryAgain, recordAgain }

    var action: Action?
    /// The row of the downloads says it, or the button does.
    var showsLine = true
    /// Its text comes by itself. Only then is there something to be told about.
    var isPending = false
    /// "Your text will appear in Library when … is ready."
    var waitsForDownload = false
    /// "Set up transcription to get the text."
    var needsSetup = false

    init(_ state: TextState) {
        switch state {
        case .audioOnly, .notStarted: action = .transcribe
        case .chooseLanguage: (action, showsLine, needsSetup) = (.chooseLanguage, false, true)
        case .setUp: (action, showsLine, needsSetup) = (.setUp, false, true)
        case .unsupported: action = .chooseAnotherLanguage
        case .waitingForDownload, .downloading, .checkingDownload: (showsLine, isPending, waitsForDownload) = (false, true, true)
        case .downloadFailed: (showsLine, needsSetup) = (false, true)
        case .waiting, .preparing, .transcribing: isPending = true
        case .failed: action = .tryAgain
        case .noSpeech: action = .recordAgain
        case .checkingLanguage, .ready: break
        }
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
