import AVCore
import SwiftUI

/// The way from a recording to its older transcripts.
struct OlderTranscriptsButton: View {
    let count: Int?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: AvaTheme.gap) {
                Label("Older transcripts", systemImage: "clock.arrow.circlepath").foregroundStyle(AvaTheme.ink)
                Spacer(minLength: AvaTheme.gap)
                if let count { Text(count, format: .number).monospacedDigit() }
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(AvaTheme.secondary)
            .padding(.horizontal, AvaTheme.inset)
            .padding(.vertical, AvaTheme.gap)
            .frame(maxWidth: .infinity, minHeight: AvaTheme.target)
            .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.contentRadius))
            .padding(.horizontal, AvaTheme.gap)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the transcripts that were kept when this recording was transcribed again")
    }
}

/// The transcripts that were kept when a recording was transcribed again: read,
/// share or delete them. The current transcript is not among them.
struct OlderTranscriptsSheet: View {
    let recording: Recording
    /// The one to open at once.
    var opening: TranscriptVersionID? = nil
    @Environment(AppServices.self) private var services

    var body: some View {
        OlderTranscriptsContent(
            recording: recording,
            model: OlderTranscriptsModel(id: recording.id, library: services.library, path: opening.map { [$0] } ?? [])
        )
    }
}

private struct OlderTranscriptsContent: View {
    enum Sheet: Hashable, Identifiable {
        case share(TranscriptVersionID)
        case engine(EngineRun)
        var id: Self { self }
    }

    let recording: Recording
    @State var model: OlderTranscriptsModel
    @State private var sheet: Sheet?
    @Environment(\.dismiss) private var dismiss
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?

    var body: some View {
        NavigationStack(path: $model.path) {
            list
                .navigationTitle("Older transcripts")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                .navigationDestination(for: TranscriptVersionID.self) { id in
                    if let version = model.version(id) {
                        OlderTranscriptReader(recording: recording, version: version, model: model, sheet: $sheet)
                    } else {
                        ProgressView("Loading transcript")
                    }
                }
        }
        // Outside the stack: the list stops listening while a transcript covers it.
        .task {
            model.copier.isLocked = { [settings] in settings?.appLock.isClosed ?? false }
            await model.run()
        }
        .olderTranscriptQuestions(model)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .share(let version): ShareRecordingSheet(recording: recording, audioOnly: false, version: version)
            case .engine(let run): EngineInfoSheet(run: run)
            }
        }
    }

    private var list: some View {
        List {
            if !model.versions.isEmpty {
                Section {
                    ForEach(model.versions) { row($0).listRowBackground(AvaTheme.surface) }
                } header: {
                    Text("Kept when “\(recording.title)” was transcribed again. Current transcript not listed.")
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
    }

    @ViewBuilder private func row(_ version: TranscriptVersion) -> some View {
        if version.isReadable {
            NavigationLink(value: version.id) { OlderTranscriptRow(version: version) }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    deleteButton(version)
                    Button("Share", systemImage: "square.and.arrow.up") { sheet = .share(version.id) }.tint(AvaTheme.deep)
                }
                .contextMenu {
                    Button("Copy transcript", systemImage: "doc.on.doc") { Task { await model.copy(version) } }
                    Button("Share", systemImage: "square.and.arrow.up") { sheet = .share(version.id) }
                    Button("Transcript details", systemImage: "info.circle") { sheet = .engine(version.engineRun) }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) { model.question = .delete(version) }
                }
        } else {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                OlderTranscriptRow(version: version)
                Button("Delete", systemImage: "trash", role: .destructive) { model.question = .delete(version) }
                    .contentButton(.destructive)
                    .padding(.bottom, AvaTheme.gap)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) { deleteButton(version) }
        }
    }

    // Without the destructive role, which would take the row away before the answer.
    private func deleteButton(_ version: TranscriptVersion) -> some View {
        Button("Delete", systemImage: "trash") { model.question = .delete(version) }.tint(AvaTheme.recording)
    }

    @ViewBuilder private var placeholder: some View {
        switch model.phase {
        case .loading: ProgressView("Loading older transcripts")
        case .failed(let message):
            ContentUnavailableView {
                Label("Older transcripts could not be read", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            } actions: {
                Button("Try again") { Task { await model.load() } }.contentButton(.secondary)
            }
        case .ready:
            if model.versions.isEmpty {
                EmptyState(title: String(localized: "No older transcripts"), symbol: "clock.arrow.circlepath",
                           message: String(localized: "Transcripts you keep when transcribing again appear here."))
            }
        }
    }
}

/// Which engine made it, when, since when it is not the current one, and what was made by hand.
private struct OlderTranscriptRow: View {
    let version: TranscriptVersion

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Text(verbatim: HistoryText.engine(version.engineRun)).font(.headline).foregroundStyle(AvaTheme.ink)
            OlderTranscriptFacts(version: version)
            if !version.isReadable {
                StatusLine(text: String(localized: "Unreadable transcript. Can only be deleted."), tone: .error)
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, AvaTheme.gap)
        .accessibilityElement(children: .combine)
    }
}

