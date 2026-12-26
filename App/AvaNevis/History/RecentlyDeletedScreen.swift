import AVCore
import SwiftUI

/// The recordings the user deleted in the last 30 days: restore them or delete
/// them for good. Nothing is played, read or shared from here. Needs a
/// navigation stack around it.
struct RecentlyDeletedScreen: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        RecentlyDeletedContent(model: RecentlyDeletedModel(library: services.library, transcription: services.transcription))
    }
}

private struct RecentlyDeletedContent: View {
    @State var model: RecentlyDeletedModel
    @State private var questions = AttentionQuestions()
    @Environment(NeedsAttentionModel.self) private var attention
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            if model.unreadableCount > 0 || !notices.isEmpty {
                Section {
                    ForEach(notices) { notice in
                        AttentionNoticeRow(notice: notice, model: attention, dismiss: { attention.dismiss(notice) })
                    }
                    // Each one listed below says this itself.
                    if model.unreadableCount > model.unreadable.count {
                        StatusLine(text: HistoryText.unreadableEntries(count: model.unreadableCount), tone: .warning)
                    }
                    ForEach(model.unreadable) { UnreadableEntryRow(entry: $0, model: attention, questions: questions) }
                }
                .listRowBackground(AvaTheme.surface)
            }
            if !model.entries.isEmpty {
                Section {
                    ForEach(model.entries) { row($0) }
                } header: {
                    Text(HistoryText.recentlyDeletedRule(bytes: model.byteCount))
                        .font(.subheadline)
                        .foregroundStyle(AvaTheme.secondary)
                        .textCase(nil)
                        .padding(.bottom, AvaTheme.gap)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AvaTheme.background)
        .overlay { placeholder }
        .navigationTitle("Recently Deleted")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !model.entries.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("Delete all", role: .destructive) { Task { await model.askDeleteAll() } }
                        .tint(AvaTheme.recording)
                }
            }
        }
        .task { await model.run() }
        // The days left go on counting while the app is away.
        .onChange(of: scenePhase) { if scenePhase == .active { Task { await model.load() } } }
        .recentlyDeletedQuestions(model)
        .attentionQuestions(questions, model: attention)
    }

    /// What became of entries that could not be read. History shows the same.
    private var notices: [AttentionNotice] {
        attention.notices.filter { if case .library(let finding) = $0.subject { finding.unreadable != nil } else { false } }
    }

    private func row(_ entry: DeletedRecording) -> some View {
        DeletedRecordingRow(entry: entry, timeLeft: model.timeLeft(entry))
            .listRowBackground(AvaTheme.surface)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // Without the destructive role, which would take the row away before the answer.
                Button("Delete now", systemImage: "trash") { model.question = .deleteNow(entry) }
                    .tint(AvaTheme.recording)
                Button("Restore", systemImage: "arrow.uturn.backward") { restore(entry) }
                    .tint(AvaTheme.deep)
            }
            .contextMenu {
                Button("Restore", systemImage: "arrow.uturn.backward") { restore(entry) }
                Divider()
                Button("Delete now", systemImage: "trash", role: .destructive) { model.question = .deleteNow(entry) }
            }
    }

    private func restore(_ entry: DeletedRecording) {
        Task { await model.restore(entry) }
    }

    @ViewBuilder private var placeholder: some View {
        switch model.phase {
        case .loading: ProgressView("Loading recordings")
        case .failed(let message):
            ContentUnavailableView {
                Label("Recently Deleted could not be read", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            } actions: {
                Button("Try again") { Task { await model.load() } }.contentButton(.secondary)
            }
            .background(AvaTheme.background)
        case .ready:
            if model.entries.isEmpty, model.unreadableCount == 0, notices.isEmpty {
                EmptyState(title: String(localized: "Nothing in Recently Deleted"), symbol: "trash",
                           message: String(localized: "A recording you delete in History is kept here for \(RecentlyDeleted.keepingDays) days. After that it is deleted for good."))
            }
        }
    }
}

private struct DeletedRecordingRow: View {
    let entry: DeletedRecording
    let timeLeft: String

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(verbatim: entry.recording.title).font(.headline).foregroundStyle(AvaTheme.ink)
                RecordingFacts(recording: entry.recording)
            }
            ViewThatFits(in: .horizontal) {
                HStack { status; Spacer(minLength: 4); size }
                VStack(alignment: .leading, spacing: AvaTheme.gap) { status; size }
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .font(AvaTheme.metadata)
        .padding(.vertical, AvaTheme.small)
        .separatorFromEdge()
        .accessibilityElement(children: .combine)
    }

    private var status: some View { StatusLine(text: timeLeft, symbol: "clock") }

    private var size: some View {
        Text(entry.byteCount, format: .byteCount(style: .file)).foregroundStyle(AvaTheme.secondary)
    }
}

extension View {
    /// Shows the questions of `model`.
    func recentlyDeletedQuestions(_ model: RecentlyDeletedModel) -> some View {
        modifier(RecentlyDeletedQuestions(model: model))
    }
}

private struct RecentlyDeletedQuestions: ViewModifier {
    let model: RecentlyDeletedModel
    @State private var deletions = 0

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: isAsking, presenting: model.question) { question in
                switch question {
                case .deleteNow(let entry):
                    Button("Delete now", role: .destructive) {
                        deletions += 1
                        Task { await model.deleteNow(entry) }
                    }
                    Button("Cancel", role: .cancel) {}
                case .deleteAll(let ids):
                    Button("Delete all", role: .destructive) {
                        deletions += 1
                        Task { await model.deleteAll(ids) }
                    }
                    Button("Cancel", role: .cancel) {}
                case .problem: Button("OK") {}
                }
            } message: { question in
                switch question {
                case .deleteNow: Text("The audio and transcript are deleted from this \(HistoryText.device) for good. This cannot be undone.")
                case .deleteAll(let ids): Text(HistoryText.deleteAllMessage(count: ids.count))
                case .problem(_, let message): Text(verbatim: message)
                }
            }
            .sensoryFeedback(.warning, trigger: deletions)
    }

    private var isAsking: Binding<Bool> {
        Binding { model.question != nil } set: { if !$0 { model.question = nil } }
    }

    private var title: Text {
        switch model.question {
        case .deleteNow(let entry): Text("Delete “\(entry.recording.title)” now?")
        case .deleteAll: Text("Delete everything in Recently Deleted?")
        case .problem(let title, _): Text(verbatim: title)
        case nil: Text(verbatim: "")
        }
    }
}
