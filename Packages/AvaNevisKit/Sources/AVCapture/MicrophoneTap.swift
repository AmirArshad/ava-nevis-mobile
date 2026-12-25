import AVFAudio
import Foundation

/// What runs on the audio thread: converts and hands over. After `finish` nothing
/// is delivered.
///
/// Installed by `MicrophoneAudioSource`. Kept apart from it so that it is tested
/// without a microphone.
final class MicrophoneTap: @unchecked Sendable {
    private let lock = NSLock()
    private let converter = PCMConverter()
    private var deliver: (@Sendable (AudioSourceEvent) -> Void)?

    init(_ deliver: @escaping @Sendable (AudioSourceEvent) -> Void) { self.deliver = deliver }

    func take(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let deliver else { return }
        do {
            deliver(.audio(try converter.convert(buffer)))
        } catch {
            self.deliver = nil
            deliver(.failed("The microphone's audio could not be converted: \(error.localizedDescription)"))
        }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        if let deliver, let rest = try? converter.flush(), !rest.isEmpty { deliver(.audio(rest)) }
        deliver = nil
    }
}
