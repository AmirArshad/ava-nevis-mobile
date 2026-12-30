import AVCore
import Foundation

/// Which engine may work after the app is left, on this version of iOS and in this build.
///
/// The table is the only place that says so. An engine is in it as proved for a version of iOS once an
/// iPhone has shown that it works there. Until then it pauses, as it always did.
public struct OffScreenRules: Sendable {
    enum Chip: Sendable {
        case processor
        /// From iOS 27 on, work on it after leaving needs an entitlement.
        case neuralEngine
        /// Needs an entitlement and a device that offers it to work after leaving.
        case graphics
        /// Apple does not say. Taken for the Neural Engine, the stricter one.
        case untold
    }

    struct Row: Sendable {
        var engine: WorkEngine
        var chip: Chip
        /// The major versions of iOS on which an iPhone has shown it. For example `[26, 27]`.
        var provedOn: Set<Int>
    }

    /// Proved on 30 December 2026 on an iPhone 17 Pro Max with iOS 27.2: locked for 31 minutes, on the cable.
    /// The system can freeze the app all the same, so nothing may promise that work goes on.
    static let table: [Row] = [
        Row(engine: .parakeet, chip: .neuralEngine, provedOn: [27]),
        Row(engine: .tinyASR, chip: .processor, provedOn: [27]),
        Row(engine: .appleSpeech, chip: .untold, provedOn: [27]),
        Row(engine: .communityOne, chip: .neuralEngine, provedOn: [27]),
        Row(engine: .nemotron, chip: .neuralEngine, provedOn: [27]),
        Row(engine: .appleSummary, chip: .untold, provedOn: [27]),
        Row(engine: .bonsai, chip: .graphics, provedOn: []),
        Row(engine: .gemma, chip: .graphics, provedOn: []),
    ]

    /// In Info.plist: whether the build is signed with the entitlement for the Neural Engine after
    /// leaving. `scripts/check-bundle.sh` compares it with the signature.
    public static let inferenceKey = "AvaNevisBackgroundInference"

    var table = Self.table
    var system: Int
    var hasInferenceEntitlement: Bool

    /// For this device and this build.
    public init(_ bundle: Bundle = .main) {
        system = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        hasInferenceEntitlement = bundle.object(forInfoDictionaryKey: Self.inferenceKey) as? Bool ?? false
    }

    init(table: [Row], system: Int, hasInferenceEntitlement: Bool) {
        (self.table, self.system, self.hasInferenceEntitlement) = (table, system, hasInferenceEntitlement)
    }

    /// Whether any engine may work after the app is left, on this version of iOS and in this build.
    public var allowsAny: Bool { table.contains { answer(for: $0.engine, offersGraphics: false) != .pauses } }

    enum Answer: Hashable, Sendable {
        case pauses
        case runs(needsGraphics: Bool)
    }

    /// Whether the system can take the engine away after the app is left. Nobody takes the processor.
    func canBeTakenAway(_ engine: WorkEngine) -> Bool { table.first { $0.engine == engine }?.chip != .processor }

    /// - Parameter offersGraphics: What the system says of this device.
    func answer(for engine: WorkEngine, offersGraphics: Bool) -> Answer {
        guard let row = table.first(where: { $0.engine == engine }), row.provedOn.contains(system) else { return .pauses }
        switch row.chip {
        case .processor: return .runs(needsGraphics: false)
        case .neuralEngine, .untold: return system < 27 || hasInferenceEntitlement ? .runs(needsGraphics: false) : .pauses
        case .graphics: return offersGraphics ? .runs(needsGraphics: true) : .pauses
        }
    }
}
