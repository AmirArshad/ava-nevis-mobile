import AVCore
@testable import AVLibrary
import Foundation
import SQLite3
import Testing

@Suite struct SearchTests {
    private func seeded() async throws -> (TestLibrary, FileRecordingLibrary, RecordingID) {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture())
        try await library.rename(id, to: "Café résumé")
        try await library.saveTranscript(transcript([
            (0, 2, "The Übergang was naïve."), (2.5, 4, "می‌خواهم كتاب را ببينم"), (5, 6, "今日は会議です"), (7, 8, "50% of \"it\" at 9"),
        ]), for: id)
        return (files, library, id)
    }

    @Test(arguments: [
        ("CAFE", nil as Double?), ("resume cafe", nil), ("ubergang NAIVE", 0.0), ("bergan", 0.0), ("کتاب", 2.5), ("ميخواهم", 2.5),
        ("ببینم", 2.5), ("ها", nil), ("会議", 5.0), ("議", 5.0), ("50%", 7.0), ("\"it\"", 7.0), ("۵۰", 7.0),
    ])
    func words(_ query: String, _ position: Double?) async throws {
        let (_, library, id) = try await seeded()
        let hits = try await library.search(query).hits
        if query == "ها" {
            #expect(hits.isEmpty)
        } else {
            #expect(hits.map(\.recordingID) == [id])
            #expect(hits.map(\.position) == [position])
        }
    }

    @Test func noWordsNoHits() async throws {
        let (_, library, _) = try await seeded()
        for query in ["", "  ", "cafe missing", "ubergang ببینم", "' OR 1=1 --", "NEAR(", "*"] {
            #expect(try await library.search(query).hits.isEmpty, "\(query)")
        }
    }

    @Test func changesShowAtOnce() async throws {
        let (files, library, id) = try await seeded()
        #expect(try await library.search("Übergang").hits.count == 1)
        try await library.saveTranscript(transcript([(0, 2, "Something else.")]), for: id)
        #expect(try await library.search("Übergang").hits.isEmpty)
        #expect(try await library.search("something").hits.count == 1)
        try await library.rename(id, to: "Other name")
        #expect(try await library.search("café").hits.isEmpty)
        try await library.delete(id)
        #expect(try await library.search("something").hits.isEmpty)
        // Its words are not left in the index file either.
        let index = try Data(contentsOf: files.directories.search.appendingPathComponent("library-index.sqlite"))
        #expect(index.range(of: Data("something".utf8)) == nil)
    }

    /// The Markdown has whole seconds only, so short lines often share a time.
    @Test func linesAtOneTimeAreAllFound() async throws {
        let (_, library, id) = try await seeded()
        try await library.saveTranscript(transcript([(0, 0, "budget one"), (0, 0, "budget two"), (0, 0, "budget two"), (3, 4, "budget three")]), for: id)
        let hits = try await library.search("budget").hits
        #expect(hits.map(\.snippet) == ["budget one", "budget two", "budget three"])
        #expect(Set(hits.map(\.id)).count == 3)
    }

    @Test func aLineWithANullCharacterIsShownWhole() async throws {
        let (_, library, id) = try await seeded()
        try await library.saveTranscript(transcript([(1, 2, "before\u{0}after")]), for: id)
        #expect(try await library.search("after").hits.map(\.snippet) == ["before\u{0}after"])
    }

    @Test func recordingsWithHitsAreNewestFirst() async throws {
        let files = try TestLibrary()
        let library = files.open()
        var ids: [RecordingID] = []
        for offset in [0.0, 200, -100, 200] {
            let id = try await library.commit(files.capture("s\(ids.count)", at: TestLibrary.clock + offset))
            try await library.saveTranscript(transcript([(0, 1, ids.count == 0 ? "nothing" : "budget")]), for: id)
            ids.append(id)
        }
        let all = try await library.recordings().map(\.id)
        #expect(try await library.search("budget").hits.map(\.recordingID) == all.filter { $0 != ids[0] })
    }

    /// The flag sits on the folder, so a folder made again has to get it again.
    @Test func aSearchFolderMadeAgainStaysOutOfTheBackup() async throws {
        let (files, library, _) = try await seeded()
        #expect(try await library.search("naive").hits.count == 1)
        try FileManager.default.removeItem(at: files.directories.search)
        #expect(try await library.search("naive").hits.count == 1)
        var folder = files.directories.search
        folder.removeAllCachedResourceValues()
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func aMissingOrBrokenIndexIsMadeAgain() async throws {
        let (files, library, _) = try await seeded()
        let index = files.directories.search.appendingPathComponent("library-index.sqlite")
        #expect(try await library.search("naive").hits.count == 1)
        try FileManager.default.removeItem(at: index)
        #expect(try await library.search("naive").hits.count == 1)
        try Data(repeating: 7, count: 9000).write(to: index)
        #expect(try await files.open().search("naive").hits.count == 1)
        // Damage in the middle of a file that is open.
        let size = try Data(contentsOf: index).count
        let handle = try FileHandle(forWritingTo: index)
        try handle.seek(toOffset: 4096)
        try handle.write(contentsOf: Data(repeating: 0xEE, count: size - 4096))
        try handle.close()
        #expect(try await files.open().search("naive").hits.count == 1)
    }

    /// Every hit and its place, by the rule and without the index: recordings newest first,
    /// in each the title and then the lines by time.
    private func expected(_ query: String, _ library: FileRecordingLibrary) async throws -> [SearchHit] {
        let words = SearchText.words(query).map { Array($0.utf8) }
        var hits: [SearchHit] = []
        for recording in try await library.recordings() {
            if SearchText.matches(recording.title, words: words) { hits.append(SearchHit(recordingID: recording.id, position: nil, snippet: recording.title)) }
            for segment in try await library.transcript(for: recording.id)?.segments ?? [] where SearchText.matches(segment.text, words: words) {
                hits.append(SearchHit(recordingID: recording.id, position: segment.start, snippet: segment.text))
            }
        }
        return hits
    }

    private static let queries = ["budget", "bud", "bu", "budget 1", "budget line 1", "Übergang", "کتاب", "会議", "title 1", "roadmap", "nowhere"]

    /// Several recordings with transcripts, one without, and one of the desktop.
    private func corpus(_ count: Int) async throws -> (TestLibrary, FileRecordingLibrary, [RecordingID]) {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        var ids: [RecordingID] = []
        for index in 0..<count {
            let id = try await library.commit(files.capture("s\(index)", at: TestLibrary.clock + Double(index % 3) * 100 + Double(index)))
            if index % 4 == 1 { try await library.rename(id, to: "Budget title \(index)") }
            if index != 2 {
                try await library.saveTranscript(transcript((0..<4).map {
                    (Double($0), Double($0) + 1, ["budget line", "Der Übergang", "می‌خواهم كتاب", "今日は会議 budget"][$0] + " \(index)")
                }), for: id)
            }
            ids.append(id)
        }
        return (files, library, ids)
    }

    private func expectAll(_ files: TestLibrary, _ library: FileRecordingLibrary, _ label: String) async throws {
        for query in Self.queries {
            let hits = try await expected(query, library)
            #expect(hits.isEmpty == (query == "nowhere"), "\(label): \(query)")
            #expect(try await library.search(query).hits == hits, "\(label): \(query)")
        }
    }

    @Test func theHitsAndTheirOrderAreThoseOfTheFiles() async throws {
        let (files, library, _) = try await corpus(12)
        try await expectAll(files, library, "cold")
        try await expectAll(files, library, "warm")
        try await expectAll(files, files.open(), "next launch")
    }

    /// Changed, removed and added in one update, by this library and behind its back.
    @Test func anUpdateBringsTheIndexInLine() async throws {
        let (files, library, ids) = try await corpus(12)
        try await expectAll(files, library, "before")
        try await library.saveTranscript(transcript([(0, 1, "budget line 2, changed"), (1, 2, "今日は会議")]), for: ids[3])
        try await library.rename(ids[4], to: "Budget title 3")
        try await library.delete(ids[5])
        _ = try await library.commit(files.capture("new", at: TestLibrary.clock + 5_000))
        try files.write(desktopTranscript.replacingOccurrences(of: "roadmap", with: "budget"), to: "meeting_20260302_101500.md")
        try await expectAll(files, library, "changed")
        var rows = try files.rows()
        rows.removeAll { [ids[6], ids[7]].map(\.rawValue).contains(RecordMapping.id($0)) }
        try LibraryContents.serialize(rows).write(to: files["meetings.json"])
        try await expectAll(files, library, "an older list")
    }

    // MARK: While the first index is made

    /// Many recordings, written without the library: that forces every file to disk.
    private func many() throws -> (TestLibrary, FileRecordingLibrary, [RecordingID]) {
        let files = try TestLibrary()
        let ids = (0..<40).map { "20260302_1015\($0 + 10)" }
        try files.write("[" + ids.enumerated().map { desktopRecord(id: $1, title: $0 % 4 == 1 ? "Budget title \($0)" : "Roadmap") }.joined(separator: ",") + "]", to: "meetings.json")
        for (index, id) in ids.enumerated() {
            try files.write("sound", to: "meeting_\(id).opus")
            let lines = ["budget line \(index)", "Der Übergang \(index)", "می‌خواهم كتاب", "今日は会議 budget \(index)"]
            try files.write("## Transcript\n\n" + lines.enumerated().map { "**[00:0\($0) - 00:0\($0 + 1)]**  \n\($1)\n" }.joined(separator: "\n"), to: "meeting_\(id).md")
        }
        return (files, files.open(), ids.map(RecordingID.init(_:)))
    }

    private func indexFile(_ files: TestLibrary) throws -> Data {
        try Data(contentsOf: files.directories.search.appendingPathComponent("library-index.sqlite"))
    }

    /// The library as a new launch finds it, without an index. `atPart` runs inside the
    /// library's turn, each time files for a part of the index were read.
    private func unindexed(_ files: TestLibrary, atPart: @escaping @Sendable (FileRecordingLibrary, Int) throws -> Void) -> FileRecordingLibrary {
        try? FileManager.default.removeItem(at: files.directories.search)
        let place = Place()
        let library = FileRecordingLibrary(
            directories: files.directories,
            hooks: LibraryHooks(cut: { step in if case .indexPartRead(let part) = step, let library = place.library { try atPart(library, part) } }),
            timeZone: { TestLibrary.zone }, now: { files.time.now }
        )
        place.library = library
        return library
    }

    private final class Place: @unchecked Sendable { weak var library: FileRecordingLibrary? }

    private final class Log<Item: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Item] = []
        var items: [Item] { lock.withLock { stored } }
        func add(_ item: Item) { lock.withLock { stored.append(item) } }
    }

    /// The other calls get their turn, and no search answers from a part of the index.
    @Test func aSearchThatComesWhileTheIndexIsMadeWaitsAndOtherCallsDoNot() async throws {
        let (files, plain, ids) = try many()
        let all = try await expected("budget", plain)
        let ended = Log<String>(), calls = Log<Task<Void, any Error>>(), searches = Log<Task<[SearchHit], any Error>>()
        let library = unindexed(files) { library, part in
            calls.add(Task {
                let found = try await library.recording(ids[0])
                ended.add(found == nil ? "no recording" : "call")
            })
            searches.add(Task { try await library.search("budget").hits })
        }
        #expect(try await library.search("budget").hits == all)
        ended.add("search")
        // Each recording is read in a turn of its own, so that no more than one is in memory.
        #expect(searches.items.count == ids.count)
        for search in searches.items { #expect(try await search.value == all) }
        #expect(ended.items.first == "call")
    }

    /// Deleted, renamed, transcribed again and added, when a part of the files was read and
    /// the rest was not. The answer is that of the library at the end.
    @Test func changesWhileTheIndexIsMade() async throws {
        let (files, _, ids) = try many()
        let changes = Log<Task<Void, any Error>>()
        let capture = try files.capture("new", at: TestLibrary.clock + 5_000)
        let library = unindexed(files) { library, part in
            switch part {
            case 1: for id in [ids[0], ids[39], ids[20]] { changes.add(Task { try await library.delete(id) }) }
            case 2:
                for id in [ids[1], ids[38]] {
                    changes.add(Task { try await library.save(transcript([(0, 1, "budget changed"), (1, 2, "Der Übergang")]), for: id, choosing: .replace) })
                }
            case 3:
                changes.add(Task { try await library.rename(ids[37], to: "Budget title 1, renamed") })
                changes.add(Task { _ = try await library.commit(capture) })
            default: break
            }
        }
        _ = try await library.search("budget").hits
        try #require(changes.items.count == 7)
        for change in changes.items { try await change.value }
        try await expectAll(files, library, "after")
        // Nor are the words of a deleted recording left in the file.
        #expect(try indexFile(files).range(of: Data("budget line 39".utf8)) == nil)
        #expect(try indexFile(files).range(of: Data("budget line 21".utf8)) != nil)
    }

    /// Whether the app ends there or the disk refuses, a part is never taken for the whole.
    @Test(arguments: [1, 2, 20, 39, 40]) func anIndexThatIsOnlyPartlyMade(_ part: Int) async throws {
        let (files, plain, _) = try many()
        let search = files.directories.search, atTheEnd = files.base.appendingPathComponent("at the end")
        let library = unindexed(files) { _, read in
            guard read == part else { return }
            try FileManager.default.copyItem(at: search, to: atTheEnd)
            throw PowerCut()
        }
        let all = try await expected("budget", plain)
        #expect(try await library.search("budget").hits == all)
        #expect(try FileManager.default.contentsOfDirectory(atPath: search.path) == ["library-index.sqlite"])
        // What a launch finds when the app ended at that point.
        try FileManager.default.removeItem(at: search)
        try FileManager.default.moveItem(at: atTheEnd, to: search)
        let next = files.open()
        try await next.start()
        #expect(try FileManager.default.contentsOfDirectory(atPath: search.path).allSatisfy { !$0.contains("new") })
        #expect(try await next.search("budget").hits == all)
        try await expectAll(files, next, "part \(part)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: search.path) == ["library-index.sqlite"])
    }

    /// An update that fails half way changes nothing, and the next one starts from there.
    @Test func aFailureInTheMiddleOfAnUpdateLeavesTheIndexAsItWas() throws {
        let files = try TestLibrary()
        let url = files.base.appendingPathComponent("index.sqlite")
        let index = try SearchIndex(url: url)
        func lines(_ id: String) -> [SearchableLine] { [SearchableLine(position: nil, text: "title \(id)"), SearchableLine(position: 1, text: "budget \(id)")] }
        try index.update(signatures: ["a": "1", "b": "1"], lines: lines)
        let before = try index.search(["budget"]).lines
        #expect(Set(before.keys) == ["a", "b"])

        // Another connection makes the last insert of every recording fail.
        var other: OpaquePointer?
        #expect(sqlite3_open(url.path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        #expect(sqlite3_exec(other, "CREATE TRIGGER refuse BEFORE INSERT ON recordings WHEN new.id = 'c' BEGIN SELECT RAISE(ABORT, 'no'); END", nil, nil, nil) == SQLITE_OK)
        #expect(throws: SearchIndex.Failure.self) { try index.update(signatures: ["b": "2", "c": "1"], lines: lines) }
        #expect(try index.search(["budget"]).lines == before)
        #expect(sqlite3_exec(other, "DROP TRIGGER refuse", nil, nil, nil) == SQLITE_OK)
        try index.update(signatures: ["b": "2", "c": "1"], lines: lines)
        #expect(try Set(index.search(["budget"]).lines.keys) == ["b", "c"])
        try index.remove("b")
        #expect(try Set(index.search(["budget"]).lines.keys) == ["c"])
    }

    /// It was closed twice, which crashed now and then.
    @Test func anIndexThatCannotBeOpenedIsClosedOnce() async throws {
        let files = try TestLibrary()
        let noFolder = files.base.appendingPathComponent("a file"), damaged = files.base.appendingPathComponent("damaged.sqlite")
        for url in [noFolder, damaged] { try Data(repeating: 7, count: 5_000).write(to: url) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<200 {
                        #expect(throws: SearchIndex.Failure.self) { _ = try SearchIndex(url: noFolder.appendingPathComponent("index.sqlite")) }
                        #expect(throws: SearchIndex.Failure.self) { _ = try SearchIndex(url: damaged) }
                    }
                }
            }
        }
    }

    @Test func withoutAnIndexTheFilesAreRead() async throws {
        let (files, _, _) = try await seeded()
        let folder = files.directories.search
        try FileManager.default.removeItem(at: folder)
        let library = files.open()
        try await library.start()
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        #expect(try await library.search("ubergang naive").hits.map(\.position) == [0])
        // The timing file, which has 2.5, is not read: the transcript has whole seconds.
        #expect(try await library.search("کتاب").hits.map(\.position) == [2])
    }

    /// In the corpus every line starts on a whole second.
    @Test func withoutAnIndexTheHitsAreThoseOfTheIndex() async throws {
        let (files, library, _) = try await corpus(12)
        try FileManager.default.removeItem(at: files.directories.search)
        try Data().write(to: files.directories.search)
        try await expectAll(files, library, "no index")
    }

    /// The desktop cuts its lines into short pieces for subtitles. Without an index the lines
    /// are those of the transcript, so words of two pieces are found together.
    @Test func withoutAnIndexTheLinesOfTheTranscriptAreSearched() async throws {
        let (files, library, id) = try await seeded()
        try await library.saveTranscript(
            transcript([(1, 20, "alpha one two three four five six seven eight nine ten eleven twelve thirteen fourteen omega")]), for: id
        )
        let name = try #require(try files.names { $0.hasPrefix("meeting_") && $0.contains("captions") }.first)
        var sidecar = try #require(try JSONValue.parse(Data(contentsOf: files[name])).value.objectValue)
        sidecar["mobileSegments"] = nil
        sidecar["cues"] = .array([(1000, "alpha one two three four five six seven"), (8000, "eight nine ten eleven twelve thirteen fourteen omega")]
            .map { .object(JSONObject([("startMs", .int($0.0)), ("endMs", .int($0.0 + 5000)), ("text", .string($0.1))])) })
        try JSONValue.object(sidecar).serialized().write(to: files[name])
        #expect(try await library.search("alpha omega").hits.isEmpty)
        #expect(try await library.search("omega").hits.map(\.position) == [8])
        try FileManager.default.removeItem(at: files.directories.search)
        try Data().write(to: files.directories.search)
        #expect(try await library.search("alpha omega").hits.map(\.position) == [1])
        #expect(try await library.search("omega").hits.map(\.position) == [1])
    }

    /// A second try mends a damaged index. On a full disk it would only read every file again.
    @Test(arguments: [true, false]) func anIndexOnAFullDiskIsNotTriedTwice(_ isFull: Bool) async throws {
        let (files, _, _) = try await seeded()
        let tries = Log<Int>()
        let library = FileRecordingLibrary(
            directories: files.directories,
            hooks: LibraryHooks(cut: { step in
                guard step == .indexUpdating else { return }
                tries.add(1)
                throw SearchIndex.Failure(message: "refused", isDiskFull: isFull)
            }),
            timeZone: { TestLibrary.zone }, now: { files.time.now }
        )
        #expect(try await library.search("naive").hits.count == 1)
        #expect(tries.items.count == (isFull ? 1 : 2))
    }

    /// Making the first index has read every file already. Without room for it the search that
    /// waited does not begin again: it reads the transcripts, which have whole seconds.
    @Test(arguments: [true, false]) func aFirstIndexOnAFullDiskIsNotTriedAgain(_ isFull: Bool) async throws {
        let (files, _, _) = try await seeded()
        let tries = Log<Int>()
        try FileManager.default.removeItem(at: files.directories.search)
        let library = FileRecordingLibrary(
            directories: files.directories,
            hooks: LibraryHooks(cut: { step in
                if step == .indexUpdating { tries.add(1) }
                if case .indexPartRead = step { throw SearchIndex.Failure(message: "refused", isDiskFull: isFull) }
            }),
            timeZone: { TestLibrary.zone }, now: { files.time.now }
        )
        #expect(try await library.search("کتاب").hits.map(\.position) == [isFull ? 2 : 2.5])
        #expect(tries.items.count == (isFull ? 0 : 1))
    }

    /// One recording with more lines than a search gives does not hide the others.
    @Test func aCommonWordGivesTheFirstLinesOfEveryRecording() throws {
        let files = try TestLibrary()
        let index = try SearchIndex(url: files.base.appendingPathComponent("index.sqlite"))
        let long = (0..<2 * SearchIndex.mostHits).map { SearchableLine(position: Double($0), text: "the line \($0)") }
        try index.update(signatures: ["a": "1", "b": "1", "c": "1"]) { id in
            switch id {
            case "a": long.reversed()
            case "b": [SearchableLine(position: 90_000, text: "the last word"), SearchableLine(position: nil, text: "The title")]
            default: [SearchableLine(position: 1, text: "zero")]
            }
        }
        for word in ["the", "th"] {
            let found = try index.search([word]), hits = found.lines
            #expect(found.leavesOut)
            #expect(hits["b"]?.map(\.position) == [nil, 90_000])
            #expect(hits["a"] == Array(long.prefix(SearchIndex.mostHits - 2)))
            #expect(hits["c"] == nil)
        }
        #expect(try index.search(["line", "1999"]).lines["a"]?.map(\.position) == [1999])
        #expect(try !index.search(["line", "1999"]).leavesOut)
    }

    /// The lines of many recordings in the shapes that decide who gives how many.
    private static func lines(_ shape: [Int]) -> [String: [SearchableLine]] {
        let texts = ["the abacus", "theory", "Thé end", "من آمدم", "我们开会", "nothing here"]
        var library: [String: [SearchableLine]] = [:]
        for (recording, count) in shape.enumerated() {
            var lines = (0..<count).map { index in
                // Not in the order of time, and some at the same time.
                let pick = (recording &* 7 &+ index &* index) % texts.count
                return SearchableLine(position: Double((index &* 37) % max(1, count * 2 / 3)), text: "\(texts[pick]) \(recording) \(index)")
            }
            lines.insert(SearchableLine(position: nil, text: "The title of the abacus \(recording)"), at: count / 2)
            library[String(format: "%04d", recording)] = lines
        }
        return library
    }

    /// What `search` promises, worked out over every line: each recording gives its first
    /// before any gives its second, and the newest come first.
    private static func firstLines(_ library: [String: [SearchableLine]], _ words: [String]) -> SearchLines {
        let wanted = words.map { Array($0.utf8) }
        let places = library.flatMap { id, lines in
            lines.enumerated().filter { SearchText.matches($0.element.text, words: wanted) }
                .sorted { ($0.element.position ?? -1, $0.offset) < ($1.element.position ?? -1, $1.offset) }
                .enumerated().map { (place: $0.offset, id: id, line: $0.element.element) }
        }.sorted { ($0.place, $1.id) < ($1.place, $0.id) }
        var result = SearchLines(leavesOut: places.count > SearchIndex.mostHits)
        for found in places.prefix(SearchIndex.mostHits) { result.lines[found.id, default: []].append(found.line) }
        return result
    }

    @Test(arguments: [
        // Many with a few each, one much longer than all others, a few long ones, and few lines in all.
        (0..<400).map { $0 % 7 }, [2500] + Array(repeating: 2, count: 60), [900, 0, 700, 3, 800], [5, 0, 3],
    ])
    func theSameLinesAreFoundHoweverManyHaveTheWords(_ shape: [Int]) throws {
        let files = try TestLibrary()
        let index = try SearchIndex(url: files.base.appendingPathComponent("index.sqlite"))
        let library = Self.lines(shape)
        try index.update(signatures: library.mapValues { _ in "1" }) { library[$0] ?? [] }
        let queries = ["th", "a", "من", "会", "zz", "the", "the ab", "th ab", "theory the", "abacus zz"]
        // All lines of the longer words sorted, or one recording after the other.
        for mostSorted in [1_000_000, 0] {
            index.mostSorted = mostSorted
            for query in queries {
                let words = SearchText.words(query)
                #expect(try index.search(words) == Self.firstLines(library, words), "\(query), \(mostSorted)")
            }
        }
    }

    /// The index of an earlier version is made again.
    @Test func anIndexOfAnEarlierVersionIsReplaced() async throws {
        let (files, library, _) = try await seeded()
        let hits = try await library.search("naive").hits
        let index = files.directories.search.appendingPathComponent("library-index.sqlite")
        try SearchIndex(url: index).execute("PRAGMA user_version=1")
        #expect(throws: SearchIndex.Failure.self) { _ = try SearchIndex(url: index) }
        #expect(try await files.open().search("naive").hits == hits)
        _ = try SearchIndex(url: index)
    }

    /// Exactly as many as a search gives, and one more.
    @Test(arguments: [0, 1]) func onlyWhatIsReallyLeftOutIsSaid(more: Int) async throws {
        let files = try TestLibrary()
        let index = try SearchIndex(url: files.base.appendingPathComponent("index.sqlite"))
        let lines = (0..<SearchIndex.mostHits + more).map { SearchableLine(position: Double($0), text: "the line \($0)") }
        try index.update(signatures: ["a": "1"]) { _ in lines }
        let found = try index.search(["the"])
        #expect(found == SearchLines(lines: ["a": Array(lines.prefix(SearchIndex.mostHits))], leavesOut: more > 0))

        // The same without an index, with the last line in an older recording.
        let library = files.open()
        for (offset, texts) in [Array(lines.suffix(more).map(\.text)), Array(lines.prefix(SearchIndex.mostHits).map(\.text))].enumerated() where !texts.isEmpty {
            let id = try await library.commit(files.capture("s\(offset)", at: TestLibrary.clock + Double(offset) * 100))
            try await library.saveTranscript(transcript(texts.enumerated().map { (Double($0.offset), Double($0.offset) + 1, $0.element) }), for: id)
        }
        try? FileManager.default.removeItem(at: files.directories.search)
        try Data().write(to: files.directories.search)
        let result = try await library.search("the")
        #expect(result.hits.count == SearchIndex.mostHits && result.leavesOut == (more > 0))
    }

    /// Without an index too there is an end, and then the newest recordings count.
    @Test func withoutAnIndexTheSearchEndsWithEnoughLines() async throws {
        let files = try TestLibrary()
        let library = files.open()
        var ids: [RecordingID] = []
        for index in 0..<3 {
            let id = try await library.commit(files.capture("s\(index)", at: TestLibrary.clock + Double(index) * 100))
            try await library.saveTranscript(transcript((0..<600).map { (Double($0), Double($0) + 1, "the line \($0)") }), for: id)
            ids.append(id)
        }
        try? FileManager.default.removeItem(at: files.directories.search)
        try Data().write(to: files.directories.search)
        let result = try await library.search("the"), hits = result.hits
        #expect(hits.count == SearchIndex.mostHits && result.leavesOut)
        #expect(hits.filter { $0.recordingID == ids[2] }.count == 600 && hits.last?.recordingID == ids[1])
        #expect(try await library.search("line 599").hits.count == 3)
    }

    @Test func aFullIndexSaysSo() throws {
        let files = try TestLibrary()
        let index = try SearchIndex(url: files.base.appendingPathComponent("index.sqlite"))
        try index.execute("PRAGMA max_page_count=1")
        let lines = (0..<2000).map { SearchableLine(position: Double($0), text: "a line with some words \($0)") }
        let failure = #expect(throws: SearchIndex.Failure.self) { try index.update(signatures: ["a": "1"]) { _ in lines } }
        #expect(failure?.isDiskFull == true)
    }
}

