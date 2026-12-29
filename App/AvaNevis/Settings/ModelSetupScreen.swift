import AVCore
import SwiftUI

/// Sets up an engine: Parakeet's download, Apple's language pack, or without an
/// engine the choice between them. Push it or put it in a sheet, inside a
/// `NavigationStack`.
struct ModelSetupScreen: View {
    /// `nil` shows the choice of engines.
    var engine: EngineID?

    var body: some View {
        switch engine {
        case .parakeetV3?: ParakeetSetupScreen()
        case .appleSpeech?: SpeechSetupScreen()
        default: EngineChoiceScreen()
        }
    }
}

/// A scrolling column of cards with a readable width.
struct SetupPage<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.section) { content() }
                .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
        }
        .background(AvaTheme.background)
    }
}

// MARK: - Parakeet

struct ParakeetSetupScreen: View {
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        SetupPage {
            DownloadSetup(model: ModelSetupModel(services: services, dependencies: dependencies, preferences: preferences))
        }
        .navigationTitle("Parakeet v3")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The cards for every state of a downloadable model.
struct DownloadSetup: View {
    @State private var model: ModelSetupModel
    /// Called when a download the user agreed to starts. Not when there turns out to
    /// be no room for it.
    private let onAgree: () -> Void
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirming: ModelSetupPresentation.Action?

    init(model: ModelSetupModel, onAgree: @escaping () -> Void = {}) {
        _model = State(initialValue: model)
        self.onAgree = onAgree
    }

    var body: some View {
        Group {
            if let presentation = model.presentation, model.hasLoaded {
                if presentation.row != nil || presentation.title != nil { stateCard(presentation) }
                if let notice = model.notice { StatusLine(text: notice) }
                if presentation.showsFacts { consentCard(presentation) }
                let maintenance = presentation.actions.filter(\.isMaintenance)
                let isUsable = model.state?.isUsable == true
                if isUsable || !maintenance.isEmpty {
                    VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                        if isUsable {
                            if model.findsSpeakers || model.writesSummaries { ChoiceUse(model: model) } else { EngineUse(engine: .parakeetV3) }
                        }
                        if let blocked = model.removal.blocked, maintenance.contains(where: { $0.isDestructive && $0 != .deletePartial }) {
                            Text(verbatim: blocked).font(.footnote).foregroundStyle(AvaTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        buttons(maintenance.filter { $0 == .deletePartial || !$0.isDestructive || model.removal.blocked == nil })
                    }
                }
            } else {
                ProgressView("Checking what is installed").frame(maxWidth: .infinity)
            }
        }
        .task { await model.observe() }
        // What may be removed follows the choice.
        .onChange(of: preferences.speakerModel) { Task { await model.refresh() } }
        .onChange(of: preferences.summaryWriter) { Task { await model.refresh() } }
        .onChange(of: scenePhase) {
            // The user may have made room in the meantime.
            if scenePhase == .active { Task { await model.refresh() } }
        }
        .confirmationDialog(
            confirmation.title, isPresented: Binding { confirming != nil } set: { if !$0 { confirming = nil } },
            titleVisibility: .visible, presenting: confirming
        ) { action in
            Button(action.title, role: .destructive) { run(action) }
        } message: { _ in
            Text(confirmation.message)
        }
    }

    private var name: String {
        if model.findsSpeakers { return SpeakerModels.name(model.model) }
        if model.writesSummaries { return SummaryModels.name(.downloaded(model.model)) }
        return model.facts?.name ?? "Parakeet v3"
    }

    private var purpose: String? {
        model.writesSummaries ? String(localized: "Makes summaries on this \(model.deviceName).") : model.facts?.purpose
    }

    private func stateCard(_ presentation: ModelSetupPresentation) -> some View {
        InfoCard(
            title: presentation.title ?? name,
            purpose: (presentation.title == nil ? purpose : presentation.notes.first) ?? ""
        ) {
            if let row = presentation.row { ProgressRow(state: row) }
            if let problem = presentation.problem { StatusLine(text: problem, tone: .error) }
            ForEach(presentation.title == nil ? presentation.notes : Array(presentation.notes.dropFirst()), id: \.self) {
                Text($0).font(.footnote.monospacedDigit()).foregroundStyle(AvaTheme.secondary)
            }
            if presentation.showsMobileData, !presentation.showsFacts { mobileDataToggle }
            ForEach(presentation.actions.filter { !$0.startsDownload && !$0.isMaintenance }, id: \.self) { action in
                Button(action.title) { tapped(action) }.contentButton(.secondary, maxWidth: .infinity)
            }
        }
    }

    private func buttons(_ actions: [ModelSetupPresentation.Action]) -> some View {
        ForEach(actions, id: \.self) { action in
            Button(action.title, role: action.isDestructive ? .destructive : nil) { tapped(action) }
                .contentButton(action.isDestructive ? .destructive : .secondary, maxWidth: .infinity)
        }
    }

    @ViewBuilder private func consentCard(_ presentation: ModelSetupPresentation) -> some View {
        if let facts = model.facts, let action = presentation.actions.first(where: \.startsDownload) {
            ConsentCard(
                model: descriptor(facts), buttonTitle: model.title(of: action),
                isEnabled: model.gate == .allowed,
                download: { run(action) }
            ) {
                DownloadFacts(facts: facts, details: model.details, freeBytes: model.freeBytes, deviceName: model.deviceName)
                mobileDataToggle
                gateMessage
            }
        } else {
            StatusLine(text: String(localized: "Download details are missing, so it can’t start."), tone: .warning)
        }
    }

    @ViewBuilder private var gateMessage: some View {
        switch model.gate {
        case .allowed:
            EmptyView()
        case .factsMissing:
            StatusLine(text: String(localized: "Download details are missing, so it can’t start."), tone: .warning)
        case .notEnoughStorage(let needed, let free):
            StatusLine(
                text: String(localized: "Not enough storage. \(ModelSetupPresentation.bytes(needed - free)) more needed."),
                tone: .warning
            )
            Button("Check storage again") { Task { await model.refresh() } }.contentButton(.secondary, maxWidth: .infinity)
        }
    }

    @ViewBuilder private var mobileDataToggle: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Toggle("Use mobile data", isOn: Binding {
                preferences.allowCellularModelDownloads
            } set: { allowed in
                Task { await model.setMobileData(allowed) }
            })
            .tint(AvaTheme.deep)
            if let bytes = model.facts?.downloadBytes {
                Text("The whole download is \(ModelSetupPresentation.bytes(bytes)). When off, it waits for Wi-Fi.")
                    .font(.footnote).foregroundStyle(AvaTheme.secondary)
            }
        }
    }

