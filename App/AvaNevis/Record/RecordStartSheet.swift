import SwiftUI

/// What the user reads before the microphone opens: the reminder once, then why
/// the system is about to ask, or how to allow the microphone again.
struct RecordStartSheet: View {
    let model: RecordModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    .frame(maxWidth: 540)
                    .padding()
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(AvaTheme.background)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.dismissStartSheet() }
                        .disabled(model.isAskingForMicrophone)
                }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .interactiveDismissDisabled(model.isAskingForMicrophone)
    }

    @ViewBuilder private var content: some View {
        switch model.startStep {
        case .reminder:
            InfoCard(
                title: String(localized: "Before you record"),
                purpose: String(localized: "Recording other people may need their permission. The law differs from place to place.")
            ) {
                Text("AvaNevis keeps the recording on this \(model.device).").foregroundStyle(AvaTheme.secondary)
                primary("Continue") { await model.acceptReminder() }
            }
        case .microphone:
            InfoCard(
                title: String(localized: "Allow the microphone"),
                purpose: String(localized: "AvaNevis needs the microphone to record. Your \(model.device) asks you next.")
            ) {
                primary("Continue") { await model.askForMicrophone() }
                    .disabled(model.isAskingForMicrophone)
            }
        case .denied:
            InfoCard(
                title: String(localized: "Microphone access is off"),
                purpose: String(localized: "AvaNevis cannot record. Nothing was recorded. Allow the microphone for AvaNevis in Settings. If it cannot be changed there, a restriction on this \(model.device) blocks it.")
            ) {
                SettingsButton()
            }
        case nil:
            EmptyView()
        }
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: AvaTheme.target)
                .foregroundStyle(AvaTheme.background)
        }
        .buttonStyle(.borderedProminent)
        .tint(AvaTheme.accent)
    }
}