@Suite struct LibraryMemoryTests {
    private func read() async throws -> (FileRecordingLibrary, RecordingID, RecordingID) {
        let files = try TestLibrary()
        let library = files.open()
        let first = try await library.commit(files.capture("one"))
        let second = try await library.commit(files.capture("two", at: TestLibrary.clock + 60))
        try await library.saveTranscript(transcript([(0, 1, "budget")]), for: first)
        #expect(try await library.transcript(for: first) != nil)
        #expect(await library.lastRead != nil)
        return (library, first, second)
    }

    @Test func theLastTranscriptIsGivenBackWhenAskedTo() async throws {
        let (library, first, _) = try await read()
        await library.releaseCaches()
        #expect(await library.lastRead == nil)
        #expect(try await library.transcript(for: first)?.segments.map(\.text) == ["budget"])
    }

    @Test(arguments: [true, false]) func aDeleteGivesTheLastTranscriptBack(_ isTheOneRead: Bool) async throws {
        let (library, first, second) = try await read()
        try await library.delete(isTheOneRead ? first : second)
        #expect(await library.lastRead == nil)
    }
}

@Suite struct LibraryFolderTests {
    @Test func theTextOfAFile() throws {
        let files = try TestLibrary()
        let folder = LibraryFolder(url: files.directories.recordings)
        // Longer than one read, and with bytes that are no UTF-8.
        let long = String(repeating: "Übergang ", count: 30_000)
        try (Data(long.utf8) + Data([0xFF])).write(to: files["long.md"])
        try Data().write(to: files["empty.md"])
        try FileManager.default.createSymbolicLink(at: files["link.md"], withDestinationURL: files["long.md"])
        try FileManager.default.createDirectory(at: files["folder.md"], withIntermediateDirectories: false)
        #expect(mkfifo(files["pipe.md"].path, 0o600) == 0)
        #expect(folder.text("long.md") == long + "\u{FFFD}")
        #expect(folder.text("empty.md") == "")
        for name in ["link.md", "folder.md", "pipe.md", "missing.md"] { #expect(folder.text(name) == nil, "\(name)") }
    }
}

@Suite struct ExportTests {
    let id = RecordingID("20260302_101500")

    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

