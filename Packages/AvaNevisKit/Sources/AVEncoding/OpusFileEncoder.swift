import AVCore
import COpusKit
import Foundation

/// Makes encoders that write 48 kHz Ogg `.opus` files, the desktop's format.
public struct OpusFileEncoderFactory: AudioEncoderFactory {
    /// 64 kbit/s per channel, variable bitrate.
    ///
    /// The desktop saves stereo at 128 kbit/s, so this spends the same number of
    /// bits on each channel. A capture here is one microphone in mono: at 64
    /// kbit/s it is at the top of the range RFC 6716 (section 2.1.1) recommends
    /// for full-band mono music (48 to 64) and well above the one for full-band
    /// speech (28 to 40), which leaves room for distant voices and room noise.
    /// One hour is about 29 MB at this rate.
    public static let bitratePerChannel = 64_000

    /// The desktop's effort level (0...10): the same size as level 10 for less
    /// work, which on a phone is battery.
    static let complexity = 7

    let bitratePerChannel: Int
    /// The Ogg stream's serial number. Random unless a test fixes it.
    let serialNumber: Int32?

    public init() {
        self.init(bitratePerChannel: Self.bitratePerChannel)
    }

    init(bitratePerChannel: Int, serialNumber: Int32? = nil) {
        self.bitratePerChannel = bitratePerChannel
        self.serialNumber = serialNumber
    }

    public var fileExtension: String { "opus" }

    public func readableFrames(in url: URL) throws -> Int64? {
        do {
            let reader = try OpusFileReader(url: url)
            defer { reader.close() }
            var frames: Int64 = 0
            while case let block = try reader.read(maxFrames: 48_000), !block.isEmpty {
                frames += Int64(block.count / reader.format.channels)
            }
            return frames - reader.allMissingFrames
        } catch AudioFileError.damaged, AudioFileError.unsupportedFormat {
            // The app cannot play it either.
            return 0
        }
    }

    public func makeEncoder(at url: URL, format: PCMFormat) throws -> any IncrementalAudioEncoder {
        try OpusFileEncoder(
            url: url,
            format: format,
            bitrate: bitratePerChannel * format.channels,
            serialNumber: serialNumber ?? Int32.random(in: .min ... .max)
        )
    }
}

/// Streams Int16 frames into one Ogg Opus file through libopusenc.
///
/// Memory is bounded: the library holds about 2.5 seconds of audio and one page
/// of output, whatever the length of the recording or of one `append`.
final class OpusFileEncoder: IncrementalAudioEncoder {
    private enum State {
        case open
        case finished
        case failed(any Error)
        case abandoned
    }

    /// Receives the finished Ogg pages from the C library.
    private final class PageSink {
        let fd: Int32
        /// The `errno` of the first write that failed.
        var writeError: Int32 = 0

        init(fd: Int32) { self.fd = fd }
    }

    private let url: URL
    private let format: PCMFormat
    private let sink: PageSink
    private var encoder: OpaquePointer?
    private var state = State.open
    private var frameCount: Int64 = 0

