#if DEBUG
import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import AVModels
import AVTranscription
import SwiftUI

/// Shows History on a library made for looking at it.
///
/// Launch with `-HistoryPreview list|detail|imported|rtl|empty|states|search|failed|audio|share|engine|rename|delete|transcribe`,
/// `replace` (the detail of a recording whose speakers have names, with the question before it is
/// transcribed again), `replacemany` (the same with more names and changed text), `needsanswer` (without
/// the question), `older` (its older transcripts), `oldertext` (one of them open), `olderdelete`,
/// or, for Recently Deleted, `deleted|deletednone|deletedunread|deletednow|deletedall`: the list, its
/// empty state, one entry that cannot be read, and its two questions; `short|onlydeleted`: the way there from a History with two
/// recordings, and from one with none left.
/// `transcribemissing` is the sheet for a language whose only model is not there, `transcribenone`
/// for a language nobody takes; `transcribeagain` has several models.
/// For "Needs attention", read from real folders by the real recorder and library:
/// `attentionreal`, `attentionsingle`, `attentiondelete`, `attentionshare` (the system's share
/// sheet), `attentionentry` and `attentionremove` (an entry of Recently Deleted that cannot be
/// read, and its question), `deletedentry` and `deletedremove` (the same on its own screen).
/// Scripted, for states that cannot be made on demand: `attention` (every kind of item; `attentionend` starts
/// at its last ones, `attentionlast` at the leftover files),
/// `attentionexport`, `attentionexported`, `attentionnotices`, `attentionfailed` (the list cannot
/// be read) and `attentionsheet` (the recovery sheet).
/// For the Summary side of a recording's page, any state of `SummaryFixture.State`, such as `summary`,
/// `summaryrunning` or `summarydesktop`. For its speakers, any of `SpeakerFixture.State`.
/// Everything is written to a temporary folder by the real library and the real
/// encoder. Add `-HistoryAutoplay YES` to start playback (`detail`) and
/// `-HistoryQuery <text>` to search (`list`), `-HistoryLeavesOut YES` as if it had found too much. `-HistorySidebar YES` opens the iPad's sidebar.
/// `-HistoryScroll <points>` scrolls the page down, for the largest text.
/// For the queue's row on the list, scripted: `queuerowone` (one job), `queuerowseveral`,
/// `queuerowdownloads` (with two downloads) and `queuerowfailed` (a failure beside work).
/// For the queue's page: `queueone`, `queueunmeasured`, `queueseveral` (with two downloads),
/// `queuewaits`, `queuepausing`, `queuepaused`, `queuefailed` (also a download), `queueonlyfailed`,
/// `queuelowpower`, `queuelowpowerpaused`, `queuehot`, `queueempty`, `queueunreadable`, `queuesetaside`, `queuenotsaved` and
/// `queuefollows` (speakers after a download; `queuerowfollows` is its row).
/// `-QueueAsk cancel` or `pause` presses that button on the job under way.
/// For tags: `tagged` (the list, some recordings with a tag) and `taggeddetail` (a page with one).
/// Add `-HistoryTag meeting`, `none` or another slug to filter the list (`music` matches nothing).
struct HistoryDebugHost: View {
    enum Page: String {
        case list, detail, imported, rtl, empty, states, search, failed, audio, share, engine, rename, delete, transcribe
        case replace, replacemany, needsanswer, older, oldertext, olderdelete
        case deleted, deletednone, deletedunread, deletednow, deletedall, short, onlydeleted
        case tagged, taggeddetail
        case attention, attentionend, attentionlast, attentionsingle, attentiondelete, attentionexport, attentionexported, attentionnotices
        case attentionreal, attentionshare, attentionfailed, attentionsheet, attentionentry, attentionremove, deletedentry, deletedremove
        /// The sheet with the language, a recording that waits for a download and one whose
        /// language nobody takes.
        case transcribeagain, needsdownload, unsupported
        case transcribemissing, transcribenone
        /// The question about backups: its notice above the list, and the question itself.
        case backupnotice, backupsheet
        /// The transcript page with the summary discovery footer (ready, or setup needed).
        case transcriptsummary, transcriptsummarysetup

        var summaryOfferState: SummaryFixture.State? {
            switch self {
            case .transcriptsummary: .summaryoffer
            case .transcriptsummarysetup: .summaryoff
            default: nil
            }
        }

        var waiting: TranscriptionRequest? {
            switch self {
            case .needsdownload, .transcribemissing: TranscriptionRequest(engine: .tinyASR, language: "fa")
            case .unsupported, .transcribenone: TranscriptionRequest(engine: .unassigned, language: "zu")
            default: nil
            }
        }

        var isHandmade: Bool { [.replace, .replacemany, .needsanswer, .older, .oldertext, .olderdelete].contains(self) }

        var kept: AttentionFixture.Kept {
            switch self {
            case .attention, .attentionfailed: .everything
            case .attentionend: .lastOnes
            case .attentionlast: .leftovers
            case .attentionexport, .attentionexported: .one
            case .attentionsingle, .attentiondelete, .attentionshare: .realCapture
            case .attentionreal: .realMix
            case .attentionnotices: .leaving
            case .attentionsheet: .unsaved
            case .attentionentry, .attentionremove, .deletedentry, .deletedremove: .realEntry
            default: .nothing
            }
        }
    }

    static var isRequested: Bool { UserDefaults.standard.string(forKey: "HistoryPreview") != nil }

