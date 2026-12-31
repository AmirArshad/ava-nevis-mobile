import AVCore
import Foundation
import SwiftUI

/// What the user can do to a recording, the same from the list and the detail.
/// Holds the question on screen and carries out the answer.
@MainActor
@Observable
final class RecordingActions {
    enum Question: Hashable {
        case rename(Recording)
        case delete(Recording)
        /// The transcript there has hand-made things that a new one will not have.
        case replace(Recording, TranscriptionRequest, TranscriptHandwork)
        case problem(title: String, message: String)
    }

    enum Sheet: Hashable, Identifiable {
        case share(Recording, audioOnly: Bool)
        case details(EngineRun, RecordingSpeakers.Result?, language: LanguagePick?, summary: RecordingSummary?, summaryFirst: Bool = false)
        /// The language can be another one this time.
        case transcribeAgain(Recording)
        /// The setup of what a waiting recording needs.
        case setUp(SpeechAsset, language: String?)
        /// How the download that a waiting recording needs goes.
        case download(SpeechAsset, language: String?)
        case olderTranscripts(Recording)
        var id: Self { self }
    }

    var question: Question?
    var sheet: Sheet?
    /// Chosen in the sheet and carried out once it is gone, so that a question can follow.
    @ObservationIgnored private var chosen: (Recording, TranscriptionRequest)?
    /// The text in the rename alert.
    var newTitle = ""
    /// Goes up with every copied transcript.
    private(set) var copies = 0
    @ObservationIgnored var copier = TextCopier()

    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let transcription: any TranscriptionService
    @ObservationIgnored private let work: any WorkQueueService

    init(
        library: any RecordingLibrary, transcription: any TranscriptionService,
        work: any WorkQueueService = NoWork()
    ) {
        self.library = library
        self.transcription = transcription
        self.work = work
    }

    /// A tap on a recording's status line.
    func open(_ tap: RecordingStatus.Tap) {
        sheet = switch tap {
        case .setUp(let asset, let language): .setUp(asset, language: language)
        case .download(let asset, let language): .download(asset, language: language)
        }
    }

    func askRename(_ recording: Recording) {
        newTitle = recording.title
        question = .rename(recording)
    }

    /// Returns whether the title was changed or needed no change.
    @discardableResult
    func rename(_ recording: Recording, to title: String) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title != recording.title else { return true }
        do {
            try await library.rename(recording.id, to: title)
            return true
        } catch LibraryError.notFound {
            // Deleted in another window, which its page says.
            return false
        } catch {
            report(String(localized: "The recording was not renamed"), error)
            return false
        }
    }

    /// The page shows what the library holds, so a tag that is not saved stays as it was.
    func setTag(_ tag: String?, for recording: Recording) async {
        // Also keeps a tag of the desktop that this app does not know, and shows as none.
        guard tag != recording.tag else { return }
        do {
            try await library.setTag(tag, for: recording.id)
        } catch {
            report(String(localized: "The tag was not saved"), error)
        }
    }

    /// Moves the recording to Recently Deleted.
    func delete(_ recording: Recording) async {
        do {
            try await library.delete(recording.id)
        } catch LibraryError.notFound {
            // Already gone, which is what was asked for.
        } catch {
            // The list can have been changed, and only making sure of it failed. Then the
            // recording is in Recently Deleted, and "not deleted" would not be true.
            if await isListed(recording.id) {
                // Its job goes on.
                report(String(localized: "The recording was not deleted"), error)
                return
            }
        }
        // After it has left the list: the queue drops the job, and what is kept in
        // Recently Deleted is still waiting when it is restored. When it has been restored
        // by now, the job goes on.
        await transcription.dropJobIfDeleted(recording.id)
        if await !isListed(recording.id) { await work.recordingWasDeleted(recording.id) }
    }

    /// Also when that cannot be told.
    private func isListed(_ id: RecordingID) async -> Bool {
        do { return try await library.recording(id) != nil } catch { return true }
    }

    func copyTranscript(_ recording: Recording) async {
        do {
            try await copier.copy(saying: String(localized: "Transcript copied")) {
                try await library.plainTranscript(recording.id, version: nil)
            }
            copies += 1
        } catch {
            report(String(localized: "The transcript was not copied"), error)
        }
    }

    // MARK: - Transcribing

    /// Goes on with what the recording asked for while nothing has gone wrong with it. Where
    /// it failed, or nothing is left to go on with, the language can be another one.
    func startTranscription(_ recording: Recording) async {
        let goesOn = switch recording.transcription {
        case .pending: true
        // Only the answer about the old transcript was missing.
        case .failed(HistoryText.replacementNotConfirmedCode, _): true
        case .failed, .completed: false
        }
        if goesOn, !recording.audioOnly, let request = recording.transcriptionRequest, request.engine != .unassigned {
            await transcribe(recording, request)
        } else {
            sheet = .transcribeAgain(recording)
        }
    }

    /// Another language for a recording whose transcription has not started.
    func changeLanguage(of recording: Recording, to request: TranscriptionRequest) async {
        do {
            guard try await transcription.change(recording.id, to: request) else {
                question = .problem(title: String(localized: "The language was not changed"), message: HistoryText.languageTooLate)
                return
            }
        } catch {
            report(String(localized: "The language was not changed"), error)
        }
    }

    func choose(_ request: TranscriptionRequest, for recording: Recording) {
        chosen = (recording, request)
        sheet = nil
    }

    func sheetClosed() async {
        guard let (recording, request) = chosen else { return }
        chosen = nil
        await transcribe(recording, request)
    }

    /// Asks first when the transcript there has hand-made things that a new one
    /// will not have. Nothing is queued or marked before the answer.
    func transcribe(_ recording: Recording, _ request: TranscriptionRequest) async {
        var request = request
        // An answer counts for one question. One stored with an earlier request is over.
        request.replacement = nil
        do {
            if let handwork = try await library.transcriptHandwork(for: recording.id), !handwork.isEmpty {
                question = .replace(recording, request, handwork)
                return
            }
        } catch {
            return report(String(localized: "Transcription did not start"), error)
        }
        await enqueue(recording, request)
    }

    /// The user has answered `.replace`.
    func transcribe(_ recording: Recording, _ request: TranscriptionRequest, replacing handwork: TranscriptHandwork,
                    _ choice: ReplacedTranscriptChoice) async {
        var request = request
        request.replacement = ReplacementAnswer(choice: choice, stamp: handwork.stamp)
        await enqueue(recording, request)
    }

    private func enqueue(_ recording: Recording, _ request: TranscriptionRequest) async {
        // The queue refuses audio-only recordings. The user has just lifted that choice.
        let wasAudioOnly = recording.audioOnly
        do {
            if wasAudioOnly { try await library.markTranscriptionPending(recording.id, request: request) }
            try await transcription.enqueue(recording.id, request: request)
        } catch {
            if wasAudioOnly {
                try? await library.markTranscriptionFailed(recording.id, code: TranscriptionStatus.audioOnlyCode, message: nil)
            }
            // Changed since it was looked at, or since the answer: that answer was about something else.
            if case TranscriptionError.replacementNeedsAnswer(let handwork) = error, !handwork.isEmpty {
                var request = request
                request.replacement = nil
                question = .replace(recording, request, handwork)
                return
            }
            report(String(localized: "Transcription did not start"), error)
        }
    }

    private func report(_ title: String, _ error: any Error) {
        question = .problem(title: title, message: HistoryText.message(for: error))
    }
}