    init(url: URL, format: PCMFormat, bitrate: Int, serialNumber: Int32) throws {
        guard format.sampleRate == 48_000, (1...2).contains(format.channels) else {
            throw AudioFileError.unsupportedFormat("Opus files are written from 48 kHz mono or stereo, not \(format.sampleRate) Hz with \(format.channels) channels")
        }
        let fd = try url.withPath { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644) }
        guard fd >= 0 else {
            let code = errno
            throw code == EEXIST
                ? AudioFileError.alreadyExists(name: url.lastPathComponent)
                : AudioFileError.cannotOpen(name: url.lastPathComponent, errno: code)
        }
        self.url = url
        self.format = format
        sink = PageSink(fd: fd)
        do {
            try start(bitrate: bitrate, serialNumber: serialNumber)
        } catch {
            abandon()
            throw error
        }
    }

    deinit {
        // Dropped without `finish()`: the partial file is worthless by design.
        abandon()
    }

    private func start(bitrate: Int, serialNumber: Int32) throws {
        guard let comments = ope_comments_create() else { throw AudioFileError.codecFailed("out of memory") }
        defer { ope_comments_destroy(comments) }
        // The library fills in the vendor string: its own name and version and
        // libopus's. This tag names the program that used them.
        try check(ope_comments_add(comments, "ENCODER", "AvaNevis (\(String(cString: ope_get_version_string())))"))

        var callbacks = OpusEncCallbacks(
            write: { context, bytes, count in
                let sink = Unmanaged<PageSink>.fromOpaque(context!).takeUnretainedValue()
                let code = writeAll(sink.fd, UnsafeRawBufferPointer(start: bytes, count: Int(count)))
                if code != 0, sink.writeError == 0 { sink.writeError = code }
                return code == 0 ? 0 : 1
            },
            // The descriptor is closed by `finish()`, after the sync.
            close: { _ in 0 }
        )
        var error: Int32 = 0
        encoder = ope_encoder_create_callbacks(
            &callbacks,
            Unmanaged.passUnretained(sink).toOpaque(),
            comments,
            opus_int32(format.sampleRate),
            Int32(format.channels),
            0, // Channel mapping family 0: mono or stereo.
            &error
        )
        try check(error)
        guard encoder != nil else { throw AudioFileError.codecFailed("out of memory") }

        try set(OPE_SET_SERIALNO_REQUEST, serialNumber)
        try set(OPUS_SET_BITRATE_REQUEST, Int32(bitrate))
        // Unconstrained variable bitrate and effort as on the desktop. The
        // library already uses the `audio` application and 20 ms frames.
        try set(OPUS_SET_VBR_REQUEST, 1)
        try set(OPUS_SET_VBR_CONSTRAINT_REQUEST, 0)
        try set(OPUS_SET_COMPLEXITY_REQUEST, Int32(OpusFileEncoderFactory.complexity))
        try set(OPUS_SET_LSB_DEPTH_REQUEST, 16)
        // Writes the two header pages now, so a file that cannot be written
        // fails at the start and not a minute into the recording.
        try check(ope_encoder_flush_header(encoder))
    }

    func append(_ samples: UnsafeBufferPointer<Int16>) throws {
        try requireOpen()
        guard samples.count.isMultiple(of: format.channels) else { throw AudioFileError.incompleteFrame }
        let frames = samples.count / format.channels
        guard frames > 0, let base = samples.baseAddress else { return }
        do {
            var offset = 0
            while offset < frames {
                // The library counts in Int32.
                let count = min(frames - offset, 1 << 20)
                try check(ope_encoder_write(encoder, base + offset * format.channels, Int32(count)))
                offset += count
            }
            frameCount += Int64(frames)
        } catch {
            state = .failed(error)
            throw error
        }
    }

    func finish() throws -> EncodedAudioFile {
        try requireOpen()
        do {
            try check(ope_encoder_drain(encoder))
            destroyEncoder()
            try DurableFile.sync(fileDescriptor: sink.fd, path: url.lastPathComponent)
            var info = stat()
            guard fstat(sink.fd, &info) == 0 else {
                throw AudioFileError.writeFailed(name: url.lastPathComponent, errno: errno)
            }
            try DurableFile.syncDirectory(url.deletingLastPathComponent())
            state = .finished
            // Everything is on disk, so a failing close can lose nothing.
            close(sink.fd)
            return EncodedAudioFile(
                url: url,
                frameCount: frameCount,
                duration: format.duration(ofFrames: frameCount),
                byteCount: Int64(info.st_size)
            )
        } catch {
            state = .failed(error)
            throw error
        }
    }

    func abandon() {
        switch state {
        case .finished, .abandoned:
            return
        case .open, .failed:
            state = .abandoned
            destroyEncoder()
            close(sink.fd)
            _ = try? url.withPath { unlink($0) }
        }
    }

    private func destroyEncoder() {
        if let encoder { ope_encoder_destroy(encoder) }
        encoder = nil
    }

    private func requireOpen() throws {
        switch state {
        case .open: return
        case .finished: throw AudioFileError.alreadyFinished
        case .failed(let error): throw error
        case .abandoned: throw AudioFileError.abandoned
        }
    }

    private func set(_ request: Int32, _ value: Int32) throws {
        try check(copuskit_encoder_set(encoder, request, value))
    }

    private func check(_ code: Int32) throws {
        guard code != OPE_OK else { return }
        if sink.writeError != 0 {
            throw AudioFileError.writeFailed(name: url.lastPathComponent, errno: sink.writeError)
        }
        throw AudioFileError.codecFailed(String(cString: ope_strerror(code)))
    }
}
