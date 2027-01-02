import AVCore
import AVTranscription
import SwiftUI

/// One recording: its name and facts, the transcript or why there is none, and
/// the player.
struct RecordingDetail: View {
    let id: RecordingID
    var position: TimeInterval?
    @Environment(AppServices.self) private var services

    init(id: RecordingID, position: TimeInterval? = nil) {
        self.id = id
        self.position = position
    }

    var body: some View {
        // A new recording is a new screen: its own player, scroll place and edits.
        RecordingDetailContent(id: id, position: position, services: services).id(id)
    }
}

@MainActor
@Observable
final class RecordingDetailModel {
    enum Phase: Hashable { case loading, ready, gone, failed(String) }

    let id: RecordingID
    private(set) var phase = Phase.loading
    private(set) var recording: Recording?
    private(set) var transcript: Transcript?
    /// What the transcript says about its speakers.
    private(set) var speakers: RecordingSpeakers?
    /// Speakers can be looked for: there are times, and nothing is about to replace the transcript.
    private(set) var canFindSpeakers = false
    /// Why a transcript that should be there cannot be read.
    private(set) var transcriptProblem: String?
    /// The error behind a failed transcription, as far as this launch knows it.
    private(set) var failureDetail: String?
    /// How many older transcripts are kept. `nil` when that could not be read; the way
    /// there is then shown without a number.
    private(set) var olderCount: Int? = 0
    private(set) var timeline = ReadingTimeline(segments: [], gaps: [], markers: [])
    private var job: TranscriptionJobState?
    /// Loads can overtake each other: only one asked for after the last that counted is used.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var answered = 0
    /// Loads that have not ended.
    @ObservationIgnored private var loading = 0

    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let transcription: any TranscriptionService
    @ObservationIgnored private let speakerLibrary: any SpeakerLibrary

    init(id: RecordingID, library: any RecordingLibrary, transcription: any TranscriptionService, speakers: any SpeakerLibrary = NoSpeakers()) {
        self.id = id
        self.library = library
        self.transcription = transcription
        speakerLibrary = speakers
    }

    var row: HistoryRow? { recording.map { HistoryRow(recording: $0, job: job) } }

