import AVCore
import AVFAudio
import CoreMedia
import Foundation
import Speech

/// Apple's on-device speech model through `SpeechAnalyzer`.
///
/// `SFSpeechRecognizer` is never used: it can send audio to Apple. Apple's
/// documentation states that `SpeechAnalyzer` transcriber modules do not.
///
/// Each window gets its own analysis session. The analyzer could also read a whole
/// file, but it finalizes results at points it chooses itself, and a session cannot
/// be saved and reopened. One session per window ends with everything finalized
/// exactly where the queue writes its checkpoint, so pausing, resuming and retrying
/// work as for any other engine. The price is that context does not carry over from
/// one window to the next. `modelRetention` keeps the model in memory in between.
///
/// NOT PROVEN: nothing that calls the Speech framework here has run. Only the
/// mapping from attributed text to words is covered by tests.
actor AppleSpeechEngine: TranscriptionEngine {
    nonisolated let id = EngineID.appleSpeech
    nonisolated let label: String
    nonisolated let hasWordTimings = true
    /// It leaves out words, or writes wrong ones, where speech is quiet: evened out it makes about
    /// half as many mistakes there, for some more words where people only murmur.
    nonisolated let hearsEvenedSound = true

    private let assets: AppleSpeechAssets
    private let osVersion: String
    private var locale: Locale?
    private var format: AVAudioFormat?

    init(assets: AppleSpeechAssets, environment: RunEnvironment) {
        self.assets = assets
        osVersion = environment.osVersion
        label = "Apple Speech (on this \(environment.deviceName))"
    }

    static func transcriber(for locale: Locale) -> SpeechTranscriber {
        // No volatile results: a window only needs the final text.
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    }

    func descriptor() async -> EngineDescriptor {
        EngineDescriptor(
            id: id,
            name: "Apple Speech",
            summary: "Apple’s speech model, running on this device. Needs a language pack from Apple once per language.",
            languages: await assets.supportedLanguages(),
            requiredModel: nil
        )
    }

    func availability(language: String?) async -> EngineAvailability {
        guard assets.isDeviceSupported else {
            return .unsupportedDevice(reason: "This device cannot run Apple’s on-device speech model.")
        }
        guard let locale = await assets.locale(for: language) else { return .unsupportedLanguage }
        return await assets.state(of: locale) == .ready ? .ready : .needsSetup
    }

    func readySignals(language: String?) async -> AsyncStream<Void> {
        guard let locale = await assets.locale(for: language) else { return AsyncStream { $0.finish() } }
        let states = await assets.stateStream(for: locale.identifier(.bcp47))
        return AsyncStream { continuation in
            let task = Task {
                for await state in states where state == .ready { continuation.yield() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// iOS updates the model by itself and gives it no version. The system version
    /// is the nearest thing to one, so a checkpoint does not outlive a system update.
    func identity(language: String?) async -> EngineModelIdentity {
        EngineModelIdentity(model: await loadKey(language: language), revision: nil, variant: osVersion)
    }

    func loadKey(language: String?) async -> String {
        await assets.locale(for: language)?.identifier(.bcp47) ?? language ?? "unknown"
    }

    func prepare(language: String?) async throws -> EngineCompute {
        // Asked again right before the analyzer is made: without the asset nothing
        // may be started.
        guard let locale = await assets.locale(for: language), await assets.state(of: locale) == .ready else {
            throw EngineFailure.modelNotInstalled
        }
        let transcriber = Self.transcriber(for: locale)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: Self.windowFormat) else {
            throw EngineFailure.loadFailed("The speech model accepts no audio format.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: Self.options)
        do {
            try await analyzer.prepareToAnalyze(in: format)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw await failure(error, locale: locale) { .loadFailed($0) }
        }
        await analyzer.cancelAndFinishNow()
        self.locale = locale
        self.format = format
        // The framework offers no choice of compute units and does not report them.
        return EngineCompute(requested: nil, actual: nil)
    }

    func transcribe(_ window: AudioWindow) async throws -> EngineOutput {
        guard let locale, let format else { throw EngineFailure.windowFailed("The model is not loaded.") }
        let transcriber = Self.transcriber(for: locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: Self.options)
        let input = AnalyzerInput(buffer: try Self.buffer(window.samples, format: format))
        do {
            return try await withTaskCancellationHandler {
                async let results = Self.collect(transcriber)
                do {
                    let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
                    continuation.yield(input)
                    continuation.finish()
                    if let last = try await analyzer.analyzeSequence(stream) {
                        try await analyzer.finalizeAndFinish(through: last)
                    } else {
                        await analyzer.cancelAndFinishNow()
                    }
                } catch {
                    // Ends the results, which the child task is waiting for.
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
                let tokens = try await results
                try Task.checkCancellation()
                return EngineOutput(pieces: PieceAssembly.words(from: tokens))
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            if error is CancellationError { throw error }
            throw await failure(error, locale: locale) { .windowFailed($0) }
        }
    }

    func unload() async {
        guard locale != nil else { return }
        locale = nil
        format = nil
        await SpeechModels.endRetention()
    }

    // MARK: - Speech framework helpers

    private static let options = SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime)
    private static let windowFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioWindow.sampleRate), channels: 1, interleaved: false
    )

    private func failure(_ error: any Error, locale: Locale, _ make: (String) -> EngineFailure) async -> EngineFailure {
        if let code = (error as? SFSpeechError)?.code, code == .noModel || code == .assetLocaleNotAllocated {
            await assets.assetWasRefused(locale)
            return .modelNotInstalled
        }
        return make(String(describing: error))
    }

    private static func collect(_ transcriber: SpeechTranscriber) async throws -> [TimedToken] {
        var tokens: [TimedToken] = []
        for try await result in transcriber.results where result.isFinal {
            tokens += self.tokens(from: result.text, range: result.range)
        }
        return tokens
    }

    /// The samples in the format the analyzer asked for.
    static func buffer(_ samples: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let failure = EngineFailure.windowFailed("The audio could not be converted for the speech model.")
        guard let source = windowFormat,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(max(1, samples.count))),
              let channel = input.floatChannelData?[0]
        else { throw failure }
        samples.withUnsafeBufferPointer {
            if let base = $0.baseAddress { channel.update(from: base, count: $0.count) }
        }
        input.frameLength = AVAudioFrameCount(samples.count)
        if format == source { return input }

        let capacity = Double(samples.count) * format.sampleRate / source.sampleRate + 4096
        guard let converter = AVAudioConverter(from: source, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity))
        else { throw failure }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            defer { pending = nil }
            state.pointee = pending == nil ? .endOfStream : .haveData
            return pending
        }
        guard status != .error, error == nil else { throw failure }
        return output
    }

    // MARK: - Mapping

    /// Timed tokens from one result, relative to the start of the window.
    ///
    /// The transcriber puts a time range on runs of text. A run with several words
    /// is split, and its time shared out by length: an estimate inside the run's
    /// true range. A run without a time joins the one before it.
    static func tokens(from text: AttributedString, range: CMTimeRange) -> [TimedToken] {
        var tokens: [TimedToken] = []
        for run in text.runs {
            let string = String(text[run.range].characters)
            guard !string.isEmpty else { continue }
            if let time = run.audioTimeRange, time.start.isNumeric, time.end.isNumeric {
                tokens += split(string, start: time.start.seconds, end: time.end.seconds)
            } else if let last = tokens.last {
                tokens += split(string, start: last.end, end: last.end)
            } else {
                let start = range.start.isNumeric ? range.start.seconds : 0
                tokens += split(string, start: start, end: start)
            }
        }
        // Results follow one another as separate phrases.
        if let first = tokens.first, !PieceAssembly.key(first.text).isEmpty, !first.text.first!.isWhitespace {
            tokens[0].text = " " + first.text
        }
        return tokens
    }

    private static func split(_ text: String, start: TimeInterval, end: TimeInterval) -> [TimedToken] {
        var parts: [String] = []
        for character in text {
            let startsWord = character.isWhitespace && parts.last?.contains { !$0.isWhitespace } == true
            if parts.isEmpty || startsWord { parts.append("") }
            parts[parts.count - 1].append(character)
        }
        let total = Double(text.count)
        var used = 0.0
        return parts.map { part in
            let from = start + (end - start) * used / total
            used += Double(part.count)
            return TimedToken(start: from, end: start + (end - start) * used / total, text: part)
        }
    }
}
