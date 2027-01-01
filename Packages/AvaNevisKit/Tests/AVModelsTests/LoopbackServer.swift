import Foundation
import Network

/// A small HTTP/1.1 server on 127.0.0.1 that serves fixtures and misbehaves on
/// request. Every connection and request is logged.
final class LoopbackServer: @unchecked Sendable {
    enum Behaviour: Sendable {
        /// Correct, with Range support.
        case normal
        case ignoreRange
        /// Promises the whole body, sends this many bytes of it, and hangs up once
        /// they have arrived. Hanging up at once would make the test depend on
        /// timing: URLSession drops what it had buffered when a connection breaks.
        case hangUp(after: Int)
        /// Sends this many bytes and then nothing, with the connection open.
        case stall(after: Int)
        /// Correct answer with another body.
        case body(Data)
        /// A shorter body, presented as the whole file without a length.
        case shortWithoutLength(Int)
        case status(Int)
        case redirect(String)
        /// 206 that starts at the wrong place.
        case wrongRange
        /// 206 from the right place, of a file with another size.
        case wrongTotal
    }

    struct Request: Sendable, Hashable {
        var path: String
        var headers: [String: String]
        var range: String? { headers["range"] }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "LoopbackServer")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var files: [String: Data] = [:]
    private var plans: [String: [Behaviour]] = [:]
    private var log: [Request] = []
    private var probeLog: [Request] = []
    private var probePlans: [Behaviour] = []
    private var accepted = 0
    /// Tells whether the client has stored a file up to this many bytes.
    private let hasArrived: @Sendable (Int) -> Bool
    private(set) var port: UInt16 = 0

    init(hasArrived: @escaping @Sendable (Int) -> Bool = { _ in true }) { self.hasArrived = hasArrived }

    var requests: [Request] { lock.withLock { log } }
    /// The requests for a few bytes before a large file. They are kept apart, with a plan of their
    /// own, so that a test about parts does not have to count them.
    var probes: [Request] { lock.withLock { probeLog } }
    func planProbes(_ behaviours: [Behaviour]) { lock.withLock { probePlans = behaviours } }
    var connectionCount: Int { lock.withLock { accepted } }
    var origin: URL { URL(string: "http://127.0.0.1:\(port)")! }

    func serve(_ data: Data, at path: String) { lock.withLock { files[path] = data } }
    /// Used one per request, in order. Afterwards the path behaves normally.
    func plan(_ behaviours: [Behaviour], for path: String) { lock.withLock { plans[path] = behaviours } }
    func clearLog() { lock.withLock { (log, probeLog) = ([], []) } }
    func requests(for path: String) -> [Request] { requests.filter { $0.path == path } }

    /// Starts, on the port used before if there was one.
    ///
    /// The system gives the ports from 49152 on to any connection that is opened. While the server was
    /// stopped, one of those could take its port, and it did not start again. So it picks a lower one.
    func start() async throws {
        let isFirst = port == 0
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            do {
                return try await listen(on: isFirst ? .random(in: 20_000..<49_000) : port)
            } catch NWError.posix(.EADDRINUSE) where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func listen(on wanted: UInt16) async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: wanted)!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    listener.cancel()
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        port = listener.port!.rawValue
    }

    func stop() async {
        guard let listener else { return }
        self.listener = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .cancelled = $0 { continuation.resume() } }
            listener.cancel()
        }
        lock.withLock { connections.forEach { $0.cancel() }; connections = [] }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { accepted += 1; connections.append(connection) }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let all = received + (data ?? Data())
            if all.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.answer(connection, String(decoding: all, as: UTF8.self))
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, all)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ text: String) {
        var lines = text.components(separatedBy: "\r\n")
        let path = lines.removeFirst().components(separatedBy: " ")[1]
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let (file, behaviour) = lock.withLock { () -> (Data?, Behaviour) in
            if headers["range"] == "bytes=0-15" {
                probeLog.append(Request(path: path, headers: headers))
                return (files[path], probePlans.isEmpty ? .normal : probePlans.removeFirst())
            }
            log.append(Request(path: path, headers: headers))
            let next = plans[path]?.first ?? .normal
            if plans[path]?.isEmpty == false { plans[path]?.removeFirst() }
            return (files[path], next)
        }
        let range = headers["range"]?.dropFirst("bytes=".count).split(separator: "-").map { Int($0)! }
        let start = range?.first

        func whole(_ body: Data, sending count: Int? = nil, close: Bool = true) {
            send(connection, "200 OK", ["Content-Length": "\(body.count)"], body.prefix(count ?? body.count), close: close)
        }
        func ranged(_ body: Data, sending count: Int? = nil, close: Bool = true) {
            guard let start else { return whole(body, sending: count, close: close) }
            guard start < body.count else {
                return send(connection, "416 Range Not Satisfiable", ["Content-Length": "0"], Data(), close: true)
            }
            let end = min(range!.count > 1 ? range![1] : .max, body.count - 1)
            let part = body[body.startIndex + start...body.startIndex + end]
            send(connection, "206 Partial Content", [
                "Content-Length": "\(part.count)", "Content-Range": "bytes \(start)-\(end)/\(body.count)",
            ], part.prefix(count ?? part.count), close: close)
        }

        switch behaviour {
        case .status(let code): send(connection, "\(code) Status", ["Content-Length": "0"], Data(), close: true)
        case .redirect(let target):
            send(connection, "302 Found", ["Location": target, "Content-Length": "0"], Data(), close: true)
        case .body(let data): whole(data)
        case .shortWithoutLength(let count):
            send(connection, "200 OK", [:], (file ?? Data()).prefix(count), close: true)
        case _ where file == nil:
            send(connection, "404 Not Found", ["Content-Length": "0"], Data(), close: true)
        case .normal: ranged(file!)
        case .ignoreRange: whole(file!)
        case .hangUp(let count):
            ranged(file!, sending: count, close: false)
            hangUp(connection, afterArrivalOf: (start ?? 0) + count, attempts: 1_000)
        case .stall(let count): ranged(file!, sending: count, close: false)
        case .wrongRange:
            let size = file!.count
            send(connection, "206 Partial Content", [
                "Content-Length": "\(size - 1)", "Content-Range": "bytes 1-\(size - 1)/\(size)",
            ], file!.dropFirst(1), close: true)
        case .wrongTotal:
            let size = file!.count + 1
            send(connection, "206 Partial Content", [
                "Content-Length": "\(size - (start ?? 0))", "Content-Range": "bytes \(start ?? 0)-\(size - 1)/\(size)",
            ], file!.dropFirst(start ?? 0) + Data([0]), close: true)
        }
    }

    private func hangUp(_ connection: NWConnection, afterArrivalOf count: Int, attempts: Int) {
        queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [self] in
            if hasArrived(count) || attempts == 0 {
                connection.cancel()
            } else {
                hangUp(connection, afterArrivalOf: count, attempts: attempts - 1)
            }
        }
    }

    private func send(
        _ connection: NWConnection, _ status: String, _ headers: [String: String], _ body: Data, close: Bool
    ) {
        var head = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Type: application/octet-stream\r\nSet-Cookie: track=1\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        let message = Data((head + "\r\n").utf8) + body
        connection.send(
            content: message,
            contentContext: close ? .finalMessage : .defaultMessage,
            isComplete: close,
            completion: .contentProcessed { _ in }
        )
    }
}
