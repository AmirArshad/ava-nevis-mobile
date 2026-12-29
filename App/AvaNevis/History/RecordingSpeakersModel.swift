import AVCore
import AVModels
import Foundation
import SwiftUI

/// Finding and naming the speakers of one recording. What the transcript says about them
/// comes from the page, which reads both together.
@MainActor
@Observable
final class RecordingSpeakersModel {
    enum Question: Hashable {
        /// There are names, and a new run does not have them. With the number asked for.
        case findAgain(Int?, TranscriptHandwork)
        case remove(TranscriptHandwork)
        case problem(title: String, message: String)
    }

    /// A speaker being named, with the transcript they were tapped in.
    struct Naming: Hashable, Identifiable {
        var speaker: RecordingSpeaker
        var hash: String
        var id: String { speaker.label }
    }

    let page: RecordingDetailModel
    private let id: RecordingID
    /// `nil` until it is known.
    private(set) var availability: SpeakerAvailability?
    private(set) var job: SpeakerJobState?
    /// What the chosen model still needs, together. `nil`: nothing, or it is not known.
    private(set) var missingBytes: Int64?
    @ObservationIgnored private var chosen: ModelID?
    @ObservationIgnored private let sizing = NewestAnswer()
    /// What came of a run asked for on this page, when it left nothing to see in the text.
    private(set) var outcome: String?
    var question: Question?
    var naming: Naming?
    var isSettingUp = false
    @ObservationIgnored private var wasAsked = false

    @ObservationIgnored private let library: any SpeakerLibrary
    @ObservationIgnored private let service: any SpeakerService
    @ObservationIgnored private let models: any ModelSetupService
    @ObservationIgnored private let speak: (String) -> Void
    /// Nothing is said while the app is locked.
    @ObservationIgnored var isLocked: () -> Bool = { false }

    init(page: RecordingDetailModel, services: AppServices,
         announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() }) {
        self.page = page
        id = page.id
        library = services.speakers
        service = services.speakerService
        models = services.models
        speak = announce
    }

    var found: RecordingSpeakers? { page.speakers }

    private func announce(_ text: String) {
        if !isLocked() { speak(text) }
    }

    var isWorking: Bool {
        switch job {
        case nil, .completed, .failed: false
        default: true
        }
    }

    var failure: SpeakerFailure? { if case .failed(let failure) = job { failure } else { nil } }

    /// Nobody has looked for speakers in this transcript, and it says nothing about them.
    var isNew: Bool { found.map { $0.result == nil && $0.speakers.isEmpty } ?? false }

    /// Loads and follows until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between.
        let updates = await service.jobUpdates()
        var setups: [AsyncStream<ModelSetupState>] = []
        for model in SpeakerModels.all { setups.append(await models.stateStream(of: model)) }
        job = await service.jobState(for: id)
        await refreshAvailability()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await update in updates where update.recordingID == self.id { await self.apply(update.state) }
            }
            for setup in setups {
                group.addTask {
                    for await state in setup where !state.isBusy { await self.refreshAvailability() }
                }
            }
        }
    }

    /// Whenever the page appears or another model is chosen.
    func follow(_ preferences: AppPreferences?) async {
        guard let preferences else { return }
        await ModelChoices.adopt(preferences, models: models)
        chosen = preferences.speakerModel
        // Also told by the app, which may be later than this question.
        await service.setModel(preferences.speakerModel)
        await refreshAvailability()
    }

    /// After each change of either installation, and of the choice.
    private func refreshAvailability() async {
        await sizing.ask(missing) { missingBytes = $0 }
        let current = await service.availability()
        if availability != current { availability = current }
        // What was missing is there now.
        if current == .ready, failure == .needsSetup { job = nil }
    }

    private func missing() async -> Int64? {
        guard let chosen else { return nil }
        let listed = await models.models()
        var sum: Int64 = 0
        for id in SpeakerModels.needed(for: chosen) {
            if await models.state(of: id).isUsable { continue }
            guard let size = listed.first(where: { $0.id == id })?.downloadSize else { return nil }
            sum += size
        }
        return sum > 0 ? sum : nil
    }

    private func apply(_ state: SpeakerJobState?) async {
        let before = job
        switch state {
        case .completed:
            // The labels first, so that there is never a page with neither.
            await page.load()
            job = nil
            isCancelling = false
            let text = SpeakerWording.found(found?.result?.speakerCount ?? 0)
            outcome = wasAsked && found?.speakers.isEmpty == true ? text : nil
            wasAsked = false
            announce(text)
        case .failed(let failure):
            job = state
            isCancelling = false
            wasAsked = false
            announce(String(localized: "Couldn’t find speakers") + ". " + SpeakerWording.failure(failure))
            await refreshAvailability()
        case .waiting(let reason) where before != state:
            job = state
            announce(SpeakerWording.waiting(reason))
        case nil:
            let wasWorking = isWorking
            job = nil
            // Only now: a cancel that comes while it is saved changes nothing. One nobody
            // asked for can also end by itself.
            if wasWorking, isCancelling { announce(String(localized: "Finding speakers cancelled")) }
            isCancelling = false
        default: job = state
        }
    }

    // MARK: - Finding

    @ObservationIgnored private var isCancelling = false

    /// Opens the setup when the models are missing, and asks first when there are names.
    func find(_ speakers: Int? = nil) {
        guard !isWorking else { return }
        if availability == .needsSetup {
            isSettingUp = true
        } else if let handwork = found?.handwork, !handwork.speakerNames.isEmpty {
            question = .findAgain(speakers, handwork)
        } else {
            start(SpeakerRequest(speakers: speakers))
        }
    }

    func find(_ speakers: Int?, replacing handwork: TranscriptHandwork, _ choice: ReplacedTranscriptChoice) {
        start(SpeakerRequest(speakers: speakers, replacement: ReplacementAnswer(choice: choice, stamp: handwork.stamp)))
    }

    private func start(_ request: SpeakerRequest) {
        outcome = nil
        wasAsked = true
        Task { await service.start(id, request) }
    }

    func cancel() {
        isCancelling = true
        Task { await service.cancel(id) }
    }

    // MARK: - With speakers that are there

    func askName(_ label: String) {
        guard let found, let speaker = found.speakers.first(where: { $0.label == label }), speaker.canBeNamed else { return }
        naming = Naming(speaker: speaker, hash: found.hash)
    }

    func canBeNamed(_ label: String) -> Bool { found?.speakers.contains { $0.label == label && $0.canBeNamed } ?? false }

    /// Returns why the name was not saved.
    func save(_ name: String, for naming: Naming) async -> String? {
        do {
            try await library.nameSpeaker(naming.speaker.label, name, transcriptHash: naming.hash, for: id)
            await page.load()
            return nil
        } catch { return SpeakerWording.message(for: error) }
    }

    func askToRemove() {
        if let found { question = .remove(found.handwork) }
    }

    /// The person has confirmed.
    func remove(_ handwork: TranscriptHandwork) async {
        do {
            try await library.removeSpeakers(from: id, stamp: handwork.stamp)
            outcome = nil
        } catch {
            question = .problem(title: String(localized: "Couldn’t remove speakers"), message: SpeakerWording.message(for: error))
        }
        await page.load()
    }
}

