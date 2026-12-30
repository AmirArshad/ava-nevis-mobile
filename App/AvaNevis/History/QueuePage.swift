import AVCore
import SwiftUI

/// Everything that waits for a model or a download, in the order in which it runs.
struct QueuePage: View {
    @Environment(AppServices.self) private var services

    var body: some View { QueuePageContent(model: QueueModel(services: services)) }
}

private struct QueuePageContent: View {
    @State private var model: QueueModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: QueueModel) { _model = State(initialValue: model) }

    var body: some View {
        List {
            if let condition = model.condition { card(condition) }
            section(QueueWording.needsAttention, model.attention)
            section(QueueWording.inProgress, model.inProgress)
            if !model.waiting.isEmpty {
                Section {
                    if model.isQueuePaused { StatusLine(text: QueueWording.queuePaused, symbol: "pause.circle") }
                    rows(model.waiting)
                } header: { header(QueueWording.waitingSection) }
                .listRowBackground(AvaTheme.surface)
            }
            section(QueueWording.downloads, model.downloading)
        }
        .scrollContentBackground(.hidden)
        .frame(maxWidth: AvaTheme.columnWidth)
        .frame(maxWidth: .infinity)
        .background(AvaTheme.background)
        .overlay {
            if model.isLoaded, model.isEmpty {
                EmptyState(title: QueueWording.nothing, symbol: "list.bullet", message: "")
            }
        }
        .transaction { if reduceMotion { $0.animation = nil } }
        .navigationTitle(QueueWording.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.run() }
        .alert(
            model.question.flatMap(model.ask)?.title ?? "",
            isPresented: Binding { model.question.flatMap(model.ask) != nil } set: { if !$0 { model.question = nil } },
            presenting: model.question
        ) { question in
            if let ask = model.ask(question) {
                Button(ask.confirm, role: ask.isDestructive ? .destructive : nil) { Task { await model.confirm(question) } }
                Button(ask.keep, role: .cancel) {}
            }
        } message: { question in
            Text(model.ask(question)?.message ?? "")
        }
        .alert(QueueWording.notSavedTitle, isPresented: $model.showsNotSaved) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(QueueWording.notSavedMessage)
        }
        #if DEBUG
        .task { await askForPicture() }
        #endif
    }

    #if DEBUG
    /// `-QueueAsk cancel` or `pause`: the question about the job that is under way, for a picture.
    private func askForPicture() async {
        guard let kind = UserDefaults.standard.string(forKey: "QueueAsk") else { return }
        try? await Task.sleep(for: .milliseconds(800))
        guard let item = model.inProgress.first else { return }
        await model.choose(kind == "pause" ? .pause : .cancel, on: item)
    }
    #endif

    private func card(_ condition: QueueCondition) -> some View {
        InfoCard(title: QueueWording.conditionTitle(condition, device: model.device), purpose: "", tone: condition == .lowPowerAhead ? .neutral : .warning) {
            if condition == .lowPowerAhead {
                Button(QueueWording.continueAnyway) { Task { await model.continueInLowPower() } }
                    .contentButton(.secondary)
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private func section(_ title: String, _ items: [QueueItem]) -> some View {
        if !items.isEmpty {
            Section { rows(items) } header: { header(title) }
                .listRowBackground(AvaTheme.surface)
        }
    }

    private func rows(_ items: [QueueItem]) -> some View {
        ForEach(items) { item in QueueJobRow(model: model, item: item) }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.headline).foregroundStyle(AvaTheme.ink).textCase(nil)
    }
}
