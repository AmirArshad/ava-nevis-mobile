import AVCore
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

    let id: RecordingID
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
    @ObservationIgnored private let speak: (String) -> Void
    /// Nothing is said while the app is locked.
    @ObservationIgnored var isLocked: () -> Bool = { false }

    init(id: RecordingID, services: AppServices,
         announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() }) {
        self.id = id
        library = services.library
        store = services.summaries
        service = services.summaryService
        speak = announce
    }

    private func announce(_ text: String) {
        if !isLocked() { speak(text) }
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
        let found = await service.availability(for: id, with: .apple)
        if availability != found { availability = found }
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
            announce(String(localized: "Couldn’t make a summary") + ". " + SummaryWording.failure(failure))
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
    func askToMake() {
        guard let shown else { return make() }
        question = summaries.contains { !$0.isFromDesktop } ? .makeAgain : shown.isFromDesktop ? .makeBeside : .makeAgain
    }

    func make() {
        Task { await service.start(id, with: .apple) }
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
