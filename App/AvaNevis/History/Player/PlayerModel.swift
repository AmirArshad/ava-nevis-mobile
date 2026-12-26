import AVCore
import Foundation

/// The player as the detail screen sees it. Holds the position, speed and
/// current line; the sound itself lives in an `AudioPlayerEngine` that exists
/// only while `run` does.
@MainActor
@Observable
final class PlayerModel {
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var phase = PlaybackSnapshot.Phase.paused
    private(set) var problem: PlaybackFailure?
    /// The file is open and can be played.
    private(set) var isReady = false
    private(set) var rate = 1.0
    /// The transcript line at the position. `nil` before playback was used, so
    /// that a fresh screen does not claim to be playing its first line.
    private(set) var cursor: LineCursor?

    /// While a short piece is listened to, what it was before.
    var isPlaying: Bool { excerpt?.wasPlaying ?? (phase == .playing) }

    /// A short piece that is played on its own. The page keeps its place meanwhile, and the
    /// player goes back to where it was.
    private struct Excerpt {
        var end: TimeInterval
        var returnsTo: TimeInterval
        var wasPlaying: Bool
        var wasUsed: Bool
        /// Its sound has begun.
        var isHeard = false
    }
    private var excerpt: Excerpt?
    var isPlayingExcerpt: Bool { excerpt != nil }

    @ObservationIgnored private var lines: [TranscriptSegment] = []
    @ObservationIgnored private var commands: AsyncStream<PlaybackCommand>.Continuation?
    @ObservationIgnored private var seeks = 0
    @ObservationIgnored private var wasUsed = false
    @ObservationIgnored private let makeEngine: @MainActor () -> AudioPlayerEngine

    init(makeEngine: @escaping @MainActor () -> AudioPlayerEngine) {
        self.makeEngine = makeEngine
    }

    convenience init(services: AppServices) {
        self.init { AudioPlayerEngine(decoder: services.audioDecoder, recorder: services.recorder) }
    }

    /// Opens the audio and plays on command until the task is cancelled. Run
    /// again, it goes on where it was, paused.
    func run(audio: () async throws -> URL) async {
        let engine = makeEngine()
        let (stream, continuation) = AsyncStream.makeStream(of: PlaybackCommand.self)
        do {
            try await engine.load(audio(), at: position, rate: rate)
        } catch {
            problem = error as? PlaybackFailure ?? .unreadable(HistoryText.message(for: error))
            return
        }
        guard !Task.isCancelled else { return await engine.close() }
        // A line may have been asked for while the file was being opened.
        continuation.yield(.seek(position, number: seeks))
        commands = continuation
        isReady = true
        let snapshots = await engine.snapshots()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await command in stream { await engine.perform(command) } }
            group.addTask { await engine.watchRecorder() }
            group.addTask { await engine.watchSession() }
            for await snapshot in snapshots { apply(snapshot) }
            group.cancelAll()
        }
        continuation.finish()
        commands = nil
        isReady = false
        phase = .paused
        await engine.close()
    }

    func apply(_ snapshot: PlaybackSnapshot) {
        // Written only when changed: every write redraws what reads it.
        if duration != snapshot.duration { duration = snapshot.duration }
        if phase != snapshot.phase { phase = snapshot.phase }
        if problem != snapshot.problem { problem = snapshot.problem }
        // From before the last jump: showing it would make the thumb jump back.
        guard snapshot.seek >= seeks else { return }
        if let excerpt {
            if phase == .playing { self.excerpt?.isHeard = true }
            // Also when it stopped by itself: at the end of the file, for a call or for a recording.
            if snapshot.position >= excerpt.end || problem != nil || (excerpt.isHeard && phase != .playing) { endExcerpt() }
            return
        }
        if position != snapshot.position { position = snapshot.position }
        if isPlaying { wasUsed = true }
        updateCursor()
    }

    // MARK: - Controls

    func togglePlayback() { commands?.yield(isPlaying ? .pause : .play) }
    func pause() { commands?.yield(.pause) }
    func skip(_ seconds: TimeInterval) {
        wasUsed = true
        commands?.yield(.skip(seconds))
    }

    func seek(to seconds: TimeInterval) {
        wasUsed = true
        seeks += 1
        position = duration > 0 ? min(max(seconds, 0), duration) : max(seconds, 0)
        updateCursor()
        commands?.yield(.seek(position, number: seeks))
    }

    /// Plays only this piece, then goes back.
    func playExcerpt(_ piece: ClosedRange<TimeInterval>) {
        endExcerpt()
        guard isReady else { return }
        excerpt = Excerpt(end: piece.upperBound, returnsTo: position, wasPlaying: phase == .playing, wasUsed: wasUsed)
        seeks += 1
        commands?.yield(.seek(piece.lowerBound, number: seeks))
        commands?.yield(.play)
    }

    func endExcerpt() {
        guard let excerpt else { return }
        // It goes on by itself only if it was playing and nothing else has stopped it.
        let goesOn = excerpt.wasPlaying && phase != .paused && problem == nil
        self.excerpt = nil
        seeks += 1
        if !goesOn {
            commands?.yield(.pause)
            phase = .paused
        }
        commands?.yield(.seek(excerpt.returnsTo, number: seeks))
        if goesOn { commands?.yield(.play) }
        position = excerpt.returnsTo
        wasUsed = excerpt.wasUsed
        updateCursor()
    }

    func setRate(_ rate: Double) {
        self.rate = PlaybackRate.clamp(rate)
        commands?.yield(.rate(self.rate))
    }

    // MARK: - Current line

    func show(_ segments: [TranscriptSegment]) {
        lines = segments
        updateCursor()
    }

    private func updateCursor() {
        let next = wasUsed ? LineCursor(at: position, in: lines) : nil
        if cursor != next { cursor = next }
    }
}
