@preconcurrency import AVFoundation
import AVCore

/// The sound of a file from its beginning to its end, as 48 kHz mono.
///
/// Used by one call at a time. A call can block for as long as the storage does.
protocol SoundSource: AnyObject, Sendable {
    /// About a second of sound, or `nil` after the last. Throws when the file cannot be read
    /// to its end.
    func next() throws -> [Int16]?
    func close()
}

/// A file that was opened and not decoded.
struct OpenedSound: Sendable {
    var kind: ImportSourceKind
    var trackCount: Int
    /// See `ImportCandidate.duration`.
    var duration: TimeInterval?
    /// A file that gives clearly less than this was cut short.
    var expected: TimeInterval?
    /// More sound than this cannot be in a file of its size. A time stamp that asks for days
    /// of silence ends here.
    var longest: TimeInterval
    /// Starts to read, each time from the beginning.
    var start: @Sendable () throws -> any SoundSource

    static let pieceFrames = PCMFormat.capture.sampleRate

    init(
        kind: ImportSourceKind, trackCount: Int = 1, claimed: TimeInterval?, expected: TimeInterval?, longest: TimeInterval,
        start: @escaping @Sendable () throws -> any SoundSource
    ) {
        self.kind = kind
        self.trackCount = trackCount
        duration = claimed.flatMap { $0 > 0 && $0 <= longest ? $0 : nil }
        self.expected = expected
        self.longest = longest
        self.start = start
    }

    static func open(_ url: URL, decoder: any AudioFileDecoding) async throws -> OpenedSound {
        let bytes = try FileBytes(url)
        guard let file = try RecognizedFile(bytes) else { throw ImportError.unsupported }
        guard !file.isCutShort else { throw ImportError.damaged }
        // The ten seconds are for very short files, which are mostly header.
        let longest = Double(bytes.size) / file.leastBytesPerSecond + 10
        switch file.reader {
        case .ownDecoder:
            let start: @Sendable () throws -> DecoderSource = { try DecoderSource(decoder.openReader(for: url)) }
            let source = try start()
            defer { source.close() }
            return OpenedSound(kind: .audio, claimed: source.duration, expected: source.duration, longest: longest, start: start)
        case .system(let mimeType):
            return try await open(url, mimeType: mimeType, file.length, longest: longest)
        }
    }

    private static func open(_ url: URL, mimeType: String, _ length: RecognizedFile.Length, longest: TimeInterval) async throws -> OpenedSound {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetOverrideMIMETypeKey: mimeType,
            // The header documents another default than the one that was found.
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
        ])
        // Not `AVURLAssetPreferPreciseDurationAndTimingKey: false`, although that is the documented
        // default: with it iOS 27.3 (simulator) opened no WAV, AIFF or CAF file (-17770).
        let (tracks, isProtected) = try await asset.load(.tracks, .hasProtectedContent)
        guard !isProtected else { throw ImportError.protected }
        let audio = tracks.filter { $0.mediaType == .audio }
        var kind = ImportSourceKind.audio
        // The pictures of the chapters of an audio book are a video track that is switched off.
        for track in tracks where track.mediaType == .video && kind == .audio {
            if try await track.load(.isEnabled) { kind = .video }
        }
        guard !audio.isEmpty else { throw kind == .video ? ImportError.noSound : .unsupported }

        let chosen = tracksToRead(audio)
        var end: TimeInterval = 0
        for track in chosen {
            let (isSelfContained, isDecodable, formats, range) = try await track.load(.isSelfContained, .isDecodable, .formatDescriptions, .timeRange)
            // Not covered by the restrictions above: with all of them the system still read
            // the sound of a QuickTime file out of another file on this device.
            guard isSelfContained else { throw ImportError.refersElsewhere }
            for format in formats {
                guard let rate = format.audioStreamBasicDescription?.mSampleRate, rate >= Double(ImportLimits.sampleRates.lowerBound),
                      rate <= Double(ImportLimits.sampleRates.upperBound)
                else { throw ImportError.sampleRate }
            }
            guard isDecodable else { throw ImportError.unsupported }
            if range.end.isNumeric { end = max(end, range.end.seconds) }
        }
        let start: @Sendable () throws -> any SoundSource = { try AssetSource(asset, chosen) }
        func opened(_ claimed: TimeInterval?, _ expected: TimeInterval?) -> OpenedSound {
            OpenedSound(kind: kind, trackCount: audio.count, claimed: claimed, expected: expected, longest: longest, start: start)
        }
        return switch length {
        // The system fails by itself on such a file that was cut short. Its length is only shown:
        // edits and gaps can make it longer than the sound that a whole file gives.
        case .bySystem: opened(end, nil)
        // A length that the size cannot hold is only wrong.
        case .bySystemExactly: opened(end, end <= longest ? end : nil)
        case .stated(let seconds): opened(seconds, seconds)
        case .unknown: opened(nil, nil)
        }
    }

    /// The one place that chooses. Several tracks are often other languages or a commentary, so
    /// they are not mixed: the first is taken, and the screen says that there are more. For
    /// more than one, `AssetSource` would have to add up what its tracks give.
    private static func tracksToRead(_ audio: [AVAssetTrack]) -> [AVAssetTrack] { Array(audio.prefix(1)) }
}

