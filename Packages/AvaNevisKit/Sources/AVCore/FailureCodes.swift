import Foundation

/// What a failure is made of, for the log on the device: domains and codes, one inside another.
/// Never a description, which can hold the name of a file.
public enum FailureCodes {
    public static func text(_ error: any Error) -> String {
        var parts: [String] = [], next: NSError? = error as NSError
        while let error = next, parts.count < 5 {
            parts.append("\(error.domain) \(error.code)")
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " < ")
    }
}
