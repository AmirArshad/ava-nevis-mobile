import Foundation

/// How much the app may still write.
public protocol FreeStorageProvider: Sendable {
    /// Free bytes on the volume that holds `url`, or `nil` when unknown. An
    /// unknown value never blocks a recording or an import.
    func freeBytes(at url: URL) -> Int64?
}

/// Asks the volume that holds the folder.
///
/// "Important usage" is the figure meant for content the user asked for: it
/// includes what the system can purge to make room. Apple's header adds that it
/// must not decide whether an irreplaceable resource is saved ("always attempt to
/// save"), so the recorder warns by it and refuses a new start by it, but never
/// ends a running recording because of it. Only a failed write does that.
///
/// Reading it is a "required reason" use: the app's privacy manifest has to list
/// the disk space category.
public struct VolumeFreeStorage: FreeStorageProvider {
    public init() {}

    public func freeBytes(at url: URL) -> Int64? {
        // A fresh URL value: resource values are cached per URL.
        let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? fresh.resourceValues(forKeys: keys) else { return nil }
        // Some volumes answer 0 for "important usage" although they have room.
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }
}
