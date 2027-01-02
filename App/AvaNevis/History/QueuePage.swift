import AVCore
import SwiftUI

/// Everything that waits for a model or a download, in the order in which it runs.
struct QueuePage: View {
    @Environment(AppServices.self) private var services
    /// Made once, when the page appears: not with each redraw.
    @State private var model: QueueModel?

    var body: some View {
        Group {
            if let model { QueuePageContent(model: model) } else { Color.clear }
        }
        .onAppear { if model == nil { model = QueueModel(services: services) } }
    }
}

private struct QueuePageContent: View {
    @Bindable var model: QueueModel
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        List {
            if model.snapshot.isUnreadable { card(QueueWording.unreadable, tone: .warning) {} }
            if model.snapshot.hasSetAside {
                card(QueueWording.setAside, tone: .warning) {
                    Button(QueueWording.button(.dismiss)) { Task { await model.setAsideWasSeen() } }.contentButton(.secondary)
                }
            }
            if let condition = model.condition {
                card(QueueWording.conditionTitle(condition, device: model.device), tone: condition == .lowPowerAhead ? .neutral : .warning) {
                    if condition == .lowPowerAhead {
                        Button(QueueWording.continueAnyway) { Task { await model.continueInLowPower() } }.contentButton(.secondary)
                    }
                }
            }
            section(QueueWording.needsAttention, model.attention)
            section(QueueWording.inProgress, model.inProgress)
            if model.isQueuePaused {
                Section {} header: { StatusLine(text: QueueWording.queuePaused, symbol: "pause.circle").textCase(nil) }
            }
            section(QueueWording.waitingSection, model.waiting)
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
        .task {
            model.textSetup = textSetup
            await model.run()
        }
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

    private func card(_ title: String, tone: StatusLine.Tone, @ViewBuilder actions: @escaping () -> some View) -> some View {
        // A header and not a row: the list would cut a row's corners in its own shape.
        Section {} header: {
            InfoCard(title: title, purpose: "", tone: tone, actions: actions)
                .textCase(nil)
                .listRowInsets(EdgeInsets())
        }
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