/// Reads through the system.
private final class AssetSource: SoundSource, @unchecked Sendable {
    private let reader: AVAssetReader
    private let tracks: [TrackSound]

    init(_ asset: AVAsset, _ chosen: [AVAssetTrack]) throws {
        reader = try AVAssetReader(asset: asset)
        tracks = chosen.map(TrackSound.init)
        for track in tracks {
            guard reader.canAdd(track.output) else { throw ImportError.unsupported }
            reader.add(track.output)
        }
        guard reader.startReading() else { throw reader.error ?? ImportError.damaged }
    }

    func next() throws -> [Int16]? {
        let piece = tracks[0].next()
        switch reader.status {
        case .reading, .completed: return piece
        case .cancelled: throw CancellationError()
        // It may have delivered most of the file before.
        default: throw reader.error ?? ImportError.damaged
        }
    }

    func close() { reader.cancelReading() }
}

/// One audio track as mono, with silence where its time stamps leave a gap, so that a position
/// in it is the position in the file. In rare files the system closes a gap and says nothing:
/// a compressed sample that lasts for seconds, an edit longer than the sound. What follows is
/// early then.
private final class TrackSound {
    let output: AVAssetReaderTrackOutput
    /// Frames handed out or waiting in `silence` and `held`.
    private var position: Int64 = 0
    private var silence = 0
    private var held: [Int16] = []
    private var format: CMFormatDescription?
    private var weights: [Float] = []

    /// Less is the rounding of time stamps.
    private static let smallestGap: Int64 = 2_400

    init(_ track: AVAssetTrack) {
        // The channels stay as they are: see `Downmix`.
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: PCMFormat.capture.sampleRate,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
    }

    /// `nil` at the end, and when the reader has failed.
    func next() -> [Int16]? {
        var piece: [Int16] = []
        piece.reserveCapacity(OpenedSound.pieceFrames + 8_192)
        while piece.count < OpenedSound.pieceFrames {
            if silence > 0 {
                let count = min(silence, OpenedSound.pieceFrames - piece.count)
                piece.append(contentsOf: repeatElement(0, count: count))
                silence -= count
            } else if !held.isEmpty {
                piece += held
                held = []
            } else if !autoreleasepool(invoking: readBuffer) {
                break
            }
        }
        return piece.isEmpty ? nil : piece
    }

    private func readBuffer() -> Bool {
        guard let buffer = output.copyNextSampleBuffer() else { return false }
        // The system fills late starts and gaps itself, as far as was found. What it leaves out
        // is filled here. The importer ends the silence that a wrong time stamp asks for.
        let start = buffer.presentationTimeStamp
        if start.isNumeric {
            let frame = Int64(min(max(0, start.seconds), ImportLimits.maxDuration + 1) * Double(PCMFormat.capture.sampleRate))
            if frame - position > Self.smallestGap {
                silence = Int(frame - position)
                position = frame
            }
        }
        if format != buffer.formatDescription, let new = buffer.formatDescription {
            format = new
            let channels = Int(new.audioStreamBasicDescription?.mChannelsPerFrame ?? 1)
            weights = Downmix.weights(channels: channels, layout: CMAudioFormatDescriptionGetChannelLayout(new, sizeOut: nil))
        }
        guard !weights.isEmpty else { return true }
        try? buffer.withAudioBufferList { list, _ in
            for part in list { Downmix.mix(UnsafeBufferPointer<Float>(part), weights: weights, into: &held) }
        }
        position += Int64(held.count)
        return true
    }
}

/// Reads through the app's own decoder, for Ogg Opus.
private final class DecoderSource: SoundSource, @unchecked Sendable {
    private let reader: any AudioFileReader
    var duration: TimeInterval { reader.format.duration(ofFrames: reader.frameCount) }

    init(_ reader: any AudioFileReader) throws {
        self.reader = reader
        guard reader.format.sampleRate == PCMFormat.capture.sampleRate else { throw ImportError.unsupported }
    }

    func next() throws -> [Int16]? {
        let samples = try reader.read(maxFrames: OpenedSound.pieceFrames)
        let channels = reader.format.channels
        guard channels > 1 else { return samples.isEmpty ? nil : samples }
        let mono = stride(from: 0, to: samples.count - channels + 1, by: channels).map { frame in
            Int16(samples[frame..<frame + channels].reduce(0) { $0 + Int($1) } / channels)
        }
        return mono.isEmpty ? nil : mono
    }

    func close() { reader.close() }
}
