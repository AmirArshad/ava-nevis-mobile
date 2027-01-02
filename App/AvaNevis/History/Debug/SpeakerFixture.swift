#if DEBUG
import AVCore
import AVLibrary
import Foundation

/// Speakers for looking at every state of a transcript. The words are made up; the labels and
/// names go through the real library, and only the finding is played.
actor SpeakerFixture: SpeakerService {
    enum State: String, CaseIterable {
        /// Two, one with a name, and a few words nobody can be sure about.
        case speakers
        case speakers5, speakers9, speakersfa, speakersdesktop, speakersone, speakersnone, speakersdetails
        case speakersoffer, speakersready, speakersnew
        /// The setup opened from the transcript, and the transcript while the model downloads.
        case speakerssetup, speakersfollow
        /// The setup opened from a second transcript while the model downloads for the first.
        case speakerssecond
        case speakerspreparing, speakersrunning, speakerstranscription, speakerssummary, speakersother, speakersrecording
        case speakerspaused, speakerssaving, speakersfailed, speakersbroken, speakersagain, speakersagainrunning, speakersremove
        case speakersname, speakersnamed, speakersnamelong
        /// A longer one. With `-HistoryScroll 900` it is being read when its speakers are found.
        case speakersarrive
        /// As many as the second model can tell apart.
        case speakerslimit

        var isSetUp: Bool { ![.speakersoffer, .speakersnew, .speakerssetup, .speakersfollow, .speakerssecond].contains(self) }
    }

    nonisolated let state: State
    private let library: FileRecordingLibrary
    private var isReady: Bool
    private var job: SpeakerJobState?
    private var work: Task<Void, Never>?
    private var listeners: [AsyncStream<SpeakerJobUpdate>.Continuation] = []

    init(_ state: State, library: FileRecordingLibrary) {
        self.state = state
        self.library = library
        isReady = state.isSetUp
        job = switch state {
        case .speakerspreparing: .preparing
        case .speakersrunning, .speakersagainrunning: .running(fraction: 0.42)
        case .speakerstranscription: .waiting(.transcription)
        case .speakerssummary: .waiting(.summary)
        case .speakersother: .waiting(.speakers)
        case .speakersrecording: .waiting(.recording)
        case .speakerspaused: .waiting(.appNotActive)
        case .speakerssaving: .saving
        case .speakersfailed: .failed(.transcriptChanged)
        case .speakersbroken, .speakersfollow: .waiting(.needsSetup)
        default: nil
        }
    }

    private var voices: Int {
        switch state {
        case .speakers5: 5
        case .speakers9: 9
        case .speakerslimit: 8
        case .speakersone, .speakersdetails: 1
        case .speakersnone: 0
        default: 2
        }
    }

    /// Saves the transcript and what this state has already found.
    func fill(_ id: RecordingID, run: EngineRun) async throws {
        try await library.saveTranscript(Transcript(segments: Self.segments(state), language: state == .speakersfa ? "fa" : "en", duration: 62, engineRun: run), for: id)
        switch state {
        case .speakers, .speakers5, .speakers9, .speakersfa, .speakersdesktop, .speakersone, .speakersnone, .speakersdetails,
             .speakersagain, .speakersagainrunning, .speakersremove, .speakersname, .speakersnamed, .speakersnamelong, .speakerslimit:
            try await save(voices, for: id, model: state == .speakersdesktop ? "speakrs-community1-vbx"
                : state == .speakerslimit ? SpeakerEngineName.nemotron : SpeakerEngineName.model)
        default: return
        }
        let names: [String] = switch state {
        case .speakers, .speakersagain, .speakersagainrunning, .speakersnamed: ["Sara"]
        case .speakersdesktop: ["Sara", "Robin"]
        case .speakers9: ["Sara", "علی", "", "Alexandra Montgomery-Whitfield from the city’s parks office", "Robin", "Robin"]
        case .speakersfa: ["سارا", "Robin"]
        case .speakersnamelong: ["Alexandra Montgomery-Whitfield from the city’s parks office"]
        default: []
        }
        for (index, name) in names.enumerated() where !name.isEmpty {
            guard let hash = try await library.speakers(for: id)?.hash else { return }
            try await library.nameSpeaker("Speaker \(index + 1)", name, transcriptHash: hash, for: id)
        }
    }

    private func save(_ voices: Int, for id: RecordingID, model: String = SpeakerEngineName.model, replacing answer: ReplacementAnswer? = nil) async throws {
        guard let hash = try await library.speakerSource(for: id)?.hash, let segments = try await library.transcript(for: id)?.segments else { return }
        // Each sentence is said by the next voice. The last words of the third are nobody's.
        var turns: [SpeakerTurn] = []
        if voices > 0 {
            for (index, segment) in segments.enumerated() {
                let end = index == 2 && voices > 1 ? segment.end - 2.5 : segment.end
                turns.append(SpeakerTurn(start: segment.start, end: end, voice: index % voices))
            }
        }
        try await library.saveSpeakers(FoundSpeakers(job: WorkJobID(), turns: turns, sourceHash: hash, facts: SpeakerRunFacts(
            model: model, modelRevision: "preview", requestedCompute: "cpuAndNeuralEngine", requestedSpeakers: nil,
            device: SummaryDevice(model: "Simulator", name: "iPhone", osVersion: "27.3", appVersion: "0.1.0"), seconds: 2, completedAt: .now
        )), for: id, replacing: answer)
    }

    @MainActor func show(on model: RecordingSpeakersModel) async {
        guard let found = model.found else { return }
        switch state {
        case .speakerssetup, .speakerssecond: model.isSettingUp = true
        case .speakersagain: model.question = .findAgain(nil, found.handwork)
        case .speakersremove: model.question = .remove(found.handwork)
        case .speakersname: model.askName("Speaker 2")
        case .speakersnamed, .speakersnamelong: model.askName("Speaker 1")
        case .speakersarrive:
            guard found.speakers.isEmpty else { return }
            try? await Task.sleep(for: .seconds(4))
            model.find()
        default: return
        }
    }

    // MARK: SpeakerService

    func availability() -> SpeakerAvailability { isReady ? .ready : .needsSetup }

    func start(_ id: RecordingID, _ request: SpeakerRequest) {
        guard work == nil else { return }
        if state == .speakerssecond { return set(.waiting(.needsSetup), id) }
        set(.preparing, id)
        work = Task {
            for step in 1...10 {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                set(.running(fraction: Double(step) / 10), id)
            }
            do {
                try await save(request.speakers ?? voices, for: id, replacing: request.replacement)
                set(.completed, id)
            } catch { set(.failed(.storage("\(error)")), id) }
            work = nil
        }
    }
    func setAutomatic(_ isOn: Bool) async {}
    func setModel(_ model: ModelID?) async {}
    func cancel(_ id: RecordingID) {
        work?.cancel()
        work = nil
        set(nil, id)
    }
    func dropAfterSetup(of models: [ModelID]) async {}
    func jobState(for id: RecordingID) -> SpeakerJobState? { job }
    func jobStates() -> [RecordingID: SpeakerJobState] { job.map { [RecordingID("job"): $0] } ?? [:] }
    func jobUpdates() -> AsyncStream<SpeakerJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: SpeakerJobUpdate.self)
        listeners.append(continuation)
        return stream
    }
    private func set(_ state: SpeakerJobState?, _ id: RecordingID) {
        job = state == .completed ? nil : state
        listeners.forEach { $0.yield(SpeakerJobUpdate(recordingID: id, state: state)) }
    }

    // MARK: Words

    private static func segments(_ state: State) -> [TranscriptSegment] {
        let lines = switch state {
        case .speakersfa: persian
        case .speakersarrive: garden + garden + garden + garden
        default: garden
        }
        let length = 62 / Double(lines.count)
        return lines.enumerated().map { index, line in
            let start = Double(index) * length
            let words = line.split(separator: " ")
            let step = (length - 0.4) / Double(words.count)
            return TranscriptSegment(start: start, end: start + length - 0.4, text: line, words: words.enumerated().map {
                WordTiming(start: start + Double($0.offset) * step, end: start + Double($0.offset + 1) * step, text: String($0.element))
            })
        }
    }

    private static let garden = [
        "Can you take me back to the first spring you spent here?",
        "We planted the pears in March. By May the whole wall was covered in white flowers.",
        "I remember the bees more than anything. You could hear them from the kitchen, all day long.",
        "What would you plant again?",
        "The quince, without a doubt. It took nine years to fruit and nobody believed in it but me.",
        "And the hedge? You said it was gone by the second winter.",
        "The hedge was a mistake. We learned to leave the wind a way through.",
        "That is a good rule for more than gardens.",
        "It took me long enough to find it out.",
    ]

    private static let persian = [
        "جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟", "Yes, I saw یادداشت‌ها in the shared folder.", "بله.",
        "پس از ناهار درباره‌ی بودجه و زمان‌بندی نسخه‌ی iPhone صحبت می‌کنیم و بعد تصمیم می‌گیریم.",
    ]
}
#endif
