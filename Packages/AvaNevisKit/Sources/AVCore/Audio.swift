import Foundation

/// Raw audio as the app handles it everywhere between the microphone and the
/// encoder: signed 16-bit integers, interleaved, little-endian on disk.
public struct PCMFormat: Hashable, Codable, Sendable {
    public var sampleRate: Int
    public var channels: Int

    public init(sampleRate: Int, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    /// What every capture is stored as: 48 kHz mono. The saved `.opus` file is
    /// 48 kHz like the desktop's.
    public static let capture = PCMFormat(sampleRate: 48_000, channels: 1)

    public var bytesPerFrame: Int { channels * MemoryLayout<Int16>.size }

    public func duration(ofFrames frames: Int64) -> TimeInterval {
        Double(frames) / Double(sampleRate)
    }

    public func frames(in duration: TimeInterval) -> Int64 {
        Int64((duration * Double(sampleRate)).rounded())
    }
}

/// The microphone a capture uses, as shown on the Record screen.
public struct AudioInputDescriptor: Hashable, Codable, Sendable {
    /// The system's port name, for example "iPhone Microphone" or "AirPods Pro".
    public var name: String
    /// The system's port type, for example `MicrophoneBuiltIn`. Empty when unknown.
    public var portType: String

    public init(name: String, portType: String = "") {
        self.name = name
        self.portType = portType
    }
}

// MARK: - Encoding seam (implemented by AVEncoding, used by AVCapture)

/// Writes one compressed audio file from raw audio handed over in order.
///
/// An encoder is used from one task at a time. A partial file it leaves behind
/// after a crash is worthless by design: the raw capture pieces are the truth
/// until `finish()` has returned.
public protocol IncrementalAudioEncoder: AnyObject {
    /// Appends interleaved frames in the format the encoder was made with.
    func append(_ samples: UnsafeBufferPointer<Int16>) throws

    /// Writes the end of the file, closes it and forces it to disk. After this
    /// returns the file is complete and durable.
    func finish() throws -> EncodedAudioFile

    /// Closes and deletes the unfinished file. Safe to call more than once.
    func abandon()
}

public protocol AudioEncoderFactory: Sendable {
    /// The extension of the files this factory writes, without the dot (`opus`).
    var fileExtension: String { get }

    /// Starts a new file at `url`. Fails if a file is already there.
    func makeEncoder(at url: URL, format: PCMFormat) throws -> any IncrementalAudioEncoder

    /// How much audio can still be heard in a file it wrote that was damaged since, not counting
    /// what a reader makes up with silence. Reads all of it. `nil` when it cannot tell.
    func readableFrames(in url: URL) throws -> Int64?
}

extension AudioEncoderFactory {
    public func readableFrames(in url: URL) throws -> Int64? { nil }
}

public struct EncodedAudioFile: Hashable, Sendable {
    public var url: URL
    /// Frames of input audio the file holds, at the input sample rate.
    public var frameCount: Int64
    public var duration: TimeInterval
    public var byteCount: Int64

    public init(url: URL, frameCount: Int64, duration: TimeInterval, byteCount: Int64) {
        self.url = url
        self.frameCount = frameCount
        self.duration = duration
        self.byteCount = byteCount
    }
}

// MARK: - Decoding seam (implemented by AVEncoding, used by transcription and playback)

/// Reads a saved audio file as raw audio.
public protocol AudioFileReader: AnyObject {
    var format: PCMFormat { get }
    /// Total frames in the file at `format.sampleRate`.
    var frameCount: Int64 { get }

    func seek(toFrame frame: Int64) throws

    /// Reads up to `maxFrames` frames from the current position. Returns an
    /// empty array at the end of the file.
    func read(maxFrames: Int) throws -> [Int16]

    func close()
}

public protocol AudioFileDecoding: Sendable {
    /// Opens `.opus` (and `.wav`) files from the library.
    func openReader(for url: URL) throws -> any AudioFileReader
}
