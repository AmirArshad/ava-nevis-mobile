#if BACKGROUND_TRIAL
import Foundation

/// One engine of the background trial (`scripts/device.sh --trial`): a build of its own for
/// finding out on a phone what goes on after the app is left. No other build has this code.
public struct TrialEngine: Sendable {
    public var name: String
    /// Why it cannot be tried here. `nil`: it can.
    public var missing: @Sendable () async -> String?
    /// Does nothing for an engine that loads in each round.
    public var load: @Sendable () async throws -> Void
    /// What came out. The same work each time, so off screen it can be compared with on screen.
    public var round: @Sendable () async throws -> String
    public var close: @Sendable () async -> Void

    public init(
        name: String, missing: @escaping @Sendable () async -> String?, load: @escaping @Sendable () async throws -> Void = {},
        round: @escaping @Sendable () async throws -> String, close: @escaping @Sendable () async -> Void = {}
    ) {
        self.name = name
        self.missing = missing
        self.load = load
        self.round = round
        self.close = close
    }
}
#endif
