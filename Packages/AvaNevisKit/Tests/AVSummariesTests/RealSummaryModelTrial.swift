import AVCore
@testable import AVSummaries
import Darwin
import Foundation
import LlamaKit
import Testing

/// The downloaded models with their real files, only on request:
///
///     AVANEVIS_SUMMARY_MODEL=<file.gguf> AVANEVIS_SUMMARY_TEXTS=<folder> scripts/test.sh host RealSummaryModelTrial
///
/// The texts are as in `RealModelTrial`: made-up ones only. Beside each go the summary and what the model
/// wrote before anything was checked (`.raw`). With AVANEVIS_SUMMARY_STOPS=1 the first text is also used to
/// stop the model in several ways, with times and memory in `stops.txt`.
/// `scripts/test.sh host keptInstructionsChangeNoWord` runs that one test alone, some minutes with each model.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_MODEL"] != nil && !RealModelTrial.files.isEmpty))
struct RealSummaryModelTrial {
    private struct Files: ModelSetupService {
        let folder: URL
        func models() -> [ModelDescriptor] { [] }
        func state(of model: ModelID) -> ModelSetupState { .ready }
        func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> { AsyncStream { $0.finish() } }
        func install(_ model: ModelID) throws(ModelSetupError) {}
        func cancel(_ model: ModelID) {}
        func remove(_ model: ModelID) throws(ModelSetupError) {}
        func installedLocation(of model: ModelID) -> URL? { folder }
    }

    /// The real one, with notes on what it was asked for.
    private actor Noting: LanguageEngine {
        let engine = Llama()
        private(set) var notes: [String] = []
        private(set) var isAnswering = false

        var isLoaded: Bool { get async { await engine.isLoaded } }
        func load(_ file: URL, contextTokens: Int) async throws {
            let began = ContinuousClock.now
            do { try await engine.load(file, contextTokens: contextTokens) } catch {
                notes.append("[load \(error) after \(ContinuousClock.now - began)]")
                throw error
            }
            notes.append("[loaded in \(ContinuousClock.now - began)]")
        }
        func unload() async { await engine.unload() }
        func tokens(in texts: [String]) async throws -> [Int] { try await engine.tokens(in: texts) }
        func answer(after instructions: [LlamaPart], to parts: [LlamaPart], grammar: String, sampling: LlamaSampling, limit: Int) async throws -> LlamaAnswer {
            isAnswering = true
            defer { isAnswering = false }
            let began = ContinuousClock.now
            do {
                let answer = try await engine.answer(after: instructions, to: parts, grammar: grammar, sampling: sampling, limit: limit)
                notes.append("[\(answer.isWhole ? "end" : "cut off"), \(ContinuousClock.now - began)]\n\(answer.text)")
                return answer
            } catch {
                notes.append("[\(error) after \(ContinuousClock.now - began)]")
                throw error
            }
        }
    }