    @State private var fixture: HistoryFixture?
    @State private var problem: String?
    @State private var host = HistoryHost(openModelSetup: {})
    @State private var questions = AttentionQuestions()
    private let page = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(Page.init) ?? .list
    private let summary = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(SummaryFixture.State.init)
        ?? UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(Page.init)?.summaryOfferState
    private let speakers = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(SpeakerFixture.State.init)
    private let queue = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(QueuePreview.init)
    @State private var work = ScriptedWorkQueue()
    /// The words under a recording, from the scripted downloads.
    @State private var textSetup: TextSetup?
    /// The setup of the speaker models, opened from a transcript.
    @State private var script = HistoryDebugHost.makeScript()

    private static func makeScript() -> SettingsScript {
        let summary = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(SummaryFixture.State.init)
            ?? UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(Page.init)?.summaryOfferState
        let speakers = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(SpeakerFixture.State.init)
        if speakers == .speakersfollow || speakers == .speakerssecond {
            let part = ModelSetupState.downloading(receivedBytes: 42_000_000, totalBytes: 100_000_000, fraction: 0.42)
            return SettingsScript(models: ScriptedModelStore(separate: [ModelCatalogue.speakers: .ready, ModelCatalogue.speakersNemotron: part])) {
                $0.wantedSpeakerModel = ModelCatalogue.speakersNemotron
            }
        }
        let ready = (summary?.ready ?? []).map { ($0, ModelSetupState.ready) }
        let queue = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(QueuePreview.init)
        let states = queue?.downloads ?? Dictionary(uniqueKeysWithValues: ready)
        let isAsked = UserDefaults.standard.string(forKey: "HistoryPreview")?.hasPrefix("backup") == true
        return SettingsScript(models: summary == nil && queue == nil ? ScriptedModelStore() : ScriptedModelStore(separate: states)) {
            $0.summaryWriter = summary?.writer ?? .apple
            $0.firstLaunchDone = isAsked
        }
    }

    var body: some View {
        Group {
            if let fixture, let textSetup {
                TabView(selection: .constant(1)) {
                    Tab("Record", systemImage: "mic", value: 0) { Color.clear }
                    Tab("Import", systemImage: "tray.and.arrow.down", value: 3) { Color.clear }
                    Tab("Library", systemImage: AppTab.librarySymbol, value: 1) { screen(fixture) }
                        .badge(fixture.attention.count)
                    Tab("Settings", systemImage: "gearshape", value: 2) { Color.clear }
                }
                .tabViewStyle(.sidebarAdaptable)
                .defaultAdaptableTabBarPlacement(UserDefaults.standard.bool(forKey: "HistorySidebar") ? .sidebar : .automatic)
                .environment(fixture.services)
                .environment(fixture.attention)
                .environment(host)
                .environment(script.dependencies)
                .environment(script.preferences)
                .environment(textSetup)
                .task { await textSetup.follow() }
            } else if let problem {
                Text(verbatim: problem)
            } else {
                ProgressView()
            }
        }
        .task {
            do {
                fixture = try await HistoryFixture.make(
                    empty: [.empty, .onlydeleted, .deletednone, .deletedunread].contains(page),
                    short: summary != nil || speakers != nil || page == .short || page.isHandmade || page.kept != .nothing,
                    deleted: [.empty, .deletednone, .deletedunread].contains(page) ? [] : HistoryFixture.deletedEntries(),
                    unreadable: page == .deletedunread ? 1 : 0,
                    kept: page.kept, listFails: page == .attentionfailed, exportHangs: page == .attentionexport,
                    handmade: page.isHandmade,
                    tags: page == .tagged || page == .taggeddetail,
                    summary: summary, speakers: speakers, models: script.models, waiting: page.waiting, work: work
                )
                textSetup = fixture.map { TextSetup(services: $0.services, preferences: script.preferences, speech: script.dependencies.speech) }
                if let queue, let library = fixture?.services.library { await queue.show(on: work, of: library) }
            } catch { problem = "\(error)" }
            await Self.scroll(by: UserDefaults.standard.double(forKey: "HistoryScroll"))
        }
    }

    private static func scroll(by points: Double) async {
        func pages(in view: UIView) -> [UIScrollView] { [view as? UIScrollView].compactMap(\.self) + view.subviews.flatMap(pages) }
        guard points > 0 else { return }
        try? await Task.sleep(for: .milliseconds(1_200))
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        // The tallest is the transcript; the others are fields and lists.
        let page = windows.flatMap(pages).filter { !($0 is UITextView) && !($0 is UICollectionView) }.max { $0.contentSize.height < $1.contentSize.height }
        page?.contentOffset.y += points
    }

    @ViewBuilder private func screen(_ fixture: HistoryFixture) -> some View {
        if let summary, page.summaryOfferState == nil {
            HistoryScreen(selection: (summary.isPersian ? fixture.persian : fixture.garden).map { HistorySelection($0) })
        } else if speakers != nil {
            HistoryScreen(selection: fixture.garden.map { HistorySelection($0) })
        } else if queue?.isPage == true {
            HistoryScreen(page: .queue)
        } else { page(fixture) }
    }

