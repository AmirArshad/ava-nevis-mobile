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
        /// The same, and the new one has another format.
        case makeInFormat(SummaryFormat, replacing: SummaryFormat)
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
    /// The list of all that write summaries is open.
    var isChoosing = false
    /// The downloaded model whose consent page is open.
    var consent: ModelID?
    /// What each downloaded model says about this recording.
    private(set) var downloadable: [ModelID: SummaryAvailability] = [:]
    /// Of the transcript, once the page has read it.
    var language: String?
    /// What was tapped for a summary that is still being asked about.
    @ObservationIgnored private var pending: Pending?

    private struct Pending {
        var once: SummaryWriter?
        /// The picked one.
        var format: SummaryFormat?
        /// The one that the question names. It counts, whatever tag the recording gets later.
        var named: SummaryFormat?
        /// The summary that the question is about.
        var replaces: SummaryID?
    }

    /// Of the job that is not finished, or that failed last, as it is kept with the job.
    private var request: SummaryRequest?
    /// The recording's, as the library has it now.
    private(set) var tag: String?
    /// The current one first.
    private(set) var summaries: [RecordingSummary] = []
    /// Why saved summaries cannot be read.
    private(set) var problem: String?
    /// `true` once the initial `load()` in `run()` has finished (empty, non-empty, or errored).
    private(set) var hasLoadedSummaries = false
    /// `nil` until it is known.
    private(set) var availability: SummaryAvailability?
    private(set) var job: SummaryJobState?
    var question: Question? { didSet { askedAbout = ownSummary?.id } }
    /// The summary of this app that was there when the question came up.
    @ObservationIgnored private var askedAbout: SummaryID?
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
    var asked: SummaryWriter { request?.writer ?? preferences?.askedSummaries[id]?.request.writer ?? writer }

    /// The format of the latest one, where it was picked or settled. `nil` where it follows the tag.
    var askedFormat: SummaryFormat? { preferences?.askedSummaries[id]?.request.format ?? request?.format }

    /// What a plain tap makes.
    var nextFormat: SummaryFormat { SummaryFormat(tag: tag) }

    /// The summary of this app that a new one would replace: the one on screen, else the latest.
    private var ownSummary: RecordingSummary? {
        if let shown, !shown.isFromDesktop { return shown }
        return summaries.first { !$0.isFromDesktop }
    }

    /// Set when the next one differs in format from the one it replaces.
    var otherFormat: SummaryFormat? {
        guard let old = ownSummary?.format, old != nextFormat else { return nil }
        return nextFormat
    }

    func offer(after failure: SummaryFailure, asked: SummaryWriter) -> Offer {
        switch failure {
        case .refused where asked == .apple:
            otherWriter ?? .memory
        case .unavailable(.needsSetup), .unavailable(.tooLittleMemory): .settings
        default: .retry
        }
    }

    /// A downloaded model for one summary, or the way to one. `nil` where none fits this device.
    private var otherWriter: Offer? {
        fit != .fits ? nil : readyModels.isEmpty ? .settings : .models(readyModels)
    }

    /// Under the warning, before a summary is made.
    var offerBeforeMaking: Offer? {
        SummaryWording.oftenWrong(writer, nextFormat) == nil ? nil : otherWriter
    }

    /// Under the warning of a finished one, unless the same is offered above it.
    func offer(under summary: RecordingSummary) -> Offer? {
        guard SummaryWording.oftenWrong(summary.writer, summary.format) != nil, !isWorking, let offer = otherWriter else { return nil }
        if let failure { return self.offer(after: failure, asked: asked) == offer ? nil : offer }
        // The setting's model is gone, and that is said with the way to the settings.
        return availability == .needsSetup && offer == .settings ? nil : offer
    }

    /// What the question says before a summary of this app is replaced.
    /// - Parameter old: the format that goes, where the new one is another.
    func replacingMessage(_ old: SummaryFormat?) -> String {
        let replaces = if let old {
            String(localized: "Replaces the \(SummaryWording.formatName(old)) summary made in this app once the new one is saved.")
        } else {
            String(localized: "Replaces the summary made in this app once the new one is saved.")
        }
        let warning = SummaryWording.oftenWrong(pending?.once ?? writer, pending?.format ?? nextFormat)
        return [replaces, warning].compactMap(\.self).joined(separator: " ")
    }

    func refreshModels() async {
        var found: [ModelID] = []
        var said: [ModelID: SummaryAvailability] = [:]
        for model in ModelCatalogue.summaryModels where fit == .fits {
            let availability = await service.availability(for: id, with: .downloaded(model))
            said[model] = availability
            guard await models.state(of: model).isUsable else { continue }
            // One that does not know the language, or has too little memory, could only fail.
            switch availability {
            case .unsupportedLanguage, .tooLittleMemory: continue
            default: break
            }
            found.append(model)
        }
        if downloadable != said { downloadable = said }
        if readyModels != found { readyModels = found }
    }

    /// `nil` where a summary can be offered, or the chosen model only has to be set up.
    var wayOn: SummaryWayOn? {
        availability.flatMap {
            SummaryWayOn($0, writer: writer, fit: fit, models: downloadable, installed: readyModels,
                         language: language ?? preferences?.languages.usual)
        }
    }

    /// Opens the setup of the writer that the job waits for or failed without, which need not be
    /// the usual one any more. Without such a job the page about summaries.
    func setUp() {
        if job == .waiting(.needsSetup) || failure == .unavailable(.needsSetup), let needed = asked.downloadedModel {
            consent = needed
        } else {
            isSettingUp = true
        }
    }

    /// An installed model writes summaries from now on. None is made by this.
    func use(_ model: ModelID) {
        guard let preferences else { return }
        ModelChoices.choose(.downloaded(model), preferences)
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

    /// Why a job waits for Apple's model, where the person can change it.
    var unavailableInSettings: String? {
        guard writer == .apple, availability == .turnedOff else { return nil }
        return SummaryWording.unavailable(.turnedOff)
    }

    var failure: SummaryFailure? { if case .failed(let failure) = job { failure } else { nil } }

    /// Loads and follows until the task is cancelled. It alone looks for the first time, with the
    /// choice in `preferences`; `follow` is for a choice that changes later.
    func run(_ preferences: AppPreferences? = nil) async {
        if let preferences { self.preferences = preferences }
        // Subscribed before the first read, so that nothing falls in between. The first
        // value only says to read everything.
        let changes = await library.changes().dropFirst()
        let updates = await service.jobUpdates()
        job = await service.jobState(for: id)
        request = await service.request(for: id)
        // Each stream starts with the state that is there now, which is no news. It is known by
        // one read after the subscription and before what the page reads, so that a change between
        // them is not taken for it.
        var setups: [(AsyncStream<ModelSetupState>, ModelSetupState)] = []
        for model in ModelCatalogue.summaryModels {
            setups.append((await models.stateStream(of: model), await models.state(of: model)))
        }
        if let preferences { await ModelChoices.adopt(preferences, models: models) }
        await refreshModels()
        await load()
        hasLoadedSummaries = true
        await refreshAvailability()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await change in changes {
                    switch change {
                    case .updated(self.id), .reloaded:
                        await self.load()
                        await self.refreshModels()
                        await self.refreshAvailability()
                    default: break
                    }
                }
            }
            for (setup, known) in setups {
                group.addTask {
                    var last = known
                    // A download agreed to from the page is taken up as soon as it is here.
                    for await state in setup where state != last {
                        last = state
                        if !state.isBusy { await self.follow(self.preferences) }
                    }
                }
            }
            group.addTask {
                for await update in updates where update.recordingID == self.id { await self.apply(update.state) }
            }
        }
    }

    func load() async {
        // What could not be read leaves the tag as it was.
        var isRetagged = false
        if let recording = try? await library.recording(id), tag != recording.tag {
            tag = recording.tag
            isRetagged = true
        }
        do {
            let loaded = try await store.summaries(for: id)
            if summaries != loaded { summaries = loaded }
            problem = nil
        } catch {
            summaries = []
            problem = HistoryText.message(for: error)
        }
        switch question {
        case .makeAgain, .makeBeside, .makeInFormat:
            // Another window can have made or deleted one: nobody was asked about that.
            if ownSummary?.id != askedAbout || question == .makeBeside && !summaries.contains(where: \.isFromDesktop) {
                question = nil
                pending = nil
            } else if isRetagged {
                // It names the format that will be made.
                askToMake(with: pending?.once, as: pending?.format)
            }
        case .delete, .problem, nil: break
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

    /// When the choice changes, or can have changed. The page's first look is in `run`.
    func follow(_ preferences: AppPreferences?) async {
        self.preferences = preferences
        if let preferences { await ModelChoices.adopt(preferences, models: models) }
        await refreshModels()
        await refreshAvailability()
    }

    private func apply(_ state: SummaryJobState?) async {
        let before = job
        // Another window, or the page of all tasks, can have asked.
        request = await service.request(for: id)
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
    /// - Parameters:
    ///   - once: a model for this summary only. The setting stays.
    ///   - format: for this summary only. The tag stays. `nil` follows the tag.
    func askToMake(with once: SummaryWriter? = nil, as format: SummaryFormat? = nil) {
        pending = Pending(once: once, format: format)
        guard !summaries.isEmpty else { return make() }
        if let own = ownSummary {
            pending?.replaces = own.id
            let new = format ?? nextFormat
            if let old = own.format, old != new {
                pending?.named = new
                question = .makeInFormat(new, replacing: old)
            } else { question = .makeAgain }
        } else { question = .makeBeside }
    }

    /// The failed request again, with only its model changed.
    func askToMake(instead writer: SummaryWriter) {
        askToMake(with: writer, as: askedFormat)
    }

    /// A downloaded model in the place of Apple's, for this one summary: in the format of the
    /// summary it stands under, or before there is one in the tag's.
    func askToMake(with model: ModelID, under summary: RecordingSummary?) {
        askToMake(with: .downloaded(model), as: summary?.format)
    }

    func make() {
        // Nothing where the question went meanwhile.
        guard let asked = pending else { return }
        pending = nil
        let request = SummaryRequest(writer: asked.once ?? writer, format: asked.format ?? asked.named, replaces: asked.replaces)
        // Asking again while one is made changes nothing, nor does it in the moment before the
        // service says that it has begun: what is remembered is what it was really asked for.
        guard !isWorking else { return }
        job = .preparing
        self.request = request
        preferences?.askedSummaries[id] = (request, asked.once != nil)
        Task { await service.start(id, request) }
    }

    /// The same again, and with the same model where it was chosen for one summary only. After a
    /// restart nobody knows that any more: then with the model that was asked.
    func tryAgain() {
        let asked = preferences?.askedSummaries[id]
        let request = asked?.request ?? request
        let isOnce = asked?.isOnce ?? true
        pending = Pending(once: isOnce ? request?.writer : nil, format: request?.format, replaces: request?.replaces)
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
            // Not when the page appears: `run` asks then.
            .onChange(of: preferences?.summaryWriter) { Task { await model.follow(preferences) } }
            .sheet(isPresented: $model.isSettingUp, onDismiss: { Task { await model.follow(preferences) } }) {
                NavigationStack {
                    SummariesStep(language: model.language)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.isSettingUp = false } } }
                }
            }
            .sheet(isPresented: $model.isChoosing, onDismiss: { Task { await model.follow(preferences) } }) {
                NavigationStack {
                    SummaryModelScreen(fit: model.fit)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.isChoosing = false } } }
                }
            }
            .sheet(isPresented: Binding { model.consent != nil } set: { if !$0 { model.consent = nil } },
                   onDismiss: { Task { await model.follow(preferences) } }) {
                if let id = model.consent {
                    NavigationStack {
                        ModelChoicePage(model: id, title: String(localized: "Set up summaries"))
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.consent = nil } } }
                    }
                }
            }
            .sensoryFeedback(.warning, trigger: deletions)
            .sensoryFeedback(.success, trigger: model.copies)
    }

    private var title: Text {
        switch model.question {
        case .makeBeside: Text("Make another summary?")
        case .makeAgain: Text("Make the summary again?")
        case .makeInFormat(let format, _): Text("Make a new summary in \(SummaryWording.formatName(format)) format?")
        case .delete: Text("Delete this summary?")
        case .problem(let title, _): Text(verbatim: title)
        case nil: Text(verbatim: "")
        }
    }

    @ViewBuilder private func buttons(_ question: RecordingSummaryModel.Question) -> some View {
        switch question {
        case .makeBeside, .makeAgain, .makeInFormat:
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
        case .makeAgain: Text(verbatim: model.replacingMessage(nil))
        case .makeInFormat(_, let old): Text(verbatim: model.replacingMessage(old))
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
