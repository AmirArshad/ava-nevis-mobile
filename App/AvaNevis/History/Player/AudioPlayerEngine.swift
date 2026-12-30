import AVCore
import Foundation

enum PlaybackFailure: Error, Hashable, Sendable {
    /// Playback would take the microphone's audio session away.
    case recordingInProgress
    case outputUnavailable
    case unreadable(String)
}

struct PlaybackSnapshot: Hashable, Sendable {
    enum Phase: Hashable, Sendable { case paused, playing, ended }

    var phase = Phase.paused
    var position: TimeInterval = 0
    var duration: TimeInterval = 0
    var problem: PlaybackFailure?
    /// The last seek this position already includes.
    var seek = 0
}

enum PlaybackCommand: Hashable, Sendable {
    case play
    case pause
    /// `number` counts up with each jump, so that a position from before it can be told apart.
    case seek(TimeInterval, number: Int)
    case skip(TimeInterval)
    case rate(Double)
}

/// Plays one library recording.
///
/// `AVPlayer` cannot open Ogg Opus, so this pulls raw audio from an
/// `AudioFileReader` and hands it to a `PlaybackOutput` in small buffers, a few
/// seconds ahead. Decoding runs on this actor, never on the main thread.
///
/// Pausing drops what is queued and remembers the exact frame; playing, seeking
/// and recovering all start the same way, from a frame.
actor AudioPlayerEngine {
    private let decoder: any AudioFileDecoding
    private let recorder: any Recorder
    private let session: any PlaybackSession
    private let makeOutput: @Sendable () -> sending any PlaybackOutput
    private let buffering: PlaybackBuffering
    private let tick: Duration

    private var reader: (any AudioFileReader)?
    private var output: (any PlaybackOutput)?
    private var timeline = PlaybackTimeline.empty
    private var state = PlaybackSnapshot()
    private var rate = 1.0

    /// The frame playback was last started from, or stands at.
    private var anchor: Int64 = 0
    /// The end of the audio handed to the output.
    private var queuedEnd: Int64 = 0
    private var queuedFrames: Int64 = 0
    private var reachedEnd = false
    /// Buffers of an earlier start still report back; they are told apart by this.
    private var generation = 0
    private var ticker: Task<Void, Never>?
    /// Looks while a refusal for a recording is shown.
    private var refusalWatch: Task<Void, Never>?
    private var resumesAfterInterruption = false
    /// Counts everything that stops the sound, so that a start which had to wait
    /// can tell that it is no longer wanted.
    private var stops = 0
    private var holdsSession = false
    private var listener: AsyncStream<PlaybackSnapshot>.Continuation?

    init(
        decoder: any AudioFileDecoding,
        recorder: any Recorder,
        session: any PlaybackSession = SystemPlaybackSession(),
        buffering: PlaybackBuffering = PlaybackBuffering(),
        tick: Duration = .milliseconds(100),
        makeOutput: @escaping @Sendable () -> sending any PlaybackOutput = { SystemPlaybackOutput() }
    ) {
        self.decoder = decoder
        self.recorder = recorder
        self.session = session
        self.buffering = buffering
        self.tick = tick
        self.makeOutput = makeOutput
    }

    /// The state now and after every change, about ten times a second while
    /// playing. One listener at a time.
    func snapshots() -> AsyncStream<PlaybackSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: PlaybackSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        listener?.finish()
        listener = continuation
        continuation.yield(state)
        return stream
    }

    // MARK: - Commands

    func load(_ url: URL, at seconds: TimeInterval = 0, rate: Double = 1) throws {
        reader?.close()
        do {
            let opened = try decoder.openReader(for: url)
            reader = opened
            timeline = PlaybackTimeline(sampleRate: opened.format.sampleRate, frameCount: opened.frameCount)
        } catch {
            throw PlaybackFailure.unreadable(HistoryText.message(for: error))
        }
        self.rate = PlaybackRate.clamp(rate)
        anchor = timeline.frame(at: seconds)
        state = PlaybackSnapshot(position: timeline.seconds(at: anchor), duration: timeline.duration)
        publish()
    }

    func perform(_ command: PlaybackCommand) async {
        switch command {
        case .play: await play()
        case .pause:
            resumesAfterInterruption = false
            await pause()
        case .seek(let seconds, let number):
            state.seek = max(state.seek, number)
            await seek(to: timeline.frame(at: seconds))
        case .skip(let seconds):
            await seek(to: timeline.frame(at: timeline.seconds(at: currentFrame()) + seconds))
        case .rate(let rate):
            self.rate = PlaybackRate.clamp(rate)
            output?.setRate(self.rate)
            if state.phase == .playing { await attempt { try fill() } }
        }
    }

    private func play() async {
        guard reader != nil, state.phase != .playing else { return }
        state.problem = nil
        // Asked first, so that the usual refusal touches nothing. A recording that
        // begins after the answer is caught by the session itself.
        let before = stops
        let isIdle = await recorder.status().phase == .idle
        guard stops == before else { return }
        guard isIdle else { return await refuse() }
        guard reader != nil, state.phase != .playing else { return }
        await attempt {
            try session.activate()
            holdsSession = true
            try begin(at: anchor >= timeline.frameCount ? 0 : anchor)
            state.phase = .playing
            startTicking()
        }
        await finishIfNothingIsLeft()
        publish()
    }

    /// Stops the sound at the current frame.
    private func pause(problem: PlaybackFailure? = nil) async {
        stops += 1
        if state.phase == .playing {
            anchor = currentFrame()
            state.phase = .paused
        }
        silence()
        state.problem = problem ?? state.problem
        publish()
        await releaseSession()
    }

    private func seek(to frame: Int64) async {
        if state.phase == .playing {
            if frame >= timeline.frameCount {
                await finish()
            } else {
                await attempt { try begin(at: frame) }
                await finishIfNothingIsLeft()
            }
        } else {
            anchor = frame
            state.phase = .paused
        }
        publish()
    }

    /// Lets go of the file and the hardware.
    func close() async {
        await pause()
        refusalWatch?.cancel()
        reader?.close()
        reader = nil
        output = nil
        listener?.finish()
        listener = nil
    }

    // MARK: - What happens around the player

    /// Stops as soon as a recording begins. Returns when the task is cancelled.
    func watchRecorder() async {
        for await status in await recorder.statusStream() {
            if status.phase != .idle {
                if state.phase == .playing || state.problem != .recordingInProgress { await refuse() }
            } else if state.problem == .recordingInProgress {
                state.problem = nil
                publish()
            }
        }
    }

    func watchSession() async {
        for await event in session.events() { await handle(event) }
    }

    func handle(_ event: PlaybackSessionEvent) async {
        switch event {
        case .interrupted:
            guard state.phase == .playing else { return }
            // Before the pause, which waits: the user may press Pause meanwhile.
            resumesAfterInterruption = true
            await pause()
        case .interruptionEnded(let shouldResume):
            guard resumesAfterInterruption else { return }
            resumesAfterInterruption = false
            if shouldResume { await play() }
        case .outputRemoved:
            resumesAfterInterruption = false
            await pause()
        case .servicesReset:
            resumesAfterInterruption = false
            await pause()
            output = nil
        }
    }

    /// The output's hardware changed and the system stopped it.
    private func hardwareChanged() async {
        guard state.phase == .playing else { return }
        let interrupted = generation
        // Unplugging headphones sends this and `outputRemoved`, in any order.
        // Waiting keeps the sound from jumping to the speaker in between.
        try? await Task.sleep(for: .milliseconds(300))
        guard state.phase == .playing, generation == interrupted else { return }
        await attempt { try begin(at: currentFrame()) }
        await finishIfNothingIsLeft()
        publish()
    }

    private func refuse() async {
        resumesAfterInterruption = false
        await pause(problem: .recordingInProgress)
    }

    // MARK: - Feeding the output

    private func currentFrame() -> Int64 {
        guard state.phase == .playing else { return anchor }
        guard let played = output?.playedFrames else {
            // The output does not say (just started, or stopped by the system).
            return timeline.frame(at: state.position)
        }
        return timeline.position(anchor: anchor, played: played, queuedEnd: queuedEnd)
    }

    private func preparedOutput(_ format: PCMFormat) throws -> any PlaybackOutput {
        if let output { return output }
        let made = makeOutput()
        try made.prepare(format)
        made.onHardwareChange { [weak self] in
            Task { await self?.hardwareChanged() }
        }
        output = made
        return made
    }

    private func begin(at frame: Int64) throws {
        guard let reader else { throw PlaybackFailure.outputUnavailable }
        let output = try preparedOutput(reader.format)
        // First, so that buffers dropped by the reset are not taken for played ones.
        generation += 1
        output.reset()
        output.setRate(rate)
        try reader.seek(toFrame: frame)
        anchor = frame
        queuedEnd = frame
        queuedFrames = 0
        reachedEnd = false
        state.position = timeline.seconds(at: frame)
        try fill()
        try output.start()
    }

    private func fill() throws {
        guard let reader, let output else { return }
        let format = reader.format
        let chunk = buffering.chunkFrames(sampleRate: format.sampleRate)
        while !reachedEnd, buffering.wantsMore(queuedFrames: queuedFrames, sampleRate: format.sampleRate, rate: rate) {
            let samples = try Self.read(chunk, from: reader)
            guard !samples.isEmpty else {
                reachedEnd = true
                break
            }
            let frames = Int64(samples.count / format.channels)
            let current = generation
            try output.schedule(samples) { [weak self] in
                Task { await self?.played(frames, generation: current) }
            }
            queuedEnd += frames
            queuedFrames += frames
            if queuedEnd >= timeline.frameCount { reachedEnd = true }
        }
    }

    /// A full buffer, whatever sizes the reader hands out. Shorter only at the end.
    static func read(_ frames: Int, from reader: any AudioFileReader) throws -> [Int16] {
        var samples = try reader.read(maxFrames: frames)
        while !samples.isEmpty, samples.count < frames * reader.format.channels {
            let more = try reader.read(maxFrames: frames - samples.count / reader.format.channels)
            if more.isEmpty { break }
            samples += more
        }
        return samples
    }

    private func played(_ frames: Int64, generation: Int) async {
        guard generation == self.generation, state.phase == .playing else { return }
        queuedFrames -= frames
        if reachedEnd {
            if queuedFrames <= 0 { await finish() }
        } else if queuedFrames <= 0 || (output?.playedFrames ?? 0) >= queuedEnd - anchor {
            // Decoding fell behind and the output ran dry while its clock went
            // on. Reports come late, so the clock is asked and not only counted.
            await attempt { try begin(at: queuedEnd) }
            await finishIfNothingIsLeft()
        } else {
            await attempt { try fill() }
        }
        publish()
    }

    /// After a start at the very end there is no buffer whose report would end playback.
    private func finishIfNothingIsLeft() async {
        if state.phase == .playing, reachedEnd, queuedFrames <= 0 { await finish() }
    }

    private func finish() async {
        anchor = timeline.frameCount
        state.phase = .ended
        silence()
        publish()
        await releaseSession()
    }

    private func attempt(_ work: () throws -> Void) async {
        do {
            try work()
        } catch {
            await pause(problem: error as? PlaybackFailure ?? .unreadable(HistoryText.message(for: error)))
        }
    }

    // MARK: - State

    private func silence() {
        generation += 1
        ticker?.cancel()
        ticker = nil
        output?.stop()
    }

    /// Never while a recording is open: the session is shared, and closing it
    /// would end the capture. The session refuses that too; asking the recorder
    /// also covers one whose microphone is only about to open.
    private func releaseSession() async {
        guard holdsSession else { return }
        let phase = await recorder.status().phase
        guard holdsSession, state.phase != .playing else { return }
        holdsSession = false
        if phase == .idle { session.deactivate() }
    }

    private func startTicking() {
        ticker?.cancel()
        ticker = Task { [weak self, tick] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard !Task.isCancelled else { return }
                await self?.publish()
            }
        }
    }

    /// The refusal goes when its reason does. The recorder can say that it is idle before the
    /// microphone has let go of the session, and an older answer can arrive after that; no news
    /// follows either, so both are asked.
    private func watchRefusal() {
        guard state.problem == .recordingInProgress, refusalWatch == nil else { return }
        refusalWatch = Task {
            while !Task.isCancelled, state.problem == .recordingInProgress {
                try? await Task.sleep(for: tick)
                // While one runs there is nothing to look for: its end is news.
                guard await recorder.status().phase == .idle else { break }
                guard !session.isHeldByRecording, state.problem == .recordingInProgress else { continue }
                state.problem = nil
                publish()
            }
            refusalWatch = nil
        }
    }

    private func publish() {
        watchRefusal()
        state.position = timeline.seconds(at: currentFrame())
        listener?.yield(state)
    }
}