    @ViewBuilder private func page(_ fixture: HistoryFixture) -> some View {
        switch page {
        case .list, .empty, .states, .short, .onlydeleted, .tagged, .backupnotice: HistoryScreen()
        case .backupsheet:
            HistoryScreen().sheet(isPresented: .constant(true)) {
                BackupQuestionSheet(backup: BackupChoiceModel(backup: script.backup, preferences: script.preferences))
            }
        case .taggeddetail, .transcriptsummary, .transcriptsummarysetup: HistoryScreen(selection: fixture.garden.map { HistorySelection($0) })
        case .search: HistoryScreen(selection: fixture.garden.map { HistorySelection($0, at: 18) })
        case .detail: HistoryScreen(selection: fixture.garden.map { HistorySelection($0) })
        case .imported:
            if let id = fixture.failed {
                HistoryScreen(selection: HistorySelection(id)).task { await fixture.preview.showAsImported(id, from: .video) }
            }
        case .rtl: HistoryScreen(selection: fixture.persian.map { HistorySelection($0) })
        case .failed: HistoryScreen(selection: fixture.failed.map { HistorySelection($0) })
        case .audio: HistoryScreen(selection: fixture.audioOnly.map { HistorySelection($0) })
        case .share:
            if let recording = fixture.gardenRecording {
                Color.clear.sheet(isPresented: .constant(true)) {
                    ShareRecordingSheet(recording: recording, audioOnly: false).environment(fixture.services)
                }
            }
        case .rename, .delete, .transcribe:
            let asking = fixture.actions
            HistoryScreen().recordingActions(asking).task {
                guard let id = fixture.audioOnly, let recording = try? await fixture.services.library.recording(id) else { return }
                switch page {
                case .rename: asking.askRename(recording)
                case .delete: asking.question = .delete(recording)
                default: await asking.startTranscription(recording)
                }
            }
        case .needsanswer: HistoryScreen(selection: fixture.garden.map { HistorySelection($0) })
        case .needsdownload, .unsupported: HistoryScreen(selection: fixture.waiting.map { HistorySelection($0) })
        case .transcribeagain:
            let asking = fixture.actions
            HistoryScreen(selection: fixture.garden.map { HistorySelection($0) }).recordingActions(asking).task {
                if let recording = fixture.gardenRecording { await asking.startTranscription(recording) }
            }
        case .transcribemissing, .transcribenone:
            let asking = fixture.actions
            HistoryScreen(selection: fixture.waiting.map { HistorySelection($0) }).recordingActions(asking).task {
                guard let id = fixture.waiting, let recording = try? await fixture.services.library.recording(id) else { return }
                asking.sheet = .transcribeAgain(recording)
            }
        case .replace, .replacemany:
            let asking = fixture.actions
            HistoryScreen(selection: fixture.garden.map { HistorySelection($0) }).recordingActions(asking).task {
                guard let recording = fixture.gardenRecording else { return }
                if page == .replacemany { await fixture.preview.changeMore(recording.id) }
                await asking.startTranscription(recording)
            }
        case .older, .oldertext, .olderdelete:
            if let recording = fixture.gardenRecording {
                let version = HistoryFixture.olderVersions[0].0
                HistoryScreen(selection: HistorySelection(recording.id)).sheet(isPresented: .constant(true)) {
                    if page == .olderdelete {
                        let model = OlderTranscriptsModel(id: recording.id, library: fixture.services.library)
                        OlderTranscriptsSheet(recording: recording).olderTranscriptQuestions(model)
                            .task { model.question = .delete(version) }
                    } else {
                        OlderTranscriptsSheet(recording: recording, opening: page == .oldertext ? version.id : nil)
                    }
                }
            }
        case .deleted, .deletednone, .deletedunread: HistoryScreen(page: .recentlyDeleted)
        case .attention, .attentionreal, .attentionend, .attentionlast, .attentionsingle, .attentionnotices, .attentionfailed, .attentionentry: HistoryScreen()
        case .attentiondelete, .attentionexport, .attentionexported, .attentionshare:
            HistoryScreen().attentionQuestions(questions, model: fixture.attention).task {
                let capture = fixture.attention.captures.first?.capture
                if page == .attentiondelete { questions.deleting = capture } else { questions.exporting = capture }
            }
        case .attentionsheet: HistoryScreen().recoveryOffer().onOpenRecording { _ in }
        case .deletedentry: HistoryScreen(page: .recentlyDeleted)
        case .attentionremove, .deletedremove:
            HistoryScreen(page: page == .deletedremove ? .recentlyDeleted : nil)
                .attentionQuestions(questions, model: fixture.attention).task {
                    questions.removing = fixture.attention.findings.first?.unreadable
                }
        case .deletednow, .deletedall:
            let asking = fixture.deleted
            HistoryScreen(page: .recentlyDeleted).recentlyDeletedQuestions(asking).task {
                await asking.load()
                if page == .deletedall { await asking.askDeleteAll() } else { asking.question = asking.entries.first.map { .deleteNow($0) } }
            }
        case .engine:
            if let run = fixture.gardenRecording?.engineRun {
                Color.clear.sheet(isPresented: .constant(true)) {
                    DetailsSheet(
                        run: run, speakers: .init(model: SpeakerEngineName.nemotron, speakerCount: 2, completedAt: .now),
                        language: .language("en"),
                        summary: RecordingSummary(
                            id: SummaryID("preview"), text: nil, model: "Apple on-device model",
                            device: SummaryDevice(model: RunEnvironment.current().deviceModel, name: "iPhone", osVersion: "27.3", appVersion: "1.0"),
                            madeAt: .now, format: .other
                        ),
                        summaryFirst: UserDefaults.standard.bool(forKey: "SummaryFirst")
                    )
                }
            }
        }
    }
}

