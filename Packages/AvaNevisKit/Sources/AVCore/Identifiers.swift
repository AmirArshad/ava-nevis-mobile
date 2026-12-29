import Foundation

/// The ID of a recording in the library.
///
/// Same shape as the desktop's: `YYYYMMDD_HHMMSS`, with `_1`, `_2`… appended
/// when two recordings share a second. Files of a recording are named
/// `meeting_<id>.*`, as on desktop.
public struct RecordingID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The ID of one capture, from Start until its audio is in the library or
/// discarded. It names the capture folder and makes the library save idempotent.
public struct CaptureSessionID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init() { self.rawValue = UUID().uuidString.lowercased() }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A transcription engine. Stored on every transcript.
public struct EngineID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    /// Apple's on-device speech model (`SpeechAnalyzer`).
    public static let appleSpeech = EngineID(rawValue: "apple-speech")
    /// Parakeet v3 through FluidAudio and Core ML.
    public static let parakeetV3 = EngineID(rawValue: "parakeet-v3")
    /// TinyASR on the processor, with one small model for each language or a few.
    public static let tinyASR = EngineID(rawValue: "tinyasr")

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A downloadable model set in the pinned catalogue.
public struct ModelID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
