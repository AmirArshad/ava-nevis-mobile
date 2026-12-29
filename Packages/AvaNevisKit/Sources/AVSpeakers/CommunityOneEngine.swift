import AVCore
import AVEncoding
@preconcurrency import CoreML
import FluidAudio
import Foundation

// pyannote's community-1 through FluidAudio. Only this file and NemotronEngine.swift may import
// FluidAudio in this module, and only `SpeakerRuntime` and `NemotronRuntime` may call it.

/// One of the two doors to FluidAudio in this module.
///
/// FluidAudio can download models, and its normal way to load these deletes a folder that does
/// not load and downloads it again. Read in 0.18.8 (Diarizer/Offline/Core):
///
/// - `OfflineDiarizerModels.load`, `OfflineDiarizerManager.prepareModels` and every
///   `process` or `prepare` of a manager without models end there.
/// - `OfflineDiarizerModels.init` only keeps what it is given; `initialize(models:)` only keeps
///   that. With models, `prepare(audioSource:)`, `cluster(_:)` and `embedSpans(audioSource:spans:)`
///   do not come to `ModelHub`, `URLSession` or `removeItem`.
///
/// So the models are opened here, from the folder the app has verified, and a manager is never
/// used before it has them. `ModelHub.offlineMode` is on as well: should a later version go
/// another way, it fails instead of downloading.
///
/// Never add a call to `load`, `prepareModels`, `downloadIfNeeded` or `process(_ url:)` here.
struct SpeakerRuntime: LoadedSpeakerModel {
    static let requestedCompute = "cpuAndNeuralEngine"
    static let parameters = "plda-parameters.json"
    static let segmentation = "Segmentation.mlmodelc", filterbank = "FBank.mlmodelc"
    static let embedding = "Embedding.mlmodelc", projection = "PldaRho.mlmodelc"
    static let requiredFiles = [segmentation, filterbank, embedding, projection, parameters]

    private let models: OfflineDiarizerModels

    static var isOffline: Bool { ModelHub.offlineMode }

    /// Blocks while Core ML prepares the models, which takes longer the first time.
    init(folder: URL) throws {
        if !ModelHub.offlineMode { ModelHub.offlineMode = true }
        try Self.check(Self.requiredFiles, in: folder)
        // The first step is made for the processor.
        models = OfflineDiarizerModels(
            segmentationModel: try Self.open(Self.segmentation, in: folder), fbankModel: try Self.open(Self.filterbank, in: folder, .cpuOnly),
            embeddingModel: try Self.open(Self.embedding, in: folder), pldaRhoModel: try Self.open(Self.projection, in: folder),
            pldaPsi: try Self.variances(Data(contentsOf: folder.appending(path: Self.parameters))), compilationDuration: 0
        )
    }

    static func check(_ files: [String], in folder: URL) throws {
        if let missing = files.first(where: { !FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }) {
            throw SpeakerEngineError.missingFile(missing)
        }
    }

    /// Neural engine and processor, never the graphics chip, as for transcription.
    static func open(_ name: String, in folder: URL, _ units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try MLModel(contentsOf: folder.appending(path: name), configuration: configuration)
    }

