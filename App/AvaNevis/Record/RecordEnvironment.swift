import AVCapture
import AVCore
import AVFAudio
import SwiftUI
import UserNotifications

/// What the Record screen takes from the system, so that tests and the debug host
/// never meet a permission dialog or a real microphone.
struct RecordEnvironment: Sendable {
    enum Permission: Sendable { case granted, undetermined, denied }

    var microphonePermission: @MainActor @Sendable () -> Permission
    /// Shows the system's dialog. Called on the user's tap only.
    var requestMicrophone: @MainActor @Sendable () async -> Bool
    /// The microphone the system would use now, when it says so.
    var expectedInput: @MainActor @Sendable () -> AudioInputDescriptor?
    /// The recorder reports storage only during a recording; this is for before.
    var storage: @Sendable (AppDirectories) async -> StorageEstimate?
    /// The user has not been asked about notifications yet.
    var canAskForNotifications: @Sendable () async -> Bool
    /// Shows the system's dialog. Called on the user's tap only.
    var requestNotifications: @Sendable () async -> Bool

    static let live = RecordEnvironment(
        microphonePermission: {
            if MicrophonePermission.isGranted { return .granted }
            return MicrophonePermission.isUndetermined ? .undetermined : .denied
        },
        requestMicrophone: { await MicrophonePermission.request() },
        expectedInput: {
            // Reading the route neither opens the microphone nor asks for anything.
            guard MicrophonePermission.isGranted else { return nil }
            let session = AVAudioSession.sharedInstance()
            guard let port = session.currentRoute.inputs.first ?? session.preferredInput else { return nil }
            return AudioInputDescriptor(name: port.portName, portType: port.portType.rawValue)
        },
        storage: { directories in await Self.estimateStorage(directories) },
        canAskForNotifications: {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined
        },
        requestNotifications: {
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        }
    )

    /// The recorder's own estimate, from the same free-space reading and limits.
    /// Runs away from the main actor because asking the volume can take a moment.
    @concurrent static func estimateStorage(
        _ directories: AppDirectories, provider: any FreeStorageProvider = VolumeFreeStorage()
    ) async -> StorageEstimate? {
        try? FileManager.default.createDirectory(at: directories.captures, withIntermediateDirectories: true)
        guard let free = provider.freeBytes(at: directories.captures) else { return nil }
        let limits = CaptureConfiguration()
        let format = PCMFormat.capture
        let perSecond = Int64(format.sampleRate * format.bytesPerFrame) + limits.encodedBytesPerSecond
        return StorageEstimate(
            freeBytes: free,
            remainingRecordingTime: Double(max(0, free - limits.storageReserve)) / Double(perSecond)
        )
    }
}

/// What the app does when the user wants to see a saved recording.
struct OpenRecordingAction {
    let handler: @MainActor (RecordingID) -> Void
    @MainActor func callAsFunction(_ id: RecordingID) { handler(id) }
}

/// Counts the captures that are kept because they are damaged. `Recorder` does not
/// have them; `CaptureRecorder.damagedCaptures()` does.
struct DamagedCaptureCounter: Sendable {
    let count: @Sendable () async -> Int
}

extension EnvironmentValues {
    @Entry var openRecording: OpenRecordingAction?
    @Entry var damagedCaptures: DamagedCaptureCounter?
}

extension View {
    /// Supplies "Open in History". Without it the buttons are not shown.
    func onOpenRecording(_ handler: @escaping @MainActor (RecordingID) -> Void) -> some View {
        environment(\.openRecording, OpenRecordingAction(handler: handler))
    }

    /// Supplies the number of damaged captures for the note on the recovery sheet.
    func damagedCaptureCount(_ count: @escaping @Sendable () async -> Int) -> some View {
        environment(\.damagedCaptures, DamagedCaptureCounter(count: count))
    }
}
