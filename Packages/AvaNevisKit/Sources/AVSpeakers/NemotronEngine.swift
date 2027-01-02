import AVCore
import AVEncoding
@preconcurrency import CoreML
import FluidAudio
import Foundation

/// NVIDIA's Nemotron 3 Diarization through FluidAudio, and two of community-1's models for the
/// second look at each phrase.
///
/// The rules of `SpeakerRuntime` hold here too. Read in 0.18.8 (Diarizer/Nemotron3):
/// `Nemotron3Models.loadFromHuggingFace` downloads, and deletes a folder without its own marker.
/// `Nemotron3Models.init` and `Nemotron3Diarizer` only use what they are given. Never add a call
/// to `loadFromHuggingFace` here.
final class NemotronRuntime: LoadedSpeakerModel {
    private static let silence = "learnable_sil_emb.bin", projection = "pre_encode_proj_t.bin"
    private static let network = "split/Nemotron3Diarizer_s32_split_w8a8.mlmodelc"
    static let requiredFiles = [silence, projection, network]

    /// Nemotron is good at short turns, and a phrase often has one of somebody else in it. Chosen
    /// from 1 to 3 seconds, on four public meetings (AMI) and three made-up conversations, for the
    /// fewest wrong labels without losing right ones.
    static let brief: TimeInterval = 1.5

    /// Who speaks when, as Nemotron hears it.
    typealias Hearing = @Sendable (SpeechSamples) async throws -> [SpeakerTurn]
    /// What each phrase sounds like to community-1.
    typealias SecondLook = @Sendable (SpeechSamples, [Range<TimeInterval>]) async throws -> [[Float]]

    /// Holds Nemotron. `nil` once it has heard the recording, so that it has left memory before
    /// community-1 comes in: there is one search for each load.
    nonisolated(unsafe) private var hearing: Hearing?
    /// Opens community-1. Blocks while Core ML prepares it.
    private let openSecondLook: @Sendable () throws -> SecondLook

    init(hearing: @escaping Hearing, openSecondLook: @escaping @Sendable () throws -> SecondLook) {
        self.hearing = hearing
        self.openSecondLook = openSecondLook
    }

    /// Blocks while Core ML prepares Nemotron: the first time that took over 20 seconds on a Mac.
    /// Community-1 is only looked for here, and opened when there is something to look at again.
    /// - Parameter voices: the folder of community-1.
    convenience init(folder: URL, voices: URL) throws {
        if !ModelHub.offlineMode { ModelHub.offlineMode = true }
        try SpeakerRuntime.check(Self.requiredFiles, in: folder)
        try SpeakerRuntime.check([SpeakerRuntime.filterbank, SpeakerRuntime.embedding], in: voices)
        guard let config = Nemotron3Config.preset(named: "fast32-split-w8a8"), "\(config.hubSubdirectory)/\(config.modelFileName)" == Self.network
        else { throw SpeakerEngineError.failed("The speaker models do not fit this version of the app.") }
        func numbers(_ name: String, _ count: Int) throws -> [Float] {
            try Self.numbers(Data(contentsOf: folder.appending(path: name)), count)
        }
        let silence = try numbers(Self.silence, config.preEncoderDims)
        let projection = try numbers(Self.projection, config.preEncoderDims * config.subsamplingFactor * config.melFeatures)
        // They write into buffers of their own, so only one search at a time may use them. Each
        // search loads its own.
        nonisolated(unsafe) let models = try Nemotron3Models(
            config: config, model: SpeakerRuntime.open(Self.network, in: folder), silenceEmbedding: silence, preEncodeProjection: projection
        )
        self.init(
            hearing: { try await Self.turns(in: $0, config: config, models: models) },
            openSecondLook: { try Self.secondLook(in: voices) }
        )
    }

    private static func secondLook(in folder: URL) throws -> SecondLook {
        // `embedSpans` uses the filterbank and the embedding. The other places have to be filled.
        let embedding = try SpeakerRuntime.open(SpeakerRuntime.embedding, in: folder)
        let models = OfflineDiarizerModels(
            segmentationModel: embedding, fbankModel: try SpeakerRuntime.open(SpeakerRuntime.filterbank, in: folder, .cpuOnly),
            embeddingModel: embedding, pldaRhoModel: embedding, pldaPsi: [Double](repeating: 1, count: 128), compilationDuration: 0
        )
        return { audio, phrases in
            let manager = OfflineDiarizerManager(config: SpeakerRuntime.configuration(speakers: nil))
            manager.initialize(models: models)
            return try await manager.embedSpans(audioSource: audio, spans: phrases)
        }
    }

