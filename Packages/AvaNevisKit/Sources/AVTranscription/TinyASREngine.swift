import AVCore
import Foundation
import TinyASRKit

/// A TinyASR model in memory. Tests put their own in its place.
protocol LoadedTinyASR: Sendable {
    /// The model's own codes.
    var languages: [String] { get }
    func words(in samples: [Float], language: String) async throws -> [TinyASRWord]
}

extension TinyASR: LoadedTinyASR {}

/// Speech to text with TinyASR, for languages the other engines do not have. It has one small
/// model for each language or a few, so every answer here is about a language, and without one
/// there is none: the model would write whatever it is told to hear.
///
/// The library has no network code and works only on the processor.
actor TinyASREngine: TranscriptionEngine {
    static let compute = "cpuOnly"

    nonisolated let id = EngineID.tinyASR
    nonisolated let label = "TinyASR"
    nonisolated let hasWordTimings = true
    /// It writes nothing for quiet speech that stands in one piece with loud speech.
    nonisolated let hearsEvenedSound = true

    private let setup: any ModelSetupService
    private let offered: [TinyASRLanguage]
    private let open: @Sendable (_ model: URL, _ voiceActivity: URL) async throws -> any LoadedTinyASR
    /// The model, the code of the language it is to hear, and the hold on its files.
    private var loaded: (model: any LoadedTinyASR, code: String, files: ModelReservation)?

    init(
        setup: any ModelSetupService, offered: [TinyASRLanguage] = TinyASRLanguage.offered,
        open: @escaping @Sendable (URL, URL) async throws -> any LoadedTinyASR = { try await TinyASR.load(model: $0, voiceActivity: $1) }
    ) {
        self.setup = setup
        self.offered = offered
        self.open = open
    }

    private func entry(_ language: String?) -> TinyASRLanguage? { TinyASRLanguage.entry(for: language, in: offered) }

    func descriptor() -> EngineDescriptor {
        EngineDescriptor(
            id: id,
            name: label,
            summary: "Runs on this device after one small download per language. Needs the language to be chosen.",
            languages: offered.map(\.language),
            requiredModel: nil
        )
    }

    /// `async`, or a caller outside the actor would get the protocol's own answer.
    func requiredModel(language: String?) async -> ModelID? { entry(language)?.model }

    func availability(language: String?) async -> EngineAvailability {
        guard let model = entry(language)?.model else { return .unsupportedLanguage }
        guard await setup.state(of: model).isUsable, await setup.installedLocation(of: model) != nil else { return .needsSetup }
        return .ready
    }

    func readySignals(language: String?) async -> AsyncStream<Void> {
        guard let model = entry(language)?.model else { return AsyncStream { $0.finish() } }
        let states = await setup.stateStream(of: model)
        return AsyncStream { continuation in
            let task = Task {
                for await state in states where state == .ready { continuation.yield() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func identity(language: String?) async -> EngineModelIdentity {
        guard let entry = entry(language) else { return EngineModelIdentity(model: "unknown") }
        let pinned = await setup.models().first { $0.id == entry.model }
        return EngineModelIdentity(model: entry.model.rawValue, revision: pinned?.revision, variant: "\(entry.code), beam \(TinyASR.beam)")
    }

    /// With the language: `transcribe` is not told it, also when two share one model.
    func loadKey(language: String?) -> String { entry(language).map { "\($0.model)|\($0.code)" } ?? "" }

    /// The files are reserved until `unload`, as Parakeet's are.
    func prepare(language: String?) async throws -> EngineCompute { try await prepare(language: language) { true } }

    func prepare(language: String?, mayLoad: @escaping @Sendable () async -> Bool) async throws -> EngineCompute {
        await unload()
        guard let entry = entry(language) else { throw EngineFailure.loadFailed("There is no model for the language \(language ?? "unknown")") }
        guard let files = await setup.reserve(entry.model) else {
            try Task.checkCancellation()
            throw EngineFailure.modelNotInstalled
        }
        do { loaded = (try await load(entry, from: files.folder, mayLoad), entry.code, files) } catch {
            await setup.release(files)
            throw error
        }
        await setup.finishedLoading(files)
        return EngineCompute(requested: Self.compute, actual: Self.compute)
    }

    private func load(_ entry: TinyASRLanguage, from folder: URL, _ mayLoad: @Sendable () async -> Bool) async throws -> any LoadedTinyASR {
        // By name: the store has checked only the files it pinned.
        let files = [entry.modelFile, TinyASRLanguage.voiceFile].map(folder.appendingPathComponent)
        if let missing = files.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            throw EngineFailure.loadFailed("Missing model file: \(missing.lastPathComponent)")
        }
        guard await mayLoad() else { throw NotNow() }
        try Task.checkCancellation()
        let model: any LoadedTinyASR
        do { model = try await open(files[0], files[1]) } catch let error as CancellationError {
            throw error
        } catch {
            throw EngineFailure.loadFailed(String(describing: error))
        }
        guard model.languages.contains(entry.code) else { throw EngineFailure.loadFailed("The model does not have the language \(entry.code)") }
        return model
    }

    func transcribe(_ window: AudioWindow) async throws -> EngineOutput {
        guard let loaded else { throw EngineFailure.windowFailed("The model is not loaded.") }
        return EngineOutput(pieces: Self.pieces(from: try await loaded.model.words(in: window.samples, language: loaded.code), endsRecording: window.endsRecording))
    }

    /// The words as they are, half-spaces and punctuation with them. A line break is no word.
    static func pieces(from words: [TinyASRWord], endsRecording: Bool) -> [TimedPiece] {
        var pieces = words.map {
            TimedPiece(start: $0.start, end: $0.end, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), spaceBefore: !$0.isJoined)
        }.filter { !$0.text.isEmpty }
        // The library marks a sentence that the end of the sound cut off. At the edge of a
        // window the sentence goes on in the next one.
        if !endsRecording, let last = pieces.popLast() {
            var text = last.text
            if text.hasSuffix("...") { text.removeLast(3) }
            if !text.isEmpty { pieces.append(TimedPiece(start: last.start, end: last.end, text: text, spaceBefore: last.spaceBefore)) }
        }
        return pieces
    }

    func unload() async {
        guard let loaded else { return }
        self.loaded = nil
        await setup.release(loaded.files)
    }
}
