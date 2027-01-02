import AVCore
import Foundation

// What the recorder takes from the outside world, so that tests control it.

/// Time as the recorder sees it.
public protocol CaptureClock: Sendable {
    /// Wall-clock time, for `startedAt` only. It can jump.
    func date() -> Date
    /// Seconds on a clock that never jumps and keeps counting while the device
    /// sleeps. Gaps and time limits are measured with it.
    func seconds() -> TimeInterval
    /// Waits. Throws `CancellationError` when the task is cancelled.
    func sleep(for seconds: TimeInterval) async throws
}

public struct SystemCaptureClock: CaptureClock {
    private let origin = ContinuousClock.now

    public init() {}

    public func date() -> Date { Date() }

    public func seconds() -> TimeInterval {
        let (seconds, attoseconds) = origin.duration(to: .now).components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    public func sleep(for seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds), clock: .continuous)
    }
}

/// The recorder's limits. The defaults are the product's; tests change them.
public struct CaptureConfiguration: Hashable, Sendable {
    /// Audio reaches the disk at most this often after the first chunk.
    public var commitInterval: TimeInterval = 1
    /// A new raw file starts after this much audio (5.8 MB a minute), so one
    /// damaged file costs at most a minute.
    public var pieceDuration: TimeInterval = 60
    /// No audio for this long means `audioArriving` is false. So does a write that
    /// takes this long.
    public var watchdogInterval: TimeInterval = 2
    /// The recorder looks at its watchdog and limits this often while recording and while
    /// anything is under way. Otherwise it sleeps until there is something to do.
    public var tickInterval: TimeInterval = 0.25
    /// This much audio is held in memory while the storage hangs (5.8 MB a minute).
    /// What comes after that is dropped and marked as a gap.
    public var memoryLimit: TimeInterval = 60

    /// The start is answered with an error when the microphone has not opened by
    /// then, and so is Resume. The desktop allows 15 s for the first start.
    public var startLimit: TimeInterval = 15
    /// Stop does not wait longer than this for the microphone to close. The audio
    /// it delivered is saved either way.
    public var closeLimit: TimeInterval = 5

    /// An interruption that has not ended by then ends the recording. Half an
    /// hour covers a long phone call in the middle of a meeting; after that, going
    /// on to record without being asked would surprise more than it helps. Waiting
    /// risks nothing: all audio so far is on disk and recoverable.
    public var interruptionLimit: TimeInterval = 30 * 60
    /// Time between attempts to reopen the microphone once the system allows it.
    public var reopenInterval: TimeInterval = 5
    /// After each return to the app an interrupted recording tries the microphone for this
    /// long, also without the system's word that the interruption is over. Short: a call can
    /// go on for much longer, and nobody may be looking any more.
    public var returnTriesLimit: TimeInterval = 30
    /// The microphone itself failed and could not be reopened. Short, because the
    /// system soon suspends an app that no longer records, and then nothing can
    /// be saved or said until the user comes back.
    public var inputLossLimit: TimeInterval = 20

    /// Kept free and left out of the time estimate: room for the encoder's last
    /// data, the library's copy and the system itself.
    public var storageReserve: Int64 = 200_000_000
    /// What the encoded file may need per second, on the safe side (128 kbit/s).
    public var encodedBytesPerSecond: Int64 = 16_000
    /// Low: a long meeting (two hours, about 0.8 GB above the reserve) no longer
    /// fits. The desktop's 10 GB would be a permanent warning on many phones.
    public var storageLowTime: TimeInterval = 2 * 60 * 60
    /// Critical: twenty minutes, enough to finish a point and stop.
    public var storageCriticalTime: TimeInterval = 20 * 60
    /// A start needs room for at least this much audio.
    public var minimumRecordingTime: TimeInterval = 60
    public var storageCheckInterval: TimeInterval = 10

    public init() {}

    func estimate(freeBytes: Int64, format: PCMFormat) -> StorageEstimate {
        let perSecond = Int64(format.sampleRate * format.bytesPerFrame) + encodedBytesPerSecond
        let usable = max(0, freeBytes - storageReserve)
        return StorageEstimate(freeBytes: freeBytes, remainingRecordingTime: Double(usable) / Double(perSecond))
    }
}
