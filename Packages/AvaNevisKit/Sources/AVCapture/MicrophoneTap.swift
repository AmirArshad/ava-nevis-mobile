import AVFAudio
import Foundation

/// What runs on the audio thread: converts and hands over. After `finish` nothing
/// is delivered.
///
/// Installed by `MicrophoneAudioSource`. Kept apart from it so that it is tested
/// without a microphone.
final class MicrophoneTap: @unchecked Sendable {
    /// Held only to look at the two values below or to change them, never while audio is
    /// converted or handed over.
    private let state = NSCondition()
    /// `nil` once nothing may be delivered any more.
    private var deliver: (@Sendable (AudioSourceEvent) -> Void)?
    /// A callback, or `finish`, is using the converter and handing over.
    private var isBusy = false
    /// Belongs to whoever has set `isBusy`.
    private let converter = PCMConverter()

    init(_ deliver: @escaping @Sendable (AudioSourceEvent) -> Void) { self.deliver = deliver }

    func take(_ buffer: AVAudioPCMBuffer) {
        guard let deliver = begin(closing: false) else { return }
        do {
            deliver(.audio(try converter.convert(buffer)))
            end()
        } catch {
            // Closed first, so that nothing follows the message.
            state.withLock { self.deliver = nil }
            deliver(.failed("The microphone's audio could not be converted: \(error.localizedDescription)"))
            end()
        }
    }

    /// Waits for a callback that runs, so that its audio comes before what the converter
    /// still holds, and so that nothing comes after this has returned.
    func finish() {
        guard let deliver = begin(closing: true) else { return }
        if let rest = try? converter.flush(), !rest.isEmpty { deliver(.audio(rest)) }
        end()
    }

    /// Takes the converter, one at a time. `nil` when the tap is closed.
    private func begin(closing: Bool) -> (@Sendable (AudioSourceEvent) -> Void)? {
        state.withLock {
            while isBusy, closing || deliver != nil { state.wait() }
            guard let deliver else { return nil }
            if closing { self.deliver = nil }
            isBusy = true
            return deliver
        }
    }

    private func end() {
        state.withLock {
            isBusy = false
            state.broadcast()
        }
    }
}
