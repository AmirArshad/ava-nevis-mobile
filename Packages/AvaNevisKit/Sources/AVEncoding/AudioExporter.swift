import AVCore
import AudioToolbox
import Foundation

/// Converts a library recording into a file other apps open.
public struct AudioExporter: Sendable {
    public enum Format: String, CaseIterable, Codable, Sendable {
        /// AAC, small, plays everywhere.
        case m4a
        /// 16-bit PCM, exact and large (about 350 MB an hour in mono).
        case wav

        public var fileExtension: String { rawValue }
    }

    /// One second at 48 kHz. Not taken from the file, whose sample rate may be
    /// anything.
    private static let framesPerPiece = 48_000

    private let decoder: any AudioFileDecoding

    public init(decoder: any AudioFileDecoding = AudioFileDecoder()) {
        self.decoder = decoder
    }

    /// Writes `source` to `destination`.
    ///
    /// The file is built under a hidden temporary name in the same folder and
    /// renamed when it is complete and on disk. After an error or when the task
    /// is cancelled (`CancellationError`), neither name is left. An app that is
    /// killed halfway leaves the hidden file, `.export-<id>.<extension>`.
    ///
    /// - Parameters:
    ///   - replacingExisting: whether a file at `destination` may be replaced.
    ///     Otherwise the export fails and leaves it alone.
    ///   - progress: called with 0...1 from the exporting task.
    public func export(
        _ source: URL,
        to destination: URL,
        as format: Format,
        replacingExisting: Bool = false,
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let name = destination.lastPathComponent
        if !replacingExisting, FileManager.default.fileExists(atPath: destination.path) {
            throw AudioFileError.alreadyExists(name: name)
        }
        let reader = try decoder.openReader(for: source)
        defer { reader.close() }

        let directory = destination.deletingLastPathComponent()
        // Without the name in it, which may already be as long as names can be.
        let temporary = directory.appendingPathComponent(".export-\(UUID().uuidString).\(format.fileExtension)")
        do {
            let writer: any ExportWriter = switch format {
            case .m4a: try M4AWriter(url: temporary, name: name, format: reader.format)
            case .wav: try WAVWriter(url: temporary, name: name, format: reader.format, frameCount: reader.frameCount)
            }
            defer { writer.close() }

            progress(0)
            var done: Int64 = 0
            while true {
                try Task.checkCancellation()
                let samples = try reader.read(maxFrames: Self.framesPerPiece)
                if samples.isEmpty { break }
                try writer.write(samples)
                done += Int64(samples.count / reader.format.channels)
                progress(min(1, Double(done) / Double(max(reader.frameCount, 1))))
                await Task.yield()
            }
            // Never pass off a shorter file as the whole recording.
            guard done == reader.frameCount else {
                throw AudioFileError.damaged(name: source.lastPathComponent, detail: "the audio ends early")
            }
            try writer.finish()
            try DurableFile.sync(temporary)
            try Task.checkCancellation()
            try Self.move(temporary, to: destination, replacing: replacingExisting)
        } catch {
            _ = try? temporary.withPath { unlink($0) }
            throw error
        }
        try DurableFile.syncDirectory(directory)
        progress(1)
    }

    private static func move(_ source: URL, to destination: URL, replacing: Bool) throws {
        let code: Int32 = try source.withPath { from in
            try destination.withPath { to in
                renamex_np(from, to, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
        switch code {
        case 0: return
        case EEXIST: throw AudioFileError.alreadyExists(name: destination.lastPathComponent)
        default: throw AudioFileError.writeFailed(name: destination.lastPathComponent, errno: code)
        }
    }
}

private protocol ExportWriter: AnyObject {
    func write(_ samples: [Int16]) throws
    /// Completes the file and closes it.
    func finish() throws
    /// Closes the file if `finish` did not. Safe to call more than once.
    func close()
}

private final class WAVWriter: ExportWriter {
    private let name: String
    private var fd: Int32

    /// `name` is the one the user knows, for errors.
    init(url: URL, name: String, format: PCMFormat, frameCount: Int64) throws {
        self.name = name
        let header = try WAVHeader.make(format: format, frames: frameCount)
        fd = try url.withPath { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644) }
        guard fd >= 0 else { throw AudioFileError.cannotOpen(name: name, errno: errno) }
        do {
            try header.withUnsafeBytes(write)
        } catch {
            close()
            throw error
        }
    }

    func write(_ samples: [Int16]) throws {
        try samples.withUnsafeBytes(write)
    }

    private func write(_ bytes: UnsafeRawBufferPointer) throws {
        let code = writeAll(fd, bytes)
        guard code == 0 else { throw AudioFileError.writeFailed(name: name, errno: code) }
    }

    func finish() throws { close() }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }
}

private final class M4AWriter: ExportWriter {
    /// Above the 64 kbit/s per channel of the source, because encoding twice
    /// loses quality twice.
    private static let bitratePerChannel: UInt32 = 96_000