    @Test func markdownAndPlainTextUseTheSpeakersNames() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let markdown = try await library.exportTranscript(id, as: .markdown)
        #expect(markdown == files.directories.exports.appendingPathComponent("Roadmap sync.md"))
        #expect(try text(markdown) == desktopTranscript.replacingOccurrences(of: "**Speaker 1:**", with: #"**Zoë \<host\>:**"#))
        #expect(try text(await library.exportTranscript(id, as: .plainText)) == """
            Audio Transcript

            File: meeting_20260302_101500.opus
            Date: 2026-03-02 10:16:00
            Duration: 0:00:11
            Language: English
            Transcribed with: Diarization-guided Parakeet v3

            Transcript

            [00:00 - 00:05] Zoë <host>:
            We agreed to ship the quarterly roadmap on Friday.

            [00:06 - 00:11] Speaker 2:
            Then the onboarding checklist moves to next sprint.

            """)
    }

    /// The case of tests/js/subtitle-export-helpers.test.js, "strips Markdown formatting and normalizes timestamps".
    @Test func plainTextRules() {
        let markdown = [
            "# Weekly Sync", "", "**Date:** 2026-11-20", "**Language:** en", "", "---", "", "## Transcript", "",
            "**[00:00 - 00:13]** **Speaker 1:** We should **ship** this today.", "**[01:02:03 - 01:02:15]** Sounds good.",
            "***", "___", "### Notes", "Follow-up with **Alex** tomorrow.",
        ].joined(separator: "\r\n")
        #expect(TranscriptExport.plainText(markdown) == [
            "Weekly Sync", "", "Date: 2026-11-20", "Language: en", "", "Transcript", "",
            "[00:00 - 00:13] Speaker 1: We should ship this today.", "[01:02:03 - 01:02:15] Sounds good.", "Notes",
            "Follow-up with Alex tomorrow.", "",
        ].joined(separator: "\n"))
    }

    @Test func subtitlesComeFromTheTimingFile() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture())
        await #expect(throws: TranscriptExportError.noTranscript) { try await library.exportTranscript(id, as: .markdown) }
        try await library.rename(id, to: "Talk")
        try await library.saveTranscript(transcript([(0, 1.25, "Hello --> there."), (1.5, 3723.045, "Bye.")], speaker: nil), for: id)
        #expect(try text(await library.exportTranscript(id, as: .srt))
            == "1\n00:00:00,000 --> 00:00:01,250\nHello -> there.\n\n2\n00:00:01,500 --> 00:01:05,000\nBye.\n")
        #expect(try text(await library.exportTranscript(id, as: .vtt))
            == "WEBVTT\n\n00:00:00.000 --> 00:00:01.250\nHello -&gt; there.\n\n00:00:01.500 --> 00:01:05.000\nBye.\n")
    }

    /// `-->` is not allowed anywhere in the words of a cue.
    @Test(arguments: ["a ---> b", "a -----> b", "a --> b ---> c", "a --->\u{338} b"])
    func noArrowIsLeftInACue(_ words: String) throws {
        let cues = [CaptionCue(startMs: 0, endMs: 1000, text: words, speaker: "Speaker 1")]
        let names = SpeakerNames(record: JSONObject([]))
        for text in [TranscriptExport.srt(cues, names: names), TranscriptExport.vtt(cues, names: names)] {
            // By code units, as a parser reads it: a mark after the arrow does not hide it.
            let arrows = text.utf8.split(separator: 0x0A).filter { Data($0).range(of: Data("-->".utf8)) != nil }
            #expect(arrows.map { String(decoding: $0, as: UTF8.self).prefix(2) } == ["00"])
            #expect(Data(text.utf8).range(of: Data("Speaker 1: a -\(text.hasPrefix("WEBVTT") ? "&gt;" : ">")".utf8)) != nil)
        }
    }

    /// As on the desktop: WebVTT reads these three as markup, SRT knows no escapes.
    @Test func onlyWebVTTEscapesMarkup() {
        let cues = [CaptionCue(startMs: 0, endMs: 1000, text: "R&D <b>is</b> &amp; > 3", speaker: "Speaker 1")]
        let names = SpeakerNames(record: JSONObject([("ai", .object(JSONObject([("diarization", .object(JSONObject([
            ("speakerNames", .object(JSONObject([("Speaker 1", .string("Zoë <host> & Co"))]))),
        ])))])))]))
        #expect(TranscriptExport.vtt(cues, names: names).contains("\nZoë &lt;host&gt; &amp; Co: R&amp;D &lt;b&gt;is&lt;/b&gt; &amp;amp; &gt; 3\n"))
        #expect(TranscriptExport.srt(cues, names: names).contains("\nZoë <host> & Co: R&D <b>is</b> &amp; > 3\n"))
    }

    @Test func textToCopyIsTheTextOfThePageAndLeavesNoFile() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let copied = try await library.plainTranscript(id, version: nil)
        #expect(copied.contains("] Zoë <host>:") && !copied.contains("Speaker 1") && !copied.contains("**"))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: files.directories.exports.path)) ?? [] == [])
        // Every line of the page, as the page has it.
        let shown = try #require(try await library.transcript(for: id)).segments
        #expect(copied.split(separator: "\n").count == shown.count)
        #expect(zip(copied.split(separator: "\n"), shown).allSatisfy { $0.hasSuffix("\($1.speaker.map { "\($0): " } ?? "")\($1.text)") })
    }

    @Test func aNameIsAlsoCopiedFromAnEarlyFormOfTheTranscript() async throws {
        let files = try TestLibrary()
        try files.seedDesktop([desktopRecord().replacingOccurrences(of: "\"Speaker 1\"", with: "\"SPEAKER_01\"")])
        try files.write("# Meeting\n\n## Transcript\n\n**[00:00] SPEAKER_00:** We agreed.\n\n**[00:06] SPEAKER_01:** Then we left.\n",
                        to: "meeting_20260302_101500.md")
        let copied = try await files.open().plainTranscript(id, version: nil)
        #expect(copied == "[00:00] SPEAKER_00: We agreed.\n[00:06] Zoë <host>: Then we left.")
    }

    /// The timing file names the engine that ran, and reading it back asks for no particular one.
    @Test func appleSpeechTranscriptsExportInEveryFormat() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture())
        var spoken = transcript([(0, 1.25, "Hello there.")])
        spoken.engineRun.engine = .appleSpeech
        spoken.engineRun.engineLabel = "Apple Speech"
        try await library.saveTranscript(spoken, for: id)
        let name = try #require(RecordMapping.fileName(files.rows()[0], "captionsPath"))
        #expect(try JSONValue.parse(Data(contentsOf: files[name])).value.objectValue?["engine"] == .string("apple-speech"))
        let next = files.open()
        #expect(try text(await next.exportTranscript(id, as: .srt)) == "1\n00:00:00,000 --> 00:00:01,250\nHello there.\n")
        #expect(try text(await next.exportTranscript(id, as: .vtt)) == "WEBVTT\n\n00:00:00.000 --> 00:00:01.250\nHello there.\n")
        #expect(try text(await next.exportTranscript(id, as: .markdown)).contains("**Transcribed with:** Apple Speech\n"))
        #expect(try text(await next.exportTranscript(id, as: .plainText)).contains("[00:00 - 00:01]"))
        #expect(try await next.transcript(for: id)?.engineRun.engine == .appleSpeech)
    }

    @Test func subtitlesNeedRealTimings() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        await #expect(throws: TranscriptExportError.subtitleTimingsInvalid) { try await library.exportTranscript(id, as: .vtt) }
        try FileManager.default.removeItem(at: files["meeting_\(id).captions.json"])
        await #expect(throws: TranscriptExportError.subtitleTimingsMissing) { try await library.exportTranscript(id, as: .srt) }
        #expect(!FileManager.default.fileExists(atPath: files.directories.exports.path))
    }

    @Test func nothingIsReplaced() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.prepareExportsDirectory()
        try Data("mine".utf8).write(to: files.directories.exports.appendingPathComponent("roadmap SYNC.md"))
        let names = [try await library.exportTranscript(id, as: .markdown), try await library.exportTranscript(id, as: .markdown)]
        #expect(names.map(\.lastPathComponent) == ["Roadmap sync 2.md", "Roadmap sync 3.md"])
        #expect(try text(files.directories.exports.appendingPathComponent("roadmap SYNC.md")) == "mine")
    }

    @Test(arguments: [
        ("a/b\\c:d*?\"<>|e", "a b c d e"), ("../../etc", "etc"), (".hidden. ", "hidden"), ("///", "transcript"), ("Notes.md", "Notes"),
        ("CON", "file CON"), ("گفتگو ۱", "گفتگو ۱"), ("a\u{0}b\nc", "a b c"),
    ])
    func fileNames(_ title: String, _ name: String) {
        #expect(TranscriptExport.fileBaseName(title: title) == name)
    }

    @Test func longNamesFitTheFileSystem() {
        let name = TranscriptExport.fileBaseName(title: String(repeating: "会", count: 200))
        #expect(name.utf8.count <= 200 && name.allSatisfy { $0 == "会" })
    }

    @Test func theBackupChoiceIsApplied() async throws {
        let files = try TestLibrary()
        let library = files.open()
        func excluded(_ url: URL) throws -> Bool? {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        try await library.setIncludedInDeviceBackup(false)
        _ = try await library.commit(files.capture())
        #expect(try excluded(files.directories.recordings) == true)
        #expect(try excluded(files.directories.search) == true)
        try await library.setIncludedInDeviceBackup(true)
        #expect(try excluded(files.directories.recordings) == false)
    }

    /// A locked folder refuses the attribute.
    @Test(arguments: [true, false])
    func aBackupChoiceThatFailsHalfwayChangesNothing(included: Bool) async throws {
        let files = try TestLibrary()
        let library = files.open()
        let folders = [files.directories.recordings, files.directories.recentlyDeleted]
        func excluded() throws -> [Bool?] {
            try folders.map { try URL(fileURLWithPath: $0.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup }
        }
        try await library.setIncludedInDeviceBackup(!included)
        let before = try excluded()
        #expect(before == [included, included], "the first choice, of the recordings and of Recently Deleted")
        let locked = files.directories.recentlyDeleted
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }
        await #expect(throws: LibraryError.self) { try await library.setIncludedInDeviceBackup(included) }
        // Two changes within milliseconds: macOS sometimes brings the first one back for a
        // moment, also without this library. What counts is where it settles.
        var after = try excluded()
        for _ in 0..<200 where after != before {
            try await Task.sleep(for: .milliseconds(50))
            after = try excluded()
        }
        #expect(after == before, "the recordings and Recently Deleted")
    }
}