    static func numbers(_ data: Data, _ count: Int) throws -> [Float] {
        guard data.count == count * MemoryLayout<Float>.size else { throw SpeakerEngineError.damagedParameters }
        let values = data.withUnsafeBytes { raw in (0..<count).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
        guard values.allSatisfy(\.isFinite) else { throw SpeakerEngineError.damagedParameters }
        return values
    }

    func turns(
        in audio: SpeechSamples, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        let phrases = PhraseVoices.usable(phrases, duration: Double(audio.sampleCount) / Double(SpeechAudioReader.sampleRate))
        let said = phrases.reduce(0) { $0 + $1.upperBound - $1.lowerBound } * Double(SpeechAudioReader.sampleRate)
        audio.expect(audio.sampleCount + Int(said)) { progress($0 * 0.95) }
        do {
            guard let heard = try await hearing?(audio) else { throw SpeakerEngineError.stopped }
            // One model at a time.
            hearing = nil
            let turns = Self.most(speakers, of: heard)
            guard Set(turns.map(\.voice)).count > 1, !phrases.isEmpty else { return turns }
            try Task.checkCancellation()
            // Nobody is asked again, also not after a memory warning: with Nemotron gone this takes less
            // memory than it did, and giving up the turn would lose all of it. With a warning each time
            // the search would never end.
            let look = try await DownloadedEngine.offSharedThreads(openSecondLook)
            try Task.checkCancellation()
            let sounds = try await look(audio, phrases)
            try Task.checkCancellation()
            return PhraseVoices.corrected(turns, phrases: phrases, sounds: sounds, keepingTurnsUnder: Self.brief)
        } catch let error where error is Nemotron3Error || error is OfflineDiarizationError {
            // Their own texts are for developers.
            throw SpeakerEngineError.stopped
        }
    }

    private static func turns(in audio: SpeechSamples, config: Nemotron3Config, models: Nemotron3Models) async throws -> [SpeakerTurn] {
        let diarizer = Nemotron3Diarizer(config: config, models: models)
        var chances: [Float] = [], frames = 0
        // A row for every hundredth of a second and one more: 35 MB for three hours. An array that grows
        // step by step takes up to twice that, and three times while it moves.
        chances.reserveCapacity((audio.sampleCount / (SpeechAudioReader.sampleRate / 100) + 1) * config.numSpeakers)
        func keep(_ results: [Nemotron3ChunkResult]) {
            for result in results {
                chances.append(contentsOf: result.probabilities)
                frames += result.frameCount
            }
        }
        for offset in stride(from: 0, to: audio.sampleCount, by: SpeechSamples.block) {
            let count = min(SpeechSamples.block, audio.sampleCount - offset)
            let piece = try [Float](unsafeUninitializedCapacity: count) { buffer, filled in
                try audio.copySamples(into: buffer.baseAddress!, offset: offset, count: count)
                filled = count
            }
            diarizer.appendAudio(piece)
            keep(try diarizer.processBufferedAudio())
            await Task.yield()
        }
        try Task.checkCancellation()
        keep(try diarizer.finishStream())
        let turns = Nemotron3Diarizer.segments(probabilities: chances, frameCount: frames).map {
            SpeakerTurn(start: Double($0.startSeconds), end: Double($0.endSeconds), voice: $0.speakerIndex)
        }
        return within(Double(audio.sampleCount) / Double(SpeechAudioReader.sampleRate), turns)
    }

    /// Its last frame can reach a hundredth of a second past the recording.
    static func within(_ duration: TimeInterval, _ turns: [SpeakerTurn]) -> [SpeakerTurn] {
        turns.filter { $0.start < duration }.map { SpeakerTurn(start: $0.start, end: min($0.end, duration), voice: $0.voice) }
    }

    /// The model cannot be told how many there are. When it hears more, those who speak least
    /// lose their turns, and the second look gives their phrases to the others.
    static func most(_ speakers: Int?, of turns: [SpeakerTurn]) -> [SpeakerTurn] {
        guard let speakers else { return turns }
        let times = turns.reduce(into: [Int: TimeInterval]()) { $0[$1.voice, default: 0] += $1.end - $1.start }
        let kept = Set(times.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(speakers).map(\.key))
        return turns.filter { kept.contains($0.voice) }
    }
}

extension DownloadedEngine {
    static let nemotron = ModelID(rawValue: "nemotron-3-diarization-coreml")

    static func nemotron(
        setup: any ModelSetupService, decoder: any AudioFileDecoding,
        open: @escaping @Sendable ([URL]) throws -> any LoadedSpeakerModel = { try NemotronRuntime(folder: $0[0], voices: $0[1]) }
    ) -> DownloadedEngine {
        DownloadedEngine(
            model: SpeakerEngineName.nemotron, requestedCompute: SpeakerRuntime.requestedCompute, downloads: [nemotron, communityOne],
            setup: setup, decoder: decoder, open: open
        )
    }
}
