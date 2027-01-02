import AVCore
import AVModels
import Observation

/// What the downloads for languages are doing. It only looks: nothing here downloads.
@MainActor
@Observable
final class AssetStates {
    /// To the whole percent: no page that reads them shows bytes, and every write draws each row
    /// of a recording that waits for text again.
    private(set) var states: [SpeechAsset: ModelSetupState] = [:]
    /// The system makes the model of Parakeet ready for this device, once after its download.
    private(set) var isPreparing = false
    /// Models of which a part has arrived and nothing downloads it.
    private(set) var partly: Set<SpeechAsset> = []
    /// Whether each asset of a `follow` with patience has said how it stands.
    private(set) var hasAllFirstStates = false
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

    /// What tells the state of `asset`, starting with the current one. `nil`: nothing does.
    static func stream(
        of asset: SpeechAsset, services: AppServices, speech: (any SpeechLanguageSetup)?
    ) async -> AsyncStream<ModelSetupState>? {
        if let model = model(of: asset) { return await services.models.stateStream(of: model) }
        guard case .appleSpeech(let language) = asset, let speech else { return nil }
        return await speech.stateStream(for: language)
    }

    /// Whether it is here now: there is nothing to agree to.
    static func isUsable(_ asset: SpeechAsset, services: AppServices, speech: (any SpeechLanguageSetup)?) async -> Bool {
        guard let states = await stream(of: asset, services: services, speech: speech) else { return false }
        for await state in states { return state.isUsable }
        return false
    }

    /// Follows each asset until the task is cancelled.
    /// - Parameters:
    ///   - details: asked about a model that is not installed, to tell whether a part of it
    ///     is here.
    ///   - tracksPreparing: also whether Parakeet is being made ready. Only `shown` says so.
    ///   - patience: for a long list. The first states are written in one go, when all have
    ///     arrived or this returns, whichever is first. `nil`: each is written as it comes.
    func follow(
        _ assets: [SpeechAsset], services: AppServices, speech: (any SpeechLanguageSetup)?,
        details: (any ModelSetupDetailsProviding)? = nil, tracksPreparing: Bool = false,
        patience: (@Sendable () async throws -> Void)? = nil
    ) async {
        if patience != nil, hasAllFirstStates { hasAllFirstStates = false }
        for model in await services.models.models() where sizes[model.id] != model.downloadSize {
            sizes[model.id] = model.downloadSize
        }
        let first = patience.map { _ in FirstStates(awaited: Set(assets)) }
        await withTaskGroup(of: Void.self) { group in
            if tracksPreparing, assets.contains(.parakeet) {
                group.addTask { [self] in
                    for await snapshot in await services.work.snapshots() { await set(isPreparing: snapshot.isPreparingModel) }
                }
            }
            if let patience, let first {
                group.addTask { [self] in
                    try? await patience()
                    await write(first)
                }
            }
            for asset in Set(assets) {
                group.addTask { [self] in
                    if let updates = await Self.stream(of: asset, services: services, speech: speech) {
                        for await state in updates {
                            var staged: Int64 = 0
                            if state == .notInstalled, let model = await Self.model(of: asset) {
                                staged = await details?.progressDetails(of: model)?.stagedBytes ?? 0
                            }
                            await take(state, isPartly: staged > 0, of: asset, first: first)
                        }
                    }
                    // One that has nothing to say is not waited for.
                    if let first { await answered(asset, first) }
                }
            }
        }
    }

    /// A part that was deleted leaves the state as it was, so nothing says so by itself.
    func recheckParts(_ details: any ModelSetupDetailsProviding) async {
        for asset in partly {
            guard let model = Self.model(of: asset) else { continue }
            if await details.progressDetails(of: model)?.stagedBytes ?? 0 == 0 { partly.remove(asset) }
        }
    }

    /// Its state, also while it is made ready.
    func shown(_ asset: SpeechAsset) -> ModelSetupState? {
        states[asset] == .ready && asset == .parakeet && isPreparing ? .preparing : states[asset]
    }

    private func set(isPreparing: Bool) {
        if self.isPreparing != isPreparing { self.isPreparing = isPreparing }
    }

    private func take(_ state: ModelSetupState, isPartly: Bool, of asset: SpeechAsset, first: FirstStates?) {
        guard let first else { return set(state, isPartly: isPartly, of: asset) }
        if first.isWritten { set(state, isPartly: isPartly, of: asset) } else { first.held[asset] = (state, isPartly) }
        answered(asset, first)
    }

    private func answered(_ asset: SpeechAsset, _ first: FirstStates) {
        first.awaited.remove(asset)
        // A newer follow may have taken over.
        guard first.awaited.isEmpty, !Task.isCancelled else { return }
        write(first)
        if !hasAllFirstStates { hasAllFirstStates = true }
    }

    /// One write for all that are held. Those still missing are written as they come.
    private func write(_ first: FirstStates) {
        // A newer follow may have taken over.
        guard !first.isWritten, !Task.isCancelled else { return }
        first.isWritten = true
        var next = states
        var nextPartly = partly
        for (asset, found) in first.held {
            if next[asset]?.looksLike(found.state) != true { next[asset] = found.state }
            if found.isPartly { nextPartly.insert(asset) } else { nextPartly.remove(asset) }
        }
        if next != states { states = next }
        if nextPartly != partly { partly = nextPartly }
    }

    private func set(_ state: ModelSetupState, isPartly: Bool, of asset: SpeechAsset) {
        if states[asset]?.looksLike(state) != true { states[asset] = state }
        // Also a change that changes nothing would be heard.
        if isPartly != partly.contains(asset) {
            if isPartly { partly.insert(asset) } else { partly.remove(asset) }
        }
    }
}

/// The first states of one `follow`, while they are held back.
@MainActor
private final class FirstStates {
    var awaited: Set<SpeechAsset>
    var held: [SpeechAsset: (state: ModelSetupState, isPartly: Bool)] = [:]
    var isWritten = false

    init(awaited: Set<SpeechAsset>) { self.awaited = awaited }
}
