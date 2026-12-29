import Foundation
import Testing

@Suite struct LibraryWordingTests {
    /// The page is called Library. Reads the English of the string catalogue, keys and values,
    /// plural forms included. The built app will not do: it carries a table only for plural
    /// entries. Text written in code and missing from the catalogue is not seen.
    @Test func noStringOfTheAppSaysHistory() throws {
        let catalogue = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "AvaNevis/Localizable.xcstrings")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: catalogue)) as? [String: Any])
        let entries = try #require(root["strings"] as? [String: Any])

        func values(in node: Any) -> [String] {
            guard let table = node as? [String: Any] else { return [] }
            return table.flatMap { key, child in key == "value" ? [child as? String].compactMap { $0 } : values(in: child) }
        }
        let strings = entries.keys + entries.values.flatMap(values)

        // Reading nothing would pass the last check.
        #expect(strings.contains("Library"))
        #expect(strings.contains("%lld more needs attention. See Library."))
        #expect(strings.filter { $0.contains(/\bHistory\b/) } == [])
    }
}
