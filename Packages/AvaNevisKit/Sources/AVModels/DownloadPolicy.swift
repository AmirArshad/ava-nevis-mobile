import AVCore
import Foundation

/// Where a download may go. Checked for the first address and again for every
/// redirect, before any connection to it is made.
struct DownloadPolicy: Sendable {
    var scheme: String
    /// Exact names. No wildcards: a new delivery host is a reviewed change here.
    var hosts: Set<String>
    /// `nil` accepts only the scheme's own port.
    var ports: Set<Int>?

    /// `huggingface.co` serves small files itself and sends large ones to
    /// `us.aws.cdn.hf.co`. Those are the hosts seen in the redirects of the
    /// pinned files, of the mirror and of the original, when each was pinned. If the source moves to another
    /// delivery host, downloads fail with a clear message until it is added.
    static let production = DownloadPolicy(
        scheme: "https",
        hosts: ["huggingface.co", "us.aws.cdn.hf.co"],
        ports: nil
    )

    func allows(_ url: URL) -> Bool {
        // The host as written: an escaped name is never one of ours, whatever it
        // decodes to.
        guard url.scheme?.lowercased() == scheme,
              let host = url.host(percentEncoded: true)?.lowercased(), hosts.contains(host),
              url.user == nil, url.password == nil
        else { return false }
        guard let port = url.port else {
            // `host:` has no port either, but is not an address the source sends.
            return url.absoluteString.wholeMatch(of: /[^:]+:\/\/[^\/?#]*:(?:[\/?#].*)?/) == nil
        }
        return ports.map { $0.contains(port) } ?? (port == 443)
    }
}

/// What the network looks like, reduced to what decides the wording of a wait.
struct NetworkFacts: Hashable, Sendable {
    /// There is a usable connection, or one the system withholds because it is
    /// cellular.
    var hasConnection: Bool
    /// Cellular, a personal hotspot, or Low Data Mode.
    var isMetered: Bool
}

enum DownloadRules {
    static let userAgent = "AvaNevis"
    static let maximumRedirects = 5

    /// Whether this download could be running on the network as it is.
    static func isUsable(_ network: NetworkFacts?, allowsCellular: Bool) -> Bool {
        guard let network else { return false }
        return network.hasConnection && (allowsCellular || !network.isMetered)
    }

    /// Waiting for Wi-Fi means: there is a connection, and it is one the user
    /// has not allowed for this download. Anything else is waiting for a connection.
    static func waitReason(network: NetworkFacts?, allowsCellular: Bool) -> ModelWaitReason {
        guard let network, network.hasConnection, network.isMetered, !allowsCellular else {
            return .waitingForConnection
        }
        return .waitingForWiFi
    }

    /// Errors that a later attempt can cure without anything else changing.
    static func isTransient(_ code: URLError.Code) -> Bool {
        switch code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            true
        default:
            false
        }
    }

    static func isTransient(httpStatus: Int) -> Bool {
        [408, 429, 500, 502, 503, 504].contains(httpStatus)
    }

    /// Whether an answer means that this source does not have the file or cannot
    /// serve it, so that another source may be asked. The same answers as on the
    /// desktop; the host says 401 for a repository that is gone. The last group
    /// counts once the attempts at it are used up.
    static func meansUnavailable(httpStatus: Int) -> Bool {
        [401, 403, 404, 410].contains(httpStatus) || (500..<600).contains(httpStatus)
    }

    static func meansUnreachable(_ code: URLError.Code) -> Bool {
        [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(code)
    }

    static func failure(_ error: any Error) -> TransferFailure {
        guard let error = error as? URLError else { return .other("network error") }
        if error.code == .cancelled { return .cancelled }
        if meansUnreachable(error.code) { return .unreachable }
        return isTransient(error.code) ? .connection("the connection was lost") : .other("network error \(error.errorCode)")
    }

    /// A foreground session: transfers stop when the app is suspended, and every
    /// redirect can be refused before it is followed.
    static func configuration(allowsCellular: Bool) -> URLSessionConfiguration {
        restrict(.ephemeral, allowsCellular: allowsCellular)
    }

    /// A session of the system, which goes on without the app. See `BackgroundTransfer`.
    static func backgroundConfiguration(_ identifier: String, allowsCellular: Bool) -> URLSessionConfiguration {
        let configuration = restrict(.background(withIdentifier: identifier), allowsCellular: allowsCellular)
        // The person asked for it now.
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        return configuration
    }

    /// Keeps nothing: no cookies, cache or credentials.
    private static func restrict(_ configuration: URLSessionConfiguration, allowsCellular: Bool) -> URLSessionConfiguration {
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = true
        configuration.allowsCellularAccess = allowsCellular
        configuration.allowsExpensiveNetworkAccess = allowsCellular
        configuration.allowsConstrainedNetworkAccess = allowsCellular
        configuration.timeoutIntervalForRequest = 60
        configuration.httpAdditionalHeaders = headers
        return configuration
    }

    /// `identity` keeps byte counts equal to the pinned sizes. The language is
    /// fixed so the request does not carry the user's own.
    static let headers = [
        "User-Agent": userAgent,
        "Accept": "*/*",
        "Accept-Encoding": "identity",
        "Accept-Language": "*",
    ]

    enum ResponsePlan: Hashable, Sendable {
        case write(at: Int64)
        /// The partial file cannot be continued. Delete it and start over.
        case startOver
        case wrongSize
        case serverError(Int)
    }

    /// Decides what to do with a response to a request that asked for the bytes
    /// from `offset` (0: the whole file).
    static func plan(
        status: Int,
        contentRange: String?,
        contentLength: Int64?,
        offset: Int64,
        expectedSize: Int64
    ) -> ResponsePlan {
        switch status {
        case 200:
            // The whole file, also when a range was asked for and ignored.
            if let contentLength, contentLength != expectedSize { return .wrongSize }
            return .write(at: 0)
        case 206:
            guard offset > 0, let range = contentRange.flatMap(parseContentRange) else { return .startOver }
            if let total = range.total, total != expectedSize { return .wrongSize }
            guard range.start == offset, range.end == expectedSize - 1 else { return .startOver }
            return .write(at: offset)
        case 416:
            return offset > 0 ? .startOver : .serverError(status)
        default:
            return .serverError(status)
        }
    }

    /// Why an answer to a request for `range` is not used, or `nil` when it is exactly what was asked
    /// for: from an allowed address, those bytes, of a file with the pinned size. Everyone who
    /// fetches parts asks this before a byte of the answer counts.
    static func refusal(of response: HTTPURLResponse, for range: Range<Int64>, of total: Int64, policy: DownloadPolicy) -> TransferFailure? {
        guard response.url.map(policy.allows) == true else { return .refusedAddress }
        switch response.statusCode {
        case 206:
            guard let sent = response.value(forHTTPHeaderField: "Content-Range").flatMap(parseContentRange),
                  sent.start == range.lowerBound, sent.end == range.upperBound - 1, sent.total == total
            else { return .unexpectedAnswer }
            let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
            return length == nil || length == range.upperBound - range.lowerBound ? nil : .unexpectedAnswer
        case 200: return .wholeFile
        case 416: return .unexpectedAnswer
        default: return .server(response.statusCode)
        }
    }

    static func parseContentRange(_ value: String) -> (start: Int64, end: Int64, total: Int64?)? {
        guard let match = value.wholeMatch(of: /(?i:bytes)\s+(\d+)-(\d+)\/(\d+|\*)/),
              let start = Int64(match.1), let end = Int64(match.2), start <= end
        else { return nil }
        if match.3 == "*" { return (start, end, nil) }
        guard let total = Int64(match.3) else { return nil }
        return (start, end, total)
    }
}