@MainActor
struct HistoryFixture {
    let services: AppServices
    let actions: RecordingActions
    let deleted: RecentlyDeletedModel
    let attention: NeedsAttentionModel
    let preview: PreviewLibrary
    var garden: RecordingID?
    var gardenRecording: Recording?
    var persian: RecordingID?
    var failed: RecordingID?
    var audioOnly: RecordingID?
    var waiting: RecordingID?

    static func make(empty: Bool, short: Bool = false, deleted: [DeletedRecording] = [], unreadable: Int = 0,
                     kept: AttentionFixture.Kept = .nothing, listFails: Bool = false, exportHangs: Bool = false,
                     handmade: Bool = false, tags: Bool = false, summary: SummaryFixture.State? = nil, speakers: SpeakerFixture.State? = nil,
                     models: (any ModelSetupService)? = nil, waiting: TranscriptionRequest? = nil,
                     work: any WorkQueueService = NoWork()) async throws -> HistoryFixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "HistoryPreview", directoryHint: .isDirectory)
        // Written by an earlier run of this preview only.
        try? FileManager.default.removeItem(at: root)
        let directories = AppDirectories(root: root.appending(path: "Library"), exports: root.appending(path: "Exports"))
        try await AttentionFixture.leaveCaptures(kept, in: directories)
        let real = FileRecordingLibrary(directories: directories)
        let preview = PreviewLibrary(base: real, entries: deleted, unreadable: unreadable)
        let library: any RecordingLibrary = kept.isReal ? real : preview
        let jobs = PreviewTranscription(library: library)
        let previewRecorder = PreviewRecorder(exportHangs: exportHangs)
        let recorder: any Recorder = kept.isReal
            ? CaptureRecorder(directories: directories, encoders: OpusFileEncoderFactory(), library: real, makeSource: { SyntheticAudioSource() })
            : previewRecorder
        let environment = RunEnvironment.current()
        let summaries = summary.map { SummaryFixture($0, deviceModel: environment.deviceModel, deviceName: environment.deviceName) }
        let speakerFixture = speakers.map { SpeakerFixture($0, library: real) }
        let services = AppServices(
            recorder: recorder, library: library, transcription: jobs, models: models ?? PreviewModels(),
            audioDecoder: AudioFileDecoder(), directories: directories,
            summaries: summaries ?? NoSummaries(), summaryService: summaries ?? NoSummaries(),
            speakers: real, speakerService: speakerFixture ?? NoSpeakers(), work: work
        )
        var fixture = HistoryFixture(
            services: services, actions: RecordingActions(library: library, transcription: jobs),
            deleted: RecentlyDeletedModel(library: library, transcription: jobs), attention: NeedsAttentionModel(services: services),
            preview: preview
        )
        guard !empty else { return fixture }

        let captures = root.appending(path: "Captures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let request = TranscriptionRequest(engine: .parakeetV3)

        func add(_ title: String, hoursAgo: Double, seconds: Double = 8, audioOnly: Bool = false,
                 end: CaptureEndReason = .stopped, gaps: [CaptureGap] = [], markers: [TimeInterval] = []) async throws -> RecordingID {
            let session = CaptureSessionID()
            let file = captures.appending(path: "\(session).opus")
            try await writeTone(to: file, seconds: seconds)
            let id = try await library.commit(FinishedCapture(
                sessionID: session, audioFile: file, startedAt: .now.addingTimeInterval(-hoursAgo * 3600), duration: seconds,
                audioOnly: audioOnly, endReason: end, gaps: gaps, markers: markers,
                input: AudioInputDescriptor(name: "iPhone Microphone"), transcription: audioOnly ? nil : request
            ))
            try await library.rename(id, to: title)
            return id
        }

        let garden = try await add("Garden interview", hoursAgo: 1, seconds: 62,
                                   gaps: [CaptureGap(position: 18, duration: 42, reason: .interruption),
                                          CaptureGap(position: 41, duration: 120, reason: .userPause)], markers: [9, 33])
        try await library.saveTranscript(Transcript(segments: [
            TranscriptSegment(start: 0, end: 9, text: "Can you take me back to the first spring you spent here?", speaker: "Speaker 1"),
            TranscriptSegment(start: 9, end: 18, text: "We planted the pears in March. By May the whole wall was covered in white flowers.", speaker: "Speaker 2"),
            TranscriptSegment(start: 18, end: 26, text: "I remember the bees more than anything. You could hear them from the kitchen.", speaker: "Speaker 2"),
            TranscriptSegment(start: 26, end: 33, text: "What would you plant again?", speaker: "Speaker 1"),
            TranscriptSegment(start: 33, end: 41, text: "The quince, without a doubt. It took nine years to fruit and nobody believed in it but me.", speaker: "Speaker 2"),
            TranscriptSegment(start: 41, end: 52, text: "And the hedge? You said it was gone by the second winter.", speaker: "Speaker 1"),
            TranscriptSegment(start: 52, end: 61, text: "The hedge was a mistake. We learned to leave the wind a way through.", speaker: "Speaker 2"),
        ], language: "en", duration: 62, engineRun: run), for: garden)
        try await speakerFixture?.fill(garden, run: run)
        fixture.garden = garden
        if handmade {
            await preview.keep(olderVersions, names: ["Speaker 1": "Sara", "Speaker 2": "Robin"], for: garden)
            // As the queue leaves it when a second transcription had no answer.
            try await library.markTranscriptionPending(garden, request: request)
            try await library.markTranscriptionFailed(garden, code: HistoryText.replacementNotConfirmedCode, message: nil)
        }
        fixture.gardenRecording = try await library.recording(garden)

        let persian = try await add("جلسه برنامه‌ریزی", hoursAgo: 3, seconds: 30)
        try await library.saveTranscript(Transcript(segments: [
            TranscriptSegment(start: 0, end: 7, text: "جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟"),
            TranscriptSegment(start: 7, end: 14, text: "Yes, I saw یادداشت‌ها in the shared folder."),
            TranscriptSegment(start: 14, end: 22, text: "بله."),
            TranscriptSegment(start: 22, end: 30, text: "پس از ناهار درباره‌ی بودجه و زمان‌بندی نسخه‌ی iPhone صحبت می‌کنیم و بعد تصمیم می‌گیریم."),
        ], language: "fa", duration: 30, engineRun: run), for: persian)
        fixture.persian = persian
        if let tag = summary?.tag, let id = summary?.isPersian == true ? fixture.persian : garden {
            try await library.setTag(tag, for: id)
            fixture.gardenRecording = try await library.recording(garden)
        }
        if tags {
            try await library.setTag("interview", for: garden)
            try await library.setTag("meeting", for: persian)
            fixture.gardenRecording = try await library.recording(garden)
        }
        if kept != .nothing {
            if kept.isReal {
                let spare = try await add("Spare", hoursAgo: 50)
                try await AttentionFixture.spoil(kept, library, in: directories, deleting: spare, missing: persian)
                await fixture.attention.load()
            }
            try await AttentionFixture(recorder: previewRecorder, library: preview, model: fixture.attention, saved: garden).show(kept)
            await preview.set(listFails: listFails)
            fixture.attention.follow()
        }
        if let waiting {
            let id = try await add("Morning call", hoursAgo: 0.5)
            try await library.markTranscriptionPending(id, request: waiting)
            if waiting.engine != .unassigned { await jobs.set(.waiting(.needsModelSetup), for: id) }
            fixture.waiting = id
        }
        guard !short else { return fixture }

        let states: [(String, TranscriptionJobState?)] = [
            ("Workshop notes", .running(fraction: 0.38)), ("Research planning", .waiting(.queued)),
            ("Site visit", .waiting(.appNotActive)), ("Reading group", .preparing),
            ("Studio review", .waiting(.needsModelSetup)), ("Kitchen table", nil),
        ]
        for (index, state) in states.enumerated() {
            let id = try await add(state.0, hoursAgo: 5 + Double(index) * 4, end: index == 2 ? .inputLost : .stopped)
            await jobs.set(state.1, for: id)
        }
        fixture.audioOnly = try await add("Voice memo", hoursAgo: 30, audioOnly: true, markers: [3])
        let failed = try await add("Morning walk", hoursAgo: 34, gaps: [CaptureGap(position: 4, duration: 95, reason: .userPause)])
        try await library.markTranscriptionFailed(failed, code: "MODEL_LOAD_FAILED", message: "The model could not be loaded.")
        await jobs.set(.failed(code: "MODEL_LOAD_FAILED", message: "The model could not be loaded."), for: failed)
        fixture.failed = failed
        return fixture
    }

    /// Two transcripts of the garden interview, by different engines and from different days.
    static let olderVersions = makeOlderVersions()

    private static func makeOlderVersions() -> [(TranscriptVersion, Transcript)] {
        func version(_ id: String, _ engine: EngineID, _ label: String, _ model: String, madeDaysAgo: Double, keptDaysAgo: Double,
                     names: [String], _ lines: [TranscriptSegment]) -> (TranscriptVersion, Transcript) {
            var made = run
            made.engine = engine
            made.engineLabel = label
            made.model = model
            made.completedAt = .now.addingTimeInterval(-madeDaysAgo * 86_400)
            return (TranscriptVersion(id: TranscriptVersionID(id), engineRun: made, keptAt: .now.addingTimeInterval(-keptDaysAgo * 86_400),
                                      speakerNames: names, textEdited: false, isReadable: true),
                    Transcript(segments: lines, language: "en", duration: 62, engineRun: made))
        }
        return [
            version("older-2", .parakeetV3, "Parakeet v3 on this iPhone", run.model, madeDaysAgo: 6, keptDaysAgo: 1.2, names: ["سارا", "Robin"], [
                TranscriptSegment(start: 0, end: 9, text: "Can you take me back to the first spring you spent here?", speaker: "سارا"),
                TranscriptSegment(start: 9, end: 18, text: "We planted the pairs in March. By May the whole wall was covered in white flowers.", speaker: "Robin"),
                TranscriptSegment(start: 26, end: 33, text: "What would you plant again?", speaker: "سارا"),
                TranscriptSegment(start: 33, end: 41, text: "The quince, without a doubt.", speaker: "Robin"),
            ]),
            version("older-1", .appleSpeech, "Apple Speech (on this iPhone)", "en-US", madeDaysAgo: 21, keptDaysAgo: 6, names: [], [
                TranscriptSegment(start: 0, end: 18, text: "Can you take me back to the first spring we planted the pears in March"),
                TranscriptSegment(start: 18, end: 41, text: "I remember the bees more than anything"),
            ]),
        ]
    }

    /// Most recently deleted first. The ages cannot be made with the real library.
    static func deletedEntries(now: Date = .now) -> [DeletedRecording] {
        func entry(_ title: String, daysAgo: Double, seconds: Double, bytes: Int64, isDue: Bool = false) -> DeletedRecording {
            let deletedAt = now.addingTimeInterval(-daysAgo * 86_400)
            let recording = Recording(
                id: RecordingID("deleted-\(Int(daysAgo * 10))"), title: title, date: deletedAt.addingTimeInterval(-7_200),
                duration: seconds, transcription: .completed, audioByteCount: bytes
            )
            return DeletedRecording(
                id: DeletedRecordingID(recording.id.rawValue), recording: recording, deletedAt: deletedAt,
                removalDate: deletedAt.addingTimeInterval(RecentlyDeleted.keepingTime), isDue: isDue, byteCount: bytes
            )
        }
        return [
            entry("Kitchen planning", daysAgo: 0.1, seconds: 754, bytes: 3_100_000),
            entry("Conversation with the neighbours about the shared garden wall, the gate and who waters the pears in August",
                  daysAgo: 12.5, seconds: 4_210, bytes: 17_400_000),
            entry("Open day, whole afternoon", daysAgo: 26.5, seconds: 21_600, bytes: 1_240_000_000),
            entry("Phone notes", daysAgo: 29.5, seconds: 48, bytes: 210_000),
            entry("Old rehearsal", daysAgo: 30.6, seconds: 1_830, bytes: 7_600_000, isDue: true),
        ]
    }

    static let run = EngineRun(
        engine: .parakeetV3, engineLabel: "Parakeet v3", model: "parakeet-tdt-0.6b-v3-coreml (int8-v2)", modelRevision: "4f0c6d2a9be17385c1d04e6fa28b97d3510ce84b",
        requestedCompute: "cpuAndNeuralEngine", actualCompute: nil, deviceModel: RunEnvironment.current().deviceModel, osVersion: "27.3", appVersion: "0.1.0",
        completedAt: .now
    )

    /// A quiet tone that rises each second, so that a jump can be heard.
    @concurrent private nonisolated static func writeTone(to url: URL, seconds: Double) async throws {
        let format = PCMFormat.capture
        let encoder = try OpusFileEncoderFactory().makeEncoder(at: url, format: format)
        var phase = 0.0
        let samples = (0..<Int(format.frames(in: seconds))).map { frame -> Int16 in
            phase += 2 * .pi * (220 + 20 * Double(frame / format.sampleRate)) / Double(format.sampleRate)
            return Int16(sin(phase) * 1500)
        }
        try samples.withUnsafeBufferPointer { try encoder.append($0) }
        _ = try encoder.finish()
    }
}

