import Foundation

/// Makes an untrusted file name safe to store inside a single folder on APFS/POSIX.
///
/// Strips control characters and Unicode BiDi formatting overrides (while keeping normal
/// right-to-left letters), removes path separators and leading dots, and caps the UTF-8
/// byte length at 255 bytes while preserving a valid extension.
public enum SafeFileName {
    public static let fallbackStem = "Shared file"
    public static let maxUTF8Bytes = 255
    private static let maxExtensionBytes = 24

    public static func sanitize(_ raw: String) -> String {
        let collapsed = collapseSpaces(replaceSeparators(stripControls(raw)))
        let trimmed = collapsed.trimmingCharacters(in: .whitespaces)

        // Split stem and extension before removing leading dots so `.m4a` keeps its extension.
        let (rawStem, rawExt) = splitExtension(trimmed)
        let ext = sanitizeExtension(rawExt)

        // Strip leading dots and spaces so the file is never hidden and never `.` or `..`.
        var stem = rawStem.drop(while: { $0 == "." || $0 == " " })
        while stem.last == " " || stem.last == "." {
            stem = stem.dropLast()
        }
        // Neutralize any internal `..` sequences just in case.
        var stemString = String(stem)
        while stemString.contains("..") {
            stemString = stemString.replacingOccurrences(of: "..", with: ".")
        }
        stemString = stemString.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if stemString.isEmpty { stemString = fallbackStem }

        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let maxStemBytes = max(1, maxUTF8Bytes - suffix.utf8.count)
        var truncatedStem = truncateUTF8(stemString, maxBytes: maxStemBytes)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if truncatedStem.isEmpty { truncatedStem = fallbackStem }

        let result = truncatedStem + suffix
        if result == "." || result == ".." || result.isEmpty {
            return fallbackStem + suffix
        }
        return result
    }

    /// The name for a copy. Apps suggest a title such as "Call 12.06", which has no ending
    /// although it looks as if it had, and without the right one the file may not open. So the
    /// ending of the file itself counts, or else the usual one of its type.
    public static func name(suggested: String?, source: URL, usualEnding: String? = nil) -> String {
        let ending = source.pathExtension.isEmpty ? usualEnding ?? "" : source.pathExtension
        let name = suggested.flatMap { $0.isEmpty ? nil : $0 } ?? source.lastPathComponent
        guard !ending.isEmpty, (name as NSString).pathExtension.lowercased() != ending.lowercased() else { return name }
        return "\(name).\(ending)"
    }

    private static func stripControls(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // ASCII C0 controls, DEL, C1 controls
            if v <= 0x1F || v == 0x7F || (v >= 0x80 && v <= 0x9F) { continue }
            // Unicode BiDi formatting controls & BOM (prevents extension spoofing like RLO U+202E)
            if v == 0x061C || v == 0x200E || v == 0x200F || v == 0xFEFF
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069)
            {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Path separators and the colon (HFS/APFS separator) become spaces, so that the name stays a
    /// single path component. By scalar: with an accent after it, a slash is another `Character`,
    /// and the file system still sees a slash.
    private static func replaceSeparators(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { $0 == "/" || $0 == "\\" || $0 == ":" ? " " : $0 }))
    }

    private static func collapseSpaces(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var lastWasSpace = false
        for ch in text {
            if ch == " " {
                if !lastWasSpace { out.append(ch) }
                lastWasSpace = true
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        return out
    }

    private static func splitExtension(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: ".") else { return (name, "") }
        let stem = String(name[..<dot])
        let ext = String(name[name.index(after: dot)...])
        // Only treat as extension if it looks like a short file extension (no spaces/dots).
        if ext.isEmpty || ext.contains(" ") || ext.utf8.count > maxExtensionBytes {
            return (name, "")
        }
        return (stem, ext)
    }

    private static func sanitizeExtension(_ ext: String) -> String {
        let allowed = ext.unicodeScalars.filter { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "_" || scalar == "-"
        }
        return truncateUTF8(String(String.UnicodeScalarView(allowed)), maxBytes: maxExtensionBytes)
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var result = ""
        for ch in text {
            let count = String(ch).utf8.count
            if bytes + count > maxBytes { break }
            result.append(ch)
            bytes += count
        }
        return result
    }
}
