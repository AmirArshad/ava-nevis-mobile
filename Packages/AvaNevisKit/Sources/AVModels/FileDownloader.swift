import AVCore
import Foundation
import Network

/// Why one attempt at one file ended without the whole file.
enum TransferFailure: Error, Hashable, Sendable {
    case cancelled
    /// Worth another attempt. What has arrived stays on disk.
    case connection(String)
    /// No connection to the host could be made. Worth another attempt.
    case unreachable
    case server(Int)
    /// The system held the request for the whole wait limit. With a usable
    /// network that means the server cannot be reached.
    case stillWaiting(networkIsUsable: Bool)
    /// The partial file could not be continued and is gone.
    case startOver
    case wrongSize
    /// The answer to a request for the rest of a file was about something of
    /// another size, such as a sign-in page. What had arrived is untouched.
    case unexpectedAnswer
    /// The whole file came when a part of it was asked for. This source cannot serve parts.
    case wholeFile
    /// A redirect to a place that is not allowed.
    case refusedAddress
    /// Every address was allowed, and there was no end to them.
    case tooManyRedirects
    case storageFull
    case write(Int32)
    /// The person swiped the app away. Nothing goes on before they ask for it.
    case userQuit
    case other(String)
}

/// Fetches files one at a time, each into a partial file that a later attempt
/// continues. Made for one `install` call and shut down with it, so no
/// connection outlives the download the user asked for.
final class FileDownloader: Sendable {
    private let session: URLSession
    private let delegate: SessionDelegate
    private let monitor: NWPathMonitor

