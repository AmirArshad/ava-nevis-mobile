import AVCore
import AVModels
import FoundationModels
import SwiftUI

/// What the page about summaries offers. Pure.
struct SetupSummaries: Equatable {
    /// The button at the bottom.
    enum Main: Equatable {
        case chooseLanguage, done, useApple, use(ModelID)
        /// The card of the download has it.
        case none
    }

    /// Nobody knows yet what could be offered.
    var needsLanguage = false
    /// Makes summaries now, in this language.
    var current: SummaryWriter?
    /// The system's model works here, and another one is chosen.
    var offersApple = false
    /// Why the system's model, which is chosen, makes none.
    var notice: AppleModelNotice?
    /// Agreed to and on its way.
    var arriving: ModelID?
    /// The one downloaded model to set up or to take. None while a choice works or Apple's would.
    var suggestion: ModelID?
    /// Why none is offered.
    var explanation: String?

    /// - Parameters:
    ///   - kept: a download agreed to on this page. A failure stays where it happened.
    ///   - apple: for this language, on this device.
    ///   - states: of the downloadable models, as far as they are known.
    @MainActor init(
        language: String?, writer: SummaryWriter, wanted: ModelID?, kept: ModelID? = nil, apple: SummaryAvailability,
        fit: SummaryModelFit, states: [ModelID: ModelSetupState]
    ) {
        guard let language else {
            needsLanguage = true
            return
        }
        func isUsable(_ model: ModelID) -> Bool { fit == .fits && states[model]?.isUsable == true }
        arriving = [wanted, writer.downloadedModel].compactMap(\.self).first { states[$0]?.isArriving == true }
        let works = writer.downloadedModel.map(isUsable) ?? (apple == .ready)
        if works { current = writer }
        guard !works, arriving == nil else { return }
        offersApple = apple == .ready && kept == nil
        if offersApple { return }
        notice = AppleModelNotice(apple)
        guard fit == .fits else {
            explanation = SummaryModels.explanation(fit)
            return
        }
        // For Persian the one that writes it well comes before one that happens to be here.
        let ordered = SummaryModels.ordered(for: language)
        let here = LanguageNames.base(language) == "fa" ? nil : ordered.first(where: isUsable)
        suggestion = kept ?? wanted ?? writer.downloadedModel ?? here ?? ordered.first
    }

    func main(_ states: [ModelID: ModelSetupState]) -> Main {
        if needsLanguage { return .chooseLanguage }
        if current != nil || arriving != nil { return .done }
        if offersApple { return .useApple }
        guard let suggestion else { return .done }
        return states[suggestion]?.isUsable == true ? .use(suggestion) : .none
    }
}

/// What the device says about its own summary model and its memory. Replaced in previews.
struct SummaryProbe: Sendable {
    var fit = SummaryModelFit.thisDevice
    /// `nil`: the app's own question to the system.
    var apple: (@Sendable () async -> SummaryAvailability)?

    /// Whether the system's model works for `language`.
    @MainActor func readApple(for language: String?, service: any SummaryService) async -> SummaryAvailability {
        if let apple { return await apple() }
        if let problem = await SummaryModels.appleProblem(service) { return problem }
        guard let language, !SystemLanguageModel.default.supportsLocale(Locale(identifier: language)) else { return .ready }
        return .unsupportedLanguage(language)
    }
}

extension EnvironmentValues {
    @Entry var summaryProbe = SummaryProbe()
}

struct SummariesStep: View {
    /// Of the recording the page was opened from. `nil`: the usual one.
    var language: String?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        SummariesPage(recordingLanguage: language, rows: ModelCatalogue.summaryModels.map {
            ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
        })
    }
}