    /// 128 numbers the clustering weighs a voice with, as the pinned file has them.
    static func variances(_ data: Data) throws -> [Double] {
        struct File: Decodable {
            struct Tensor: Decodable { var data_base64: String }
            var tensors: [String: Tensor]
        }
        guard let text = try? JSONDecoder().decode(File.self, from: data).tensors["psi"]?.data_base64,
              let bytes = Data(base64Encoded: text, options: .ignoreUnknownCharacters), bytes.count == 128 * 4
        else { throw SpeakerEngineError.damagedParameters }
        let values = bytes.withUnsafeBytes { raw in
            (0..<128).map { Double(Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))) }
        }
        guard values.allSatisfy(\.isFinite) else { throw SpeakerEngineError.damagedParameters }
        return values
    }

    static func configuration(speakers: Int?) -> OfflineDiarizerConfig {
        var configuration = OfflineDiarizerConfig.default
        // Smaller batches need less memory at once.
        configuration.segmentation.batchSize = 8
        // A trial with made-up conversations: with these two, short answers go to the right
        // speaker more often, and nothing got worse.
        configuration.embedding.minActiveRatio = 0.05
        configuration.zeroVoteReembed.enabled = true
        configuration.clustering.numSpeakers = speakers
        return configuration
    }

    func turns(
        in audio: SpeechSamples, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        let configuration = Self.configuration(speakers: speakers)
        let steps = max(1, (audio.sampleCount + configuration.samplesPerStep - 1) / configuration.samplesPerStep)
        // Every window is read twice, once for each of the two models that run side by side.
        // Grouping the voices afterwards is short.
        let phrases = PhraseVoices.usable(phrases, duration: Double(audio.sampleCount) / Double(SpeechAudioReader.sampleRate))
        let said = phrases.reduce(0) { $0 + $1.upperBound - $1.lowerBound } * Double(SpeechAudioReader.sampleRate)
        audio.expect(2 * steps * configuration.samplesPerWindow + Int(said)) { progress($0 * 0.95) }
        let manager = OfflineDiarizerManager(config: configuration)
        manager.initialize(models: models)
        do {
            let prepared = try await manager.prepare(audioSource: audio)
            try Task.checkCancellation()
            // What a voice sounds like is in `prepared`, the segments and `sounds`. It ends here:
            // only times and numbers go on.
            var voices: [String: Int] = [:]
            let turns = try manager.cluster(prepared).segments.map { segment in
                let voice = voices[segment.speakerId] ?? voices.count
                voices[segment.speakerId] = voice
                return SpeakerTurn(start: Double(segment.startTimeSeconds), end: Double(segment.endTimeSeconds), voice: voice)
            }
            guard voices.count > 1, !phrases.isEmpty else { return turns }
            let sounds = try await manager.embedSpans(audioSource: audio, spans: phrases)
            try Task.checkCancellation()
            return PhraseVoices.corrected(turns, phrases: phrases, sounds: sounds)
        } catch OfflineDiarizationError.noSpeechDetected {
            return []
        } catch is OfflineDiarizationError {
            // Its own texts are for developers.
            throw SpeakerEngineError.failed("The speaker models could not finish.")
        }
    }
}

extension DownloadedEngine {
    static let communityOne = ModelID(rawValue: "speaker-diarization-coreml")

    static func communityOne(
        setup: any ModelSetupService, decoder: any AudioFileDecoding,
        open: @escaping @Sendable ([URL]) throws -> any LoadedSpeakerModel = { try SpeakerRuntime(folder: $0[0]) }
    ) -> DownloadedEngine {
        DownloadedEngine(
            model: SpeakerEngineName.model, requestedCompute: SpeakerRuntime.requestedCompute, downloads: [communityOne],
            setup: setup, decoder: decoder, open: open
        )
    }
}

/// A saved recording as FluidAudio reads it: in pieces, from two places at once, at 16 kHz.
///
/// The few seconds around both places are kept, not the whole recording. FluidAudio does not
/// look for a cancellation at every step; reading fails after one, which stops it.
final class SpeechSamples: AudioSampleSource, @unchecked Sendable {
    static let block = 10 * SpeechAudioReader.sampleRate
    static let kept = 8

    let sampleCount: Int
    private let lock = NSLock()
    private let reader: SpeechAudioReader
    private var blocks: [(index: Int, samples: [Float])] = []
    private var expected = 0
    private var copied = 0
    private var report: @Sendable (Double) -> Void = { _ in }

    init(_ source: any AudioFileReader) throws {
        reader = try SpeechAudioReader(source)
        sampleCount = Int(reader.frameCount)
    }

    func close() { lock.withLock { reader.close() } }

    /// Reports the share of `count` samples that were read.
    func expect(_ count: Int, _ report: @escaping @Sendable (Double) -> Void) {
        lock.withLock { (expected, copied, self.report) = (count, 0, report) }
    }

    /// What is past the end is silence.
    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        try Task.checkCancellation()
        let (share, report) = try lock.withLock {
            var done = 0
            while done < count {
                let position = offset + done
                guard position >= 0, position < sampleCount else {
                    (destination + done).update(repeating: 0, count: count - done)
                    break
                }
                let samples = try block(position / Self.block)
                let start = position % Self.block
                let length = min(count - done, samples.count - start)
                samples.withUnsafeBufferPointer { (destination + done).update(from: $0.baseAddress! + start, count: length) }
                done += length
            }
            copied += count
            return (min(1, Double(copied) / Double(max(expected, 1))), self.report)
        }
        report(share)
    }

    private func block(_ index: Int) throws -> [Float] {
        if let found = blocks.firstIndex(where: { $0.index == index }) {
            blocks.append(blocks.remove(at: found))
            return blocks[blocks.count - 1].samples
        }
        let start = Int64(index * Self.block)
        if reader.position != start { try reader.seek(toFrame: start) }
        let samples = try reader.read(maxFrames: min(Self.block, sampleCount - Int(start)))
        guard !samples.isEmpty else { throw SpeakerEngineError.failed("The audio could not be read.") }
        if blocks.count >= Self.kept { blocks.removeFirst() }
        blocks.append((index, samples))
        return samples
    }
}
