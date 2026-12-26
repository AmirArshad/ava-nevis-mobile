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
/// Never use a real recording. The summary is written beside it, and a library that holds it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_TEXTS"] != nil))
struct RealModelTrial {
    static var files: [URL] {
        guard let folder = ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_TEXTS"] else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: URL(filePath: folder), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "txt" }.sorted { $0.path < $1.path }
    }

    @Test(arguments: files) func summarize(_ file: URL) async throws {
        let segments = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            let start = parts[0].split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            let words = parts[1].split(separator: ": ", maxSplits: 1)
            return TranscriptSegment(start: start, end: start + 3, text: String(words.last!), speaker: words.count > 1 ? String(words[0]) : nil)
        }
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
        let service = DeviceSummaries(library: library, gate: HeavyWorkGate(), device: device)
        let began = ContinuousClock.now
        var lines = ["availability: \(await service.availability(for: id))"]
        if await service.availability(for: id) == .ready {
            let updates = await service.jobUpdates()
            await service.start(id)
            // Once the model is at work, stop it and begin again.
            try await Task.sleep(for: .seconds(2))
            let cancelled = ContinuousClock.now
            await service.cancel(id)
            #expect(await service.jobState(for: id) == nil)
            #expect(try await library.summaries(for: id).isEmpty)
            lines.append("cancelled in \(ContinuousClock.now - cancelled)")
            await service.start(id)
            loop: for await update in updates {
                switch update.state {
                case .completed: break loop
                case .failed(let failure): lines.append("failed: \(failure)"); break loop
                default: break
                }
            }
        }
        if let saved = try await library.summaries(for: id).first, let text = saved.text {
            lines += ["\(ContinuousClock.now - began), unsure \(saved.languageIsUnsure), missing \(saved.missing)", "S: \(text.overview)"]
            for section in text.sections {
                lines += section.items.map {
                    "\(section.key): \($0.title.map { "\($0) | " } ?? "")\($0.text) [\($0.owner ?? "-"), \($0.due ?? "-")] @\(formatTranscriptTimestamp($0.times.first ?? 0))"
                }
            }
        }
        try lines.joined(separator: "\n").write(to: file.deletingPathExtension().appendingPathExtension("summary"), atomically: true, encoding: .utf8)
    }
}
