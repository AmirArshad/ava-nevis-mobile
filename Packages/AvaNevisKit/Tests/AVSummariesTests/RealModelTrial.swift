import AVCore
import AVLibrary
@testable import AVSummaries
import Foundation
import Testing

/// The real model of this device, only on request:
///
///     AVANEVIS_SUMMARY_TEXTS=<folder> scripts/test.sh host RealModelTrial
///
/// Each `.txt` in the folder is a made-up transcript with lines of `MM:SS<tab>Name: words`.
/// A name that begins with a format, as `lecture-tides.txt`, asks for that one. AVANEVIS_SUMMARY_FORMAT asks for
/// one format for all. Otherwise it is General. Never use a real recording. The summary is written beside it, and a library that holds it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_TEXTS"] != nil))
struct RealModelTrial {
    static var files: [URL] {
        guard let folder = ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_TEXTS"] else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: URL(filePath: folder), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "txt" }.sorted { $0.path < $1.path }
    }

    static func format(of file: URL) -> SummaryFormat {
        if let asked = ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_FORMAT"].flatMap(SummaryFormat.init) { return asked }
        return SummaryFormat.allCases.first { file.lastPathComponent.hasPrefix($0.rawValue + "-") } ?? .other
    }

    /// What each format leaves of the room, in `room.csv`.
    static func writeRoom(_ model: any SummaryModel, _ tuning: SummaryTuning, beside file: URL) async throws {
        let context = await model.contextTokens()
        var lines = ["format, overhead, left for a piece of \(context)"]
        for format in SummaryFormat.allCases {
            let overhead = await model.pieceOverhead(language: "de", as: format)
            lines.append("\(format.rawValue), \(overhead), \(context - overhead - tuning.answerTokens - tuning.reserveTokens)")
        }
        try lines.joined(separator: "\n").write(to: file.deletingLastPathComponent().appending(path: "room.csv"), atomically: true, encoding: .utf8)
    }

    static func lines(_ text: SummaryText) -> [String] {
        ["S: \(text.overview)"] + text.sections.flatMap { section in
            section.items.map {
                "\(section.key): \($0.title.map { "\($0) | " } ?? "")\($0.text) [\($0.owner ?? "-"), \($0.due ?? "-")\($0.note.map { ", \($0)" } ?? "")] @\(formatTranscriptTimestamp($0.times.first ?? 0))"
            }
        }
    }

    @Test(arguments: files) func summarize(_ file: URL) async throws {
        let segments = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            let start = parts[0].split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            let words = parts[1].split(separator: ": ", maxSplits: 1)
            return TranscriptSegment(start: start, end: start + 3, text: String(words.last!), speaker: words.count > 1 ? String(words[0]) : nil)
        }
        if file == Self.files.first { try await Self.writeRoom(AppleSummaryModel(), SummaryTuning(), beside: file) }
        let root = file.deletingPathExtension().appendingPathExtension("library")
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = root.appending(path: "made-up.m4a")
        try Data("no audio".utf8).write(to: audio)
        let library = FileRecordingLibrary(directories: AppDirectories(root: root, exports: root))
        let id = try await library.commit(FinishedImport(
            id: ImportID(rawValue: "trial"), audioFile: audio, importedAt: Date(), duration: segments.last?.end ?? 0, kind: .audio,
            title: "Trial", audioOnly: false, transcription: nil
        )).id
        try await library.saveTranscript(Transcript(
            segments: segments, language: nil, duration: segments.last?.end ?? 0,
            engineRun: EngineRun(
                engine: EngineID(rawValue: "trial"), engineLabel: "Trial", model: "Trial", deviceModel: "", osVersion: "", appVersion: "",
                completedAt: Date()
            )
        ), for: id)

        let device = SummaryDevice(model: "", name: "", osVersion: "", appVersion: "")
        let notes = Notes()
        let gate = HeavyWorkGate()
        let service = DeviceSummaries(library: library, gate: gate, device: device) { _ in (NotingModel(notes: notes), SummaryTuning()) }
        let order = await Order(service, gate)
        defer { order.remove() }
        let began = ContinuousClock.now
        var lines = ["availability: \(await service.availability(for: id))"]
        if await service.availability(for: id) == .ready {
            let updates = await service.jobUpdates()
            await service.start(id, SummaryRequest(writer: .apple, format: Self.format(of: file)))
            // Once the model is at work, stop it and begin again.
            try await Task.sleep(for: .seconds(2))
            let cancelled = ContinuousClock.now
            await service.cancel(id)
            #expect(await service.jobState(for: id) == nil)
            #expect(try await library.summaries(for: id).isEmpty)
            lines.append("cancelled in \(ContinuousClock.now - cancelled)")
            await service.start(id, SummaryRequest(writer: .apple, format: Self.format(of: file)))
            loop: for await update in updates {
                switch update.state {
                case .completed: break loop
                case .failed(let failure): lines.append("failed: \(failure)"); break loop
                default: break
                }
            }
        }
        if let saved = try await library.summaries(for: id).first, let text = saved.text {
            lines.append("\(ContinuousClock.now - began), unsure \(saved.languageIsUnsure), missing \(saved.missing)")
            lines += Self.lines(text)
        }
        try await notes.lines.joined(separator: "\n").write(to: file.deletingPathExtension().appendingPathExtension("raw"), atomically: true, encoding: .utf8)
        try lines.joined(separator: "\n").write(to: file.deletingPathExtension().appendingPathExtension("summary"), atomically: true, encoding: .utf8)
    }
}

private actor Notes {
    private(set) var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

/// Apple's model, with notes on what it wrote before anything was checked.
private struct NotingModel: SummaryModel {
    let model = AppleSummaryModel(), notes: Notes
    var name: String { model.name }
    func availability() async -> SummaryAvailability { await model.availability() }
    func supports(language: String) async -> Bool { await model.supports(language: language) }
    func contextTokens() async -> Int { await model.contextTokens() }
    func pieceOverhead(language: String, as format: SummaryFormat) async -> Int { await model.pieceOverhead(language: language, as: format) }
    func tokens(in text: String) async -> Int { await model.tokens(in: text) }

    func summarize(piece: String, language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft {
        do throws(SummaryModelError) {
            let draft = try await model.summarize(piece: piece, language: language, as: format, answerTokens: answerTokens)
            await notes.add("[a piece of \(piece.count) letters] \(draft.overview)")
            for (key, entries) in draft.entries { for entry in entries { await notes.add("\(key): \(entry)") } }
            return draft
        } catch {
            await notes.add("[a piece of \(piece.count) letters: \(error)]")
            throw error
        }
    }

    func overview(of overviews: [String], language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> String {
        try await model.overview(of: overviews, language: language, as: format, answerTokens: answerTokens)
    }
}
