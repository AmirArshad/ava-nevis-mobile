import Foundation

/// What `meetings.json` holds. `problem` names the damage; it is `nil` for a sound file.
struct LibraryContents: Sendable {
    /// Every sound row, each with a usable ID of its own.
    var rows: [JSONObject]
    var problem: String?

    /// Reads every sound row out of the file, whatever shape the file is in.
    static func parse(_ data: Data) -> LibraryContents {
        let parsed: JSONValue.Parsed
        do {
            parsed = try JSONValue.parse(data)
        } catch {
            let detail = (error as? JSONSyntaxError).map { "\($0.message) at byte \($0.offset)" } ?? "unreadable"
            return LibraryContents(rows: [], problem: "invalid JSON: \(detail)")
        }
        var problem = parsed.textIsSound ? nil : "invalid characters"
        let items: [JSONValue]
        if let list = parsed.value.arrayValue {
            items = list
        } else {
            problem = problem ?? "not a list of recordings"
            items = parsed.value.objectValue?["meetings"]?.arrayValue ?? []
        }
        let objects = items.compactMap(\.objectValue)
        if objects.count != items.count { problem = problem ?? "entries that are not recordings" }
        let (rows, idProblem) = withUsableIDs(objects)
        return LibraryContents(rows: rows, problem: problem ?? idProblem)
    }

    private static func usableID(_ row: JSONObject) -> String? {
        guard let id = row["id"]?.stringValue, !TextRules.trimmed(id).isEmpty else { return nil }
        return id
    }

    private static func audioStem(_ row: JSONObject) -> String? {
        row["audioPath"]?.stringValue.flatMap(DesktopNaming.fileName(inPath:)).map { DesktopNaming.stem($0).lowercased() }
    }

    private static func attemptID(_ row: JSONObject) -> String? {
        row["transcriptionRequest"]?.objectValue?["attemptId"]?.stringValue?.lowercased()
    }

    /// Gives a stable ID to a row without one and to a second recording under a
    /// used ID. A second row for the same audio is the same recording: the first
    /// is kept, as on desktop (the byte-exact backup has both).
    private static func withUsableIDs(_ rows: [JSONObject]) -> ([JSONObject], String?) {
        var taken = Set(rows.compactMap(usableID))
        var attempts: [String: Int] = [:]
        for attempt in rows.compactMap(attemptID) { attempts[attempt, default: 0] += 1 }
        var stems: [String: Set<String?>] = [:]
        var result: [JSONObject] = []
        var problem: String?
        for var row in rows {
            let stem = audioStem(row)
            if let id = usableID(row) {
                guard let known = stems[id] else {
                    stems[id] = [stem]
                    result.append(row)
                    continue
                }
                problem = "recordings share an ID"
                stems[id]?.insert(stem)
                if stem == nil || known.contains(stem) { continue }
            } else {
                problem = "recordings without an ID"
            }
            let id = freeID(for: row, stem: stem, taken: taken)
            taken.insert(id)
            stems[id] = [stem]
            row["id"] = .string(id)
            if let attempt = attemptID(row), attempts[attempt, default: 0] > 1 { renewAttempt(attempt, in: &row, id: id) }
            result.append(row)
        }
        return (result, problem)
    }

    private static func freeID(for row: JSONObject, stem: String?, taken: Set<String>) -> String {
        if let named = stem.flatMap(DesktopNaming.id(fromStem:)), !taken.contains(named) { return named }
        let base = "recovered_" + TextRules.sha256Hex(JSONValue.object(row).serialized()).prefix(16)
        var candidate = base
        var counter = 1
        while taken.contains(candidate) {
            candidate = "\(base)_\(counter)"
            counter += 1
        }
        return candidate
    }

    /// Two rows must not share a desktop attempt: the attempt names a transcript file.
    private static func renewAttempt(_ old: String, in row: inout JSONObject, id: String) {
        let digits = Array(TextRules.sha256Hex(Data("\(old):\(id)".utf8)).prefix(32))
        let new = [digits[0..<8], digits[8..<12], digits[12..<16], digits[16..<20], digits[20..<32]].map { String($0) }.joined(separator: "-")
        for key in ["transcriptionRequest", "transcriptionAttemptGuard"] {
            guard var object = row[key]?.objectValue, object["attemptId"]?.stringValue?.lowercased() == old else { continue }
            object["attemptId"] = .string(new)
            row[key] = .object(object)
        }
    }

    static func serialize(_ rows: [JSONObject]) -> Data {
        JSONValue.array(rows.map(JSONValue.object)).serialized()
    }
}

/// The names of all files a set of rows refers to, in lower case. The rows'
/// paths are compared by file name because all files live in one folder.
struct FileReferences {
    private(set) var names: Set<String> = []

    /// - Parameter withImplied: also the timing file that an audio file can have unsaid.
    init(_ rows: [JSONObject], withImplied: Bool = true) {
        for row in rows {
            if withImplied, let audio = row["audioPath"]?.stringValue.flatMap(DesktopNaming.fileName(inPath:)) {
                names.insert("\(DesktopNaming.stem(audio)).captions.json".lowercased())
            }
            collect(.object(row))
        }
    }

    private mutating func collect(_ value: JSONValue) {
        switch value {
        case .object(let object):
            for entry in object.entries {
                if entry.key.hasSuffix("Path"), let name = entry.value.stringValue.flatMap(DesktopNaming.fileName(inPath:)) {
                    names.insert(name.lowercased())
                }
                collect(entry.value)
            }
        case .array(let items): items.forEach { collect($0) }
        default: break
        }
    }

    func contains(_ name: String) -> Bool { names.contains(name.lowercased()) }
}