    private static func source(_ file: URL) throws -> SummarySource {
        let segments = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            let start = parts[0].split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            let words = parts[1].split(separator: ": ", maxSplits: 1)
            return TranscriptSegment(start: start, end: start + 3, text: String(words.last!), speaker: words.count > 1 ? String(words[0]) : nil)
        }
        return SummarySource(segments: segments, language: nil, hash: "trial", speakerNamesHash: "")
    }

    /// What iOS counts, and with the pages of files that are in memory.
    private static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return "unknown" }
        return "footprint \(info.phys_footprint / 1_000_000) MB, resident \(info.resident_size / 1_000_000) MB"
    }

    /// The instructions are read once for all pieces, and that changes no word: each answer is the one that
    /// comes when they are read anew. With the first three texts, whole and in parts, one format after the other.
    /// Interview has the longest instructions, longer than Gemma's window.
    @Test func keptInstructionsChangeNoWord() async throws {
        let modelFile = URL(filePath: try #require(ProcessInfo.processInfo.environment["AVANEVIS_SUMMARY_MODEL"]))
        let profile = try #require(DownloadedModelProfile.all.first { $0.file == modelFile.lastPathComponent })
        let llama = Llama()
        try await llama.load(modelFile, contextTokens: DownloadedSummaryModel.context)
        let pieces = try RealModelTrial.files.prefix(3).enumerated().map { index, file in
            let passages = Passage.all(of: try Self.source(file).segments)
            return Piece(passages: Array(passages.prefix(max(1, passages.count / (index + 1))))).text(paragraph: 30)
        }
        func ask(_ piece: String, _ format: SummaryFormat, _ language: String) async throws -> LlamaAnswer {
            let form = PieceForm(format)
            return try await llama.answer(
                after: profile.instructions(AppleSummaryModel.pieceInstructions(language, as: format) + DownloadedSummaryModel.words(form)),
                to: profile.prompt(AppleSummaryModel.piecePrompt(piece, language: language)),
                grammar: DownloadedSummaryModel.grammar(form), sampling: profile.sampling, limit: 2000
            )
        }
        func forget() async throws {
            _ = try await llama.answer(to: [.text("a")], grammar: #"root ::= "a""#, sampling: profile.sampling, limit: 4)
        }
        for (format, language) in [(SummaryFormat.meeting, "en"), (.interview, "en"), (.meeting, "de")] {
            // As the app asks, with a read that is stopped and a call that fails between the pieces.
            var kept: [LlamaAnswer] = [], reads: [Int] = []
            for (index, piece) in pieces.enumerated() {
                let before = await llama.tokensRead
                kept.append(try await ask(piece, format, language))
                reads.append(await llama.tokensRead - before)
                if index == 0 {
                    let stopped = Task { try await ask(pieces[0], format, language) }
                    try await Task.sleep(for: .milliseconds(300))
                    stopped.cancel()
                    await #expect(throws: CancellationError.self) { try await stopped.value }
                } else {
                    await #expect(throws: LlamaError.tooLong) { try await ask(String(repeating: "word ", count: 9000), format, language) }
                }
            }
            for (index, piece) in pieces.enumerated() {
                try await forget()
                let before = await llama.tokensRead
                #expect(try await ask(piece, format, language) == kept[index], "\(format), \(language), piece \(index)")
                let anew = await llama.tokensRead - before
                #expect(index == 0 ? reads[0] == anew : reads[index] < anew - 300, "Piece \(index) read \(reads[index]) of \(anew) tokens")
            }
        }
        await llama.unload()
    }

    @Test(arguments: RealModelTrial.files) func summarize(_ file: URL) async throws {
        let environment = ProcessInfo.processInfo.environment
        let modelFile = URL(filePath: try #require(environment["AVANEVIS_SUMMARY_MODEL"]))
        let profile = try #require(DownloadedModelProfile.all.first { $0.file == modelFile.lastPathComponent })
        if file == RealModelTrial.files.first {
            let model = DownloadedSummaryModel(profile, files: Files(folder: modelFile.deletingLastPathComponent()), fit: .fits)
            try await model.open()
            try await RealModelTrial.writeRoom(model, .downloaded, beside: file)
            await model.close()
        }
        let engine = Noting(), gate = HeavyWorkGate(), id = RecordingID("trial")
        let library = StandInLibrary(try Self.source(file))
        let service = DeviceSummaries(library: library, gate: gate, device: SummaryDevice(model: "", name: "", osVersion: "", appVersion: "")) { _ in
            (DownloadedSummaryModel(profile, files: Files(folder: modelFile.deletingLastPathComponent()), fit: .fits, engine: engine), .downloaded)
        }
        let order = await Order(service, gate)
        defer { order.remove() }

        if environment["AVANEVIS_SUMMARY_STOPS"] == "1", file == RealModelTrial.files.first {
            var lines = ["before: \(Self.memory())"]
            func stop(_ name: String, after delay: Duration, whileLoading: Bool = false, _ stop: () async -> Void) async throws {
                await service.start(id)
                await eventually("It does not begin") {
                    if whileLoading { await service.jobState(for: id) == .preparing } else { await engine.isAnswering }
                }
                try await Task.sleep(for: delay)
                lines.append("\(name), during: \(Self.memory())")
                let began = ContinuousClock.now
                await stop()
                await eventually("The gate is held") { await gate.holder == nil }
                lines.append("\(name): gate free after \(ContinuousClock.now - began), \(Self.memory())")
                #expect(await !engine.isLoaded)
            }
            try await stop("cancelled while it loads", after: .milliseconds(150), whileLoading: true) { await service.cancel(id) }
            try await stop("cancelled while it reads", after: .milliseconds(200)) { await service.cancel(id) }
            try await stop("cancelled while it writes", after: .seconds(4)) { await service.cancel(id) }
            try await stop("a recording starts", after: .seconds(4)) { await order.queue.setRecording(true) }
            await service.cancel(id)
            await order.queue.setRecording(false)
            try await stop("the app leaves the screen", after: .seconds(4)) { await order.queue.setAppActive(false) }
            // It goes on below.
            await order.queue.setAppActive(true)
            lines += await engine.notes.map { $0.components(separatedBy: "\n")[0] }
            try lines.joined(separator: "\n").write(to: file.deletingLastPathComponent().appending(path: "stops.txt"), atomically: true, encoding: .utf8)
        }

        let began = ContinuousClock.now
        await service.start(id, SummaryRequest(writer: .apple, format: RealModelTrial.format(of: file)))
        var state: SummaryJobState?
        while true {
            state = await service.jobState(for: id)
            if state == nil { break }
            if case .failed = state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await eventually("The gate is held") { await gate.holder == nil }
        #expect(await !engine.isLoaded)
        var lines = ["\(ContinuousClock.now - began), \(state.map { "\($0)" } ?? "saved"), \(Self.memory())"]
        if let saved = await library.saved.first {
            #expect(saved.model == profile.name)
            lines.append("\(saved.language), unsure \(saved.languageIsUnsure), missing \(saved.missing), \(saved.facts)")
            lines += RealModelTrial.lines(saved.text)
        }
        let place = file.deletingPathExtension()
        try lines.joined(separator: "\n").write(to: place.appendingPathExtension("summary"), atomically: true, encoding: .utf8)
        try await engine.notes.joined(separator: "\n").write(to: place.appendingPathExtension("raw"), atomically: true, encoding: .utf8)
    }
}
