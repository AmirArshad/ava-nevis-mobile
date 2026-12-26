import AVCore
@testable import AVSpeakers
import Foundation
import Testing

/// Answers as a test wants, and stops when told to, like the real one.
actor StandInEngine: SpeakerEngine {
    nonisolated let model = SpeakerEngineName.model
    nonisolated let requestedCompute = "none"
    private var ready = true
    private var held = false
    private var failure: (any Error)?
    private var answer = [SpeakerTurn(start: 0, end: 5, voice: 0), SpeakerTurn(start: 5, end: 9, voice: 1)]
    private(set) var asked: [Int?] = []
    private(set) var running = 0

    func set(ready: Bool) { self.ready = ready }
    func set(answer: [SpeakerTurn]) { self.answer = answer }
    func hold(_ held: Bool) { self.held = held }
    func fail(_ error: (any Error)?) { failure = error }

    func revision() -> String { "rev" }
    func isReady() -> Bool { ready }

    func turns(in audio: URL, speakers: Int?, progress: @escaping @Sendable (Double) -> Void) async throws -> [SpeakerTurn] {
        asked.append(speakers)
        running += 1
        defer { running -= 1 }
        progress(0.42)
        while held {
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(2))
        }
        if let failure { throw failure }
        return answer
    }
}

/// One transcript and what is saved for it.
actor StandInLibrary: SpeakerLibrary {
    var hash = "sha256:1"
    private(set) var saved: [FoundSpeakers] = []
    private(set) var answers: [ReplacementAnswer?] = []
    private var refusal: (any Error)?
    private var sourceError: (any Error)?
    private var result: RecordingSpeakers.Result?

    func set(hash: String) { self.hash = hash }
    func refuse(_ error: (any Error)?) { refusal = error }
    func refuseSource(_ error: (any Error)?) { sourceError = error }

    func speakers(for id: RecordingID) -> RecordingSpeakers? {
        RecordingSpeakers(speakers: [], lines: [nil], hash: hash, handwork: TranscriptHandwork(speakerNames: [], textEdited: false, stamp: hash), result: result)
    }

    func speakerSource(for id: RecordingID) throws -> SpeakerSource? {
        if let sourceError { throw sourceError }
        return SpeakerSource(audio: URL(filePath: "/nowhere"), hash: hash)
    }

    func saveSpeakers(_ found: FoundSpeakers, for id: RecordingID, replacing answer: ReplacementAnswer?) throws {
        if let refusal { throw refusal }
        guard found.sourceHash == hash else { throw SpeakerSaveError.transcriptChanged }
        saved.append(found)
        answers.append(answer)
        result = .init(model: found.facts.model, speakerCount: 2, completedAt: nil)
    }

    func nameSpeaker(_ label: String, _ name: String, transcriptHash hash: String, for id: RecordingID) {}
    func removeSpeakers(from id: RecordingID, stamp: String) {}
}

func eventually(_ what: Comment, _ isTrue: () async -> Bool) async {
    for _ in 0..<2_000 {
        if await isTrue() { return }
        try? await Task.sleep(for: .milliseconds(3))
    }
    Issue.record(what)
}
