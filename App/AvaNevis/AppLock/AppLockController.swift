import AVCore
import AVIntents
import SwiftUI

/// The optional app lock, one for the whole app.
///
/// Rules:
/// - Turning it on needs one successful authentication. Turning it off happens
///   inside the unlocked app and needs none.
/// - A fresh launch starts locked. Once every window has left the screen for
///   `gracePeriod` or longer, the next return is locked.
/// - The clock is monotonic, so changing the device's time does not help.
/// - The lock never touches a recording. The cover says that a recording is in
///   progress and for how long, and has Stop: no title, no waveform, no other
///   control. What is allowed from outside the app is in `RecordingStartAccess`.
/// - If the device's passcode was removed there is nothing to authenticate
///   with. The app stays locked and says how to get back in.
@MainActor
@Observable
final class AppLockController {
    /// Long enough to answer a message, short enough for a phone left on a table.
    static let gracePeriod: Duration = .seconds(15)

    private let preferences: AppPreferences
    private let authenticator: any DeviceOwnerAuthenticating
    private let grace: Duration
    private let now: @MainActor () -> ContinuousClock.Instant

    private(set) var isLocked: Bool
    private(set) var isAuthenticating = false
    /// Why the last attempt did not work.
    private(set) var message: String?
    /// What the recorder says, for the cover. Set by the root modifier.
    var recorderStatus: RecorderStatus?
    private(set) var isStoppingRecording = false
    /// How the Stop on the cover went. Never a title.
    private(set) var stopResult: StopResult?
    /// The last window left the screen.
    @ObservationIgnored var onLeavingApp: (@MainActor () -> Void)?
    /// The user unlocked the app.
    @ObservationIgnored var onUnlock: (@MainActor () -> Void)?

    @ObservationIgnored private var windowsOnScreen: Set<ObjectIdentifier> = []
    @ObservationIgnored private var leftAt: ContinuousClock.Instant?
    /// The system's prompt takes the app out of the active state and back. One
    /// automatic prompt per lock, or a cancelled prompt would return forever.
    @ObservationIgnored private var hasPrompted = false

    init(
        preferences: AppPreferences,
        authenticator: any DeviceOwnerAuthenticating = DeviceOwnerAuthenticator(),
        gracePeriod: Duration = AppLockController.gracePeriod,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.preferences = preferences
        self.authenticator = authenticator
        grace = gracePeriod
        self.now = now
        isLocked = preferences.appLockEnabled
    }

    var isEnabled: Bool { preferences.appLockEnabled }
    var method: AuthenticationMethod { authenticator.method() }

    // MARK: Setting

    @discardableResult
    func enable() async -> Bool {
        guard !isEnabled else { return true }
        guard await authenticate(reason: String(localized: "Turn on the app lock")) else { return false }
        preferences.appLockEnabled = true
        return true
    }

    func disable() {
        guard !isLocked else { return }
        preferences.appLockEnabled = false
        message = nil
    }

    // MARK: Unlocking

    func unlock() async {
        guard isLocked, await authenticate(reason: String(localized: "Open AvaNevis")) else { return }
        isLocked = false
        stopResult = nil
        onUnlock?()
    }

    /// Called when a window becomes active.
    func promptOnce() async {
        guard isLocked, !hasPrompted, !isAuthenticating else { return }
        hasPrompted = true
        await unlock()
    }

    // MARK: The recording

    struct StopResult: Equatable {
        var text: String
        var isSaved: Bool
    }

    /// Stops and saves from the cover, with the same command and the same words as
    /// the Live Activity and Siri.
    func stopRecording(with commands: RecordingCommands) async {
        guard isLocked, !isStoppingRecording, CoverRecordingStatus(recorderStatus)?.canStop == true else { return }
        isStoppingRecording = true
        defer { isStoppingRecording = false }
        stopResult = nil
        do {
            let reply = try await commands.stop()
            stopResult = StopResult(text: String(localized: reply.text), isSaved: reply.savedDuration != nil)
        } catch let error as RecordingIntentError {
            stopResult = StopResult(text: String(localized: error.localizedStringResource), isSaved: false)
        } catch {
            stopResult = StopResult(text: String(localized: RecordingIntentError.notStopped.localizedStringResource), isSaved: false)
        }
    }

    private func authenticate(reason: String) async -> Bool {
        guard !isAuthenticating else { return false }
        isAuthenticating = true
        defer { isAuthenticating = false }
        message = nil

        var outcome = AuthenticationOutcome.unavailable
        let method = authenticator.method()
        if case .biometrics = method {
            outcome = await authenticator.authenticate(with: .biometrics, reason: reason)
        }
        // The user asked for the passcode, or biometrics are off or locked out.
        if outcome == .unavailable, method != .none {
            outcome = await authenticator.authenticate(with: .biometricsOrPasscode, reason: reason)
        }
        switch outcome {
        case .success:
            return true
        case .cancelled:
            return false
        case .failed:
            message = String(localized: "That didn’t work. Try again.")
        case .unavailable:
            message = String(localized: "No device passcode set. Add one in Settings, then try again.")
        }
        return false
    }

    // MARK: Windows

    /// Locked, or away with the lock on: whether it locks is only decided on the return.
    var isClosed: Bool { isLocked || (isEnabled && leftAt != nil) }

    func windowEntered(_ id: ObjectIdentifier) {
        if windowsOnScreen.isEmpty, let leftAt, isEnabled, now() - leftAt >= grace { lock() }
        leftAt = nil
        windowsOnScreen.insert(id)
    }

    func windowLeft(_ id: ObjectIdentifier) {
        guard windowsOnScreen.remove(id) != nil, windowsOnScreen.isEmpty else { return }
        leftAt = now()
        // The next return may prompt again.
        hasPrompted = false
        onLeavingApp?()
    }

    private func lock() {
        guard !isLocked else { return }
        isLocked = true
        hasPrompted = false
        message = nil
        stopResult = nil
    }
}

/// What the cover says about the recorder. Never a title or any content.
struct CoverRecordingStatus: Hashable {
    var text: String
    var tone: StatusLine.Tone
    var symbol: String?
    var elapsed: TimeInterval
    /// The microphone session is open and not on its way out.
    var canStop: Bool

    init?(_ status: RecorderStatus?) {
        guard let status else { return nil }
        elapsed = status.capturedDuration
        canStop = [.recording, .paused, .interrupted].contains(status.phase)
        switch status.phase {
        case .idle, .cancelling:
            return nil
        case .starting:
            (text, tone, symbol) = (String(localized: "Starting a recording"), .neutral, "mic")
        case .recording where !status.audioArriving || status.warnings.contains(.noAudioArriving):
            (text, tone) = (String(localized: "No audio arriving"), .warning)
        case .recording:
            (text, tone) = (String(localized: "Recording in progress"), .recording)
        case .paused:
            (text, tone, symbol) = (String(localized: "Recording paused"), .neutral, "pause.circle")
        case .interrupted:
            (text, tone) = (String(localized: "Recording interrupted"), .warning)
        case .stopping:
            (text, tone, symbol) = (String(localized: "Saving the recording"), .neutral, "square.and.arrow.down")
        }
    }
}
