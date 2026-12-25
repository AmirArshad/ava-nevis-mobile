#if os(iOS)
import AVCore
import AVFAudio
import Foundation

/// Microphone permission. The recorder only reads it; the app asks for it when the
/// user taps.
public enum MicrophonePermission {
    public static var isGranted: Bool { AVAudioApplication.shared.recordPermission == .granted }
    /// Not asked yet: `request` will show the system's dialog.
    public static var isUndetermined: Bool { AVAudioApplication.shared.recordPermission == .undetermined }

    /// Shows the system's dialog the first time. Call it on a user's tap only.
    public static func request() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}

/// The device's microphone.
///
/// Thin on purpose: it opens, closes and reports. When to resume, what a gap is and
/// when to give up is decided in `CaptureRecorder`, where it is tested. Nothing in
/// this file has been run on a device.
///
/// Category `.playAndRecord`: both it and `.record` keep recording with the screen
/// locked when the app has the `audio` background mode, which it has. Apple advises
/// against `.record` unless every other sound must be silenced ("Unless you need to
/// prevent any unexpected sounds from being played, use playAndRecord instead"),
/// and with `.playAndRecord` the user can listen to an earlier recording without a
/// change of category, which would rebuild the route in the middle of a recording.
/// It does not mix with others: another app that starts playing interrupts us, and
/// we hear about it, instead of its sound ending up in the recording.
public final class MicrophoneAudioSource: AudioSource, @unchecked Sendable {
    /// Everything below is touched on this queue only. Starting the engine blocks.
    private let queue = DispatchQueue(label: "AvaNevis.microphone", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var tap: Tap?
    private var input: AudioInputDescriptor?
    private var deliver: (@Sendable (AudioSourceEvent) -> Void)?
    private var sessionObservers: [any NSObjectProtocol] = []
    private var engineObserver: (any NSObjectProtocol)?
    /// We hold the audio session. The system takes it away in an interruption.
    private var sessionIsActive = false
    /// From the first `open` until `shutDown`, also while paused or interrupted.
    private var keepsPlaybackOut = false

    public init() {}

    deinit {
        if keepsPlaybackOut { AudioSessionGate.shared.recordingEnded() }
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
    }

    // MARK: AudioSource

    public func open(
        deliver: @escaping @Sendable (AudioSourceEvent) -> Void
    ) async throws(AudioSourceError) -> AudioInputDescriptor? {
        // Also when it was never asked for: starting the engine would show the
        // system's dialog, and only the app may do that.
        guard MicrophonePermission.isGranted else { throw .permissionDenied }
        return try await onQueue { self.openNow(deliver) }.get()
    }

    public func close() async {
        await onQueue { self.closeNow() }
    }

    public func shutDown() async {
        await onQueue {
            self.closeNow()
            for observer in self.sessionObservers { NotificationCenter.default.removeObserver(observer) }
            self.sessionObservers = []
            self.deliver = nil
            if self.keepsPlaybackOut { AudioSessionGate.shared.recordingEnded() }
            self.keepsPlaybackOut = false
        }
    }

    private func onQueue<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    private func openNow(
        _ deliver: @escaping @Sendable (AudioSourceEvent) -> Void
    ) -> Result<AudioInputDescriptor?, AudioSourceError> {
        if !keepsPlaybackOut { AudioSessionGate.shared.recordingBegins() }
        keepsPlaybackOut = true
        stopEngine()
        self.deliver = deliver
        observeSession()
        do {
            let session = AVAudioSession.sharedInstance()
            let options: AVAudioSession.CategoryOptions = [
                .defaultToSpeaker, .allowBluetoothHFP, .bluetoothHighQualityRecording,
            ]
            // Setting it again would only cause another route change.
            if session.category != .playAndRecord || session.categoryOptions != options {
                try session.setCategory(.playAndRecord, mode: .default, options: options)
            }
            // With calls shown as a banner, only an answered call interrupts, not
            // the ringing. Apple names recording apps as candidates for this.
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            // Without this the system mutes haptics while the microphone is open,
            // and "mark this moment" could not be felt.
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            sessionIsActive = true

            // A new engine each time: after a media services reset the old one is dead,
            // and after a route change its formats are out of date.
            let engine = AVAudioEngine()
            self.engine = engine
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard !session.currentRoute.inputs.isEmpty, format.sampleRate > 0, format.channelCount > 0 else {
                stopEngine()
                return .failure(.unavailable("No microphone is available."))
            }
            let tap = Tap(deliver)
            try tap.install(on: node, format: format)
            self.tap = tap
            engineObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self, id = ObjectIdentifier(engine)] _ in
                // The engine has stopped itself. Apple: do not take it apart in here.
                guard let self else { return }
                queue.async {
                    // It may have been replaced in the meantime.
                    guard let engine = self.engine, ObjectIdentifier(engine) == id else { return }
                    self.reportInput(needsReopen: true)
                }
            }
            engine.prepare()
            try engine.start()
            input = Self.currentInput()
            return .success(input)
        } catch {
            stopEngine()
            return .failure(.unavailable(error.localizedDescription))
        }
    }

    private func closeNow() {
        stopEngine()
        // Not after an interruption: the session is inactive already, and giving it up
        // ourselves might cost us the message that the interruption is over.
        guard sessionIsActive else { return }
        sessionIsActive = false
        // Lets the app whose audio we stopped go on.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func stopEngine() {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        guard let engine else { return }
        if tap != nil { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        tap?.finish()
        tap = nil
        self.engine = nil
    }

    private static func currentInput() -> AudioInputDescriptor? {
        AVAudioSession.sharedInstance().currentRoute.inputs.first.map {
            AudioInputDescriptor(name: $0.portName, portType: $0.portType.rawValue)
        }
    }

    private func reportInput(needsReopen: Bool) {
        guard let engine else { return }
        let now = Self.currentInput()
        // Also when the engine stopped without a word.
        let needsReopen = needsReopen || !engine.isRunning
        guard needsReopen || now != input else { return }
        input = now
        deliver?(.inputChanged(now, needsReopen: needsReopen))
    }

    // MARK: The system's notifications

    private func observeSession() {
        guard sessionObservers.isEmpty else { return }
        let session = AVAudioSession.sharedInstance()
        observe(AVAudioSession.routeChangeNotification, session) { source, _ in source.reportInput(needsReopen: false) }
        observe(AVAudioSession.mediaServicesWereResetNotification, session) { source, _ in
            source.deliver?(.mediaServicesReset)
        }
        if #available(iOS 27, *) {
            // The old notification is deprecated from here on. Its "ended" may never
            // come; these do not depend on the other app.
            observe(AVAudioSession.didBecomeInactiveNotification, session) { source, info in
                if info.wasInterrupted { source.wasInterrupted() }
            }
            observe(AVAudioSession.resumptionRecommendationNotification, session) { source, info in
                source.deliver?(.interruptionEnded(shouldResume: info.shouldResume))
            }
        } else {
            observe(AVAudioSession.interruptionNotification, session) { source, info in
                if info.wasInterrupted {
                    source.wasInterrupted()
                } else if info.interruptionEnded {
                    source.deliver?(.interruptionEnded(shouldResume: info.shouldResume))
                }
            }
        }
    }

    private func wasInterrupted() {
        sessionIsActive = false
        deliver?(.interruptionBegan)
    }

    private func observe(
        _ name: Notification.Name, _ object: AVAudioSession,
        _ handle: @escaping @Sendable (MicrophoneAudioSource, NotificationInfo) -> Void
    ) {
        sessionObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] note in
            // Read here: a Notification must not travel to another thread.
            let info = NotificationInfo(note)
            guard let self else { return }
            queue.async { handle(self, info) }
        })
    }

    /// Not private, for the tests.
    struct NotificationInfo: Sendable {
        var wasInterrupted = false
        var interruptionEnded = false
        var shouldResume = false

        init(_ note: Notification) {
            guard #available(iOS 27, *) else {
                self.init(interruption: note.userInfo)
                return
            }
            self.init(interruption: nil)
            // Our own `setActive(false)` also reports "inactive"; it is no interruption.
            let deactivation = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            wasInterrupted = deactivation?.source == .system
            let resumption = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            shouldResume = resumption?.recommendation == .shouldResume
        }

        /// What `interruptionNotification` carries, the only one before iOS 27.
        init(interruption info: [AnyHashable: Any]?) {
            let type = (info?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            wasInterrupted = type == .began
            interruptionEnded = type == .ended
            let options = info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
        }
    }
}

/// The block on the audio thread: converts and hands over. After `finish` nothing
/// is delivered.
private final class Tap: @unchecked Sendable {
    private let lock = NSLock()
    private let converter = PCMConverter()
    private var deliver: (@Sendable (AudioSourceEvent) -> Void)?

    init(_ deliver: @escaping @Sendable (AudioSourceEvent) -> Void) { self.deliver = deliver }

    func install(on node: AVAudioInputNode, format: AVAudioFormat) throws {
        // The supported range is 100 to 400 ms; short blocks keep the level lively.
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        // Without a format the tap follows the hardware's, which cannot mismatch.
        if #available(iOS 27, *) {
            // Reports a problem as an error; the older call raises an exception.
            try node.installAudioTap(onBus: 0, bufferSize: frames, format: nil) { [self] buffer, _ in
                take(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            node.installTap(onBus: 0, bufferSize: frames, format: nil) { [self] buffer, _ in take(buffer) }
        }
    }

    private func take(_ buffer: AVAudioPCMBuffer) {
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
#endif
