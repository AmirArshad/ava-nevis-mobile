import AVCore
import AVModels
import Foundation
import SwiftUI

/// The summaries of one recording, the one being made, and whether one can be made. Holds
/// the question on screen and carries out the answer.
@MainActor
@Observable
final class RecordingSummaryModel {
    enum Question: Hashable {
        /// There is one from the desktop, and it stays.
        case makeBeside
        /// The one made here goes when the new one is saved.
        case makeAgain
        case delete(RecordingSummary)
        case problem(title: String, message: String)
    }

    /// What the card of a failed summary offers.
    enum Offer: Hashable {
        case retry
        /// Apple's model declined: these can make this one summary.
        case models([ModelID])
        case settings
        /// No downloaded model runs here.
        case memory
    }

    let id: RecordingID
    let fit: SummaryModelFit
    /// Set by the page. It holds who writes summaries.
    var preferences: AppPreferences?
    /// The downloaded models that can write one now.
    private(set) var readyModels: [ModelID] = []
    var isSettingUp = false
    /// Who was tapped for a summary that is still being asked about.
    @ObservationIgnored private var pending: SummaryWriter?
    /// The current one first.
    private(set) var summaries: [RecordingSummary] = []
    /// Why saved summaries cannot be read.
    private(set) var problem: String?
    /// `nil` until it is known.
    private(set) var availability: SummaryAvailability?
    private(set) var job: SummaryJobState?
    var question: Question?
    /// The copy to share.
    var shared: URL?
    /// Goes up with every copied summary.
    private(set) var copies = 0
    @ObservationIgnored var copier = TextCopier()
    private var chosen: SummaryID?

    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let store: any SummaryLibrary
    @ObservationIgnored private let service: any SummaryService
    @ObservationIgnored private let models: any ModelSetupService
    @ObservationIgnored private let speak: (String) -> Void
    /// Nothing is said while the app is locked.
    @ObservationIgnored var isLocked: () -> Bool = { false }

    init(id: RecordingID, services: AppServices, fit: SummaryModelFit = .thisDevice,
         announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() }) {
        self.id = id
        library = services.library
        store = services.summaries
        service = services.summaryService
        models = services.models
        self.fit = fit
        speak = announce
    }

    private func announce(_ text: String) {
        if !isLocked() { speak(text) }
    }

    /// Who the setting says writes summaries.
    var writer: SummaryWriter { preferences?.summaryWriter ?? .apple }

    /// Who was asked for the latest one: what its failure is about.
    var asked: SummaryWriter { preferences?.askedSummaries[id]?.writer ?? writer }

    func offer(after failure: SummaryFailure, asked: SummaryWriter) -> Offer {
        switch failure {
        case .refused where asked == .apple:
            fit != .fits ? .memory : readyModels.isEmpty ? .settings : .models(readyModels)
        case .unavailable(.needsSetup), .unavailable(.tooLittleMemory): .settings
        default: .retry
        }
    }

    func refreshModels() async {
        var found: [ModelID] = []
        for model in ModelCatalogue.summaryModels where fit == .fits {
            if await models.state(of: model).isUsable { found.append(model) }
        }
        if readyModels != found { readyModels = found }
    }

    /// The one on screen.
    var shown: RecordingSummary? {
        get { summaries.first { $0.id == chosen } ?? summaries.first }
        set { chosen = newValue?.id }
    }

    var isWorking: Bool {
        switch job {
        case nil, .completed, .failed: false
        default: true
        }
    }

    var failure: SummaryFailure? { if case .failed(let failure) = job { failure } else { nil } }

    /// Loads and follows until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between. The first
        // value only says to read everything.
        let changes = await library.changes().dropFirst()
        let updates = await service.jobUpdates()
        job = await service.jobState(for: id)
        var setups: [AsyncStream<ModelSetupState>] = []
        for model in ModelCatalogue.summaryModels { setups.append(await models.stateStream(of: model)) }
        await refreshModels()
        await load()
        await refreshAvailability()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await change in changes {
                    switch change {
                    case .updated(self.id), .reloaded:
                        await self.load()
                        await self.refreshAvailability()
                    default: break
                    }
                }
            }
            for setup in setups {
                group.addTask {
                    for await state in setup where !state.isBusy {
                        await self.refreshModels()
                        await self.refreshAvailability()
                    }
                }
            }
            group.addTask {
                for await update in updates where update.recordingID == self.id { await self.apply(update.state) }
            }
        }
    }

    func load() async {
        do {
            let loaded = try await store.summaries(for: id)
            if summaries != loaded { summaries = loaded }
            problem = nil
        } catch {
            summaries = []
            problem = HistoryText.message(for: error)
        }
    }

    /// Also when the app comes back: the person may have been in Settings.
    func refreshAvailability() async {
        let writer = writer
        let found = await service.availability(for: id, with: writer)
        // The choice changed meanwhile; its own question follows.
        guard writer == self.writer else { return }
        if availability != found { availability = found }
        // What was missing is there now.
        if found == .ready, failure == .unavailable(.needsSetup) { job = nil }
    }

    /// Whenever the page appears or the choice changes.
    func follow(_ preferences: AppPreferences?) async {
        self.preferences = preferences
        if let preferences { await ModelChoices.adopt(preferences, models: models) }
        await refreshModels()
        await refreshAvailability()
    }

    private func apply(_ state: SummaryJobState?) async {
        let before = job
        switch state {
        case .completed:
            chosen = nil
            await load()
            job = nil
            announce(String(localized: "Summary ready"))
        case .failed(let failure):
            job = state
            announce(String(localized: "Couldn’t make a summary") + ". " + SummaryWording.failure(failure, writer: asked))
            await refreshAvailability()
        case .waiting(let reason) where before != state:
            job = state
            announce(SummaryWording.waiting(reason))
        case nil:
            let wasWorking = isWorking
            job = nil
            // Only now: a cancel that comes while it is saved changes nothing.
            if wasWorking { announce(String(localized: "Summary cancelled")) }
        default: job = state
        }
    }

    // MARK: - Making

    /// Asks first when there is a summary already.
    /// - Parameter once: a model for this summary only. The setting stays.
    func askToMake(with once: SummaryWriter? = nil) {
        pending = once
        guard let shown else { return make() }
        question = summaries.contains { !$0.isFromDesktop } ? .makeAgain : shown.isFromDesktop ? .makeBeside : .makeAgain
    }

    func make() {
        let once = pending
        pending = nil
        let writer = once ?? writer
        // Asking again while one is made changes nothing.
        if !isWorking { preferences?.askedSummaries[id] = (writer, once != nil) }
        Task { await service.start(id, with: writer, as: nil) }
    }

    /// The same model again where it was chosen for one summary only.
    func tryAgain() {
        pending = preferences?.askedSummaries[id].flatMap { $0.isOnce ? $0.writer : nil }
        make()
    }

    func cancel() {
        Task { await service.cancel(id) }
    }

    // MARK: - With one that is there

    func share(_ summary: RecordingSummary) async {
        do { shared = try await store.exportSummary(summary.id, for: id) } catch {
            question = .problem(title: String(localized: "The summary was not shared"), message: HistoryText.message(for: error))
        }
    }

    func copy(_ summary: RecordingSummary) async {
        do {
            try await copier.copy(saying: String(localized: "Summary copied")) {
                try await store.plainSummary(summary.id, for: id)
            }
            copies += 1
        } catch {
            question = .problem(title: String(localized: "The summary was not copied"), message: HistoryText.message(for: error))
        }
    }

    /// The person has confirmed.
    func delete(_ summary: RecordingSummary) async {
        do {
            try await store.deleteSummary(summary.id, for: id)
            await load()
        } catch {
            await load()
            // Gone all the same, which is what was asked for.
            if problem == nil, !summaries.contains(where: { $0.id == summary.id }) { return }
            question = .problem(title: String(localized: "The summary was not deleted"), message: HistoryText.message(for: error))
        }
    }
}

