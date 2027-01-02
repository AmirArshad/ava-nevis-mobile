import AVCore
import SwiftUI

/// The language pack of one language.
struct SpeechSetupScreen: View {
    let language: String
    var onAgree: () -> Void = {}
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        let device = SettingsDependencies.deviceName
        SetupPage {
            SpeechSetup(language: language, model: SpeechLanguageModel(speech: dependencies.speech, deviceName: device, services: services, preferences: preferences)) {
                // Remembered, so that the pack can be removed also after the language is.
                if !preferences.speechPackLanguages.contains(language) { preferences.speechPackLanguages.append(language) }
                onAgree()
            }
        }
        .navigationTitle("Transcription")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The cards for every state of a language pack.
struct SpeechSetup: View {
    private let language: String
    @State private var model: SpeechLanguageModel
    private let consentStyle: ConsentCardStyle
    private let onAgree: () -> Void
    @State private var confirming = false

    init(language: String, model: SpeechLanguageModel, consentStyle: ConsentCardStyle = .standard, onAgree: @escaping () -> Void = {}) {
        self.language = language
        _model = State(initialValue: model)
        self.consentStyle = consentStyle
        self.onAgree = onAgree
    }

    var body: some View {
        Group {
            if !model.isDeviceSupported {
                InfoCard(
                    title: String(localized: "Apple Speech"),
                    purpose: String(localized: "Recordings on this \(model.deviceName) are unaffected.")
                ) { StatusLine(text: String(localized: "Not available on this \(model.deviceName)"), tone: .warning) }
            } else {
                if let presentation = model.presentation, let descriptor = model.descriptor {
                    let action = presentation.actions.first(where: \.startsDownload)
                    if action == nil, let row = presentation.row { stateCard(presentation, row: row, descriptor: descriptor) }
                    notice
                    if let action {
                        // After a failure the same card says what happened, instead of two that name the pack.
                        ConsentCard(
                            model: descriptor, heading: heading, style: consentStyle, buttonTitle: action.title, status: presentation.row,
                            download: { run(action) }
                        ) {
                            if consentStyle == .onboarding {
                                Text("Apple Speech · Works offline")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AvaTheme.ink)
                            }
                            Text("The system updates this language pack automatically.")
                                .font(.footnote).foregroundStyle(AvaTheme.secondary)
                        }
                    }
                    if presentation.actions.contains(.release) {
                        Button(SpeechLanguagePresentation.Action.release.title, role: .destructive) {
                            Task {
                                await model.lookForWaiting()
                                confirming = true
                            }
                        }
                            .contentButton(.destructive, maxWidth: .infinity)
                    }
                } else {
                    if model.isUnsupported {
                        StatusLine(text: LanguageNames.waits(language, device: model.deviceName), tone: .warning)
                    } else {
                        ProgressView("Checking what is installed").frame(maxWidth: .infinity)
                    }
                    notice
                }
            }
        }
        .task(id: language) { await model.observe(language) }
        .confirmationDialog("Remove this language pack?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Remove language pack", role: .destructive) { run(.release) }
        } message: {
            if model.isWaitedFor {
                Text("Recordings waiting for this language will need the pack again. Recordings and transcripts stay. The system removes the pack when unused.")
            } else {
                Text("Recordings and transcripts stay. The system removes the pack when unused.")
            }
        }
    }

    private var heading: String { ConsentWords.heading(languages: [language]) }

    @ViewBuilder private var notice: some View {
        if let notice = model.notice { StatusLine(text: notice) }
    }

    private func stateCard(
        _ presentation: SpeechLanguagePresentation, row: ModelSetupState, descriptor: ModelDescriptor
    ) -> some View {
        InfoCard(title: model.state == .ready ? String(localized: "Apple Speech · On device") : heading, purpose: descriptor.purpose) {
            ProgressRow(state: row)
            ForEach(presentation.notes, id: \.self) {
                Text($0).font(.footnote).foregroundStyle(AvaTheme.secondary)
            }
            if presentation.actions.contains(.cancel) {
                Button(SpeechLanguagePresentation.Action.cancel.title) { run(.cancel) }.contentButton(.secondary, maxWidth: .infinity)
            }
        }
    }

    private func run(_ action: SpeechLanguagePresentation.Action) {
        let model = model
        let onAgree = onAgree
        // The system can finish the pack in the same moment: it is not taken for the language then.
        if action == .cancel { LanguageSwitches.shared.end(language) }
        Task { await model.perform(action, willDownload: onAgree) }
    }
}
