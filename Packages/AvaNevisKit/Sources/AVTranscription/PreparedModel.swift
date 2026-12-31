import Foundation

/// Which model was loaded on this device before, so that it is prepared ahead only once.
struct PreparedModel: Sendable {
    private static let key = "preparedTranscriptionModel"

    var read: @Sendable () -> String? = { UserDefaults.standard.string(forKey: key) }
    var write: @Sendable (String) -> Void = { UserDefaults.standard.set($0, forKey: key) }
    /// Preparing keeps the device busy for up to a minute or more, and nobody asked for it.
    var isCool: @Sendable () -> Bool = { [.nominal, .fair].contains(ProcessInfo.processInfo.thermalState) }
}
