#if DEBUG
import AVCore
import AVEncoding
import AVLibrary
import SwiftUI

/// Shows History on a library made for looking at it.
///
/// Launch with `-HistoryPreview list|detail|rtl|empty|states|search|failed|audio|share|engine|rename|delete|transcribe`.
/// Everything is written to a temporary folder by the real library and the real
/// encoder. Add `-HistoryAutoplay YES` to start playback (`detail`) and
/// `-HistoryQuery <text>` to search (`list`).
struct HistoryDebugHost: View {
    enum Page: String { case list, detail, rtl, empty, states, search, failed, audio, share, engine, rename, delete, transcribe }

    static var isRequested: Bool { UserDefaults.standard.string(forKey: "HistoryPreview") != nil }

    @State private var fixture: HistoryFixture?
    @State private var problem: String?
    @State private var host = HistoryHost(openModelSetup: {})
    private let page = UserDefaults.standard.string(forKey: "HistoryPreview").flatMap(Page.init) ?? .list

    var body: some View {
        Group {
            if let fixture {
                TabView(selection: .constant(1)) {
                    Tab("Record", systemImage: "waveform", value: 0) { Color.clear }
                    Tab("History", systemImage: "clock", value: 1) { screen(fixture) }
                    Tab("Settings", systemImage: "gearshape", value: 2) { Color.clear }
                }
                .environment(fixture.services)
                .environment(host)
            } else if let problem {
                Text(verbatim: problem)
            } else {
                ProgressView()
            }
        }
        .task {
            do { fixture = try await HistoryFixture.make(empty: page == .empty) } catch { problem = "\(error)" }
        }
    }

    @ViewBuilder private func screen(_ fixture: HistoryFixture) -> some View {
        switch page {
        case .list, .empty, .states: HistoryScreen()
        case .search: HistoryScreen(selection: fixture.garden.map { HistorySelection($0, at: 18) })
        case .detail: HistoryScreen(selection: fixture.garden.map { HistorySelection($0) })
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
        case .engine:
            if let run = fixture.gardenRecording?.engineRun {
                Color.clear.sheet(isPresented: .constant(true)) { EngineInfoSheet(run: run) }
            }
        }
    }
}

@MainActor
struct HistoryFixture {
    let services: AppServices
    let actions: RecordingActions
    var garden: RecordingID?
    var gardenRecording: Recording?
    var persian: RecordingID?
    var failed: RecordingID?
    var audioOnly: RecordingID?

    static func make(empty: Bool) async throws -> HistoryFixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "HistoryPreview", directoryHint: .isDirectory)
        // Written by an earlier run of this preview only.
        try? FileManager.default.removeItem(at: root)
        let directories = AppDirectories(root: root.appending(path: "Library"), exports: root.appending(path: "Exports"))
        let library = FileRecordingLibrary(directories: directories)
        let jobs = PreviewTranscription(library: library)
        var fixture = HistoryFixture(services: AppServices(
            recorder: PreviewRecorder(), library: library, transcription: jobs, models: PreviewModels(),
            audioDecoder: AudioFileDecoder(), directories: directories
        ), actions: RecordingActions(library: library, transcription: jobs))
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
        fixture.garden = garden
        fixture.gardenRecording = try await library.recording(garden)

        let persian = try await add("جلسه برنامه‌ریزی", hoursAgo: 3, seconds: 30)
        try await library.saveTranscript(Transcript(segments: [
            TranscriptSegment(start: 0, end: 7, text: "جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟"),
            TranscriptSegment(start: 7, end: 14, text: "Yes, I saw یادداشت‌ها in the shared folder."),
            TranscriptSegment(start: 14, end: 22, text: "بله."),
            TranscriptSegment(start: 22, end: 30, text: "پس از ناهار درباره‌ی بودجه و زمان‌بندی نسخه‌ی iPhone صحبت می‌کنیم و بعد تصمیم می‌گیریم."),
        ], language: "fa", duration: 30, engineRun: run), for: persian)
        fixture.persian = persian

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
        try await library.markTranscriptionFailed(failed, code: "ENGINE_FAILED", message: "The model could not be loaded.")
        fixture.failed = failed
        return fixture
    }

    static let run = EngineRun(
        engine: .parakeetV3, engineLabel: "Parakeet v3 on this iPhone", model: "parakeet-tdt-0.6b-v3-coreml (int8-v2)", modelRevision: "preview",
        requestedCompute: "cpuAndNeuralEngine", actualCompute: nil, deviceModel: "Simulator", osVersion: "27.3", appVersion: "0.1.0",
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
    func availability(of engine: EngineID, language: String?) -> EngineAvailability { engine == .parakeetV3 ? .needsSetup : .ready }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {
        do { try await library.markTranscriptionPending(id, request: request) } catch { throw .engineFailed("\(error)") }
        set(.waiting(.queued), for: id)
    }
    func cancel(_ id: RecordingID) { states[id] = nil }
    func resumePending() {}
    func setAppActive(_ active: Bool) {}
    func jobState(for id: RecordingID) -> TranscriptionJobState? { states[id] }
    func jobUpdates() -> AsyncStream<TranscriptionJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: TranscriptionJobUpdate.self)
        listeners.append(continuation)
        return stream
    }
}

/// Never records.
private struct PreviewRecorder: Recorder {
    func status() async -> RecorderStatus { .idle }
    func statusStream() async -> AsyncStream<RecorderStatus> { AsyncStream { $0.yield(.idle) } }
    func levelStream() async -> AsyncStream<AudioLevel> { AsyncStream { $0.finish() } }
    func eventStream() async -> AsyncStream<RecorderEvent> { AsyncStream { $0.finish() } }
    func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID { throw .startFailed("Preview") }
    func pause() async throws(RecorderError) {}
    func resume() async throws(RecorderError) {}
    func addMarker() async {}
    func stop() async throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func discard() async throws(RecorderError) {}
    func recoverableCaptures() async -> [RecoverableCapture] { [] }
    func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError) {}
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