private struct SummariesPage: View {
    let recordingLanguage: String?
    @State var rows: [ModelSetupModel]
    @State private var apple: SummaryAvailability?
    @State private var kept: ModelID?
    @State private var isChoosingLanguage = false
    @State private var showsOthers = false
    /// Counts the taps on "Check again".
    @State private var checks = 0
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.summaryProbe) private var probe
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    private struct Question: Equatable {
        var isActive: Bool
        var language: String?
        var checks: Int
    }

    private var language: String? { recordingLanguage ?? preferences.languages.usual }
    private var device: String { SettingsDependencies.deviceName }
    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }
    private var states: [ModelID: ModelSetupState] {
        Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.state.map { (row.model, $0) } })
    }

    private var content: SetupSummaries? {
        apple.map {
            SetupSummaries(
                language: language, writer: preferences.summaryWriter, wanted: preferences.wantedSummaryModel,
                kept: kept, apple: $0, fit: probe.fit, states: states
            )
        }
    }

    var body: some View {
        let content = content
        SetupFrame(.summaries, title: String(localized: "Summaries"), isOptional: true, action: content.flatMap(action)) {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                Text("Make a summary on this \(device) whenever you choose.").foregroundStyle(AvaTheme.secondary)
                if flow != nil {
                    TransferRow(SetupTransfers.items(preferences, on: .summaries))
                    if let id = preferences.tryOutRecording { TryOutLinkRow(id: id).id(id) }
                }
            }
            if let content { choices(content) } else { ProgressView("Checking what is installed").frame(maxWidth: .infinity) }
        }
        .languageSheet(isPresented: $isChoosingLanguage, selection: preferences.languages.usual) {
            SetupLanguages.save($0, in: preferences)
        }
        .sheet(isPresented: $showsOthers) {
            NavigationStack {
                SummaryModelScreen(fit: probe.fit, readApple: othersApple)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsOthers = false } } }
            }
        }
        // What is chosen there is what the page is about.
        .onChange(of: preferences.summaryWriter) { kept = nil }
        .onChange(of: preferences.wantedSummaryModel) { if let wanted = preferences.wantedSummaryModel { kept = wanted } }
        .task {
            await withTaskGroup(of: Void.self) { group in
                // Not as rows: a card takes its model from here, with the free space.
                for row in rows { group.addTask { await row.observe() } }
            }
        }
        // Again after a visit to the Settings app.
        .task(id: Question(isActive: scenePhase == .active, language: language, checks: checks)) {
            let found = await probe.readApple(for: language, service: services.summaryService)
            if !Task.isCancelled { apple = found }
        }
    }

    @ViewBuilder private func choices(_ content: SetupSummaries) -> some View {
        if let writer = content.current {
            SetupCard {
                ModelRow(
                    name: writer == .apple ? SummaryModels.name(writer) : String(localized: "Summaries"),
                    detail: writer == .apple ? String(localized: "On device") : nil
                ) {
                    MarkLine.inUse.font(AvaTheme.metadata)
                }
            }
        }
        if content.offersApple {
            SetupCard {
                ModelRow(name: SummaryModels.name(.apple), detail: SummaryModels.lead(.apple)) {
                    MarkLine.onDevice(spoken: String(localized: "On device")).font(AvaTheme.metadata)
                }
            }
        }
        if let notice = content.notice {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                StatusLine(text: notice.reason, tone: .warning)
                if let directions = notice.directions {
                    Text(directions).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true).besideRowSymbol()
                }
                if notice.canCheckAgain { Button("Check again") { checks += 1 }.contentButton(.secondary) }
            }
        }
        // One place for both: the consent stays the same card while the download is on its way.
        if let model = content.arriving ?? content.suggestion, let row = rows.first(where: { $0.model == model }) {
            if row.state?.isUsable == true {
                SetupCard {
                    ModelRow(name: String(localized: "Summaries")) {
                        MarkLine.onDevice(spoken: String(localized: "Installed on this \(device), not in use")).font(AvaTheme.metadata)
                    }
                }
            } else {
                SetupConsent(model: row) { kept = model }
            }
        }
        if let explanation = content.explanation { Text(verbatim: explanation).foregroundStyle(AvaTheme.secondary) }
        // Where nothing fits, there are none.
        if !content.needsLanguage, probe.fit == .fits {
            Button("Other options") { showsOthers = true }.contentButton(.quiet)
        }
    }

    /// Without the language, which its list knows nothing about.
    private var othersApple: (@Sendable () async -> SummaryAvailability?)? {
        guard let apple = probe.apple else { return nil }
        return {
            let found = await apple()
            return found == .ready ? nil : found
        }
    }

    private func action(_ content: SetupSummaries) -> SetupAction? {
        switch content.main(states) {
        case .none: nil
        case .done: advance.action(from: .summaries)
        case .chooseLanguage: SetupAction(title: String(localized: "Choose language")) { isChoosingLanguage = true }
        case .useApple:
            SetupAction(title: String(localized: "Use Apple Intelligence")) {
                ModelChoices.choose(.apple, preferences)
                advance(from: .summaries)
            }
        case .use(let model):
            SetupAction(title: String(localized: "Use for summaries")) {
                ModelChoices.choose(.downloaded(model), preferences)
                advance(from: .summaries)
            }
        }
    }
}
