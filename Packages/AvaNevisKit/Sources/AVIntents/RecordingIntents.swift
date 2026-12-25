import AVCore
import AppIntents
import Foundation

// The type names below are a published contract: saved shortcuts, the Action
// Button and controls on people's devices find an intent by its name.
//
// Which process runs them. The widget extension links this module because its
// buttons name these types, but it has no recorder. Apple, "Adding interactivity to
// widgets and Live Activities": "If you adopt the LiveActivityIntent or
// AudioPlaybackIntent protocol, the system runs the app intent in the app's
// process." So every intent that works on a running recording is a
// `LiveActivityIntent`. Start is not: it has `.foreground`, which also runs in the
// app. From iOS 27 on, `allowedExecutionTargets` says the same thing outright.
//
// None is an `AudioRecordingIntent`. That protocol makes the system stop the audio
// when no Live Activity is running, so a user who has turned Live Activities off
// would lose the rest of the recording.
//
// There is no `AppIntentsPackage`: this module is linked statically, so its metadata
// is already in both targets, and the build warns about naming it a second time.

public struct StartRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Start Recording"
    public static let description = IntentDescription(
        "Opens AvaNevis and starts recording with the microphone. If a recording is already open, nothing changes."
    )
    /// The microphone can only be opened in the foreground, so the app comes first.
    public static let supportedModes: IntentModes = .foreground

    @Parameter(
        title: "Audio Only",
        description: "Save the audio and do not transcribe it. Leave empty to use your setting in AvaNevis."
    )
    public var audioOnly: Bool?

    @Dependency private var commands: RecordingCommands

    public static var parameterSummary: some ParameterSummary {
        Summary("Start recording") { \.$audioOnly }
    }

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: IntentDialog(await commands.start(audioOnly: audioOnly).text))
    }
}

public struct StopRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Stop Recording"
    public static let description = IntentDescription(
        "Stops the recording and saves it.", resultValueName: "Duration"
    )
    public static let supportedModes: IntentModes = .background

    @Dependency private var commands: RecordingCommands

    public static var parameterSummary: some ParameterSummary { Summary("Stop and save the recording") }

    public init() {}

    /// Returns the length of the saved recording, or nothing when none was saved.
    public func perform() async throws -> some IntentResult & ReturnsValue<Measurement<UnitDuration>?> & ProvidesDialog {
        let reply = try await commands.stop()
        return .result(
            value: reply.savedDuration.map { Measurement(value: $0, unit: UnitDuration.seconds) },
            dialog: IntentDialog(reply.text)
        )
    }
}

public struct PauseRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Pause Recording"
    public static let description = IntentDescription("Pauses the recording. Nothing is recorded until you resume.")
    public static let supportedModes: IntentModes = .background

    @Dependency private var commands: RecordingCommands

    public static var parameterSummary: some ParameterSummary { Summary("Pause the recording") }

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: IntentDialog(try await commands.pause().text))
    }
}

public struct ResumeRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Resume Recording"
    public static let description = IntentDescription(
        "Continues a paused recording. Opens AvaNevis if the microphone is not available in the background."
    )
    public static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Dependency private var commands: RecordingCommands

    public static var parameterSummary: some ParameterSummary { Summary("Resume the recording") }

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let reply = try await commands.resume {
            try await openApp(orAsk: "Open AvaNevis to continue recording")
        }
        return .result(dialog: IntentDialog(reply.text))
    }
}

public struct MarkMomentIntent: AppIntent {
    public static let title: LocalizedStringResource = "Mark This Moment"
    public static let description = IntentDescription("Marks the current position in the recording.")
    public static let supportedModes: IntentModes = .background

    @Dependency private var commands: RecordingCommands

    public static var parameterSummary: some ParameterSummary { Summary("Mark this moment in the recording") }

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: IntentDialog(await commands.mark().text))
    }
}

/// One press starts, the next one stops and saves. For the Action Button and
/// Control Center.
public struct ToggleRecordingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Start or Stop Recording"
    public static let description = IntentDescription(
        "Opens AvaNevis and starts recording. If a recording is open, stops and saves it instead."
    )
    /// Stopping needs no app on screen; starting brings it to the front first.
    public static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Dependency private var commands: RecordingCommands

    public static var parameterSummary: some ParameterSummary { Summary("Start or stop recording") }

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let reply = try await commands.toggle {
            try await openApp(orAsk: "Open AvaNevis to start recording")
        }
        return .result(dialog: IntentDialog(reply.text))
    }
}

extension AppIntent {
    /// Brings the app to the foreground, or throws the request the system shows where
    /// it cannot do that by itself (voice only, for example).
    fileprivate func openApp(orAsk dialog: IntentDialog) async throws {
        let mode = systemContext.currentMode
        guard mode != .foreground else { return }
        guard mode.canContinueInForeground else { throw needsToContinueInForegroundError(dialog) }
        // Pressing the button was the decision; do not ask again.
        try await continueInForeground(alwaysConfirm: false)
    }
}

#if os(iOS)
extension StopRecordingIntent: LiveActivityIntent {}
extension PauseRecordingIntent: LiveActivityIntent {}
extension ResumeRecordingIntent: LiveActivityIntent {}
extension MarkMomentIntent: LiveActivityIntent {}
extension ToggleRecordingIntent: LiveActivityIntent {}
#endif

@available(iOS 27.0, macOS 27.0, *)
extension StartRecordingIntent { public static var allowedExecutionTargets: IntentExecutionTargets { .main } }
@available(iOS 27.0, macOS 27.0, *)
extension StopRecordingIntent { public static var allowedExecutionTargets: IntentExecutionTargets { .main } }
@available(iOS 27.0, macOS 27.0, *)
extension PauseRecordingIntent { public static var allowedExecutionTargets: IntentExecutionTargets { .main } }
@available(iOS 27.0, macOS 27.0, *)
extension ResumeRecordingIntent { public static var allowedExecutionTargets: IntentExecutionTargets { .main } }
@available(iOS 27.0, macOS 27.0, *)
extension MarkMomentIntent { public static var allowedExecutionTargets: IntentExecutionTargets { .main } }
@available(iOS 27.0, macOS 27.0, *)
extension ToggleRecordingIntent { public static var allowedExecutionTargets: IntentExecutionTargets { .main } }
