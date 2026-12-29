import AVCore
import AVEncoding
import AVLibrary
import AVModels
@testable import AVSpeakers
import Foundation
import Testing

/// The real models on made-up conversations, only on request:
///
///     AVANEVIS_SPEAKER_AUDIO=<folder> scripts/test.sh host RealSpeakerTrial
///
/// The folder holds `<name>.wav` and `<name>.ref.json` with `turns` and `words`, each with
/// `start`, `end`, `speaker` (and `text`). Never use a private
/// recording; public research meetings (AMI) are fine. The first run downloads the pinned
/// models through the app's own store into `<folder>/app`; the results are written beside the audio.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_SPEAKER_AUDIO"] != nil))
struct RealSpeakerTrial {
    static let folder = URL(filePath: ProcessInfo.processInfo.environment["AVANEVIS_SPEAKER_AUDIO"] ?? "/")
    static var names: [String] {
        let only = ProcessInfo.processInfo.environment["AVANEVIS_SPEAKER_ONLY"]?.split(separator: ",").map(String.init)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".ref.json") }.map { String($0.dropLast(9)) }.filter { only?.contains($0) ?? true }.sorted()
    }

    struct Reference: Decodable {
        struct Word: Decodable { var start: Double, end: Double, speaker: String, text: String? }
        struct Turn: Decodable { var speaker: String }
        var turns: [Turn]
        var words: [Word]
    }

    @Test(arguments: names) func find(_ name: String) async throws {
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: Self.folder.appending(path: "\(name).ref.json")))
        let app = Self.folder.appending(path: "app")
        let models = PinnedModelStore(directories: AppDirectories(root: app, exports: app), catalogue: try ModelCatalogue.bundled())
        if await models.state(of: ModelCatalogue.speakers) != .ready {
            try await models.install(ModelCatalogue.speakers)
            await eventually("The models did not arrive") { await models.state(of: ModelCatalogue.speakers) == .ready }
        }
        let files = try #require(await models.verifiedLocation(of: ModelCatalogue.speakers))
        let before = try Self.list(files)

        let root = Self.folder.appending(path: "library-\(name)")
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = FileRecordingLibrary(directories: AppDirectories(root: root, exports: root))
        let copy = root.appending(path: "import.wav")
        try FileManager.default.copyItem(at: Self.folder.appending(path: "\(name).wav"), to: copy)
        let decoder = AudioFileDecoder()
        let audio = try decoder.openReader(for: copy)
        let duration = audio.format.duration(ofFrames: audio.frameCount)
        audio.close()
        let id = try await library.commit(FinishedImport(
            id: ImportID(rawValue: name), audioFile: copy, importedAt: Date(), duration: duration, kind: .audio, title: name, audioOnly: false,
            transcription: nil
        )).id
        // Lines as the engine makes them: they end with a sentence or before a pause, and know nothing of speakers.
        var lines: [TranscriptSegment] = []
        for (index, word) in reference.words.enumerated() {
            let text = word.text ?? "w\(index)"
            let timed = WordTiming(start: word.start, end: word.end, text: text)
            if var line = lines.last, word.start - line.end < 1, word.end - line.start <= 20, !".!?".contains(line.text.last ?? " ") {
                line.text += " " + text
                line.end = max(line.end, word.end)
                line.words?.append(timed)
                lines[lines.count - 1] = line
            } else {
                lines.append(TranscriptSegment(start: word.start, end: word.end, text: text, words: [timed]))
            }
        }
        try await library.saveTranscript(Transcript(segments: lines, language: "en", duration: duration, engineRun: EngineRun(
            engine: .parakeetV3, engineLabel: "Trial", model: "Trial", deviceModel: "", osVersion: "", appVersion: "", completedAt: Date()
        )), for: id)

        let service = DeviceSpeakers(
            library: library, gate: HeavyWorkGate(), models: models, decoder: decoder,
            device: SummaryDevice(model: "Mac", name: "Mac", osVersion: "", appVersion: "")
        )
        // Once it is at work, stop it and begin again.
        let updates = await service.jobUpdates()
        await service.start(id, SpeakerRequest())
        for await update in updates { if case .running = update.state { break } }
        let cancelled = ContinuousClock.now
        await service.cancel(id)
        #expect(try await library.speakers(for: id)?.result == nil)
        await service.start(id, SpeakerRequest())
        var stopped: Duration?, steps = 0, last: SpeakerJobState?
        let began = ContinuousClock.now
        for await update in await service.jobUpdates() {
            if stopped == nil, update.state == .preparing || { if case .running = update.state { true } else { false } }() { stopped = ContinuousClock.now - cancelled }
            steps += 1
            last = update.state
            if update.state == .completed { break }
            if case .failed = update.state { break }
        }
        #expect(last == .completed)
        let time = (ContinuousClock.now - began) / .seconds(1)
        #expect(try Self.list(files) == before)

        let speakers = try #require(await library.speakers(for: id))
        let words = try #require(await library.transcript(for: id)).segments.flatMap { line in (line.words ?? []).map { ($0, line.speaker) } }
        #expect(words.map(\.0.text) == reference.words.enumerated().map { $1.text ?? "w\($0)" })
        let (right, wrong) = Self.score(zip(reference.words, words).map { ($0.speaker, $1.1) })
        let count = Double(max(1, words.count))
        let line = String(
            format: "%@: %.0f s, speakers %d of %d, right %.1f, wrong %.1f, open %.1f, lines %d from %d, took %.1f s, stopped after %.2f s, %d updates",
            name, duration, speakers.result?.speakerCount ?? -1, Set(reference.turns.map(\.speaker)).count, Double(right) / count * 100,
            Double(wrong) / count * 100, Double(words.count - right - wrong) / count * 100, speakers.lines.count, lines.count, time,
            (stopped ?? .zero) / .seconds(1), steps
        )
        print(line)
        try Data((line + "\n").utf8).write(to: Self.folder.appending(path: "\(name).result.txt"))
    }

    private static func list(_ folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
    }

    /// The best way to match labels and voices, one to one, by the words they share.
    private static func score(_ words: [(voice: String, label: String?)]) -> (right: Int, wrong: Int) {
        let voices = Array(Set(words.map(\.voice))).sorted(), labels = Array(Set(words.compactMap(\.label))).sorted()
        // Without labels everything belongs to the one speaker there is.
        if labels.isEmpty { return voices.count == 1 ? (words.count, 0) : (0, 0) }
        func best(_ index: Int, _ used: Set<String>) -> Int {
            guard index < labels.count else { return 0 }
            return voices.filter { !used.contains($0) }.map { voice in
                words.count { $0.label == labels[index] && $0.voice == voice } + best(index + 1, used.union([voice]))
            }.max().map { max($0, best(index + 1, used)) } ?? 0
        }
        let right = best(0, [])
        return (right, words.count { $0.label != nil } - right)
    }
}
