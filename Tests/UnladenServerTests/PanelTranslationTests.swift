import Foundation
import Testing

/// The panel's translation tables hold the same entries in the same order.
@Suite struct PanelTranslationTests {
    /// What an entry of a table translates: a line's first string, or its
    /// pattern.
    private func entry(_ line: Substring) -> String? {
        let line = line.drop { $0 == " " }
        let body: Substring
        let end: Character
        if line.hasPrefix("[/") {
            (body, end) = (line.dropFirst(2), "/")
        } else if let quote = line.first, quote == "'" || quote == "\"" {
            (body, end) = (line.dropFirst(), quote)
        } else {
            return nil
        }
        var text = "", escaped = false
        for character in body {
            if character == end, !escaped { return text }
            escaped = character == "\\" && !escaped
            text.append(character)
        }
        return nil
    }

    private func tables() throws -> [String: [String]] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOfFile: root.appendingPathComponent("Sources/UnladenServer/Panel/i18n.js").path, encoding: .utf8)
        var tables: [String: [String]] = [:]
        var language: String?
        for line in text.split(separator: "\n") {
            if line == "};" { language = nil }
            // Two spaces: a language. Six: an entry (a long one's value is deeper).
            if line.hasPrefix("  "), line.dropFirst(2).first != " ", line.hasSuffix(": {") {
                language = line.dropFirst(2).dropLast(3).filter { $0 != "'" }
            } else if let language, line.hasPrefix("      "), line.dropFirst(6).first != " ", let entry = entry(line) {
                tables[language, default: []].append(entry)
            }
        }
        return tables
    }

    @Test func everyLanguageHasTheSameEntriesInTheSameOrder() throws {
        let tables = try tables()
        #expect(tables.keys.sorted() == ["ja", "zh", "zh-Hant"])
        let zh = try #require(tables["zh"])
        #expect(zh.count > 300)
        #expect(Set(zh).count == zh.count, "an entry is written twice")
        for (language, entries) in tables {
            let missing = zh.filter { !entries.contains($0) }, extra = entries.filter { !zh.contains($0) }
            #expect(missing.isEmpty && extra.isEmpty, "\(language) lacks \(missing) and adds \(extra)")
            let moved = zip(zh, entries).first { $0 != $1 }
            #expect(moved == nil, "\(language) differs from zh in order at \(moved?.1 ?? "")")
        }
    }
}