    func run() async {
        // Subscribed before the first read. The first value only says to read everything.
        let changes = await library.changes().dropFirst()
        let updates = await transcription.jobUpdates()
        await apply(await transcription.jobState(for: id))
        await load()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await change in changes {
                    switch change {
                    case .updated(self.id): await self.load(isUpdate: true)
                    case .deleted(self.id), .reloaded: await self.load()
                    default: break
                    }
                }
            }
            group.addTask {
                for await update in updates where update.recordingID == self.id { await self.apply(update.state) }
            }
        }
    }

    func apply(_ state: TranscriptionJobState?) async {
        job = state
        let detail: String? = if case .failed? = state { await transcription.failureDetail(for: id) } else { nil }
        // The next state may be here already.
        if job == state { failureDetail = detail }
    }

    /// - Parameter isUpdate: the library said this recording changed. Without it,
    ///   everything is read.
    func load(isUpdate: Bool = false) async {
        asked += 1
        let turn = asked
        loading += 1
        defer { loading -= 1 }
        do {
            guard let loaded = try await library.recording(id) else {
                guard turn > answered else { return }
                answered = turn
                phase = .gone
                return
            }
            if isUpdate, onlyNameChanged(to: loaded) {
                guard turn > answered else { return }
                answered = turn
                recording = loaded
                return
            }
            var text: Transcript?
            var problem: String?
            var found: RecordingSpeakers?
            // Of the text that speakers can be put on. `nil`: they cannot.
            var hash: String?
            // The text is read between the speakers and the source. When both are about the same
            // text, it is that one. Otherwise it changed meanwhile: once more. A later change
            // sends an update of its own.
            for _ in 0..<2 {
                (text, problem) = (nil, nil)
                found = try? await speakerLibrary.speakers(for: id)
                do { text = try await library.transcript(for: id) } catch { problem = HistoryText.message(for: error) }
                // Only its hash: the rest is for a run, and reading it takes a while.
                hash = text == nil ? nil : try? await speakerLibrary.speakerSourceHash(for: id)
                guard let found, let hash, found.hash != hash else { break }
            }
            // Still about another text. Without labels until the update for that change is here.
            if let known = found, let hash, known.hash != hash { found = nil }
            if text == nil { found = nil }
            let canFind = hash != nil && text?.segments.isEmpty == false
            let older = try? await library.transcriptVersionCount(for: id)
            let comparedWith = answered
            let page = await Self.page(text, found, loaded, shown: (transcript, timeline))
            guard turn > answered else { return }
            // Another load answered during the comparison, which is then of no use.
            let isStale = answered != comparedWith
            answered = turn
            // No await from here on: what is shown together changes together.
            recording = loaded
            if olderCount != older { olderCount = older }
            if isStale || page.isNewText { transcript = text }
            if speakers != found { speakers = found }
            if canFindSpeakers != canFind { canFindSpeakers = canFind }
            transcriptProblem = problem
            // An equal one is not written: its new version would pass for a new text. Compared here
            // only when another load answered meanwhile, as what was compared with is then gone.
            if isStale ? page.timeline != timeline : page.isNewTimeline { timeline = page.timeline }
            phase = .ready
        } catch {
            guard turn > answered else { return }
            answered = turn
            phase = .failed(HistoryText.message(for: error))
        }
    }

    /// The name or the tag explains the whole change, and the content stays as read.
    /// An equal recording changed somewhere it does not show: speakers, a summary, a
    /// kept transcript. Not while another load is on its way, whose content this one
    /// would overtake.
    private func onlyNameChanged(to loaded: Recording) -> Bool {
        guard loading == 1, phase == .ready, transcriptProblem == nil, var known = recording, known != loaded else { return false }
        known.title = loaded.title
        known.tag = loaded.tag
        return known == loaded
    }

    /// Off the main actor: hours of text take a while to put in order and to compare.
    @concurrent private nonisolated static func page(
        _ text: Transcript?, _ found: RecordingSpeakers?, _ recording: Recording, shown: (Transcript?, ReadingTimeline)
    ) async -> (timeline: ReadingTimeline, isNewText: Bool, isNewTimeline: Bool) {
        let timeline = ReadingTimeline(segments: text?.segments ?? [], gaps: recording.gaps, markers: recording.markers,
                                       labels: found?.lines ?? [])
        return (timeline, text != shown.0, timeline != shown.1)
    }
}

private struct RecordingDetailContent: View {
    let id: RecordingID
    let position: TimeInterval?
    private let library: any RecordingLibrary
    private let work: any WorkQueueService
    #if DEBUG
    private let debugSummaries: SummaryFixture?
    private let debugSpeakers: SpeakerFixture?
    #endif
    @State private var model: RecordingDetailModel
    @State private var player: PlayerModel
    @State private var actions: RecordingActions
    @State private var summary: RecordingSummaryModel
    @State private var speakers: RecordingSpeakersModel
    @State private var page = DetailPage.first
    /// The transcript was left for the summary and comes back at the place that plays.
    @State private var hasLeftTranscript = false
    /// That place. Taken once: with every line that plays the reader would be moved again.
    @State private var returnsTo: TimeInterval?
    @State private var titleHidden = false
    @State private var mayGoOnAway: Set<WorkKind> = []
    @FocusState private var editingTitle: Bool
    @Environment(AppPreferences.self) private var preferences: AppPreferences?
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @Environment(\.scenePhase) private var scenePhase

    init(id: RecordingID, position: TimeInterval?, services: AppServices) {
        self.id = id
        self.position = position
        library = services.library
        work = services.work
        let model = RecordingDetailModel(
            id: id, library: services.library, transcription: services.transcription, speakers: services.speakers
        )
        _model = State(initialValue: model)
        _speakers = State(initialValue: RecordingSpeakersModel(page: model, services: services))
        _player = State(initialValue: PlayerModel(services: services))
        _actions = State(initialValue: RecordingActions(
            library: services.library, transcription: services.transcription, work: services.work
        ))
        #if DEBUG
        debugSummaries = services.summaries as? SummaryFixture
        debugSpeakers = services.speakerService as? SpeakerFixture
        #endif
        _summary = State(initialValue: RecordingSummaryModel(id: id, services: services))
    }