extension View {
    /// Shows the questions and sheets of `actions`.
    func recordingActions(_ actions: RecordingActions) -> some View { modifier(RecordingActionsPresenter(actions: actions)) }
}

private struct RecordingActionsPresenter: ViewModifier {
    @Bindable var actions: RecordingActions
    @State private var deletions = 0

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: isAsking, presenting: actions.question) { question in
                buttons(question)
            } message: { question in
                message(question)
            }
            .sheet(item: $actions.sheet, onDismiss: { Task { await actions.sheetClosed() } }) { sheet in
                switch sheet {
                case .share(let recording, let audioOnly): ShareRecordingSheet(recording: recording, audioOnly: audioOnly)
                case .details(let run, let speakers, let language, let summary, let summaryFirst):
                    DetailsSheet(run: run, speakers: speakers, language: language, summary: summary, summaryFirst: summaryFirst)
                case .transcribeAgain(let recording): TranscribeAgainSheet(recording: recording, actions: actions)
                case .setUp(let asset, let language): SpeechAssetSetupSheet(asset: asset, language: language)
                case .download(let asset, let language): SpeechDownloadSheet(item: .speech(asset, language: language))
                case .olderTranscripts(let recording): OlderTranscriptsSheet(recording: recording)
                }
            }
            .sensoryFeedback(.warning, trigger: deletions)
            .sensoryFeedback(.success, trigger: actions.copies)
    }

    private var isAsking: Binding<Bool> {
        Binding { actions.question != nil } set: { if !$0 { actions.question = nil } }
    }

    private var title: Text {
        switch actions.question {
        case .rename: Text("Rename recording")
        case .delete(let recording): Text("Delete “\(recording.title)”?")
        case .replace(let recording, _, _): Text("Transcribe “\(recording.title)” again?")
        case .problem(let title, _): Text(verbatim: title)
        case nil: Text(verbatim: "")
        }
    }

    @ViewBuilder private func buttons(_ question: RecordingActions.Question) -> some View {
        switch question {
        case .rename(let recording):
            TextField("Recording name", text: $actions.newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let title = actions.newTitle
                Task { await actions.rename(recording, to: title) }
            }
        case .delete(let recording):
            Button("Delete", role: .destructive) {
                deletions += 1
                Task { await actions.delete(recording) }
            }
            Button("Cancel", role: .cancel) {}
        case .replace(let recording, let request, let handwork):
            Button("Transcribe and keep old") {
                Task { await actions.transcribe(recording, request, replacing: handwork, .keepAlongside) }
            }
            Button("Transcribe and replace old", role: .destructive) {
                deletions += 1
                Task { await actions.transcribe(recording, request, replacing: handwork, .replace) }
            }
            Button("Cancel", role: .cancel) {}
        case .problem:
            Button("OK") {}
        }
    }

    @ViewBuilder private func message(_ question: RecordingActions.Question) -> some View {
        switch question {
        case .rename: EmptyView()
        case .delete: Text(HistoryText.deleteMessage)
        case .replace(_, _, let handwork): Text(verbatim: HistoryText.replacementMessage(handwork))
        case .problem(_, let message): Text(verbatim: message)
        }
    }
}

/// The sheet of one download for speech to text, followed while it is open.
struct SpeechDownloadSheet: View {
    let item: TransferItem
    @State private var transfers = Transfers()
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        TransferSheet(transfers: transfers)
            .task { await transfers.follow([item], services: services, speech: dependencies.speech) }
    }
}
