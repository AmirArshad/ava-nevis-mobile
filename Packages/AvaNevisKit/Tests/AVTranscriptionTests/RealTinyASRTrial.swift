import AVCore
import AVEncoding
import AVLibrary
import AVModels
import AVSpeakers
import AVWork
import Darwin
import Foundation
import Testing
import TinyASRKit
@testable import AVTranscription

/// The real Persian model, from its download to the names of the speakers, only on request:
///
///     AVANEVIS_TINYASR_AUDIO=<folder> scripts/test.sh host RealTinyASRTrial
///
/// The folder holds `<name>.wav` with Persian speech; `none-<name>.wav` has none, and
/// `two-<name>.wav` two speakers. Never use a private recording. The first run downloads the
/// pinned models through the app's own store into `<folder>/app`. The texts and the figures
/// are written beside the sound: `.windows.txt` as the app makes it, `.whole.txt` in one go.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_TINYASR_AUDIO"] != nil))
struct RealTinyASRTrial {
    static let folder = URL(filePath: ProcessInfo.processInfo.environment["AVANEVIS_TINYASR_AUDIO"] ?? "/")
    static let persian = ModelID(rawValue: "tinyasr-fa")
    static var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".wav") }.map { String($0.dropLast(4)) }.sorted()
    }

    private static func store() async throws -> PinnedModelStore {
        let app = folder.appending(path: "app")
        let models = PinnedModelStore(directories: AppDirectories(root: app, exports: app), catalogue: try ModelCatalogue.bundled())
        for model in [persian, ModelCatalogue.speakers] where await models.state(of: model) != .ready {
            try await models.install(model)
            try await eventually("\(model) is there") { await models.state(of: model) == .ready }
        }
        return models
    }

    @Test(arguments: names) func fromTheSoundToTheSpeakers(_ name: String) async throws {
        let models = try await Self.store()
        let root = Self.folder.appending(path: "library-\(name)")
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directories = AppDirectories(root: root, exports: root.appending(path: "exports"))
        let library = FileRecordingLibrary(directories: directories)
        let copy = root.appending(path: "import.wav")
        try FileManager.default.copyItem(at: Self.folder.appending(path: "\(name).wav"), to: copy)
        let decoder = AudioFileDecoder(), gate = HeavyWorkGate()
        let audio = try decoder.openReader(for: copy)
        let duration = audio.format.duration(ofFrames: audio.frameCount)
        audio.close()
        let id = try await library.commit(FinishedImport(
            id: ImportID(rawValue: name), audioFile: copy, importedAt: Date(), duration: duration, kind: .audio, title: name, audioOnly: false,
            transcription: nil
        )).id

        let queue = TranscriptionQueue(
            library: library, decoder: decoder, modelSetup: models, speechAssets: AppleSpeechAssets(), gate: gate, directories: directories
        )
        let desk = await Desk.started(gate, queue)
        defer { withExtendedLifetime(desk) {} }
        let before = Self.footprint
        let began = ContinuousClock.now
        try await queue.enqueue(id, request: TranscriptionRequest(engine: .tinyASR, language: "fa-IR"))
        var peak = before
        while await queue.jobState(for: id) != .completed {
            if case .failed(let code, let message)? = await queue.jobState(for: id) {
                Issue.record("\(code): \(message ?? "")")
                return
            }
            peak = max(peak, Self.footprint)
            try await Task.sleep(for: .milliseconds(5))
        }
        let time = (ContinuousClock.now - began) / .seconds(1)
        try await eventually("the model has left") { await gate.holder == nil }
        let after = Self.footprint

        let transcript = try #require(await library.transcript(for: id))
        let words = transcript.segments.flatMap { $0.words ?? [] }
        let text = transcript.segments.map(\.text).joined(separator: "\n")
        try Data(text.utf8).write(to: Self.folder.appending(path: "\(name).windows.txt"))
        let run = transcript.engineRun
        #expect(run.engine == .tinyASR && run.model == "tinyasr-fa" && run.modelRevision == "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239")
        #expect(run.actualCompute == "cpuOnly")
        #expect(words.isEmpty == name.hasPrefix("none-"))
        #expect(words.allSatisfy { $0.start >= 0 && $0.end >= $0.start && $0.end <= duration + 0.01 })
        #expect(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })
        #expect(transcript.segments.map(\.text).joined(separator: " ") == words.map(\.text).joined(separator: " "))
        if let word = words.first(where: { $0.text.contains("\u{200C}") }) { #expect(try await library.search(word.text).hits.map(\.recordingID) == [id]) }

        // In one go, to see what the windows change.
        let files = try #require(await models.verifiedLocation(of: Self.persian))
        let model = try await TinyASR.load(model: files.appending(path: "fa.tzf"), voiceActivity: files.appending(path: "silero_vad.onnx"))
        let source = try AudioWindowSource(url: try await library.audioURL(for: id), decoding: decoder)
        var samples: [Float] = []
        while samples.count < Int(await source.sampleCount), let window = try await source.window(from: Int64(samples.count)) {
            let start = Int((window.audio.offset * 16_000).rounded())
            samples += window.audio.samples.dropFirst(samples.count - start).prefix(Int(window.end) - samples.count)
        }
        let whole = try await model.words(in: samples, language: "fa")
        try Data(whole.map(\.text).joined(separator: " ").utf8).write(to: Self.folder.appending(path: "\(name).whole.txt"))

        // Stopping in the middle.
        let call = Task { try await model.words(in: samples, language: "fa") }
        try await Task.sleep(for: .milliseconds(200))
        let cancelled = ContinuousClock.now
        call.cancel()
        _ = await call.result
        let stopped = (ContinuousClock.now - cancelled) / .seconds(1)
        #expect(stopped < 2)

        var speakers = "-"
        if name.hasPrefix("two-") {
            // The transcription is over: another order on a gate of its own.
            let gate = HeavyWorkGate()
            let order = WorkQueue(gate: gate, directories: directories) { _ in .withTranscript }
            let service = DeviceSpeakers(
                library: library, gate: gate, models: models, decoder: decoder, device: SummaryDevice(model: "Mac", name: "Mac", osVersion: "", appVersion: "")
            )
            await order.connect(service, for: .speakers)
            await service.follow(order)
            await order.setAppActive(true)
            await order.start()
            await service.setModel(ModelCatalogue.speakers)
            await service.start(id, SpeakerRequest(speakers: nil))
            for await update in await service.jobUpdates() {
                if update.state == .completed { break }
                if case .failed(let reason) = update.state {
                    Issue.record("speakers: \(reason)")
                    break
                }
            }
            let named = try #require(await library.transcript(for: id))
            #expect(named.segments.flatMap { $0.words ?? [] }.map(\.text) == words.map(\.text))
            #expect(Set(named.segments.compactMap(\.speaker)).count == 2)
            speakers = String(Set(named.segments.compactMap(\.speaker)).count)
            try Data(named.segments.map { "\(Int($0.start)) \($0.speaker ?? "-"): \($0.text)" }.joined(separator: "\n").utf8)
                .write(to: Self.folder.appending(path: "\(name).speakers.txt"))
        }
        let line = String(
            format: "%@: %.1f s of sound in %.2f s, %d words, %d in one go, %d lines, memory +%.0f MB while it worked and +%.0f MB after, stopped after %.2f s, speakers %@",
            name, duration, time, words.count, whole.count, transcript.segments.count, Double(peak - before) / 1e6, Double(after - before) / 1e6, stopped, speakers
        )
        print(line)
        try Data((line + "\n").utf8).write(to: Self.folder.appending(path: "\(name).result.txt"))
    }

    /// What the system counts against the process, in bytes.
    private static var footprint: Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }
}
