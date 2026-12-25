import AVCore
import Foundation

/// A source that makes its own audio: for tests, and for running the app in the
/// simulator, where there must be no microphone.
///
/// The sound is a pure function of the frame number (`sample(at:)`), so a test can
/// compare a saved recording bit by bit. Frames are numbered in the order they are
/// delivered; time without delivery skips none.
///
/// Without a script nothing happens by itself: the owner calls `deliver` and
/// `send`. With a script the source plays the steps once it is opened, in real time
/// or as fast as it can, and is silent after the last one.
public final class SyntheticAudioSource: AudioSource, @unchecked Sendable {
    public enum Step: Sendable {
        case audio(seconds: TimeInterval)
        /// Open, but nothing arrives.
        case stall(seconds: TimeInterval)
        case interruption(seconds: TimeInterval, shouldResume: Bool)
        case changeInput(AudioInputDescriptor, needsReopen: Bool)
        case mediaServicesReset
        case fail(String)
    }

    public enum Pace: Sendable {
        case realTime
        case asFastAsPossible
    }

    public static let defaultInput = AudioInputDescriptor(name: "Synthetic Microphone")

    private let lock = NSLock()
    private let chunkFrames: Int
    private let pace: Pace
    private let clock: any CaptureClock
    private var steps: [Step]
    private var remaining: TimeInterval?
    private let isScripted: Bool
    private var deliverEvent: (@Sendable (AudioSourceEvent) -> Void)?
    private var isOpen = false
    private var nextFrame: Int64 = 0
    private var input: AudioInputDescriptor
    private var openFailures: [AudioSourceError] = []
    private var opened = 0
    private var player: Task<Void, Never>?

    public init(
        script: [Step]? = nil,
        pace: Pace = .realTime,
        input: AudioInputDescriptor = SyntheticAudioSource.defaultInput,
        chunkDuration: TimeInterval = 0.1,
        clock: any CaptureClock = SystemCaptureClock()
    ) {
        steps = script ?? []
        isScripted = script != nil
        self.pace = pace
        self.input = input
        self.clock = clock
        chunkFrames = max(1, Int(PCMFormat.capture.frames(in: chunkDuration)))
    }

    /// Endless audio in real time, for the app in the simulator.
    public static func continuous() -> SyntheticAudioSource {
        SyntheticAudioSource(script: [.audio(seconds: .infinity)])
    }

    // MARK: The sound

    /// A 440 Hz tone that swells every two seconds, with a little noise.
    public static func sample(at frame: Int64) -> Int16 {
        let time = Double(frame) / Double(PCMFormat.capture.sampleRate)
        let swell = 0.25 + 0.25 * sin(.pi * time)
        let tone = sin(2 * .pi * 440 * time.truncatingRemainder(dividingBy: 1))
        var hash = UInt64(bitPattern: frame) &* 0x9E37_79B9_7F4A_7C15
        hash = (hash ^ (hash >> 32)) &* 0xD6E8_FEB8_6659_FD93
        let noise = Int(hash >> 54) - 512
        return Int16(clamping: Int(tone * swell * 20_000) + noise)
    }

    public static func samples(_ frames: Range<Int64>) -> [Int16] { frames.map(sample(at:)) }

    // MARK: By hand

    /// Delivers audio now. Does nothing while closed.
    public func deliver(seconds: TimeInterval) {
        var rest = Int(PCMFormat.capture.frames(in: seconds))
        while rest > 0, deliverChunk(min(rest, chunkFrames)) { rest -= chunkFrames }
    }

    /// Delivers any other event now, also while closed, as the system does.
    public func send(_ event: AudioSourceEvent) {
        lock.lock()
        let deliver = deliverEvent
        if case .inputChanged(let newInput?, _) = event { input = newInput }
        lock.unlock()
        deliver?(event)
    }

    /// Makes the next calls of `open` fail, one per error.
    public func failNextOpens(_ errors: [AudioSourceError]) {
        lock.withLock { openFailures = errors }
    }

    public var isDelivering: Bool { lock.withLock { isOpen } }
    /// How often `open` succeeded.
    public var openCount: Int { lock.withLock { opened } }

    // MARK: AudioSource

    public func open(
        deliver: @escaping @Sendable (AudioSourceEvent) -> Void
    ) async throws(AudioSourceError) -> AudioInputDescriptor? {
        try begin(deliver).get()
    }

    private func begin(_ deliver: @escaping @Sendable (AudioSourceEvent) -> Void) -> Result<AudioInputDescriptor?, AudioSourceError> {
        lock.lock()
        defer { lock.unlock() }
        deliverEvent = deliver
        if !openFailures.isEmpty { return .failure(openFailures.removeFirst()) }
        isOpen = true
        opened += 1
        if isScripted, player == nil { player = Task { [weak self] in await self?.play() } }
        return .success(input)
    }

    public func close() async { lock.withLock { isOpen = false } }

    public func shutDown() async {
        lock.withLock {
            isOpen = false
            deliverEvent = nil
            player?.cancel()
            player = nil
        }
    }

    // MARK: Playing the script

    @discardableResult
    private func deliverChunk(_ frames: Int) -> Bool {
        // Delivered under the lock, so that `close` really is the end of it. The
        // recorder's handler only appends to a queue.
        lock.lock()
        defer { lock.unlock() }
        guard isOpen, let deliverEvent else { return false }
        deliverEvent(.audio(Self.samples(nextFrame..<(nextFrame + Int64(frames)))))
        nextFrame += Int64(frames)
        return true
    }

    private func play() async {
        while let step = lock.withLock({ steps.isEmpty ? nil : steps.removeFirst() }) {
            switch step {
            case .audio(let seconds):
                var left = seconds
                let chunk = PCMFormat.capture.duration(ofFrames: Int64(chunkFrames))
                while left > 0.000_01 {
                    let length = min(chunk, left)
                    guard await wait(length) else { return }
                    // Paused or interrupted: the script stands still.
                    if deliverChunk(Int(PCMFormat.capture.frames(in: length))) {
                        left -= length
                    } else if pace == .asFastAsPossible {
                        guard (try? await Task.sleep(for: .milliseconds(1))) != nil else { return }
                    }
                }
            case .stall(let seconds):
                guard await wait(seconds) else { return }
            case .interruption(let seconds, let shouldResume):
                lock.withLock { isOpen = false }
                send(.interruptionBegan)
                guard await wait(seconds) else { return }
                send(.interruptionEnded(shouldResume: shouldResume))
            case .changeInput(let input, let needsReopen):
                if needsReopen { lock.withLock { isOpen = false } }
                send(.inputChanged(input, needsReopen: needsReopen))
            case .mediaServicesReset:
                lock.withLock { isOpen = false }
                send(.mediaServicesReset)
            case .fail(let reason):
                lock.withLock { isOpen = false }
                send(.failed(reason))
            }
        }
    }

    /// Returns false when the source was shut down.
    private func wait(_ seconds: TimeInterval) async -> Bool {
        guard pace == .realTime else {
            await Task.yield()
            return !Task.isCancelled
        }
        return (try? await clock.sleep(for: seconds)) != nil
    }
}
