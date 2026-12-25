import AVIntents
import AppIntents

/// The shortcuts that exist without any setup: in Siri, Spotlight, the Shortcuts app
/// and the list of the Action Button.
///
/// The phrases are a published contract. Add new ones; do not change or remove one
/// that has shipped.
struct AvaNevisShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleRecordingIntent(),
            phrases: [
                "Toggle recording in \(.applicationName)",
                "Toggle \(.applicationName)",
            ],
            shortTitle: "Start or Stop Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: StartRecordingIntent(),
            phrases: [
                "Start recording with \(.applicationName)",
                "Start a recording in \(.applicationName)",
                "Record with \(.applicationName)",
            ],
            shortTitle: "Start Recording",
            systemImageName: "mic"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: [
                "Stop recording with \(.applicationName)",
                "Stop the \(.applicationName) recording",
            ],
            shortTitle: "Stop Recording",
            systemImageName: "stop.circle"
        )
        AppShortcut(
            intent: PauseRecordingIntent(),
            phrases: ["Pause recording in \(.applicationName)", "Pause the \(.applicationName) recording"],
            shortTitle: "Pause Recording",
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: ResumeRecordingIntent(),
            phrases: ["Resume recording in \(.applicationName)", "Resume the \(.applicationName) recording"],
            shortTitle: "Resume Recording",
            systemImageName: "play.circle"
        )
        AppShortcut(
            intent: MarkMomentIntent(),
            phrases: ["Mark this moment in \(.applicationName)", "Mark this in \(.applicationName)"],
            shortTitle: "Mark This Moment",
            systemImageName: "bookmark"
        )
    }
}