    private func descriptor(_ facts: ModelFacts) -> ModelDescriptor {
        ModelDescriptor(
            id: model.model, name: name, purpose: model.writesSummaries ? purpose ?? facts.purpose : facts.purpose, kind: .pinnedDownload,
            downloadSize: facts.downloadBytes, source: facts.source,
            revision: facts.revision, license: facts.license, attribution: facts.attribution
        )
    }

    private var confirmation: (title: String, message: String) {
        if confirming == .deletePartial {
            return (
                String(localized: "Delete the partial download?"),
                String(localized: "Deletes downloaded files so far. Recordings and transcripts stay.")
            )
        }
        return (String(localized: "Remove \(name)?"), model.removalMessage)
    }

    private func tapped(_ action: ModelSetupPresentation.Action) {
        switch action {
        case .remove, .deletePartial: confirming = action
        default: run(action)
        }
    }

    /// Not tied to the view: a download goes on when the user leaves the screen.
    private func run(_ action: ModelSetupPresentation.Action) {
        let model = model
        let onAgree = onAgree
        Task { await model.perform(action, willDownload: onAgree) }
    }
}

/// The rest of what must be known before a download.
private struct DownloadFacts: View {
    let facts: ModelFacts
    let details: ModelProgressDetails?
    let freeBytes: Int64?
    let deviceName: String

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            // They belong to the source, which stands right above.
            fact("Revision", facts.revision)
            // The revision of a mirror would stand here, below the one it copies.
            fact("Licence", facts.license)
            if let bytes = facts.downloadBytes {
                fact("Exact size", ModelSetupPresentation.exactBytes(bytes))
            }
            if let details { fact("Free space needed", ModelSetupPresentation.bytes(details.neededBytes)) }
            fact("Free space available", freeBytes.map(ModelSetupPresentation.bytes) ?? String(localized: "Not reported by the system"))
            Text("Stays on this \(deviceName) and is used only here.")
        }
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(AvaTheme.secondary)
    }

    private func fact(_ label: LocalizedStringKey, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { Text(label); Spacer(); Text(value).foregroundStyle(AvaTheme.ink) }
            VStack(alignment: .leading, spacing: 0) { Text(label); Text(value).foregroundStyle(AvaTheme.ink) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// For an installed summary or speaker model: says whether it is the chosen one, and offers it.
private struct ChoiceUse: View {
    let model: ModelSetupModel
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        if model.isChosen {
            StatusLine(
                text: model.writesSummaries ? String(localized: "Chosen for summaries") : String(localized: "Chosen to find speakers"),
                tone: .success
            )
        } else {
            Button(model.writesSummaries ? "Use for summaries" : "Use to find speakers") {
                if model.writesSummaries {
                    ModelChoices.choose(.downloaded(model.model), preferences)
                } else {
                    ModelChoices.chooseSpeakers(model.model, preferences)
                }
            }
            .contentButton(.secondary, maxWidth: .infinity)
        }
    }
}

/// For an installed engine: says whether new recordings use it, and offers it.
struct EngineUse: View {
    let engine: EngineID
    @State private var problem: String?
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            if preferences.transcriptionEngine == engine {
                StatusLine(text: String(localized: "Chosen for new recordings"), tone: .success)
            } else {
                Text("Installed, not chosen for new recordings.").foregroundStyle(AvaTheme.secondary)
                Button("Use for new recordings") { Task { await choose() } }.contentButton(.secondary, maxWidth: .infinity)
            }
            if let problem { StatusLine(text: problem, tone: .warning) }
        }
        .onChange(of: preferences.transcriptionLanguage) { problem = nil }
    }

    private func choose() async {
        let choice = EngineChoiceModel(
            transcription: services.transcription, preferences: preferences, deviceName: SettingsDependencies.deviceName
        )
        problem = switch await choice.choose(engine) {
        case .chosen, .needsSetup: nil
        case .needsLanguage, .unavailable: choice.wording(for: engine).text
        }
    }
}
