import Foundation
import SQLite3

/// A line of a recording that can be found: the title (`position` is `nil`) or
/// a transcript line.
struct SearchableLine: Hashable, Sendable {
    var position: TimeInterval?
    var text: String
}

enum SearchText {
    /// Text and queries in the form they are compared in: lower case, without
    /// diacritics, vowel marks or invisible joiners, with Arabic and Persian
    /// letter forms and all decimal digits brought together.
    static func folded(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.lowercased().decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.value {
            case 0x0300...0x036F, 0x0591...0x05C7, 0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06ED, 0x0640: continue
            case 0x064A, 0x0649, 0x06D0: out.append("ی")
            case 0x0643: out.append("ک")
            case 0x0629: out.append("ه")
            case 0x00DF: out.append(contentsOf: "ss".unicodeScalars)
            case 0x0131: out.append("i")
            case 0x00F8: out.append("o")
            case 0x0142: out.append("l")
            case 0x0111: out.append("d")
            default:
                let properties = scalar.properties
                if TextRules.isSpace(scalar) {
                    out.append(" ")
                } else if properties.generalCategory == .format || properties.generalCategory == .control {
                    continue
                } else if properties.numericType == .decimal, let digit = properties.numericValue {
                    out.append(contentsOf: String(Int(digit)).unicodeScalars)
                } else {
                    out.append(scalar)
                }
            }
        }
        // Composed again, so that a Korean syllable is one character and not a run of letters.
        return String(out).precomposedStringWithCanonicalMapping
    }

    /// The words of a query. Every one of them must be in a line.
    static func words(_ query: String) -> [String] {
        Array(Set(folded(query).unicodeScalars.split(separator: " ").map { String($0) })).sorted()
    }

    /// The slow way, without an index.
    static func matches(_ line: String, words: [[UInt8]]) -> Bool {
        let text = Array(folded(line).utf8)
        return words.allSatisfy { text.contains($0) }
    }
}

/// The disposable full-text index: SQLite FTS5 with the `trigram` tokenizer, so
/// that parts of words are found in every script, also in those without spaces.
/// The library's files are the truth; any error here means "delete and rebuild".
///
/// Used from inside the library actor only, except that a new one is filled outside of it,
/// in a file of its own that nothing else has open.
final class SearchIndex {
    struct Failure: Error {
        var message: String
        var isDiskFull = false
    }