    var body: some View {
        Group {
            switch model.phase {
            case .loading: ProgressView("Loading recording")
            case .gone:
                EmptyState(title: String(localized: "Recording deleted"), symbol: "trash",
                           message: String(localized: "This recording is no longer in the library."))
            case .failed(let message):
                ContentUnavailableView {
                    Label("Recording could not be read", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: message)
                } actions: {
                    Button("Try again") { Task { await model.load() } }.contentButton(.secondary)
                }
            case .ready:
                if let row = model.row { reader(row) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AvaTheme.background)
        .navigationTitle(model.recording?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.run() }
        .environment(\.mayGoOnAway, mayGoOnAway)
        .task {
            for await snapshot in await work.snapshots() {
                let isStoppedByPower = snapshot.isLowPower && !snapshot.allowsLowPower
                let kinds = isStoppedByPower ? [] : Set(snapshot.jobs.filter { $0.recordingID == id && $0.runsAfterLeaving }.map(\.kind))
                if kinds != mayGoOnAway { mayGoOnAway = kinds }
            }
        }
        .task {
            summary.language = model.transcript?.language
            summary.isLocked = { [settings] in settings?.appLock.isLocked ?? false }
            summary.copier.isLocked = { [settings] in settings?.appLock.isClosed ?? false }
            await summary.run(preferences)
        }
        .task { actions.copier.isLocked = { [settings] in settings?.appLock.isClosed ?? false } }
        .task {
            speakers.isLocked = { [settings] in settings?.appLock.isLocked ?? false }
            await speakers.run(preferences)
        }
        // Another search hit in this recording is a place in its transcript.
        .onChange(of: position) {
            hasLeftTranscript = false
            page = .transcript
        }
        .onChange(of: model.transcript?.language) { summary.language = model.transcript?.language }
        .onChange(of: scenePhase) {
            if scenePhase == .active { Task { await summary.refreshAvailability() } }
        }
        // Back to the list. Beside the list there is nothing to go back to; the page then says it is gone.
        .onChange(of: model.phase) { if model.phase == .gone, isPresented { dismiss() } }
        .recordingActions(actions)
        .summaryQuestions(summary)
        .speakerQuestions(speakers, player: player)
        #if DEBUG
        .task(id: summary.summaries) {
            // Not while the page is still coming in.
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled, let fixture = debugSummaries, let question = fixture.question(for: summary.shown) { summary.question = question }
        }
        .task(id: model.phase) {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, model.phase == .ready, let debugSpeakers else { return }
            await debugSpeakers.show(on: speakers)
            if debugSpeakers.state == .speakersdetails, let run = model.recording?.engineRun {
                actions.sheet = .details(run, model.speakers?.result, language: model.transcript?.pick, summary: nil)
            }
        }
        #endif
    }

    /// Nothing to switch to without a transcript or a summary.
    private var hasPages: Bool { model.transcript?.segments.isEmpty == false || !summary.summaries.isEmpty }

    private var summaryOffer: SummaryDiscovery? {
        SummaryDiscovery.offer(
            phase: model.phase,
            transcriptProblem: model.transcriptProblem,
            transcription: model.recording?.transcription,
            segments: model.transcript?.segments ?? [],
            availability: summary.availability,
            writer: summary.writer,
            fit: summary.fit,
            wayOn: summary.wayOn,
            hasLoadedSummaries: summary.hasLoadedSummaries,
            hasSummaries: !summary.summaries.isEmpty,
            summaryProblem: summary.problem,
            isWorking: summary.isWorking,
            hasFailure: summary.failure != nil,
            offerDismissed: preferences?.summaryOfferDismissed ?? true
        )
    }

    @ViewBuilder private func content(_ row: HistoryRow) -> some View {
        if page == .summary, hasPages {
            SummaryPage(model: summary, player: player, readTranscript: showTranscript) { header(row) }
        } else {
            TranscriptReader(timeline: model.timeline, player: player, openAt: hasLeftTranscript ? returnsTo : position,
                             seeksOnOpening: !hasLeftTranscript,
                             rename: { label in speakers.canBeNamed(label) ? { speakers.askName(label) } : nil },
                             news: [
                                speakers.isWorking,
                                speakers.failure != nil,
                                speakers.found?.speakers.isEmpty == false,
                                speakers.outcome != nil,
                                speakers.showsOffer(preferences: preferences),
                             ],
                             header: {
                header(row)
                TranscriptStatus(row: row, transcript: model.transcript, problem: model.transcriptProblem,
                                 failureDetail: model.failureDetail, actions: actions)
                if model.olderCount != 0 {
                    OlderTranscriptsButton(count: model.olderCount) {
                        // The sheet has a player of its own.
                        player.pause()
                        actions.sheet = .olderTranscripts(row.recording)
                    }
                }
                SpeakersSection(model: speakers) { model.timeline.color(of: $0) }
            }, footer: {
                if let offer = summaryOffer, let preferences {
                    SummaryDiscoveryOffer(
                        offer: offer,
                        open: {
                            preferences.summaryOfferDismissed = true
                            page = .summary
                        },
                        dismiss: {
                            preferences.summaryOfferDismissed = true
                        }
                    )
                    .padding(.horizontal, AvaTheme.gap)
                    .padding(.top, AvaTheme.gap)
                }
            })
        }
    }

    private func showTranscript() {
        returnsTo = playingLine
        hasLeftTranscript = true
        page = .transcript
    }

    private var playingLine: TimeInterval? {
        guard let index = player.cursor?.index, model.timeline.lines.indices.contains(index) else { return nil }
        return model.timeline.lines[index].start
    }

    private func header(_ row: HistoryRow) -> some View {
        RecordingHeader(row: row, timeline: model.timeline, actions: actions, player: player, editing: $editingTitle,
                        speakers: model.speakers?.result, transcriptLanguage: model.transcript?.pick,
                        summary: summary.shown, summaryFirst: page == .summary,
                        makesRoom: page == .summary || row.recording.transcription == .pending)
            .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY < -40 } action: { titleHidden = $0 }
    }

    private func reader(_ row: HistoryRow) -> some View {
        content(row)
        .safeAreaBar(edge: .top, spacing: 0) {
            if hasPages {
                DetailPagePicker(page: Binding { page } set: {
                    if $0 == .summary, page != .summary {
                        preferences?.summaryOfferDismissed = true
                    }
                    if $0 == .transcript, page != .transcript {
                        returnsTo = playingLine
                        hasLeftTranscript = true
                    }
                    page = $0
                })
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { PlayerBar(player: player, markers: model.timeline.markers) }
        .toolbar {
            // The name is in the page. The bar repeats it once the page has scrolled away.
            ToolbarItem(placement: .principal) {
                Text(verbatim: row.recording.title).font(AvaTheme.recordingName(row.recording.title)).lineLimit(1)
                    .opacity(titleHidden ? 1 : 0).accessibilityHidden(!titleHidden)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Share", systemImage: "square.and.arrow.up") {
                    actions.sheet = .share(row.recording, audioOnly: false)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("More", systemImage: "ellipsis") { DetailMenu(row: row, actions: actions, speakers: speakers, summary: summary.shown, summaryFirst: page == .summary, editing: $editingTitle) }
            }
        }
        .onChange(of: model.timeline.version, initial: true) { player.show(model.timeline.lines) }
        // Ends with the screen, and the sound with it.
        .task { await player.run { try await library.audioURL(for: id) } }
        #if DEBUG
        .task(id: player.isReady) {
            if player.isReady, UserDefaults.standard.bool(forKey: "HistoryAutoplay") { player.togglePlayback() }
        }
        #endif
    }
}

/// Compact notice row after the last transcript line offering the Summary page.
/// Mirrors `NoticeView`'s centred two-column geometry with separate sibling buttons.
private struct SummaryDiscoveryOffer: View {
    let offer: SummaryDiscovery
    let open: () -> Void
    let dismiss: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        dismissButton
                        Spacer(minLength: 0)
                        chevron
                    }
                    Button(action: open) {
                        words
                            .padding([.horizontal, .bottom], AvaTheme.groupGap)
                            .frame(maxWidth: .infinity, minHeight: AvaTheme.target)
                            .contentShape(.rect)
                    }
                    .buttonStyle(NoticeOpenButtonStyle())
                    .accessibilityHint("Opens the Summary page")
                }
            } else {
                HStack(spacing: 0) {
                    dismissButton
                    Button(action: open) {
                        HStack(spacing: 0) {
                            words.padding(.vertical, AvaTheme.groupGap)
                            chevron
                        }
                        .frame(maxWidth: .infinity, minHeight: NoticeView.rowHeight)
                        .contentShape(.rect)
                    }
                    .buttonStyle(NoticeOpenButtonStyle())
                    .accessibilityHint("Opens the Summary page")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(.rect(cornerRadius: AvaTheme.contentRadius))
        .noticeShell()
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : NoticeView.rowWidth)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private var dismissButton: some View {
        Button("Dismiss summary suggestion permanently", systemImage: "xmark", action: dismiss)
            .labelStyle(.iconOnly)
            .contentButton(.quietest)
            .font(.footnote)
            .frame(width: AvaTheme.target, height: AvaTheme.target)
            .accessibilitySortPriority(-1)
    }

    private var words: some View {
        VStack(spacing: AvaTheme.small) {
            Text(verbatim: offer.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AvaTheme.ink)
            Text(verbatim: offer.line)
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(AvaTheme.strong)
            .frame(width: AvaTheme.target, height: AvaTheme.target)
            .accessibilityHidden(true)
    }
}

private struct NoticeOpenButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? AvaTheme.elevated : .clear)
    }
}

