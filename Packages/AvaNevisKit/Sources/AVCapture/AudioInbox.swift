import AVCore
import Foundation

/// Hands events from the audio thread to the recorder, in order. It only appends
/// under a short lock, so the audio thread never waits for the disk or encoder. The
/// recorder is woken after the lock is free again.
final class AudioInbox: @unchecked Sendable {
    struct Item: Sendable {
        var event: AudioSourceEvent
        /// When the event was delivered, not when the recorder got to it.
        var arrival: TimeInterval
        /// Samples dropped for lack of room right before this item.
        var dropped = 0
    }

    private let lock = NSLock()
    private var items: [Item] = []
    private var head = 0
    private var bufferedSamples = 0
    /// Samples dropped after the newest item.
    private var dropped = 0
    private var isClosed = false
    private let sampleLimit: Int
    private let clock: any CaptureClock
    private let wake: AsyncStream<Void>.Continuation
    /// Fires after a delivery. Several deliveries may share one signal.
    let signals: AsyncStream<Void>

    /// `sampleLimit` bounds memory when the disk hangs. Audio beyond it is dropped;
    /// how much it was is counted, and the recorder marks it as a gap.
    init(clock: any CaptureClock, sampleLimit: Int = 60 * PCMFormat.capture.sampleRate) {
        self.clock = clock
        self.sampleLimit = sampleLimit
        (signals, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func deliver(_ event: AudioSourceEvent) {
        if lock.withLock({ append(event) }) { wake.yield() }
    }

    /// Whether there is something new to read.
    private func append(_ event: AudioSourceEvent) -> Bool {
        guard !isClosed else { return false }
        // Read under the lock, so that the times follow the queue's order when two
        // threads deliver at once.
        let arrival = clock.seconds()
        if case .audio(let samples) = event {
            guard !samples.isEmpty else { return false }
            guard bufferedSamples + samples.count <= sampleLimit else {
                dropped += samples.count
                return false
            }
            bufferedSamples += samples.count
        }
        items.append(Item(event: event, arrival: arrival, dropped: dropped))
        dropped = 0
        return true
    }

    /// Whether every event has been read.
    var isEmpty: Bool { lock.withLock { items.isEmpty } }

    func next() -> Item? {
        lock.lock()
        defer { lock.unlock() }
        guard head < items.count else { return nil }
        let item = items[head]
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 256 {
            items.removeFirst(head)
            head = 0
        }
        if case .audio(let samples) = item.event { bufferedSamples -= samples.count }
        return item
    }

    /// What was dropped after the last item. Only when `next` has nothing more.
    func takeTrailingDrop() -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard items.isEmpty else { return 0 }
        defer { dropped = 0 }
        return dropped
    }

    /// Drops what is left and ignores everything from now on.
    func close() {
        lock.lock()
        isClosed = true
        items.removeAll()
        head = 0
        lock.unlock()
        wake.finish()
    }
}

/// Cuts incoming audio into 50 ms blocks, 20 levels per second.
struct LevelMeter {
    private let blockSize = PCMFormat.capture.sampleRate / 20
    private var count = 0
    private var peak: Float = 0
    private var sumOfSquares: Double = 0

    mutating func add(_ samples: [Int16], _ emit: (AudioLevel) -> Void) {
        for sample in samples {
            let value = Float(sample) / 32_768
            peak = max(peak, abs(value))
            sumOfSquares += Double(value) * Double(value)
            count += 1
            if count == blockSize {
                emit(AudioLevel(peak: peak, rms: Float((sumOfSquares / Double(count)).squareRoot())))
                self = LevelMeter()
            }
        }
    }
}