    /// Raise when the tables or what goes into them change.
    private static let version = 2
    /// The most lines a search gives. A word like "the" is in tens of thousands of them.
    static let mostHits = 1_000
    /// Up to this many lines with the longer words, all of them are sorted. With more it is
    /// quicker to read one recording after the other until there are enough.
    var mostSorted = 10_000
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var database: OpaquePointer?
    /// Those of `change`, by their SQL.
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        // `deinit` closes it, also when this throws. A second time here would crash.
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK else { throw error() }
        try prepareTables()
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(database)
    }

    private func error() -> Failure {
        Failure(
            message: database.map { String(cString: sqlite3_errmsg($0)) } ?? "no database",
            isDiskFull: database.map { sqlite3_errcode($0) == SQLITE_FULL } ?? false
        )
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func query(_ sql: String, _ values: [Any?] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        let statement = try compiled(sql)
        defer { sqlite3_finalize(statement) }
        try run(statement, values, row: row)
    }

    private func compiled(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error() }
        return statement
    }

    /// `values` has one entry for each parameter, so nothing of an earlier run is left.
    private func run(_ statement: OpaquePointer, _ values: [Any?], row: (OpaquePointer) -> Void = { _ in }) throws {
        defer {
            sqlite3_reset(statement)
            // The words of the last row are not kept until the next one.
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status = switch value {
            case let text as String: sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.transient)
            case let number as Double: sqlite3_bind_double(statement, index, number)
            case let number as Int: sqlite3_bind_int64(statement, index, Int64(number))
            default: sqlite3_bind_null(statement, index)
            }
            guard status == SQLITE_OK else { throw error() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default: throw error()
            }
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        // By its length: a text can hold a null character.
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    private func prepareTables() throws {
        // No write-ahead log: one file is easier to throw away.
        try execute("PRAGMA journal_mode=DELETE; PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON;")
        var version = 0
        try query("PRAGMA user_version") { version = Int(sqlite3_column_int64($0, 0)) }
        guard version != Self.version else { return }
        guard version == 0 else { throw Failure(message: "another index version") }
        try execute("""
            BEGIN;
            CREATE TABLE recordings(id TEXT PRIMARY KEY, signature TEXT NOT NULL);
            CREATE TABLE lines(line INTEGER PRIMARY KEY, recording TEXT NOT NULL, position REAL, text TEXT NOT NULL, folded TEXT NOT NULL);
            CREATE INDEX lines_by_recording ON lines(recording, position);
            CREATE VIRTUAL TABLE lines_text USING fts5(folded, content='lines', content_rowid='line', tokenize='trigram case_sensitive 1');
            CREATE TRIGGER line_added AFTER INSERT ON lines BEGIN
                INSERT INTO lines_text(rowid, folded) VALUES (new.line, new.folded);
            END;
            CREATE TRIGGER line_removed AFTER DELETE ON lines BEGIN
                INSERT INTO lines_text(lines_text, rowid, folded) VALUES ('delete', old.line, old.folded);
            END;
            PRAGMA user_version=\(Self.version);
            COMMIT;
            """)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Brings the index in line with the library: `signatures` by recording ID.
    /// `lines` is asked only for recordings that changed.
    func update(signatures: [String: String], lines: (String) -> [SearchableLine]) throws {
        var known: [String: String] = [:]
        try query("SELECT id, signature FROM recordings") { known[Self.text($0, 0)] = Self.text($0, 1) }
        let gone = known.keys.filter { signatures[$0] == nil }
        let changed = signatures.filter { known[$0.key] != $0.value }
        guard !gone.isEmpty || !changed.isEmpty else { return }
        try transaction {
            for id in gone { try removeRows(id) }
            for (id, signature) in changed { try replaceRows(id, signature, lines(id)) }
        }
    }

    func isEmpty() throws -> Bool {
        var isEmpty = true
        try query("SELECT 1 FROM recordings LIMIT 1") { _ in isEmpty = false }
        return isEmpty
    }

    /// For a new index that is filled one recording after the other: `begin`, `add` for each,
    /// `commit`. Without the last nothing is in the file.
    func begin() throws { try execute("BEGIN IMMEDIATE") }

    func add(_ id: String, _ signature: String, _ lines: [SearchableLine]) throws {
        try replaceRows(id, signature, lines)
    }

    func commit() throws { try execute("COMMIT") }

    func remove(_ id: String) throws {
        try transaction { try removeRows(id) }
    }

    /// For what changes rows. Each statement is compiled once for as long as the index is open:
    /// a first index has thousands of lines, and hundreds of recordings come one by one.
    private func change(_ sql: String, _ values: [Any?]) throws {
        if let statement = statements[sql] { return try run(statement, values) }
        let statement = try compiled(sql)
        statements[sql] = statement
        try run(statement, values)
    }

    private func replaceRows(_ id: String, _ signature: String, _ lines: [SearchableLine]) throws {
        try removeRows(id)
        for line in lines {
            try change("INSERT INTO lines(recording, position, text, folded) VALUES (?, ?, ?, ?)", [id, line.position, line.text, SearchText.folded(line.text)])
        }
        try change("INSERT INTO recordings(id, signature) VALUES (?, ?)", [id, signature])
    }

    private func removeRows(_ id: String) throws {
        try change("DELETE FROM lines WHERE recording = ?", [id])
        try change("DELETE FROM recordings WHERE id = ?", [id])
    }

    /// Lines with every word, the title first and then by position. When there are more than
    /// `mostHits`, every recording gives its first one before any gives its second, so that none
    /// is missing because of the others.
    func search(_ words: [String]) throws -> SearchLines {
        // Three characters are the shortest piece the trigram index knows.
        let indexed = words.filter { $0.unicodeScalars.count >= 3 }
        let short = words.filter { $0.unicodeScalars.count < 3 }
        guard !indexed.isEmpty else { return try firstLines(words) }
        let match = indexed.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
        var matches = 0
        try query("SELECT count(*) FROM (SELECT 1 FROM lines_text WHERE lines_text MATCH ? LIMIT ?)", [match, mostSorted + 1]) {
            matches = Int(sqlite3_column_int64($0, 0))
        }
        guard matches <= mostSorted else { return try firstLines(words) }
        let conditions = ["line IN (SELECT rowid FROM lines_text WHERE lines_text MATCH ?)"] + short.map { _ in "instr(folded, ?) > 0" }
        let values: [Any?] = [match] + short
        var found = SearchLines(), count = 0
        try query(
            """
            SELECT lines.recording, lines.position, lines.text FROM (
                SELECT line, ROW_NUMBER() OVER (PARTITION BY recording ORDER BY position IS NOT NULL, position, line) AS place
                FROM lines WHERE \(conditions.joined(separator: " AND ")) ORDER BY place, recording DESC LIMIT \(Self.mostHits + 1)
            ) AS first JOIN lines ON lines.line = first.line ORDER BY first.place
            """,
            values
        ) { row in
            count += 1
            // One more only tells that there are more.
            guard count <= Self.mostHits else { return found.leavesOut = true }
            found.lines[Self.text(row, 0), default: []].append(Self.line(row, from: 1))
        }
        return found
    }

    /// The answer of `search` for words that are in many lines, without sorting all of those:
    /// one recording after the other, each only as far as its lines can still be among the
    /// first `mostHits` of all.
    private func firstLines(_ words: [String]) throws -> SearchLines {
        var ids: [String] = []
        try query("SELECT id FROM recordings ORDER BY id DESC") { ids.append(Self.text($0, 0)) }
        // The index gives the lines of a recording in this order, the title (no position) first,
        // so the reading ends with the last one that is wanted.
        let statement = try compiled("""
            SELECT position, text FROM lines WHERE recording = ? AND \(words.map { _ in "instr(folded, ?) > 0" }.joined(separator: " AND "))
            ORDER BY position, line LIMIT ?
            """)
        defer { sqlite3_finalize(statement) }
        // The most lines one recording can give: with one more than `mostHits` in all, which
        // tells that there are more. It gets smaller with every recording that has some.
        var depth = Self.mostHits + 1
        // At each place, the number of recordings with a line there.
        var reaching = [Int](repeating: 0, count: depth)
        var total = 0
        var found: [(id: String, lines: [SearchableLine])] = []
        let sought: [Any?] = words
        for id in ids {
            var lines: [SearchableLine] = []
            try run(statement, [id] + sought + [depth]) { lines.append(Self.line($0, from: 0)) }
            guard !lines.isEmpty else { continue }
            for place in lines.indices { reaching[place] += 1 }
            total += lines.count
            while total - reaching[depth - 1] > Self.mostHits {
                total -= reaching[depth - 1]
                depth -= 1
            }
            found.append((id, lines))
        }
        var result = SearchLines(leavesOut: total > Self.mostHits)
        // Every recording gives all its places but the last, and the newest share what is left.
        var room = Self.mostHits - (total - reaching[depth - 1])
        for (id, lines) in found {
            var count = min(lines.count, depth - 1)
            if lines.count >= depth, room > 0 {
                count += 1
                room -= 1
            }
            if count > 0 { result.lines[id] = Array(lines.prefix(count)) }
        }
        return result
    }

    /// A line from its position in `column` and its text in the next one.
    private static func line(_ statement: OpaquePointer, from column: Int32) -> SearchableLine {
        let position = sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
        return SearchableLine(position: position, text: text(statement, column + 1))
    }
}

/// The matching lines of each recording.
struct SearchLines: Equatable {
    var lines: [String: [SearchableLine]] = [:]
    /// There are more than these.
    var leavesOut = false
}
