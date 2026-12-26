import CoreFoundation
import Foundation

/// Cross-process change notification via the Darwin notification center.
///
/// Works between the Share Extension and the host app in the same App Group without polling
/// or holding any file locks.
final class DarwinNotifier: @unchecked Sendable {
    let name: String
    private let onNotify: @Sendable () -> Void

    init(name: String, onNotify: @escaping @Sendable () -> Void) {
        self.name = name
        self.onNotify = onNotify
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let this = Unmanaged<DarwinNotifier>.fromOpaque(observer).takeUnretainedValue()
                this.onNotify()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveObserver(center, observer, CFNotificationName(name as CFString), nil)
    }

    func post() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Derives a stable notification name for a folder path so tests with separate folders
    /// never notify one another.
    static func name(for root: URL) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in root.standardizedFileURL.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "com.avanevis.shared-files.\(String(hash, radix: 16))"
    }
}