private struct OlderTranscriptFacts: View {
    let version: TranscriptVersion

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Text("Made \(HistoryText.date(version.engineRun.completedAt))")
            Text("Set aside \(HistoryText.date(version.keptAt))")
            if !version.speakerNames.isEmpty { Text("Speaker names: \(HistoryText.list(version.speakerNames))") }
            if version.textEdited { Text("Text edited") }
        }
        .font(AvaTheme.metadata)
        .foregroundStyle(AvaTheme.secondary)
    }
}

/// An older transcript to read and to listen along with.
private struct OlderTranscriptReader: View {
    private enum Phase: Hashable { case loading, ready(ReadingTimeline), failed(String) }

    let recording: Recording
    let version: TranscriptVersion
    let model: OlderTranscriptsModel
    @Binding var sheet: OlderTranscriptsContent.Sheet?
    @Environment(AppServices.self) private var services

    var body: some View {
        Content(recording: recording, version: version, model: model, sheet: $sheet, services: services)
    }

    private struct Content: View {
        let recording: Recording
        let version: TranscriptVersion
        let model: OlderTranscriptsModel
        @Binding var sheet: OlderTranscriptsContent.Sheet?
        private let library: any RecordingLibrary
        @State private var player: PlayerModel
        @State private var phase = Phase.loading

        init(recording: Recording, version: TranscriptVersion, model: OlderTranscriptsModel,
             sheet: Binding<OlderTranscriptsContent.Sheet?>, services: AppServices) {
            self.recording = recording
            self.version = version
            self.model = model
            _sheet = sheet
            library = services.library
            _player = State(initialValue: PlayerModel(services: services))
        }

        var body: some View {
            Group {
                switch phase {
                case .loading: ProgressView("Loading transcript")
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Transcript could not be read", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(verbatim: message)
                    } actions: {
                        Button("Try again") { Task { await load() } }.contentButton(.secondary)
                    }
                case .ready(let timeline): reader(timeline)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AvaTheme.background)
            // Stays in view however far the page is scrolled.
            .navigationTitle("Older transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if case .ready = phase {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Share", systemImage: "square.and.arrow.up") {
                            player.pause()
                            sheet = .share(version.id)
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Delete", systemImage: "trash", role: .destructive) { model.question = .delete(version) }
                }
            }
            .task { await load() }
        }

        private func reader(_ timeline: ReadingTimeline) -> some View {
            TranscriptReader(timeline: timeline, player: player, openAt: nil) {
                header
                if timeline.lines.isEmpty {
                    StatusLine(text: TextState.noSpeech.line(device: HistoryText.device), symbol: "text.bubble")
                        .padding(.horizontal, AvaTheme.gap)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { PlayerBar(player: player, markers: timeline.markers) }
            .task { await player.run { try await library.audioURL(for: recording.id) } }
        }

        private var header: some View {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                StatusLine(text: String(localized: "Not the current transcript"), symbol: "clock.arrow.circlepath")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: recording.title).font(AvaTheme.recordingName(recording.title)).foregroundStyle(AvaTheme.ink)
                OlderTranscriptFacts(version: version)
                Button { sheet = .engine(version.engineRun) } label: {
                    HStack(spacing: AvaTheme.gap) {
                        EngineBadge(name: HistoryText.engine(version.engineRun))
                        Image(systemName: "info.circle").foregroundStyle(AvaTheme.secondary).accessibilityHidden(true)
                    }
                    .frame(minHeight: AvaTheme.target)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows what made this transcript")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(AvaTheme.inset)
            .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.contentRadius))
            .padding(.horizontal, AvaTheme.gap)
        }

        private func load() async {
            do {
                let transcript = try await model.transcript(version.id)
                let timeline = await ReadingTimeline.made(segments: transcript.segments, gaps: recording.gaps, markers: recording.markers)
                player.show(timeline.lines)
                phase = .ready(timeline)
            } catch {
                phase = .failed(HistoryText.message(for: error))
            }
        }
    }
}

extension View {
    /// Shows the questions of `model`.
    func olderTranscriptQuestions(_ model: OlderTranscriptsModel) -> some View {
        modifier(OlderTranscriptQuestions(model: model))
    }
}

private struct OlderTranscriptQuestions: ViewModifier {
    let model: OlderTranscriptsModel
    @State private var deletions = 0

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: isAsking, presenting: model.question) { question in
                switch question {
                case .delete(let version):
                    Button("Delete", role: .destructive) {
                        deletions += 1
                        Task { await model.delete(version) }
                    }
                    Button("Cancel", role: .cancel) {}
                case .problem: Button("OK") {}
                }
            } message: { question in
                switch question {
                case .delete(let version): Text(verbatim: HistoryText.deleteVersionMessage(version))
                case .problem(_, let message): Text(verbatim: message)
                }
            }
            .sensoryFeedback(.warning, trigger: deletions)
            .sensoryFeedback(.success, trigger: model.copies)
    }

    private var isAsking: Binding<Bool> {
        Binding { model.question != nil } set: { if !$0 { model.question = nil } }
    }

    private var title: Text {
        switch model.question {
        case .delete: Text("Delete this older transcript?")
        case .problem(let title, _): Text(verbatim: title)
        case nil: Text(verbatim: "")
        }
    }
}
