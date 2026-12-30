import AVCore
import Observation
import SwiftUI

/// Deleting a language, the same from a swipe, an accessibility action and the button. Where
/// an installed model was only for it, the person says first whether that goes too, and the
/// language stays as it is until then.
@MainActor
@Observable
final class LanguageDeletion {
    /// Whose languages they are and what may be removed.
    struct Context {
        /// The saved ones, or the draft of first launch.
        var settings: Binding<LanguageSettings>
        var services: AppServices
        var dependencies: SettingsDependencies
        var preferences: AppPreferences
    }

    struct Question: Equatable {
        var language: String
        var asset: SpeechAsset
        /// `nil` for Apple's packs.
        var bytes: Int64?

        private var isPack: Bool { if case .appleSpeech = asset { true } else { false } }

        var title: String {
            isPack
                ? String(localized: "Remove the \(LanguageNames.name(language)) language pack too?")
                : String(localized: "Remove \(LanguageDeletion.name(asset)) too?")
        }

        var message: String {
            isPack
                ? String(localized: "No other language needs this language pack. Apple doesn’t report its size. The system removes it once no other app needs it. Recordings and transcripts stay.")
                : String(localized: "No other language needs this model. Recordings and transcripts stay.")
        }

        var both: String {
            guard let bytes else {
                return isPack ? String(localized: "Delete language, remove pack") : String(localized: "Delete language, remove model")
            }
            return String(localized: "Delete language, remove model (\(ImportWording.size(bytes)))")
        }

        var keep: String {
            isPack ? String(localized: "Delete language, keep pack") : String(localized: "Delete language, keep model")
        }
    }

    private(set) var question: Question?
    /// Why nothing was deleted.
    private(set) var notice: String?
    @ObservationIgnored private var isRemoving = false

    nonisolated static func name(_ asset: SpeechAsset) -> String {
        switch asset {
        case .parakeet: "Parakeet v3"
        case .tinyASR: "TinyASR"
        case .appleSpeech: "Apple Speech"
        }
    }

    func delete(_ language: String, _ context: Context) async {
        guard !isRemoving else { return }
        notice = nil
        guard let asset = await leftover(language, context) else { return remove(language, context) }
        question = await ask(language, asset, context)
    }

    func cancel() { question = nil }

    func keepModel(_ asked: Question, _ context: Context) {
        question = nil
        remove(asked.language, context)
    }

    /// Looks again first: a model that something needs by now stays.
    func deleteBoth(_ asked: Question, _ context: Context) async {
        question = nil
        guard !isRemoving, context.settings.wrappedValue.languages.contains(asked.language) else { return }
        isRemoving = true
        defer { isRemoving = false }
        let speech = context.dependencies.speech
        let now = await leftover(asked.language, context)
        if now == asked.asset {
            if let problem = await removeModel(asked.asset, context) {
                notice = problem
                return
            }
        } else if let now {
            // Another model was chosen for it meanwhile.
            question = await ask(asked.language, now, context)
            return
        } else if await AssetUse.isInstalled(asked.asset, services: context.services, speech: speech) {
            notice = String(localized: "\(Self.name(asked.asset)) is needed again. The language was kept.")
            return
        }
        remove(asked.language, context)
    }

    /// Looks again when the languages change meanwhile: two that share a model and are deleted
    /// one right after the other would each leave it to the other.
    private func leftover(_ language: String, _ context: Context) async -> SpeechAsset? {
        while true {
            let settings = context.settings.wrappedValue
            let asset = await AssetUse.leftover(
                byRemoving: language, from: settings, services: context.services,
                preferences: context.preferences, speech: context.dependencies.speech
            )
            if context.settings.wrappedValue == settings { return asset }
        }
    }

    private func ask(_ language: String, _ asset: SpeechAsset, _ context: Context) async -> Question {
        let model = AssetStates.model(of: asset)
        let bytes = await context.services.models.models().first { $0.id == model }?.downloadSize
        return Question(language: language, asset: asset, bytes: bytes)
    }

    private func remove(_ language: String, _ context: Context) {
        LanguageSwitches.shared.end(language)
        context.settings.wrappedValue.remove(language)
    }

    /// The removal that the setup pages use, so that running work is safe from it.
    /// - Returns: `nil` when it is removed, else what to say.
    private func removeModel(_ asset: SpeechAsset, _ context: Context) async -> String? {
        if let model = AssetStates.model(of: asset) {
            let setup = ModelSetupModel(
                model: model, services: context.services, dependencies: context.dependencies, preferences: context.preferences
            )
            await setup.perform(.remove)
            if await context.services.models.state(of: model) == .notInstalled { return nil }
            return languageKept(setup.notice ?? String(localized: "The model couldn’t be removed."))
        }
        guard case .appleSpeech(let language) = asset else { return nil }
        let watch = ReleaseWatch(context.dependencies.speech)
        let pack = SpeechLanguageModel(speech: watch, deviceName: SettingsDependencies.deviceName, services: context.services, preferences: context.preferences)
        let following = Task { await pack.observe(language) }
        defer { following.cancel() }
        for await hasLoaded in Observations({ pack.hasLoaded }) where hasLoaded { break }
        await pack.perform(.release)
        if await watch.hasReleased { return nil }
        return languageKept(pack.notice ?? String(localized: "The language pack couldn’t be removed."))
    }

    private func languageKept(_ why: String) -> String { why + " " + String(localized: "The language was kept.") }
}

/// Tells whether the release that was asked for reached the system: its guard can hold it back.
private actor ReleaseWatch: SpeechLanguageSetup {
    private let speech: any SpeechLanguageSetup
    nonisolated let isDeviceSupported: Bool
    private(set) var hasReleased = false

    init(_ speech: any SpeechLanguageSetup) {
        self.speech = speech
        isDeviceSupported = speech.isDeviceSupported
    }

    func descriptor(for language: String) async -> ModelDescriptor? { await speech.descriptor(for: language) }
    func stateStream(for language: String) async -> AsyncStream<ModelSetupState> { await speech.stateStream(for: language) }
    func install(language: String) async throws(ModelSetupError) { try await speech.install(language: language) }
    func cancel(language: String) async { await speech.cancel(language: language) }

    func release(language: String) async {
        await speech.release(language: language)
        hasReleased = true
    }
}

extension View {
    /// The question about the model, at the control that started the deletion.
    func deletionQuestion(_ deletion: LanguageDeletion, for language: String, _ context: LanguageDeletion.Context) -> some View {
        let asked = deletion.question.flatMap { $0.language == language ? $0 : nil }
        return confirmationDialog(
            asked?.title ?? "", isPresented: Binding { asked != nil } set: { if !$0 { deletion.cancel() } },
            titleVisibility: .visible, presenting: asked
        ) { question in
            Button(question.both, role: .destructive) { Task { await deletion.deleteBoth(question, context) } }
            Button(question.keep) { deletion.keepModel(question, context) }
            Button("Cancel", role: .cancel) { deletion.cancel() }
        } message: { question in
            Text(question.message)
        }
    }
}