/// The real library with a Recently Deleted made for looking at it. It lives in
/// memory, so that its entries can have any age.
actor PreviewLibrary: RecordingLibrary {
    private let base: FileRecordingLibrary
    private var entries: [DeletedRecording]
    private var unreadable: Int
    private var found = LibraryAttention()
    private var listFails = false
    private var restored: [Recording] = []
    private var listeners: [AsyncStream<LibraryChange>.Continuation] = []

    private var speakers: [RecordingID: [String: String]] = [:]
    private var edited: Set<RecordingID> = []
    private var imported: [RecordingID: ImportSourceKind] = [:]
    private var older: [RecordingID: [(TranscriptVersion, Transcript)]] = [:]

    init(base: FileRecordingLibrary, entries: [DeletedRecording], unreadable: Int) {
        self.base = base
        self.unreadable = unreadable
        self.entries = entries
    }

    /// As the library lists what came from a file.
    func showAsImported(_ id: RecordingID, from kind: ImportSourceKind) {
        imported[id] = kind
        send(.updated(id))
    }
    private func marked(_ recording: Recording) -> Recording {
        guard let kind = imported[recording.id] else { return recording }
        var recording = recording
        recording.importedFrom = kind
        recording.inputName = nil
        recording.gaps = []
        recording.markers = []
        recording.endReason = nil
        return recording
    }

    // Speakers cannot be renamed in the app, and versions cannot be days old. Both live here.
    func keep(_ versions: [(TranscriptVersion, Transcript)], names: [String: String], for id: RecordingID) {
        older[id] = versions
        speakers[id] = names
    }
    func changeMore(_ id: RecordingID) {
        for (index, name) in ["Mina", "Jonas", "Leila"].enumerated() { speakers[id, default: [:]]["Speaker \(index + 3)"] = name }
        edited.insert(id)
    }
    func transcriptHandwork(for id: RecordingID) async throws -> TranscriptHandwork? {
        guard let names = speakers[id] else { return try await base.transcriptHandwork(for: id) }
        return TranscriptHandwork(speakerNames: names.sorted { $0.key < $1.key }.map(\.value), textEdited: edited.contains(id), stamp: "preview")
    }
    func transcriptVersions(for id: RecordingID) async throws -> [TranscriptVersion] {
        if let kept = older[id] { return kept.map(\.0) }
        return try await base.transcriptVersions(for: id)
    }
    func transcript(for id: RecordingID, version: TranscriptVersionID) async throws -> Transcript {
        if let kept = older[id]?.first(where: { $0.0.id == version }) { return kept.1 }
        return try await base.transcript(for: id, version: version)
    }
    func exportTranscript(_ id: RecordingID, version: TranscriptVersionID, as format: TranscriptExportFormat) async throws -> URL {
        try await base.exportTranscript(id, version: version, as: format)
    }
    func plainTranscript(_ id: RecordingID, version: TranscriptVersionID?) async throws -> String {
        try await base.plainTranscript(id, version: version)
    }
    func deleteTranscriptVersion(_ version: TranscriptVersionID, for id: RecordingID) async throws {
        guard let index = older[id]?.firstIndex(where: { $0.0.id == version }) else {
            return try await base.deleteTranscriptVersion(version, for: id)
        }
        older[id]?.remove(at: index)
        send(.updated(id))
    }

    private func send(_ changes: LibraryChange...) {
        for change in changes { listeners.forEach { $0.yield(change) } }
    }

    private func take(_ id: DeletedRecordingID) throws -> DeletedRecording {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw LibraryError.notInRecentlyDeleted(id) }
        return entries.remove(at: index)
    }

    func set(found: LibraryAttention) {
        self.found = found
        unreadable = LibraryFinding.all(in: found).filter { $0.unreadable != nil }.count
    }
    func set(listFails: Bool) { self.listFails = listFails }
    func attention() -> LibraryAttention { found }
    func unreadableRecentlyDeleted() -> [UnreadableDeletedEntry] { LibraryFinding.all(in: found).compactMap(\.unreadable) }
    func removeUnreadableDeleted(_ id: DeletedRecordingID) throws {
        let left = unreadableRecentlyDeleted().filter { $0.id != id }
        guard left.count < unreadable else { throw LibraryError.notInRecentlyDeleted(id) }
        var next = found
        next.items.removeAll { if case .unreadableDeletedRecordings = $0 { true } else { false } }
        if !left.isEmpty { next.items.append(.unreadableDeletedRecordings(left)) }
        set(found: next)
        send(.recentlyDeletedChanged)
    }

    func recentlyDeleted() -> [DeletedRecording] { entries }
    func recentlyDeletedUnreadableCount() -> Int { unreadable }
    func recentlyDeletedByteCount() -> Int64 { entries.reduce(0) { $0 + $1.byteCount } }
    /// Keeps the due entry on screen.
    func purgeExpiredRecentlyDeleted() -> Int { 0 }
    func restore(_ id: DeletedRecordingID) throws -> RecordingID {
        let recording = try take(id).recording
        restored.append(recording)
        send(.added(recording.id), .recentlyDeletedChanged)
        return recording.id
    }
    func deletePermanently(_ id: DeletedRecordingID) throws {
        _ = try take(id)
        send(.recentlyDeletedChanged)
    }
    func deletePermanently(_ ids: [DeletedRecordingID]) {
        entries.removeAll { ids.contains($0.id) }
        send(.recentlyDeletedChanged)
    }
    func delete(_ id: RecordingID) async throws {
        guard let recording = try await recording(id) else { throw LibraryError.notFound(id) }
        if restored.contains(where: { $0.id == id }) { restored.removeAll { $0.id == id } } else { try await base.delete(id) }
        entries.insert(DeletedRecording(
            id: DeletedRecordingID(id.rawValue), recording: recording, deletedAt: .now,
            removalDate: .now.addingTimeInterval(RecentlyDeleted.keepingTime), isDue: false, byteCount: recording.audioByteCount ?? 0
        ), at: 0)
        send(.deleted(id), .recentlyDeletedChanged)
    }

    func recordings() async throws -> [Recording] {
        if listFails { throw LibraryError.damaged("The file could not be opened.") }
        return (try await base.recordings() + restored).map(marked).sorted { $0.date > $1.date }
    }
    func recording(_ id: RecordingID) async throws -> Recording? {
        if let recording = restored.first(where: { $0.id == id }) { return recording }
        return try await base.recording(id).map(marked)
    }
    func changes() async -> AsyncStream<LibraryChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: LibraryChange.self)
        let changes = await base.changes().dropFirst()
        continuation.yield(.reloaded)
        listeners.append(continuation)
        let forwarding = Task { for await change in changes { continuation.yield(change) } }
        continuation.onTermination = { _ in forwarding.cancel() }
        return stream
    }

    func recordingID(forCapture sessionID: CaptureSessionID) async throws -> CaptureSaveState { try await base.recordingID(forCapture: sessionID) }
    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) async throws { try await base.forgetUnfinishedCommit(of: sessionID) }
    func commit(_ capture: FinishedCapture) async throws -> RecordingID { try await base.commit(capture) }
    func rename(_ id: RecordingID, to title: String) async throws { try await base.rename(id, to: title) }
    func setTag(_ tag: String?, for id: RecordingID) async throws { try await base.setTag(tag, for: id) }
    func audioURL(for id: RecordingID) async throws -> URL { try await base.audioURL(for: id) }
    func transcript(for id: RecordingID) async throws -> Transcript? {
        var transcript = try await base.transcript(for: id)
        guard let names = speakers[id], let lines = transcript?.segments else { return transcript }
        transcript?.segments = lines.map { line in
            var line = line
            line.speaker = line.speaker.map { names[$0] ?? $0 }
            return line
        }
        return transcript
    }
    func saveTranscript(_ transcript: Transcript, for id: RecordingID) async throws { try await base.saveTranscript(transcript, for: id) }
    func markTranscriptionPending(_ id: RecordingID, request: TranscriptionRequest) async throws {
        try await base.markTranscriptionPending(id, request: request)
    }
    func markTranscriptionFailed(_ id: RecordingID, code: String, message: String?) async throws {
        try await base.markTranscriptionFailed(id, code: code, message: message)
    }
    func search(_ query: String) async throws -> SearchResult {
        var result = try await base.search(query)
        if UserDefaults.standard.bool(forKey: "HistoryLeavesOut") { result.leavesOut = true }
        return result
    }
    func exportTranscript(_ id: RecordingID, as format: TranscriptExportFormat) async throws -> URL {
        try await base.exportTranscript(id, as: format)
    }
}

