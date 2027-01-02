import AVCore
@testable import AVSpeakers
@testable import AVWork
import Foundation
import Testing

/// Answers as a test wants, and stops when told to, like the real one.
actor StandInEngine: SpeakerEngine {
    nonisolated let model: String
    nonisolated let requestedCompute = "none"
    private var ready = true
    private var held = false
    private var failure: (any Error)?
    private var answer = [SpeakerTurn(start: 0, end: 5, voice: 0), SpeakerTurn(start: 5, end: 9, voice: 1)]
    private(set) var asked: [Int?] = []
    private(set) var phrases: [[Range<TimeInterval>]] = []
    private(set) var running = 0

    init(model: String = SpeakerEngineName.model) { self.model = model }

    func set(answer: [SpeakerTurn]) { self.answer = answer }
    /// Runs after this many are held again.
    private var free = Int.max
    func hold(_ held: Bool, thenHoldAfter count: Int = .max) {
        self.held = held
        free = count
    }
    func fail(_ error: (any Error)?) { failure = error }

    func revision() -> String { "rev" }
    private var checking = false
    private let states = Broadcaster<WorkReadiness>()
    func set(ready: Bool) {
        self.ready = ready
        states.send(readiness())
    }
    func set(checking: Bool) {
        self.checking = checking
        states.send(readiness())
    }
    func readiness() -> WorkReadiness { checking ? .checking : ready ? .ready : .missing(ModelID(rawValue: model)) }
    func changes() -> AsyncStream<WorkReadiness> { states.stream(initial: readiness()) }

    func turns(
        in audio: URL, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        asked.append(speakers)
        self.phrases.append(phrases)
        running += 1
        defer { running -= 1 }
        progress(0.42)
        let call = asked.count
        while held || call > free {
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(2))
        }
        if let failure { throw failure }
        return answer
    }
}

/// One transcript and what is saved for it.
actor StandInLibrary: SpeakerLibrary {
    private var hash: String? = "sha256:1"
    private(set) var saved: [FoundSpeakers] = []
    private(set) var answers: [ReplacementAnswer?] = []
    private var isBeingReplaced = false
    /// Somebody asked for another transcript, which is not there yet.
    func set(beingReplaced: Bool) { isBeingReplaced = beingReplaced }
    private var refusal: (any Error)?
    private var sourceError: (any Error)?
    private var result: RecordingSpeakers.Result?

    private var changesLeft = 0
    func set(hash: String?) { self.hash = hash }
    /// The next saves each find that the transcript is another one.
    func changeAtSaves(_ count: Int) { changesLeft = count }
    func refuse(_ error: (any Error)?) { refusal = error }
    func refuseSource(_ error: (any Error)?) { sourceError = error }

    /// Something that happens while it looks, once.
    private var beforeSource: (@Sendable () async -> Void)?
    func beforeSource(_ work: (@Sendable () async -> Void)?) { beforeSource = work }

    func speakers(for id: RecordingID) -> RecordingSpeakers? {
        guard let hash else { return nil }
        return RecordingSpeakers(speakers: [], lines: [nil], hash: hash, handwork: TranscriptHandwork(speakerNames: [], textEdited: false, stamp: hash), result: result)
    }

    /// How often the timings were read.
    private(set) var sourceReads = 0

    func speakerSource(for id: RecordingID) async throws -> SpeakerSource? {
        let work = beforeSource
        beforeSource = nil
        await work?()
        sourceReads += 1
        return try await speakerSourceHash(for: id).map { SpeakerSource(audio: URL(filePath: "/nowhere"), hash: $0, phrases: [1..<2]) }
    }

    func speakerSourceHash(for id: RecordingID) async throws -> String? {
        guard let hash else { return nil }
        if let sourceError { throw sourceError }
        if isBeingReplaced { throw SpeakerSaveError.transcriptChanged }
        return hash
    }

    func saveSpeakers(_ found: FoundSpeakers, for id: RecordingID, replacing answer: ReplacementAnswer?) throws {
        if let refusal { throw refusal }
        if changesLeft > 0 {
            changesLeft -= 1
            hash? += "+"
        }
        guard found.sourceHash == hash, !isBeingReplaced else { throw SpeakerSaveError.transcriptChanged }
        saved.append(found)
        answers.append(answer)
        result = .init(model: found.facts.model, speakerCount: 2, completedAt: nil)
    }

    /// Saved by an app that ended right after it.
    func put(_ job: WorkJobID) {
        saved.append(FoundSpeakers(job: job, turns: [], sourceHash: "", facts: SpeakerRunFacts(
            model: "", modelRevision: "", requestedCompute: "", requestedSpeakers: nil,
            device: SummaryDevice(model: "", name: "", osVersion: "", appVersion: ""), seconds: 0, completedAt: Date(timeIntervalSince1970: 0)
        )))
    }

    func speakersAreSaved(by job: WorkJobID, for id: RecordingID) -> Bool { saved.contains { $0.job == job } }

    func nameSpeaker(_ label: String, _ name: String, transcriptHash hash: String, for id: RecordingID) {}
    func removeSpeakers(from id: RecordingID, stamp: String) {}
}

func eventually(_ what: Comment, _ isTrue: () async -> Bool) async {
    // Long, for a Mac that is busy: it ends as soon as the condition holds.
    for _ in 0..<20_000 {
        if await isTrue() { return }
        try? await Task.sleep(for: .milliseconds(3))
    }
    Issue.record(what)
}

/// The real order on a folder of its own, with nothing but speakers in it.
struct Order: Sendable {
    let queue: WorkQueue
    let root: URL

    init(_ service: DeviceSpeakers, _ gate: HeavyWorkGate, root: URL? = nil, isActive: Bool = true) async {
        self.root = root ?? FileManager.default.temporaryDirectory.appending(path: "speakers-\(UUID().uuidString)")
        queue = WorkQueue(gate: gate, store: WorkStore(root: self.root), recording: { _ in .withTranscript }, isTooHot: { false })
        await queue.connect(service, for: .speakers)
        await service.follow(queue)
        await queue.setAppActive(isActive)
        await queue.start()
    }

    var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".json") } }
    func remove() { try? FileManager.default.removeItem(at: root) }
}
