import CoreFoundation
import Foundation
import Synchronization

/// Cross-process change notification via the Darwin notification center.
///
/// Works between the Share Extension and the host app in the same App Group without polling
/// or holding any file locks.
///
/// The system gets a number and not the address of this object: a delivery on the main thread
/// can cross with the last release on another one, and would then use memory that is gone.
final class DarwinNotifier: Sendable {
    let name: String
    private let number: UInt

    private struct Listeners {
        var last: UInt = 0
        var handlers: [UInt: @Sendable () -> Void] = [:]
    }
    private static let listeners = Mutex(Listeners())

    init(name: String, onNotify: @escaping @Sendable () -> Void) {
        self.name = name
        number = Self.listeners.withLock {
            $0.last += 1
            $0.handlers[$0.last] = onNotify
            return $0.last
        }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            UnsafeRawPointer(bitPattern: number),
            { _, observer, _, _, _ in
                let number = UInt(bitPattern: observer)
                DarwinNotifier.listeners.withLock { $0.handlers[number] }?()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), UnsafeRawPointer(bitPattern: number), CFNotificationName(name as CFString), nil
        )
        Self.listeners.withLock { $0.handlers[number] = nil }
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