private actor PreviewTranscription: TranscriptionService {
    private let library: any RecordingLibrary
    private var states: [RecordingID: TranscriptionJobState] = [:]
    private var listeners: [AsyncStream<TranscriptionJobUpdate>.Continuation] = []

    init(library: any RecordingLibrary) { self.library = library }

    func set(_ state: TranscriptionJobState?, for id: RecordingID) {
        states[id] = state
        guard let state else { return }
        listeners.forEach { $0.yield(TranscriptionJobUpdate(recordingID: id, engine: .parakeetV3, state: state)) }
    }

    func engines() -> [EngineDescriptor] {
        [EngineDescriptor(id: .appleSpeech, name: "Apple Speech", summary: "", languages: ["en-US"], requiredModel: nil),
         EngineDescriptor(id: .parakeetV3, name: "Parakeet v3", summary: "", languages: [], requiredModel: nil)]
    }
    func availability(of engine: EngineID, language: String?) -> EngineAvailability {
        engine == .parakeetV3 || engine == .tinyASR && language == "fa" ? .needsSetup : .ready
    }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {
        do { try await library.markTranscriptionPending(id, request: request) } catch { throw .engineFailed("\(error)") }
        set(.waiting(.queued), for: id)
    }
    func cancel(_ id: RecordingID) { states[id] = nil }
    func dropJobIfDeleted(_ id: RecordingID) { states[id] = nil }
    func resumePending() {}
    func setAppActive(_ active: Bool) {}
    func jobState(for id: RecordingID) -> TranscriptionJobState? { states[id] }
    func jobStates() -> [RecordingID: TranscriptionJobState] { states }
    func failureDetail(for id: RecordingID) -> String? {
        ErrorReason.technical(NSError(domain: "com.apple.CoreML", code: 6, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOMEM)]))
    }
    func jobUpdates() -> AsyncStream<TranscriptionJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: TranscriptionJobUpdate.self)
        listeners.append(continuation)
        return stream
    }
}

