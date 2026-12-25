import AVIntents
import SwiftUI
import WidgetKit

/// The control for Control Center, the Lock Screen and the Action Button.
///
/// It is a button, not a toggle, on purpose. A toggle has to show whether a recording
/// is running, and the system asks this extension for that, in a process of its own.
/// Without an App Group the extension cannot read the app's state, so a toggle could
/// show "on" for a recording that has ended. The button claims nothing.
struct RecordingControl: ControlWidget {
    static let kind = "com.avanevis.control.toggle-recording"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: ToggleRecordingIntent()) {
                Label("Start or Stop Recording", systemImage: "record.circle")
            }
        }
        .displayName("Start or Stop Recording")
        .description("Opens AvaNevis and starts recording. If a recording is open, stops and saves it.")
    }
}