extension View {
    /// Shows the questions of `model`, the sheet for a name and the setup.
    func speakerQuestions(_ model: RecordingSpeakersModel, player: PlayerModel) -> some View {
        modifier(SpeakerQuestions(model: model, player: player))
    }
}

private struct SpeakerQuestions: ViewModifier {
    @Environment(AppPreferences.self) private var preferences: AppPreferences?
    @Bindable var model: RecordingSpeakersModel
    let player: PlayerModel
    @State private var deletions = 0

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding { model.question != nil } set: { if !$0 { model.question = nil } }, presenting: model.question) {
                buttons($0)
            } message: {
                message($0)
            }
            .sheet(item: $model.naming) { naming in
                SpeakerNameSheet(model: model, naming: naming, player: player)
            }
            .sheet(isPresented: $model.isSettingUp) {
                NavigationStack {
                    SpeakerSetupScreen()
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.isSettingUp = false } } }
                }
            }
            .task(id: preferences?.speakerModel) { await model.follow(preferences) }
            .sensoryFeedback(.warning, trigger: deletions)
    }

    private var title: Text {
        switch model.question {
        case .findAgain: Text("Find speakers again?")
        case .remove: Text("Remove speakers?")
        case .problem(let title, _): Text(verbatim: title)
        case nil: Text(verbatim: "")
        }
    }

    @ViewBuilder private func buttons(_ question: RecordingSpeakersModel.Question) -> some View {
        switch question {
        case .findAgain(let speakers, let handwork):
            Button("Find and keep old") { model.find(speakers, replacing: handwork, .keepAlongside) }
            Button("Find and replace old", role: .destructive) {
                deletions += 1
                model.find(speakers, replacing: handwork, .replace)
            }
            Button("Cancel", role: .cancel) {}
        case .remove(let handwork):
            Button("Remove speakers", role: .destructive) {
                deletions += 1
                Task { await model.remove(handwork) }
            }
            Button("Cancel", role: .cancel) {}
        case .problem:
            Button("OK") {}
        }
    }

    @ViewBuilder private func message(_ question: RecordingSpeakersModel.Question) -> some View {
        switch question {
        case .findAgain(_, let handwork): Text(verbatim: SpeakerWording.namesMessage(handwork))
        case .remove: Text("Permanently removes speaker labels and names from this transcript. The words and audio stay.")
        case .problem(_, let message): Text(verbatim: message)
        }
    }
}
