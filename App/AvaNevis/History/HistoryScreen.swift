import AVCore
import SwiftUI

/// The History tab. A compact window pushes the detail; a regular one shows it
/// beside the list. For another shell, use `HistoryList` and `RecordingDetail` directly.
struct HistoryScreen: View {
    @State private var selection: HistorySelection?
    @Environment(\.horizontalSizeClass) private var width

    init(selection: HistorySelection? = nil) {
        _selection = State(initialValue: selection)
    }

    var body: some View {
        if width == .regular {
            NavigationSplitView {
                HistoryList(selection: $selection)
                    .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 440)
            } detail: {
                if let selection {
                    NavigationStack { RecordingDetail(id: selection.id, position: selection.position) }
                } else {
                    EmptyState(title: String(localized: "No recording selected"), symbol: "waveform",
                               message: String(localized: "Choose a recording to read its transcript or listen to it."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(AvaTheme.background)
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack(path: path) {
                HistoryList(selection: $selection)
                    .navigationDestination(for: HistorySelection.self) { selection in
                        RecordingDetail(id: selection.id, position: selection.position)
                    }
            }
        }
    }

    /// The selection as a path, so that it survives a change of window size.
    private var path: Binding<[HistorySelection]> {
        Binding { selection.map { [$0] } ?? [] } set: { selection = $0.last }
    }
}

/// The recordings, newest first, with search. Rows are navigation links that
/// carry a `HistorySelection`; in a split view they set `selection`.
struct HistoryList: View {
    @Binding var selection: HistorySelection?
    @Environment(AppServices.self) private var services

    init(selection: Binding<HistorySelection?>) { _selection = selection }

    var body: some View { HistoryListContent(services: services, selection: $selection) }
}

private struct HistoryListContent: View {
    @Binding var selection: HistorySelection?
    @State private var model: HistoryModel
    @State private var actions: RecordingActions
    @State private var query = ""
    @Environment(HistoryHost.self) private var host: HistoryHost?

    init(services: AppServices, selection: Binding<HistorySelection?>) {
        _selection = selection
        _model = State(initialValue: HistoryModel(library: services.library, transcription: services.transcription))
        _actions = State(initialValue: RecordingActions(library: services.library, transcription: services.transcription))
    }

    private struct SearchKey: Hashable {
        var query: String
        var revision: Int
    }

    var body: some View {
        List(selection: listSelection) {
            if model.search == .idle {
                ForEach(model.rows) { row($0) }
            } else if case .found(let groups) = model.search {
                ForEach(groups) { group in
                    Section {
                        row(group.row)
                        ForEach(group.lines) { SearchLine(hit: $0) }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AvaTheme.background)
        .overlay { placeholder }
        .navigationTitle("History")
        .searchable(text: $query, prompt: "Titles and transcripts")
        .task { await model.run() }
        #if DEBUG
        .onAppear { query = UserDefaults.standard.string(forKey: "HistoryQuery") ?? query }
        #endif
        .task(id: SearchKey(query: query, revision: query.isEmpty ? 0 : model.revision)) {
            // Typing goes on; only the last pause is worth a search.
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            await model.search(query)
        }
        .onChange(of: model.revision) {
            guard model.phase == .ready, let id = selection?.id, !model.contains(id) else { return }
            selection = nil
        }
        .recordingActions(actions)
    }

    /// A search hit selects a place in a recording. Without the search, that
    /// recording's row is the selected one.
    private var listSelection: Binding<HistorySelection?> {
        Binding {
            model.search == .idle ? selection.map { HistorySelection($0.id) } : selection
        } set: { selection = $0 }
    }

    private func row(_ row: HistoryRow) -> some View {
        NavigationLink(value: HistorySelection(row.id)) {
            RecordingRow(recording: row.recording, job: row.job)
        }
        .listRowBackground(selection?.id == row.id ? AvaTheme.elevated : AvaTheme.surface)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // Without the destructive role, which would take the row away before the answer.
            Button("Delete", systemImage: "trash") { actions.question = .delete(row.recording) }
                .tint(AvaTheme.recording)
            Button("Rename", systemImage: "pencil") { actions.askRename(row.recording) }
        }
        .contextMenu { menu(row) }
    }

    @ViewBuilder private func menu(_ row: HistoryRow) -> some View {
        Button("Rename", systemImage: "pencil") { actions.askRename(row.recording) }
        TranscriptionButton(row: row, actions: actions, host: host)
        Button("Share audio", systemImage: "square.and.arrow.up") {
            actions.sheet = .share(row.recording, audioOnly: true)
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { actions.question = .delete(row.recording) }
    }

    @ViewBuilder private var placeholder: some View {
        switch (model.phase, model.search) {
        case (.loading, _): ProgressView("Loading recordings")
        case (.failed(let message), _): failure(message) { await model.reload() }
        case (.ready, .idle) where model.rows.isEmpty:
            EmptyState(title: String(localized: "No recordings yet"), symbol: "waveform",
                       message: String(localized: "Start a recording in Record. Your audio and transcripts will appear here."))
        case (.ready, .found([])): ContentUnavailableView.search(text: query)
        case (.ready, .failed(let message)): failure(message) { await model.search(query) }
        case (.ready, _): EmptyView()
        }
    }

    private func failure(_ message: String, retry: @escaping () async -> Void) -> some View {
        ContentUnavailableView {
            Label("Recordings could not be read", systemImage: "exclamationmark.triangle")
        } description: {
            Text(verbatim: message)
        } actions: {
            Button("Try again") { Task { await retry() } }.buttonStyle(.bordered)
        }
    }
}

/// "Transcribe" or "Retry transcription", when the recording can use it.
struct TranscriptionButton: View {
    let row: HistoryRow
    let actions: RecordingActions
    let host: HistoryHost?

    var body: some View {
        switch row.transcriptionAction {
        case .transcribe: Button("Transcribe", systemImage: "text.bubble", action: start)
        case .retry: Button("Retry transcription", systemImage: "arrow.clockwise", action: start)
        case nil: EmptyView()
        }
    }

    private func start() {
        Task { await actions.startTranscription(row.recording, preferred: host?.preferredRequest()) }
    }
}

private struct SearchLine: View {
    let hit: SearchHit

    var body: some View {
        NavigationLink(value: HistorySelection(hit.recordingID, at: hit.position)) {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                DurationText(seconds: hit.position ?? 0)
                    .font(AvaTheme.timestamp).foregroundStyle(AvaTheme.secondary)
                Text(verbatim: hit.snippet)
                    .foregroundStyle(AvaTheme.ink)
                    .lineLimit(3)
                    .writingDirection(strategy: .contentBased)
                    .multilineTextAlignment(strategy: .writingDirectionBased)
            }
            .padding(.vertical, AvaTheme.small)
            .accessibilityElement(children: .combine)
        }
        .listRowBackground(AvaTheme.surface)
        .accessibilityHint("Opens the recording at this line")
    }
}
