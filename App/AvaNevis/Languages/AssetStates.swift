import AVCore
import AVModels
import Observation

/// What the downloads for languages are doing. It only looks: nothing here downloads.
@MainActor
@Observable
final class AssetStates {
    private(set) var states: [SpeechAsset: ModelSetupState] = [:]
    /// Apple does not say how large its packs are.
    private(set) var sizes: [ModelID: Int64] = [:]

    static func model(of asset: SpeechAsset) -> ModelID? {
        switch asset {
        case .parakeet: ModelCatalogue.parakeetV3
        case .tinyASR(let model): model
        case .appleSpeech: nil
        }
    }

    func bytes(of asset: SpeechAsset) -> Int64? { Self.model(of: asset).flatMap { sizes[$0] } }

    /// `nil` when it is not downloading.
    func progress(of asset: SpeechAsset) -> Double? {
        if case .downloading(_, _, let fraction)? = states[asset] { fraction } else { nil }
    }

    /// Follows each asset until the task is cancelled.
    func follow(_ assets: [SpeechAsset], services: AppServices, speech: (any SpeechLanguageSetup)?) async {
        for model in await services.models.models() { sizes[model.id] = model.downloadSize }
        await withTaskGroup(of: Void.self) { group in
            for asset in Set(assets) {
                group.addTask { [self] in
                    let updates: AsyncStream<ModelSetupState>
                    if let model = await Self.model(of: asset) {
                        updates = await services.models.stateStream(of: model)
                    } else if case .appleSpeech(let language) = asset, let speech {
                        updates = await speech.stateStream(for: language)
                    } else {
                        return
                    }
                    for await state in updates { await set(state, of: asset) }
                }
            }
        }
    }

    private func set(_ state: ModelSetupState, of asset: SpeechAsset) { states[asset] = state }
}
