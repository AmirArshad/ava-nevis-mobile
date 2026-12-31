#if BACKGROUND_TRIAL
import AVCore
import Foundation

/// Fetches the same bytes in turn through the app's own connection and through the system's downloader,
/// which goes on without the app. Only in a build made with `scripts/device.sh --trial`. It keeps nothing.
public enum DownloadTrial {
    /// Of the largest file of the English model.
    private static let length: Int64 = 128 << 20

    public struct Round: Sendable {
        public var name: String
        public var seconds: Double
        /// Until the first bytes were reported.
        public var firstBytes: Double
        public var error: String?
        public var megabytesPerSecond: Double { Double(length) / 1e6 / seconds }
    }

    /// The bytes that it fetches in all, for the question before it.
    public static let megabytes = Int(length / 1_000_000) * 4

    public static func rounds(_ report: @Sendable (Round) async -> Void) async throws {
        let catalogue = try ModelCatalogue.bundled()
        guard let model = catalogue[ModelCatalogue.parakeetV3], let source = model.sources.first,
              let file = model.files.max(by: { $0.sizeBytes < $1.sizeBytes }),
              let origin = URL(string: "https://\(source.host)"),
              let url = URL(string: source.urlPath(of: file), relativeTo: origin)?.absoluteURL else { return }
        let folder = URL.cachesDirectory.appending(path: "download-trial", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Each way is first once, should the second time be faster.
        for isSystem in [false, true, true, false] {
            let place = folder.appending(path: UUID().uuidString)
            await report(await round(isSystem: isSystem, url, total: file.sizeBytes, model.id, into: place))
            try? FileManager.default.removeItem(at: place)
        }
    }

    private static func round(isSystem: Bool, _ url: URL, total: Int64, _ model: ModelID, into place: URL) async -> Round {
        let clock = ContinuousClock(), start = clock.now
        func seconds() -> Double { (clock.now - start) / .seconds(1) }
        var first: Double?, failure: String?
        if isSystem {
            let transfer = BackgroundTransfer(
                identifier: "\(Bundle.main.bundleIdentifier ?? "trial").download-trial.\(UUID().uuidString)", policy: .production, place: { _ in place }
            )
            let (events, sender) = AsyncStream.makeStream(of: PartEvent.self)
            transfer.follow(model) { sender.yield($0) }
            let id = PartID(generation: UUID(), model: model, file: "trial", offset: 0)
            transfer.start(PartRequest(id: id, url: url, length: length, total: total, allowsCellular: false, place: place))
            loop: for await event in events {
                switch event {
                case .progress(_, let bytes): if bytes > 0, first == nil { first = seconds() }
                case .waiting: continue
                case .arrived: break loop
                case .failed(_, let reason):
                    failure = "\(reason)"
                    break loop
                }
            }
            let took = seconds()
            transfer.unfollow(model)
            transfer.shutDown()
            return Round(name: "System", seconds: took, firstBytes: first ?? took, error: failure)
        }
        let downloader = FileDownloader(
            configuration: DownloadRules.configuration(allowsCellular: false), policy: .production, allowsCellular: false, waitLimit: .seconds(30), onWaiting: { _ in }
        )
        defer { downloader.shutDown() }
        let (moments, sender) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingOldest(1))
        do throws(TransferFailure) {
            try await downloader.fetchPart(url, offset: 0, length: length, total: total, into: place) { bytes in
                if bytes > 0 { sender.yield((ContinuousClock().now - start) / .seconds(1)) }
            }
        } catch { failure = "\(error)" }
        let took = seconds()
        sender.finish()
        for await moment in moments { first = moment }
        return Round(name: "App", seconds: took, firstBytes: first ?? took, error: failure)
    }
}
#endif
