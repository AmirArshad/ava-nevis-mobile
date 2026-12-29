import AVCore
import Foundation
import SwiftUI

/// What the user can do to a recording, the same from the list and the detail.
/// Holds the question on screen and carries out the answer.
@MainActor
@Observable
final class RecordingActions {
    struct EngineChoice: Hashable, Identifiable {
        var name: String
        var request: TranscriptionRequest
        var needsSetup: Bool
        var id: EngineID { request.engine }
    }

    enum Question: Hashable {
        case rename(Recording)
        case delete(Recording)
        case transcribe(Recording, [EngineChoice])
        /// The transcript there has hand-made things that a new one will not have.
        case replace(Recording, TranscriptionRequest, TranscriptHandwork)
        case problem(title: String, message: String)
    }

    enum Sheet: Hashable, Identifiable {
        case share(Recording, audioOnly: Bool)
        case engine(EngineRun, RecordingSpeakers.Result? = nil)
        case olderTranscripts(Recording)
        var id: Self { self }
    }

    var question: Question?
    var sheet: Sheet?
    /// The text in the rename alert.
    var newTitle = ""
    /// Goes up with every copied transcript.
    private(set) var copies = 0
    @ObservationIgnored var copier = TextCopier()

    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let transcription: any TranscriptionService
    @ObservationIgnored private let summaries: any SummaryService
    @ObservationIgnored private let speakers: any SpeakerService

    init(
        library: any RecordingLibrary, transcription: any TranscriptionService,
        summaries: any SummaryService = NoSummaries(), speakers: any SpeakerService = NoSpeakers()
    ) {
        self.library = library
        self.transcription = transcription
        self.summaries = summaries
        self.speakers = speakers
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
        if await !isListed(recording.id) {
            await summaries.cancel(recording.id)
            await speakers.cancel(recording.id)
        }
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

    /// Retries with the engine the recording asked for. Without one, or for an
    /// audio-only recording, the user chooses: no engine is picked silently.
    func startTranscription(_ recording: Recording, preferred: TranscriptionRequest? = nil) async {
        if !recording.audioOnly, let request = recording.transcriptionRequest {
            await transcribe(recording, request)
            return
        }
        var choices: [EngineChoice] = []
        var reasons: [String] = []
        for engine in await transcription.engines() {
            let request = preferred?.engine == engine.id
                ? preferred ?? TranscriptionRequest(engine: engine.id)
                : TranscriptionRequest(engine: engine.id, language: Self.language(for: engine))
            let availability = await transcription.availability(of: engine.id, language: request.language)
            switch availability {
            case .ready, .needsSetup:
                choices.append(EngineChoice(name: engine.name, request: request, needsSetup: availability == .needsSetup))
            case .unsupportedLanguage, .unsupportedDevice:
                reasons.append("\(engine.name): \(HistoryText.unavailable(availability))")
            }
        }
        if let first = choices.firstIndex(where: { $0.id == preferred?.engine }) { choices.insert(choices.remove(at: first), at: 0) }
        question = choices.isEmpty
            ? .problem(title: String(localized: "This recording cannot be transcribed here"), message: reasons.joined(separator: "\n"))
            : .transcribe(recording, choices)
    }

    /// The user's language, for engines that must be told one.
    static func language(for engine: EngineDescriptor, preferred: [String] = Locale.preferredLanguages) -> String? {
        for language in preferred {
            if engine.languages.contains(language) { return language }
            let code = Locale(identifier: language).language.languageCode?.identifier
            if let match = engine.languages.first(where: { Locale(identifier: $0).language.languageCode?.identifier == code }) { return match }
        }
        return nil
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
            .sheet(item: $actions.sheet) { sheet in
                switch sheet {
                case .share(let recording, let audioOnly): ShareRecordingSheet(recording: recording, audioOnly: audioOnly)
                case .engine(let run, let speakers): EngineInfoSheet(run: run, speakers: speakers)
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
        case .transcribe(let recording, _): Text("Transcribe “\(recording.title)”?")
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
        case .transcribe(let recording, let choices):
            ForEach(choices) { choice in
                Button {
                    Task { await actions.transcribe(recording, choice.request) }
                } label: {
                    choice.needsSetup ? Text("Use \(choice.name) after setup") : Text("Use \(choice.name)")
                }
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
        case .transcribe(let recording, _):
            if recording.engineRun != nil {
                // True with and without hand-made changes: with them, the next question offers to keep the old one.
                Text("Replaces the current transcript once saved. Audio is transcribed on this \(HistoryText.device) and stays here.")
            } else if recording.audioOnly {
                Text("Saved as audio only. Audio is transcribed on this \(HistoryText.device) and stays here.")
            } else {
                Text("Audio is transcribed on this \(HistoryText.device) and stays here.")
            }
        case .replace(_, _, let handwork): Text(verbatim: HistoryText.replacementMessage(handwork))
        case .problem(_, let message): Text(verbatim: message)
        }
    }
}
