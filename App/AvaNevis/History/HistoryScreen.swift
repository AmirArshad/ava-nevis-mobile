import AVCore
import SwiftUI

/// The Library tab. A compact window pushes the detail; a regular one shows it
/// beside the list. For another shell, use `HistoryList` and `RecordingDetail` directly.
struct HistoryScreen: View {
    @State private var page: HistoryPage?
    @Environment(\.horizontalSizeClass) private var width
    @Environment(HistoryHost.self) private var host: HistoryHost?

    init(selection: HistorySelection? = nil) { self.init(page: selection.map(HistoryPage.recording)) }

    init(page: HistoryPage?) { _page = State(initialValue: page) }

    var body: some View {
        layout.onChange(of: host?.requested, initial: true) {
            guard let requested = host?.requested else { return }
            page = requested.page
            host?.requested = nil
        }
    }

    @ViewBuilder private var layout: some View {
        if width == .regular {
            NavigationSplitView {
                HistoryList(page: $page, isColumn: true)
                    .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 440)
            } detail: {
                if let page {
                    NavigationStack { HistoryPageView(page: page) }
                } else {
                    EmptyState(title: String(localized: "No recording selected"), symbol: "waveform",
                               message: String(localized: "Choose a recording to read or listen."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(AvaTheme.background)
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack(path: path) {
                HistoryList(page: $page)
                    .navigationDestination(for: HistoryPage.self) { HistoryPageView(page: $0) }
            }
        }
    }

    /// The page as a path, so that it survives a change of window size.
    private var path: Binding<[HistoryPage]> {
        Binding { page.map { [$0] } ?? [] } set: { page = $0.last }
    }
}

private struct HistoryPageView: View {
    let page: HistoryPage

    var body: some View {
        switch page {
        case .recording(let selection): RecordingDetail(id: selection.id, position: selection.position)
        case .recentlyDeleted: RecentlyDeletedScreen()
        case .queue: QueuePage()
        }
    }
}

/// The recordings, newest first, with search. Rows are navigation links that
/// carry a `HistoryPage`; in a split view they set `page`.
struct HistoryList: View {
    @Binding var page: HistoryPage?
    @Environment(AppServices.self) private var services
    @Environment(NeedsAttentionModel.self) private var attention

    /// Beside the detail, where the system puts the title in the bar.
    private let isColumn: Bool

    init(page: Binding<HistoryPage?>, isColumn: Bool = false) {
        _page = page
        self.isColumn = isColumn
    }

    var body: some View {
        HistoryListContent(services: services, attention: attention, page: $page, isColumn: isColumn)
    }
}

/// The way to the queue, when there is one. A view of its own, so that a step of its progress
/// does not draw the whole list again.
private struct QueueListRow: View {
    let queue: QueueModel
    let isSelected: Bool

    var body: some View {
        if let line = queue.row {
            NavigationLink(value: HistoryPage.queue) { QueueRow(line: line) }
                .listRowBackground(HistoryRowBackground(isSelected: isSelected))
        }
    }
}

private struct HistoryListContent: View {
    @Binding var page: HistoryPage?
    @State private var model: HistoryModel
    @State private var actions: RecordingActions
    @State private var queue: QueueModel
    @State private var questions = AttentionQuestions()
    private let attention: NeedsAttentionModel
    private let isColumn: Bool
    @State private var query = ""
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @Environment(AppPreferences.self) private var preferences: AppPreferences?
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    /// The question about backups, while it is open.
    @State private var backupQuestion: BackupChoiceModel?
    @State private var isRecording = false
    private let services: AppServices

    init(services: AppServices, attention: NeedsAttentionModel, page: Binding<HistoryPage?>, isColumn: Bool) {
        _page = page
        self.isColumn = isColumn
        self.attention = attention
        self.services = services
        _queue = State(initialValue: QueueModel(services: services))
        _model = State(initialValue: HistoryModel(library: services.library, transcription: services.transcription))
        _actions = State(initialValue: RecordingActions(
            library: services.library, transcription: services.transcription, work: services.work
        ))
    }

    private struct SearchKey: Hashable {
        var query: String
        var revision: Int
    }

    /// When the downloads that the rows speak of can have changed. Not with every step of a job.
    private struct NeedKey: Hashable {
        var revision: Int
        var languages: LanguageSettings?
        var system: [String]?
    }

    var body: some View {
        List(selection: listSelection) {
            if model.tagFilter != .all { clearFilter }
            // A section of its own: the first recording keeps the round corners of the list.
            if asksAboutBackup { Section { backupNotice } }
            if model.search == .idle {
                QueueListRow(queue: queue, isSelected: page == .queue)
                if !attention.isEmpty {
                    NeedsAttentionSection(
                        model: attention, questions: questions,
                        open: { page = .recording(HistorySelection($0)) },
                        deleteRecording: { actions.question = .delete($0) },
                        checkAgain: checkAgain
                    )
                }
                if placeholderIsRow { placeholderRow }
                if !hasFailed { ForEach(model.shownRows) { row(HistoryRow(recording: $0, job: nil)) } }
                if showsDeleted { Section { recentlyDeleted } }
            } else if case .found(let groups) = model.search {
                if placeholderIsRow { placeholderRow } else if model.searchLeavesOut { leftOut }
                ForEach(model.shown(groups)) { group in
                    Section {
                        row(group.row)
                        ForEach(group.lines) { SearchLine(hit: $0) }
                    }
                }
            } else if placeholderIsRow {
                placeholderRow
            }
        }
        .contentMargins(.top, AvaTheme.gap, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(AvaTheme.background)
        .overlay { if !placeholderIsRow { placeholder } }
        .brandedTitle("Library", spaceBelow: AvaTheme.gap, inline: isColumn)
        .searchable(text: $query, prompt: "Titles and transcripts")
        .toolbar { ToolbarItem(placement: .primaryAction) { filterMenu } }
        .task { await model.run() }
        .task {
            queue.textSetup = textSetup
            await queue.run()
        }
        .task(id: NeedKey(revision: model.revision, languages: preferences?.languages, system: preferences?.systemLanguages)) {
            textSetup?.need(model.recordings.compactMap(\.transcriptionRequest))
        }
        .task { await attention.load() }
        #if DEBUG
        .onAppear {
            query = UserDefaults.standard.string(forKey: "HistoryQuery") ?? query
            if let slug = UserDefaults.standard.string(forKey: "HistoryTag") {
                model.tagFilter = slug == "none" ? .untagged : .tagged(slug)
            }
        }
        #endif
        .task(id: SearchKey(query: query, revision: query.isEmpty ? 0 : model.revision)) {
            // Typing goes on; only the last pause is worth a search.
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            await model.search(query)
        }
        .onChange(of: model.revision) {
            guard model.phase == .ready, let id = selection?.id, !model.contains(id) else { return }
            page = nil
        }
        .task {
            for await status in await services.recorder.statusStream() where isRecording != (status.phase != .idle) {
                isRecording = status.phase != .idle
            }
        }
        // Closed in any way, it is not asked again.
        .sheet(item: $backupQuestion, onDismiss: { preferences?.backupQuestionSettled = true }) { BackupQuestionSheet(backup: $0) }
        .recordingActions(actions)
        .attentionQuestions(questions, model: attention)
    }

    private var asksAboutBackup: Bool {
        guard let preferences, dependencies != nil else { return false }
        return BackupQuestion.isDue(
            settled: preferences.backupQuestionSettled, answered: preferences.includeRecordingsInDeviceBackup != nil,
            setupDone: preferences.firstLaunchDone, hasRecording: !model.recordings.isEmpty, isRecording: isRecording,
            isRecovering: !attention.unsaved.isEmpty, isSearching: model.search != .idle || !query.isEmpty
        )
    }

    private var backupNotice: some View {
        NoticeView(
            content: BackupQuestion.notice, recordingID: nil, dismiss: { preferences?.backupQuestionSettled = true },
            setUp: {
                if let preferences, let dependencies {
                    backupQuestion = BackupChoiceModel(backup: dependencies.backup, preferences: preferences)
                }
            },
            hint: String(localized: "Asks about backups")
        )
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    }

    /// The list too: it cannot know by itself that the library can be read again.
    private func checkAgain() async {
        await attention.checkAgain()
        if hasFailed { await model.reload() }
    }

    /// The recording that is open.
    private var selection: HistorySelection? {
        if case .recording(let selection) = page { selection } else { nil }
    }

    /// A search hit selects a place in a recording. Without the search, that
    /// recording's row is the selected one.
    private var listSelection: Binding<HistoryPage?> {
        Binding {
            if model.search == .idle, let selection { .recording(HistorySelection(selection.id)) } else { page }
        } set: { page = $0 }
    }

    /// Shown while it holds something, or when it could not be counted. Settings
    /// always has the way there.
    private var showsDeleted: Bool { model.phase == .ready && model.deletedCount != 0 }

    private var hasFailed: Bool { if case .failed = model.phase { true } else { false } }

    /// Beside other rows, what stands for the recordings is a part of the list and not on
    /// top of it. Also below the button that clears the filter, which must stay in reach.
    private var placeholderIsRow: Bool {
        if model.tagFilter != .all {
            return switch model.search {
            case .idle: hasFailed || model.shownRows.isEmpty
            case .found(let groups): model.shown(groups).isEmpty
            case .searching, .failed: true
            }
        }
        guard model.search == .idle, hasFailed || model.recordings.isEmpty else { return false }
        return !attention.isEmpty || showsDeleted || queue.hasRow
    }

    private var placeholderRow: some View {
        placeholder
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private var filterMenu: some View {
        @Bindable var model = model
        return Menu(
            "Filter by tag",
            systemImage: model.tagFilter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
        ) {
            Picker("Filter by tag", selection: $model.tagFilter) {
                ForEach(TagFilter.choices, id: \.self) { Text(verbatim: $0.label).tag($0) }
            }
            .pickerStyle(.inline)
        }
        .accessibilityValue(model.tagFilter.label)
    }

    /// Says what narrows the list, and takes it away. What was typed stays.
    private var clearFilter: some View {
        Button { model.tagFilter = .all } label: {
            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                Text(verbatim: model.tagFilter.label)
                Image(systemName: "xmark").accessibilityHidden(true)
            }
        }
        .contentButton(.quiet)
        .font(.subheadline)
        .accessibilityLabel("Clear filter, \(model.tagFilter.label)")
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    /// Before the results, so that nobody reads them as all there is.
    private var leftOut: some View {
        Text("Some matches aren’t shown. Add a word to narrow the search.")
            .font(AvaTheme.metadata)
            .foregroundStyle(AvaTheme.secondary)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private var recentlyDeleted: some View {
        NavigationLink(value: HistoryPage.recentlyDeleted) {
            LabeledContent {
                if let count = model.deletedCount {
                    Text(count, format: .number).monospacedDigit().foregroundStyle(AvaTheme.secondary)
                        .accessibilityLabel("\(count) recordings")
                }
            } label: {
                Label("Recently Deleted", systemImage: "trash").foregroundStyle(AvaTheme.secondary)
            }
        }
        .listRowBackground(HistoryRowBackground(isSelected: page == .recentlyDeleted))
    }

    private var noRecordings: some View {
        ContentUnavailableView {
            VStack(spacing: AvaTheme.inset) {
                BrandMark(size: 56)
                Text("No recordings yet").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            }
        } description: {
            Text("Start in Record. Audio and transcripts appear here.").foregroundStyle(AvaTheme.secondary)
        }
    }

    private var noMatches: some View {
        ContentUnavailableView("No matching recordings", systemImage: "line.3.horizontal.decrease.circle")
    }

    private var noneOfTheFirst: some View {
        ContentUnavailableView {
            Label("None of the first matches fit this filter", systemImage: "line.3.horizontal.decrease.circle")
        } description: {
            Text("Add a word to narrow the search.").foregroundStyle(AvaTheme.secondary)
        }
    }

    private func row(_ row: HistoryRow) -> some View {
        ListedRecording(model: model, row: row, isSelected: selection?.id == row.id, actions: actions)
    }

    @ViewBuilder private var placeholder: some View {
        switch (model.phase, model.search) {
        case (.loading, _): ProgressView("Loading recordings")
        case (.failed(let message), _): failure(message) {
            await model.reload()
            await attention.load()
        }
        case (.ready, .idle) where model.recordings.isEmpty: noRecordings
        case (.ready, .idle) where model.shownRows.isEmpty: noMatches
        case (.ready, .found(let groups)) where model.tagFilter != .all && model.shown(groups).isEmpty:
            // The filter comes after the limit: what fits it can be among those left out.
            if model.searchLeavesOut { noneOfTheFirst } else { noMatches }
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
            Button("Try again") { Task { await retry() } }.contentButton(.secondary)
        }
    }
}

/// One recording of the list with what can be done with it. A view of its own, and the only
/// one that reads its job: a step of progress draws this row and not the list.
private struct ListedRecording: View {
    let model: HistoryModel
    /// As the list or the search has it.
    let row: HistoryRow
    let isSelected: Bool
    let actions: RecordingActions

    var body: some View {
        let row = model.current(self.row)
        NavigationLink(value: HistoryPage.recording(HistorySelection(row.id))) {
            RecordingRow(recording: row.recording, job: row.job) { actions.open($0) }
        }
        .listRowBackground(HistoryRowBackground(isSelected: isSelected))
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
        TranscriptionButton(row: row, actions: actions)
        Button("Share audio", systemImage: "square.and.arrow.up") {
            actions.sheet = .share(row.recording, audioOnly: true)
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { actions.question = .delete(row.recording) }
    }
}

/// The selected row is raised and has a line in its margin.
private struct HistoryRowBackground: View {
    let isSelected: Bool

    var body: some View {
        (isSelected ? AvaTheme.elevated : AvaTheme.surface)
            .overlay(alignment: .leading) {
                if isSelected { AvaTheme.accent.frame(width: 2).padding(.vertical, AvaTheme.gap) }
            }
    }
}

/// "Transcribe", "Retry transcription" or "Transcribe again", when the recording can use it.
struct TranscriptionButton: View {
    let row: HistoryRow
    let actions: RecordingActions

    var body: some View {
        switch row.transcriptionAction {
        case .transcribe: Button("Transcribe", systemImage: "text.bubble", action: start)
        case .retry: Button("Retry transcription", systemImage: "arrow.clockwise", action: start)
        case .again: Button("Transcribe again", systemImage: "arrow.clockwise", action: start)
        case nil: EmptyView()
        }
    }

    private func start() {
        Task { await actions.startTranscription(row.recording) }
    }
}

private struct SearchLine: View {
    let hit: SearchHit

    var body: some View {
        NavigationLink(value: HistoryPage.recording(HistorySelection(hit.recordingID, at: hit.position))) {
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