private struct DetailMenu: View {
    let row: HistoryRow
    let actions: RecordingActions
    let speakers: RecordingSpeakersModel
    let summary: RecordingSummary?
    let summaryFirst: Bool
    let editing: FocusState<Bool>.Binding

    var body: some View {
        Button("Rename", systemImage: "pencil") { editing.wrappedValue = true }
        Menu("Tag", systemImage: row.recording.tag == nil ? "tag" : "tag.fill") {
            RecordingTagPicker(selection: Binding {
                row.recording.tag
            } set: { slug in
                Task { await actions.setTag(slug, for: row.recording) }
            })
        }
        if speakers.page.transcript?.segments.isEmpty == false {
            Button("Copy transcript", systemImage: "doc.on.doc") { Task { await actions.copyTranscript(row.recording) } }
        }
        TranscriptionButton(row: row, actions: actions)
        // With speakers in the text, their own menu has it.
        if speakers.page.canFindSpeakers, !speakers.isWorking, speakers.found?.speakers.isEmpty == true {
            if speakers.isNew {
                Button("Find speakers", systemImage: "person.2") { speakers.find() }
            } else {
                FindAgainMenu(model: speakers)
            }
        }
        if let run = row.recording.engineRun {
            Button("Details", systemImage: "info.circle") {
                actions.sheet = .details(run, speakers.found?.result, language: speakers.page.transcript?.pick, summary: summary, summaryFirst: summaryFirst)
            }
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { actions.question = .delete(row.recording) }
    }
}

/// Name, date, length, microphone or file, how it ended and which engine wrote it down.
private struct RecordingHeader: View {
    let row: HistoryRow
    let timeline: ReadingTimeline
    let actions: RecordingActions
    let player: PlayerModel
    let editing: FocusState<Bool>.Binding
    let speakers: RecordingSpeakers.Result?
    let transcriptLanguage: LanguagePick?
    /// The one on screen, for the details sheet.
    let summary: RecordingSummary?
    let summaryFirst: Bool
    /// At the largest text the facts fill a screen, and the summary, or the language and the
    /// set-up of a recording that waits, would start below it.
    var makesRoom = false
    @State private var title = ""
    /// What the person chose.
    @State private var choice: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var expanded: Bool { choice ?? !(makesRoom && typeSize.isAccessibilitySize) }