extension View {
    /// Shows the questions of `model` and shares its copy.
    func summaryQuestions(_ model: RecordingSummaryModel) -> some View { modifier(SummaryQuestions(model: model)) }
}

private struct SummaryQuestions: ViewModifier {
    @Environment(AppPreferences.self) private var preferences: AppPreferences?
    private struct SharedFile: Identifiable {
        let url: URL
        var id: URL { url }
    }

    @Bindable var model: RecordingSummaryModel
    @State private var deletions = 0

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding { model.question != nil } set: { if !$0 { model.question = nil } }, presenting: model.question) {
                buttons($0)
            } message: {
                message($0)
            }
            .sheet(item: Binding { model.shared.map(SharedFile.init) } set: { if $0 == nil { model.shared = nil } }) { file in
                SystemShareSheet(url: file.url) { model.shared = nil }.presentationDetents([.medium, .large])
            }
            .task(id: preferences?.summaryWriter) { await model.follow(preferences) }
            .sheet(isPresented: $model.isSettingUp, onDismiss: { Task { await model.follow(preferences) } }) {
                NavigationStack {
                    SummaryModelScreen(fit: model.fit)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.isSettingUp = false } } }
                }
            }
            .sensoryFeedback(.warning, trigger: deletions)
            .sensoryFeedback(.success, trigger: model.copies)
    }

    private var title: Text {
        switch model.question {
        case .makeBeside: Text("Make another summary?")
        case .makeAgain: Text("Make the summary again?")
        case .delete: Text("Delete this summary?")
        case .problem(let title, _): Text(verbatim: title)
        case nil: Text(verbatim: "")
        }
    }

    @ViewBuilder private func buttons(_ question: RecordingSummaryModel.Question) -> some View {
        switch question {
        case .makeBeside, .makeAgain:
            Button(question == .makeAgain ? "Make again" : "Make a summary") { model.make() }
            Button("Cancel", role: .cancel) {}
        case .delete(let summary):
            Button("Delete", role: .destructive) {
                deletions += 1
                Task { await model.delete(summary) }
            }
            Button("Cancel", role: .cancel) {}
        case .problem:
            Button("OK") {}
        }
    }

    @ViewBuilder private func message(_ question: RecordingSummaryModel.Question) -> some View {
        switch question {
        case .makeBeside: Text("Your computer’s summary is kept. You can switch between the two.")
        case .makeAgain: Text("Replaces the summary made in this app once the new one is saved.")
        case .delete(let summary):
            if summary.isFromDesktop {
                Text("Permanently deletes the summary made on your computer. The recording and transcript stay.")
            } else {
                Text("Permanently deletes the summary made in this app. The recording and transcript stay.")
            }
        case .problem(_, let message): Text(verbatim: message)
        }
    }
}