    init(
        configuration: URLSessionConfiguration,
        policy: DownloadPolicy,
        allowsCellular: Bool,
        waitLimit: Duration,
        onWaiting: @escaping @Sendable (ModelWaitReason) -> Void
    ) {
        delegate = SessionDelegate(
            policy: policy, allowsCellular: allowsCellular, waitLimit: waitLimit, onWaiting: onWaiting
        )
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        // Reads the state of the device's interfaces. It opens no connection.
        monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak delegate] path in delegate?.networkChanged(NetworkFacts(path)) }
        monitor.start(queue: DispatchQueue(label: "AVModels.network-path"))
    }

    func shutDown() {
        monitor.cancel()
        session.invalidateAndCancel()
    }

    /// One attempt. Returns once `partial` holds `size` bytes; the caller still
    /// has to check the hash.
    ///
    /// - Parameter onFirstBytes: Called before the first byte of this attempt is
    ///   written, with the place in the file it goes to. A failure ends the attempt.
    func fetch(
        _ url: URL,
        into partial: URL,
        size: Int64,
        onFirstBytes: @escaping @Sendable (Int64) -> TransferFailure? = { _ in nil },
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws(TransferFailure) {
        guard delegate.policy.allows(url) else { throw .refusedAddress }
        guard FileState.of(partial).kind != .unknown else { throw .write(EIO) }
        var offset = FileState.of(partial).size ?? 0
        if offset > size {
            unlink(partial.path)
            offset = 0
        }
        if offset == size { return }

        try await run(Transfer(
            partial: partial, offset: offset, size: size, onFirstBytes: onFirstBytes, onProgress: onProgress
        ), from: url)
    }

    /// One attempt at the bytes of a file from `offset`, `length` of them. Returns once `file` holds
    /// them all. Whatever ends it, what `file` has got stays for the next attempt.
    func fetchPart(
        _ url: URL, offset: Int64, length: Int64, total: Int64, into file: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws(TransferFailure) {
        guard delegate.policy.allows(url) else { throw .refusedAddress }
        guard FileState.of(file).kind != .unknown else { throw .write(EIO) }
        var here = FileState.of(file).size ?? 0
        if here > length {
            unlink(file.path)
            here = 0
        }
        if here == length { return }
        try await run(Transfer(partial: file, offset: here, size: length, piece: (offset, total), onProgress: onProgress), from: url)
    }

    private func run(_ transfer: Transfer, from url: URL) async throws(TransferFailure) {
        var request = URLRequest(url: url)
        if let range = transfer.rangeHeader { request.setValue(range, forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        let failure: TransferFailure? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let wasCancelled = delegate.begin(transfer, taskIdentifier: task.taskIdentifier) { continuation.resume(returning: $0) }
                if wasCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            delegate.cancel(task)
        }
        if let failure { throw failure }
    }
}

/// The state of one attempt. Only touched on the session's serial delegate queue.
final class Transfer {
    let partial: URL
    let offset: Int64
    let size: Int64
    /// For a part: where it begins in the file, and the pinned size of the whole. `offset` and
    /// `size` are then places in the part.
    let piece: (offset: Int64, total: Int64)?
    let onFirstBytes: @Sendable (Int64) -> TransferFailure?
    let onProgress: @Sendable (Int64) -> Void
    var hasBytes = false
    var descriptor: Int32 = -1
    var position: Int64 = 0
    var redirects = 0
    var failure: TransferFailure?

    init(
        partial: URL, offset: Int64, size: Int64, piece: (offset: Int64, total: Int64)? = nil,
        onFirstBytes: @escaping @Sendable (Int64) -> TransferFailure? = { _ in nil },
        onProgress: @escaping @Sendable (Int64) -> Void
    ) {
        self.partial = partial
        self.offset = offset
        self.size = size
        self.piece = piece
        self.onFirstBytes = onFirstBytes
        self.onProgress = onProgress
    }

    var rangeHeader: String? {
        if let piece { return "bytes=\(piece.offset + offset)-\(piece.offset + size - 1)" }
        return offset > 0 ? "bytes=\(offset)-" : nil
    }

    func open(at start: Int64) -> TransferFailure? {
        descriptor = Darwin.open(partial.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return Self.failure(errno) }
        guard ftruncate(descriptor, start) == 0, lseek(descriptor, start, SEEK_SET) == start else {
            return Self.failure(errno)
        }
        position = start
        return nil
    }

    func append(_ data: Data) -> TransferFailure? {
        // More than the pinned size can never become the right file.
        guard Int64(data.count) <= size - position else { return .wrongSize }
        if !hasBytes, !data.isEmpty {
            if let problem = onFirstBytes(position) { return problem }
            hasBytes = true
        }
        for region in data.regions {
            let problem: TransferFailure? = region.withUnsafeBytes { buffer in
                var written = 0
                while written < buffer.count {
                    let count = write(descriptor, buffer.baseAddress! + written, buffer.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        return Self.failure(errno)
                    }
                    written += count
                }
                return nil
            }
            if let problem { return problem }
        }
        position += Int64(data.count)
        onProgress(position)
        return nil
    }

    /// Closes the partial file and gives the final outcome.
    func end(_ error: (any Error)?) -> TransferFailure? {
        var result = failure
        if result == nil, let error { result = DownloadRules.failure(error) }
        // The server said it was done, and it was not the whole file.
        // A part that stops early is only a part to go on with.
        if result == nil, position != size { result = piece == nil ? .wrongSize : .connection("the connection was lost") }
        if descriptor >= 0 {
            do {
                try DurableFile.sync(fileDescriptor: descriptor)
            } catch DurableFile.Failure.sync(_, let code) {
                // A full disk may show only now.
                if result == nil { result = Self.failure(code) }
            } catch {
                if result == nil { result = .write(EIO) }
            }
            close(descriptor)
            descriptor = -1
        }
        if result == .wrongSize || result == .startOver { unlink(partial.path) }
        return result
    }

    private static func failure(_ code: Int32) -> TransferFailure {
        code == ENOSPC || code == EDQUOT ? .storageFull : .write(code)
    }
}

final class SessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let policy: DownloadPolicy
    private let allowsCellular: Bool
    private let waitLimit: Duration
    private let onWaiting: @Sendable (ModelWaitReason) -> Void

    // Guards everything below. Callbacks arrive on the session's serial queue;
    // `begin` and `networkChanged` come from elsewhere.
    private let lock = NSLock()
    private var active: (identifier: Int, transfer: Transfer, finish: @Sendable (TransferFailure?) -> Void)?
    private var cancelledEarly: Int?
    private var network: NetworkFacts?
    private var isWaiting = false

    init(
        policy: DownloadPolicy,
        allowsCellular: Bool,
        waitLimit: Duration,
        onWaiting: @escaping @Sendable (ModelWaitReason) -> Void
    ) {
        self.policy = policy
        self.allowsCellular = allowsCellular
        self.waitLimit = waitLimit
        self.onWaiting = onWaiting
    }

    /// Returns whether the task was to be cancelled before this. The caller does it then.
    @discardableResult
    func begin(_ transfer: Transfer, taskIdentifier: Int, finish: @escaping @Sendable (TransferFailure?) -> Void) -> Bool {
        lock.withLock {
            active = (taskIdentifier, transfer, finish)
            isWaiting = false
            return cancelledEarly == taskIdentifier
        }
    }

    /// Cancelled before `begin`, a task could end while nobody listens, and its attempt would wait
    /// for ever. So that is only noted here.
    func cancel(_ task: URLSessionTask) {
        let hasBegun = lock.withLock {
            if active?.identifier == task.taskIdentifier { return true }
            cancelledEarly = task.taskIdentifier
            return false
        }
        if hasBegun { task.cancel() }
    }

    func networkChanged(_ facts: NetworkFacts) {
        lock.withLock {
            network = facts
            if isWaiting { onWaiting(DownloadRules.waitReason(network: facts, allowsCellular: allowsCellular)) }
        }
    }

    private func transfer(for task: URLSessionTask) -> Transfer? {
        lock.withLock {
            guard let active, active.identifier == task.taskIdentifier else { return nil }
            return active.transfer
        }
    }

    /// The system says this for a missing network, and also for a server that
    /// refuses the connection. In the second case it tries again only when the
    /// network changes (seen on macOS 26 with a loopback server that came back),
    /// so an attempt that waits too long is ended and made anew.
    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        lock.withLock {
            guard active?.identifier == task.taskIdentifier else { return }
            isWaiting = true
            onWaiting(DownloadRules.waitReason(network: network, allowsCellular: allowsCellular))
        }
        let limit = waitLimit
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            session.delegateQueue.addOperation { [weak self] in self?.endWait(of: task) }
        }
    }

    private func endWait(of task: URLSessionTask) {
        guard let transfer = transfer(for: task), transfer.failure == nil else { return }
        let failure = lock.withLock { () -> TransferFailure? in
            guard isWaiting else { return nil }
            return .stillWaiting(networkIsUsable: DownloadRules.isUsable(network, allowsCellular: allowsCellular))
        }
        guard let failure else { return }
        transfer.failure = failure
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // An attempt that has ended keeps its reason: this may have been queued
        // while the wait limit was reached.
        guard let transfer = transfer(for: task), transfer.failure == nil else { return completionHandler(nil) }
        transfer.redirects += 1
        guard let url = request.url, policy.allows(url), transfer.redirects <= DownloadRules.maximumRedirects else {
            let isAllowed = request.url.map(policy.allows) ?? false
            transfer.failure = isAllowed ? .tooManyRedirects : .refusedAddress
            completionHandler(nil)
            task.cancel()
            return
        }
        // Built fresh, so only our own headers reach the next host.
        var next = URLRequest(url: url)
        if let range = transfer.rangeHeader { next.setValue(range, forHTTPHeaderField: "Range") }
        completionHandler(next)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let transfer = transfer(for: dataTask), transfer.failure == nil else { return completionHandler(.cancel) }
        lock.withLock { isWaiting = false }
        guard let response = response as? HTTPURLResponse else {
            transfer.failure = .other("not an HTTP response")
            return completionHandler(.cancel)
        }
        let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        if let piece = transfer.piece {
            transfer.failure = DownloadRules.refusal(
                of: response, for: piece.offset + transfer.offset..<piece.offset + transfer.size, of: piece.total, policy: policy
            ) ?? transfer.open(at: transfer.offset)
            if transfer.failure == nil { transfer.onProgress(transfer.position) }
            return completionHandler(transfer.failure == nil ? .allow : .cancel)
        }
        switch DownloadRules.plan(
            status: response.statusCode,
            contentRange: response.value(forHTTPHeaderField: "Content-Range"),
            contentLength: length,
            offset: transfer.offset,
            expectedSize: transfer.size
        ) {
        case .write(let start): transfer.failure = transfer.open(at: start)
        case .startOver: transfer.failure = .startOver
        case .wrongSize: transfer.failure = transfer.offset > 0 ? .unexpectedAnswer : .wrongSize
        case .serverError(let status): transfer.failure = .server(status)
        }
        if transfer.failure == nil { transfer.onProgress(transfer.position) }
        completionHandler(transfer.failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask), transfer.failure == nil else { return }
        if let failure = transfer.append(data) {
            transfer.failure = failure
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let ended = lock.withLock {
            guard let current = active, current.identifier == task.taskIdentifier else { return nil as (Transfer, @Sendable (TransferFailure?) -> Void)? }
            active = nil
            isWaiting = false
            return (current.transfer, current.finish)
        }
        guard let (transfer, finish) = ended else { return }
        finish(transfer.end(error))
    }
}

extension NetworkFacts {
    init(_ path: NWPath) {
        // With cellular switched off for the app the path is unsatisfied, but a
        // cellular connection is what is there.
        let denied = path.status != .satisfied && path.unsatisfiedReason == .cellularDenied
        self.init(
            hasConnection: path.status == .satisfied || denied,
            isMetered: path.isExpensive || path.isConstrained || path.usesInterfaceType(.cellular) || denied
        )
    }
}