    private var recording: Recording { row.recording }

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            // Beside the largest text the buttons leave no room for a word of the name.
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                name
                    .frame(minHeight: AvaTheme.target)
                HStack(spacing: 0) {
                    if let run = recording.engineRun {
                        Button { actions.sheet = .details(run, speakers, language: transcriptLanguage, summary: summary, summaryFirst: summaryFirst) } label: {
                            Image(systemName: "info.circle")
                                .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
                                .contentShape(.rect)
                        }
                        .accessibilityLabel("Details")
                        .accessibilityHint("Shows what made the transcript and the summary")
                    }
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy) { choice = !expanded }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
                            .contentShape(.rect)
                    }
                    .accessibilityLabel(expanded ? Text("Hide recording details") : Text("Show recording details"))
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(AvaTheme.accent)
            if expanded {
                facts
                if let tag = TagWording.label(recording.tag) {
                    Label(tag, systemImage: "tag")
                        .font(AvaTheme.metadata)
                        .foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Recording tag, \(tag)")
                }
            }
            if let reason = recording.endReason?.earlyEndText {
                StatusLine(text: reason, tone: .warning)
                    .font(AvaTheme.metadata)
            }
        }
        .labelStyle(RowLabelStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, AvaTheme.gap)
    }

    private var name: some View {
        TextField("Recording name", text: $title, axis: .vertical)
            .font(AvaTheme.recordingName(title))
            .foregroundStyle(AvaTheme.ink)
            .focused(editing)
            .submitLabel(.done)
            .accessibilityLabel("Recording name")
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint("Edits the name of this recording")
            // Return ends the edit; a name has one line, however it wraps.
            .onChange(of: title) {
                guard title.contains(where: \.isNewline) else { return }
                title = title.split(whereSeparator: \.isNewline).joined(separator: " ")
                editing.wrappedValue = false
            }
            .onChange(of: recording.title, initial: true) { if !editing.wrappedValue { title = recording.title } }
            .onChange(of: editing.wrappedValue) { if !editing.wrappedValue { commit() } }
            // A page that goes away does not report that the field lost the focus.
            .onDisappear { commit() }
    }

    private var facts: some View {
        ViewThatFits(in: .horizontal) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: AvaTheme.inset, verticalSpacing: AvaTheme.small) {
                GridRow { date; length }
                GridRow { origin; engine }
                GridRow { language }
            }
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: AvaTheme.inset) { date; length }
                    VStack(alignment: .leading, spacing: AvaTheme.small) { date; length }
                }
                origin
                engine
                language
            }
        }
        .font(AvaTheme.metadata)
        .foregroundStyle(AvaTheme.secondary)
    }

    private var date: some View {
        Label {
            Text(recording.date, format: .dateTime.month().day().year().hour().minute())
        } icon: { Image(systemName: "calendar") }
    }

    private var length: some View {
        Label { DurationText(seconds: recording.duration) } icon: { Image(systemName: "clock") }
    }

    /// The microphone, or for an imported recording the kind of file.
    @ViewBuilder private var origin: some View {
        if let kind = recording.importedFrom {
            Label(ImportWording.importedFrom(kind), systemImage: "tray.and.arrow.down")
        } else if let input = recording.inputName, !input.isEmpty {
            Label { Text(verbatim: input) } icon: { Image(systemName: "mic") }
                .accessibilityLabel("Recorded with \(input)")
        }
    }

    @ViewBuilder private var language: some View {
        if let pick = transcriptLanguage {
            Label { Text(verbatim: LanguageNames.name(pick)) } icon: { Image(systemName: "globe") }
                .accessibilityLabel("Recording language, \(LanguageNames.name(pick))")
        }
    }

    @ViewBuilder private var engine: some View {
        if let run = recording.engineRun { EngineBadge(name: run.engineLabel) }
    }

    private func commit() {
        let wanted = title
        Task {
            if await !actions.rename(recording, to: wanted) { title = recording.title }
        }
    }
}