/// Never records. Its kept captures are made for looking at them.
actor PreviewRecorder: Recorder {
    private var kept = KeptCaptures()
    private let exportHangs: Bool

    init(exportHangs: Bool = false) { self.exportHangs = exportHangs }

    func set(kept: KeptCaptures) { self.kept = kept }
    func keptCaptures() -> KeptCaptures { kept }
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) async throws(RawAudioExportError) -> RawAudioExport {
        if exportHangs { try? await Task.sleep(for: .seconds(3600)) }
        let file = directory.appending(path: "Raw audio.wav")
        do { try Data(count: 4_096).write(to: file) } catch { throw .failed(error.localizedDescription) }
        return RawAudioExport(file: file, duration: 712, byteCount: 68_352_044, unreadablePieces: 2)
    }
    func status() async -> RecorderStatus { .idle }
    func statusStream() async -> AsyncStream<RecorderStatus> { AsyncStream { $0.yield(.idle) } }
    func levelStream() async -> AsyncStream<AudioLevel> { AsyncStream { $0.finish() } }
    func eventStream() async -> AsyncStream<RecorderEvent> { AsyncStream { $0.finish() } }
    func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID { throw .startFailed("Preview") }
    func pause() async throws(RecorderError) {}
    func resume() async throws(RecorderError) {}
    func addMarker() async {}
    func markIfRecording() async -> MarkResult { .notMarked(.idle) }
    func stop() async throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func discard() async throws(RecorderError) {}
    func recoverableCaptures() async -> [RecoverableCapture] { [] }
    func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError) {
        kept.captures.removeAll { $0.id == id }
        kept.settled.append(SettledCapture(id: id, outcome: .discarded))
    }
}

