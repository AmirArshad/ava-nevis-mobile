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
    /// What the offer above the transcript would download. `nil` until it is known.
    private(set) var download: SpeakerDownload?
    /// Whether any speaker model transfer is waiting, downloading, or verifying.
    private(set) var hasActiveSpeakerDownload = false
    @ObservationIgnored private var chosen: ModelID?
    @ObservationIgnored private var wanted: ModelID?
    @ObservationIgnored private var modelStates: [ModelID: ModelSetupState] = [:]
    @ObservationIgnored private var refreshVersion = 0
    @ObservationIgnored private let sizing = NewestAnswer()
    /// What came of a run asked for on this page, when it left nothing to see in the text.
    private(set) var outcome: String?
    var question: Question?
    var naming: Naming?
    /// Opened for a transcript without speakers it asks for them too.
    var isSettingUp = false { didSet { if isSettingUp, recordingToLabel != nil { wasAsked = true } } }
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

    /// For the setup opened from here: this transcript has no speakers, could have them, and only
    /// the model is missing.
    var recordingToLabel: RecordingID? { isNew && page.canFindSpeakers && availability != .ready ? id : nil }

    /// It waits for a download that is on its way, and nobody has to do anything.
    var followsDownload: Bool { job == .waiting(.needsSetup) && hasActiveSpeakerDownload }

    /// Whether the quiet manual **Find speakers** button should appear above the transcript.
    var showsReadyButton: Bool {
        isNew && page.canFindSpeakers && availability == .ready && !isWorking && failure == nil && outcome == nil
    }

    /// Whether the promotional speaker setup card should appear above the transcript.
    func showsOffer(preferences: AppPreferences?) -> Bool {
        SpeakerDiscovery.shouldShowOffer(
            phase: page.phase,
            transcriptProblem: page.transcriptProblem,
            recordingTranscription: page.recording?.transcription,
            canFindSpeakers: page.canFindSpeakers,
            isNew: isNew,
            segments: page.transcript?.segments ?? [],
            availability: availability,
            isWorking: isWorking,
            hasFailure: failure != nil,
            hasOutcome: outcome != nil,
            hasActiveSpeakerDownload: hasActiveSpeakerDownload,
            offerDismissed: preferences?.speakerOfferDismissed ?? true
        )
    }

    /// Loads and follows until the task is cancelled. It alone looks for the first time, with the
    /// choice in `preferences`; `follow` is for a choice that changes later.
    func run(_ preferences: AppPreferences? = nil) async {
        // Subscribed before the first read, so that nothing falls in between.
        let updates = await service.jobUpdates()
        var setups: [(ModelID, AsyncStream<ModelSetupState>)] = []
        for model in SpeakerModels.all { setups.append((model, await models.stateStream(of: model))) }
        job = await service.jobState(for: id)
        if let preferences { await follow(preferences) } else { await refreshAvailability() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await update in updates where update.recordingID == self.id { await self.apply(update.state) }
            }
            for (model, setup) in setups {
                group.addTask {
                    for await state in setup { await self.applyModelState(state, of: model) }
                }
            }
        }
    }

    /// When another model is chosen or wanted. The page's first look is in `run`.
    func follow(_ preferences: AppPreferences?) async {
        guard let preferences else { return }
        await ModelChoices.adopt(preferences, models: models)
        chosen = preferences.speakerModel
        wanted = preferences.wantedSpeakerModel
        // Also told by the app, which may be later than this question.
        await service.setModel(preferences.speakerModel)
        await refreshAvailability()
    }

    private func applyModelState(_ state: ModelSetupState, of model: ModelID) async {
        let previous = modelStates[model]
        // Each stream starts with the state that is there now, which was asked about already.
        guard state != previous else { return }
        modelStates[model] = state
        let arriving = modelStates.values.contains(where: \.isArriving)
        // Suppress immediately when a download becomes active; clearing waits until
        // refreshAvailability() finishes so pre-install download sizes never flash.
        if arriving, !hasActiveSpeakerDownload { hasActiveSpeakerDownload = true }
        // Avoid querying catalogue and availability on every download progress tick.
        if !state.isBusy || previous?.isBusy != state.isBusy || previous?.isArriving != state.isArriving {
            refreshVersion += 1
            await refreshAvailability()
        }
    }

    /// After each change of either installation, and of the choice.
    private func refreshAvailability() async {
        if modelStates.count < SpeakerModels.all.count {
            for id in SpeakerModels.all where modelStates[id] == nil {
                let fetched = await models.state(of: id)
                if modelStates[id] == nil { modelStates[id] = fetched }
            }
            if modelStates.values.contains(where: \.isArriving), !hasActiveSpeakerDownload {
                hasActiveSpeakerDownload = true
            }
        }
        let version = refreshVersion
        await sizing.ask({ [self] in
            let download = await self.findDownload()
            let current = await self.service.availability()
            return (download, current)
        }) { [self] download, current in
            // Publish together synchronously so clearing hasActiveSpeakerDownload never flashes stale sizes.
            if self.download != download { self.download = download }
            if self.availability != current { self.availability = current }
            let stillArriving = self.modelStates.values.contains(where: \.isArriving)
            if stillArriving {
                if !self.hasActiveSpeakerDownload { self.hasActiveSpeakerDownload = true }
            } else if version == self.refreshVersion {
                if self.hasActiveSpeakerDownload { self.hasActiveSpeakerDownload = false }
            }
        }
    }

    /// What the setup opens with, and what it would still download.
    private func findDownload() async -> SpeakerDownload {
        let listed = await models.models()
        var states: [ModelID: ModelSetupState] = [:]
        for id in SpeakerModels.all { states[id] = await models.state(of: id) }
        let isMissing = states.mapValues { !$0.isUsable }
        // One that needs another is not here without it.
        for id in SpeakerModels.all where SpeakerModels.needed(for: id).contains(where: { $0 != id && isMissing[$0] == true }) {
            states[id] = .notInstalled
        }
        let target = SpeakerModels.suggested(chosen: chosen, wanted: wanted, states: states)
        let missing = SpeakerModels.needed(for: target).filter { isMissing[$0] == true }
        guard !missing.isEmpty else { return SpeakerDownload(id: target, size: .noDownloadNeeded) }
        var sum: Int64 = 0
        for id in missing {
            guard let size = listed.first(where: { $0.id == id })?.downloadSize else { return SpeakerDownload(id: target, size: .unavailable) }
            sum += size
        }
        return SpeakerDownload(id: target, size: .bytes(sum))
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
            // The setup, which is open above, says it itself.
            if !isSettingUp || reason != .needsSetup { announce(SpeakerWording.waiting(reason)) }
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

private struct SpeakerChoiceKey: Equatable {
    let chosen: ModelID?
    let wanted: ModelID?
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
                    SpeakersStep()
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.isSettingUp = false } } }
                }
                .environment(\.recordingToLabel, model.recordingToLabel)
                .environment(\.labelsAreAskedFor, model.isWorking)
            }
            // Not when the page appears: `run` asks then.
            .onChange(of: SpeakerChoiceKey(chosen: preferences?.speakerModel, wanted: preferences?.wantedSpeakerModel)) {
                Task { await model.follow(preferences) }
            }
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
