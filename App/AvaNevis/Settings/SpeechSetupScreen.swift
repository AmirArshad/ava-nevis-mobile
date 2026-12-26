import AVCore
import SwiftUI

struct SpeechSetupScreen: View {
    /// The user came here to choose the engine: agreeing to its download
    /// chooses it.
    var choosesEngine = false
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        let device = SettingsDependencies.deviceName
        SetupPage {
            SpeechSetup(model: SpeechLanguageModel(speech: dependencies.speech, deviceName: device)) {
                if choosesEngine { preferences.transcriptionEngine = .appleSpeech }
            }
        }
        .navigationTitle("Apple Speech")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The language and the cards for every state of its language pack.
struct SpeechSetup: View {
    @State private var model: SpeechLanguageModel
    private let onAgree: () -> Void
    @Environment(AppPreferences.self) private var preferences
    @State private var confirming = false

    init(model: SpeechLanguageModel, onAgree: @escaping () -> Void = {}) {
        _model = State(initialValue: model)
        self.onAgree = onAgree
    }

    private var language: String? { preferences.transcriptionLanguage }

    var body: some View {
        Group {
            if !model.isDeviceSupported {
                InfoCard(
                    title: String(localized: "Apple Speech"),
                    purpose: String(localized: "This \(model.deviceName) can’t run Apple’s on-device speech model. Your recordings are not affected.")
                ) { StatusLine(text: String(localized: "Not available on this \(model.deviceName)"), tone: .warning) }
            } else {
                languageCard
                if let presentation = model.presentation, let descriptor = model.descriptor {
                    let action = presentation.actions.first(where: \.startsDownload)
                    if action == nil, let row = presentation.row { stateCard(presentation, row: row, descriptor: descriptor) }
                    notice
                    if let action {
                        // After a failure the same card says what happened, instead of two that name the pack.
                        ConsentCard(
                            model: descriptor, buttonTitle: action.title, status: presentation.row,
                            download: { onAgree(); run(action) }
                        ) {
                            Text("The language pack stays on this \(model.deviceName) and transcribes only here.")
                                .font(.footnote).foregroundStyle(AvaTheme.secondary)
                        }
                    }
                    let canRelease = presentation.actions.contains(.release)
                    if model.state == .ready || canRelease {
                        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                            if model.state == .ready { EngineUse(engine: .appleSpeech) }
                            if canRelease {
                                Button(SpeechLanguagePresentation.Action.release.title, role: .destructive) { confirming = true }
                                    .contentButton(.destructive, maxWidth: .infinity)
                            }
                        }
                    }
                } else {
                    if !model.hasLoaded || model.descriptor != nil {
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
            Text("Recordings and transcripts stay. iOS deletes the pack later, when no other app uses it.")
        }
    }

    @ViewBuilder private var notice: some View {
        if let notice = model.notice { StatusLine(text: notice) }
    }

    private var languageCard: some View {
        InfoCard(
            title: String(localized: "Language"),
            purpose: String(localized: "Apple Speech needs to know the language, and one language pack for it.")
        ) {
            NavigationLink { LanguageScreen(engine: .appleSpeech) } label: {
                Label(language.map(LanguageNames.name) ?? String(localized: "Choose a language"), systemImage: "globe")
                    .contentLinkLabel(maxWidth: .infinity)
            }
            .contentLink()
            if model.isUnsupported, let language {
                StatusLine(
                    text: String(localized: "Apple Speech doesn’t support \(LanguageNames.name(language)). Your recordings are kept. The AvaNevis desktop app can transcribe more languages, but moving recordings between devices isn’t available yet."),
                    tone: .warning
                )
            }
        }
    }

    private func stateCard(
        _ presentation: SpeechLanguagePresentation, row: ModelSetupState, descriptor: ModelDescriptor
    ) -> some View {
        InfoCard(title: descriptor.name, purpose: descriptor.purpose) {
            ProgressRow(name: String(localized: "Status"), state: row)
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
        Task { await model.perform(action) }
    }
}