private struct PreviewModels: ModelSetupService {
    func models() async -> [ModelDescriptor] { [] }
    func state(of model: ModelID) async -> ModelSetupState { .notInstalled }
    func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> { AsyncStream { $0.finish() } }
    func install(_ model: ModelID) async throws(ModelSetupError) { throw .unknownModel(model) }
    func cancel(_ model: ModelID) async {}
    func remove(_ model: ModelID) async throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) async -> URL? { nil }
}

#Preview("History") { HistoryDebugHost() }

#Preview("Persian and mixed text") {
    let lines = [
        TranscriptSegment(start: 0, end: 7, text: "جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟", speaker: "سارا"),
        TranscriptSegment(start: 7, end: 14, text: "Yes, I saw یادداشت‌ها in the shared folder.", speaker: "Robin"),
        TranscriptSegment(start: 14, end: 22, text: "بله.", speaker: "سارا"),
    ]
    TranscriptReader(timeline: ReadingTimeline(segments: lines, gaps: [CaptureGap(position: 14, duration: 40, reason: .interruption)], markers: [7]),
                     player: PlayerModel { AudioPlayerEngine(decoder: AudioFileDecoder(), recorder: PreviewRecorder()) }, openAt: nil) {}
        .background(AvaTheme.background)
}
#endif