/// The language while it can still be changed, what the queue is doing and what is missing,
/// above the text or in its place.
private struct TranscriptStatus: View {
    let row: HistoryRow
    let transcript: Transcript?
    let problem: String?
    let failureDetail: String?
    let actions: RecordingActions
    @Environment(HistoryHost.self) private var host: HistoryHost?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @Environment(\.mayGoOnAway) private var mayGoOnAway

    private var recording: Recording { row.recording }
    private var request: TranscriptionRequest? { recording.transcriptionRequest }

    var body: some View {
        let state = TranscriptState(row: row, transcript: transcript, problem: problem, table: preferences.table)
        if state != .complete {
            let status = RecordingStatus.of(recording, job: row.job, setup: textSetup, preferences: preferences, device: HistoryText.device)
            VStack(alignment: .leading, spacing: AvaTheme.inset) {
                line(state, status: status)
                if let note = state.note(
                    hasTranscript: transcript != nil, mayGoOnAway: mayGoOnAway.contains(.transcription), shown: status.state
                ) {
                    Text(verbatim: note).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if TranscriptBell.isWaiting(status.state) { TranscriptBell() }
                if state.canChangeLanguage(recording) { language }
                if case .unsupported = state {} else {
                    TranscriptionButton(row: row, actions: actions).contentButton(.secondary, maxWidth: .infinity)
                }
                if let technical = state.technical(failureDetail) { TechnicalDetails(text: technical) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(AvaTheme.inset)
            .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.contentRadius))
            .padding(.horizontal, AvaTheme.gap)
            .task { await preferences.readSystemLanguages(services.transcription) }
            .task(id: request) { textSetup?.need([request].compactMap(\.self)) }
        }
    }

    @ViewBuilder private var language: some View {
        LanguageRow(
            selection: request?.pick,
            label: String(localized: "Recording language")
        ) { pick in
            guard let request = preferences.request(for: pick) else { return }
            Task { await actions.changeLanguage(of: recording, to: request) }
        }
        if let language = request?.language, preferences.table.isWeak(language) {
            Text(verbatim: LanguageNames.weak).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func line(_ state: TranscriptState, status: RecordingStatus) -> some View {
        switch state {
        case .complete: EmptyView()
        case .noSpeech: StatusLine(text: TextState.noSpeech.line(device: HistoryText.device), symbol: "text.bubble")
        case .unsupported(let language):
            StatusLine(text: TextState.unsupported(language: language).line(device: HistoryText.device), symbol: "globe")
        // The reason stands below.
        case .failed: StatusLine(text: TextState.failed.line(device: HistoryText.device), tone: .error)
        case .needsAnswer:
            StatusLine(text: HistoryText.failure(code: HistoryText.replacementNotConfirmedCode, message: nil), tone: .warning)
        case .unreadable: StatusLine(text: String(localized: "Transcript could not be read"), tone: .error)
        case .notStarted, .audioOnly, .queued, .paused, .needsSetup, .deviceBusy, .preparing, .running:
            RecordingStatusLine(status: status) { actions.open($0) }
        }
    }
}

/// Why the reader shows what it shows.
enum TranscriptState: Hashable {
    /// The transcript is there and nothing else is going on.
    case complete
    case noSpeech, notStarted, audioOnly
    case queued, paused, needsSetup, deviceBusy, preparing
    case running(Double)
    case failed(String?, code: String)
    /// The transcript has hand-made changes, and the queue had no answer about them.
    case needsAnswer
    case unreadable(String)
    /// Saved, and nobody here takes its language.
    case unsupported(String)

    init(row: HistoryRow, transcript: Transcript?, problem: String?, table: EngineTable = EngineTable(apple: [])) {
        if !row.recording.audioOnly, row.recording.transcription == .pending, let request = row.recording.transcriptionRequest,
           request.engine == .unassigned, let language = request.language, table.isUnsupported(language) {
            self = .unsupported(language)
            return
        }
        switch row.job {
        case .waiting(.queued): self = .queued
        case .waiting(.appNotActive): self = .paused
        case .waiting(.needsModelSetup): self = .needsSetup
        case .waiting(.deviceBusy): self = .deviceBusy
        case .preparing: self = .preparing
        case .running(let fraction): self = .running(fraction)
        case .failed(let code, let message): self = Self.failed(code, message)
        case .completed, nil:
            if row.recording.audioOnly { self = .audioOnly; return }
            switch row.recording.transcription {
            case .failed(TranscriptionStatus.audioOnlyCode, _): self = .audioOnly
            case .failed(let code, let message): self = Self.failed(code, message)
            case .pending: self = .notStarted
            case .completed:
                if let problem {
                    self = .unreadable(problem)
                } else if let transcript {
                    self = transcript.segments.isEmpty ? .noSpeech : .complete
                } else {
                    self = .unreadable(String(localized: "The transcript file is missing."))
                }
            }
        }
    }

    private static func failed(_ code: String, _ message: String?) -> TranscriptState {
        code == HistoryText.replacementNotConfirmedCode ? .needsAnswer : .failed(message, code: code)
    }

    /// Until the transcription starts.
    func canChangeLanguage(_ recording: Recording) -> Bool {
        switch self {
        case .notStarted, .queued, .paused, .needsSetup, .deviceBusy, .unsupported: recording.audioOnly || recording.transcription == .pending
        case .audioOnly: true
        default: false
        }
    }

    /// For whoever asks: the code, which the library keeps, and the error while it is known.
    /// Not where nothing broke and the sentence says all there is.
    func technical(_ error: String?) -> String? {
        guard case .failed(_, let code) = self, !Self.explained.contains(code) else { return nil }
        return [code, error].compactMap(\.self).joined(separator: "\n").nilIfEmpty
    }

    private static let explained: Set = [
        TranscriptionFailureCode.cancelled, TranscriptionFailureCode.languageUnsupported, TranscriptionFailureCode.deviceUnsupported,
    ]

    /// A sentence under the state. An earlier transcript stays readable below a new attempt.
    /// - Parameter shown: what the line above says, where it says more than the job does.
    @MainActor func note(hasTranscript: Bool, mayGoOnAway: Bool = false, shown: TextState? = nil) -> String? {
        let earlier = hasTranscript ? String(localized: "The earlier transcript is shown below.") : nil
        // The line gives its own reason: nothing about a turn or about leaving goes with it.
        switch (self, shown) {
        case (.queued, let shown?) where shown != .waiting(.turn): return earlier
        case (.paused, let shown?) where shown != .waiting(.leftApp): return earlier
        default: break
        }
        return switch self {
        case .complete, .noSpeech, .notStarted, .deviceBusy: earlier.flatMap { self == .complete || self == .noSpeech ? nil : $0 }
        case .audioOnly: String(localized: "You can transcribe it now on this \(HistoryText.device).")
        case .queued: earlier ?? String(localized: "Queued behind another recording, or starting shortly.")
        case .paused: String(localized: "Continues when AvaNevis is open.")
        case .needsSetup: earlier
        case .unsupported: nil
        case .preparing: String(localized: "Loading model. First time can take over a minute.")
        case .running:
            earlier ?? (mayGoOnAway
                ? String(localized: "Runs on this \(HistoryText.device). May continue when you leave AvaNevis.")
                : String(localized: "Runs on this \(HistoryText.device). Pauses when you leave AvaNevis."))
        case .failed(let message, _): [message, earlier].compactMap(\.self).joined(separator: "\n").nilIfEmpty
        case .needsAnswer: String(localized: "Your edits were kept. No new transcript was saved. Try again to keep or replace them.")
        case .unreadable(let message): message
        }
    }
}

extension EnvironmentValues {
    /// The work on the recording that is shown which may go on after the app is left, as the queue says.
    @Entry var mayGoOnAway: Set<WorkKind> = []
}

extension Transcript {
    /// The language it was made in, as it is shown and chosen. A recording keeps its request
    /// only until the transcript is there.
    var pick: LanguagePick? {
        language.map(LanguagePick.language) ?? (engineRun.engine == .parakeetV3 ? .automatic : nil)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