    private let url: URL
    private let name: String
    private let format: PCMFormat
    private var file: ExtAudioFileRef?
    private var frameCount: Int64 = 0

    init(url: URL, name: String, format: PCMFormat) throws {
        self.url = url
        self.name = name
        self.format = format
        var aac = AudioStreamBasicDescription()
        aac.mFormatID = kAudioFormatMPEG4AAC
        aac.mSampleRate = Double(format.sampleRate)
        aac.mChannelsPerFrame = UInt32(format.channels)
        try check(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &aac, nil, 0, &file))
        do {
            #if os(iOS)
            // The system's software encoder: it does not compete for hardware
            // with a recording or playback that is running. A Mac has no other.
            try set(kExtAudioFileProperty_CodecManufacturer, kAppleSoftwareAudioCodecManufacturer)
            #endif
            let pcm = AudioStreamBasicDescription(
                mSampleRate: Double(format.sampleRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(format.bytesPerFrame),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(format.bytesPerFrame),
                mChannelsPerFrame: UInt32(format.channels),
                mBitsPerChannel: 16,
                mReserved: 0
            )
            try set(kExtAudioFileProperty_ClientDataFormat, pcm)
            try setBitrate(Self.bitratePerChannel * UInt32(format.channels))
        } catch {
            close()
            throw error
        }
    }

    func write(_ samples: [Int16]) throws {
        guard let file else { throw AudioFileError.closed }
        let frames = samples.count / format.channels
        try samples.withUnsafeBytes { bytes in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(format.channels),
                    mDataByteSize: UInt32(bytes.count),
                    // The type has no read-only form. `ExtAudioFileWrite` takes the
                    // list as `const` and only reads the audio.
                    mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)
                )
            )
            try check(ExtAudioFileWrite(file, UInt32(frames), &list))
        }
        frameCount += Int64(frames)
    }

    func finish() throws {
        guard let file else { throw AudioFileError.closed }
        self.file = nil
        // Disposing writes the index without which the file is unreadable.
        try check(ExtAudioFileDispose(file))
        let written = try AudioFileInfo(probing: url)
        guard abs(written.frameCount - frameCount) < 1_024 else {
            throw AudioFileError.damaged(name: name, detail: "the M4A file is incomplete")
        }
    }

    func close() {
        if let file { ExtAudioFileDispose(file) }
        file = nil
    }

    private func setBitrate(_ bitrate: UInt32) throws {
        guard let file else { return }
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter))
        guard let converter else { return }
        var bitrate = bitrate
        // A low sample rate does not allow this bitrate; the encoder's own
        // choice is right there.
        guard AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, 4, &bitrate) == noErr else { return }
        // Tells the file that its converter was changed.
        // The property is a `CFArray?`; none means "read the converter again".
        try set(kExtAudioFileProperty_ConverterConfig, nil as UnsafeRawPointer?)
    }

    private func set<Value: BitwiseCopyable>(_ property: ExtAudioFilePropertyID, _ value: Value) throws {
        guard let file else { return }
        var value = value
        try check(ExtAudioFileSetProperty(file, property, UInt32(MemoryLayout<Value>.size), &value))
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw AudioFileError(writingM4A: name, status: status) }
    }
}

extension AudioFileError {
    /// File errors arrive as the positive or negated `errno` or as codes of the
    /// file system layer; only a full disk has to be told apart.
    init(writingM4A name: String, status: OSStatus) {
        self = switch status {
        case ENOSPC, -ENOSPC, -34 /* dskFulErr */: .writeFailed(name: name, errno: ENOSPC)
        default: .codecFailed("M4A writing failed (\(status))")
        }
    }
}
