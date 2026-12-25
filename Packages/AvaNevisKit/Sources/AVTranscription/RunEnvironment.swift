import Foundation

/// The device and app facts stored with every transcript.
public struct RunEnvironment: Hashable, Sendable {
    /// The hardware identifier, for example `iPhone18,2`.
    public var deviceModel: String
    /// For labels: "iPhone", "iPad", "Mac" or "device".
    public var deviceName: String
    public var osVersion: String
    public var appVersion: String

    public init(deviceModel: String, deviceName: String, osVersion: String, appVersion: String) {
        self.deviceModel = deviceModel
        self.deviceName = deviceName
        self.osVersion = osVersion
        self.appVersion = appVersion
    }

    /// This device and this app, read from the system.
    public static func current(bundle: Bundle = .main) -> RunEnvironment {
        #if os(macOS)
        let model = sysctlString("hw.model")
        #else
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? sysctlString("hw.machine")
        #endif
        let name = ["iPhone", "iPad", "Mac"].first { model.hasPrefix($0) } ?? "device"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return RunEnvironment(
            deviceModel: model,
            deviceName: name,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            appVersion: [version, build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        )
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
