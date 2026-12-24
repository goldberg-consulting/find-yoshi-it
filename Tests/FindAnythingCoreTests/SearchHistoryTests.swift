import XCTest
@testable import FindAnythingCore

final class SearchHistoryTests: XCTestCase {
    func testHistoryPersistsQueryPreferenceWithoutCrossingCategories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("History-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("history.sqlite")
        let history = try SearchHistory(url: url)
        let apps = [ApplicationRecord(path: "/Calculator.app", name: "Calculator"), ApplicationRecord(path: "/Calendar.app", name: "Calendar")]
        try await history.record(query: "ca", path: apps[1].path)
        let reopened = try SearchHistory(url: url)
        let ranked = try await reopened.rank(apps, query: "ca")
        XCTAssertEqual(ranked.first?.name, "Calendar")
        var name = SearchResult(fileID: 1, sourceID: "s", sourceName: "s", filename: "notes.md", path: "/notes.md", fileExtension: "md", modifiedAt: Date())
        name.nameMatched = true
        let content = SearchResult(fileID: 2, sourceID: "s", sourceName: "s", filename: "other.md", path: "/other.md", fileExtension: "md", modifiedAt: Date())
        let code = SearchResult(fileID: 3, sourceID: "s", sourceName: "s", filename: "notes.py", path: "/notes.py", fileExtension: "py", modifiedAt: Date())
        for _ in 0..<5 { try await history.record(query: "notes", path: content.path); try await history.record(query: "notes", path: code.path) }
        let files = try await history.rank([code, content, name], query: "notes")
        XCTAssertEqual(files.map(\.fileID), [1,2,3])
    }

    func testHistoryDoesNotBoostUnrelatedQueries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryUnrelated-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = try SearchHistory(url: root.appendingPathComponent("history.sqlite"))
        let strong = SearchResult(fileID: 1, sourceID: "s", sourceName: "s", filename: "architecture.md", path: "/architecture.md", fileExtension: "md", modifiedAt: Date(), score: 0.10)
        let weak = SearchResult(fileID: 2, sourceID: "s", sourceName: "s", filename: "budget.md", path: "/budget.md", fileExtension: "md", modifiedAt: Date(), score: 0.05)
        for _ in 0..<10 {
            try await history.record(query: "budget", path: weak.path)
        }
        let ranked = try await history.rank([strong, weak], query: "architecture")
        XCTAssertEqual(ranked.map(\.fileID), [1, 2])
    }

    func testHistoryAppliesBoundedBonusForMatchingAndPrefixQueries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryBounded-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = try SearchHistory(url: root.appendingPathComponent("history.sqlite"))
        let strong = SearchResult(fileID: 1, sourceID: "s", sourceName: "s", filename: "q3-plan.md", path: "/q3-plan.md", fileExtension: "md", modifiedAt: Date(), score: 0.10)
        let close = SearchResult(fileID: 2, sourceID: "s", sourceName: "s", filename: "q3-draft.md", path: "/q3-draft.md", fileExtension: "md", modifiedAt: Date(), score: 0.096)
        let weak = SearchResult(fileID: 3, sourceID: "s", sourceName: "s", filename: "notes.md", path: "/notes.md", fileExtension: "md", modifiedAt: Date(), score: 0.02)

        for _ in 0..<5 {
            try await history.record(query: "budget", path: close.path)
        }
        for _ in 0..<25 {
            try await history.record(query: "budget", path: weak.path)
        }

        // Prefix query "budg" promotes closely-ranked `close`, but cannot let `weak` override `strong`.
        let prefixRanked = try await history.rank([strong, close, weak], query: "budg")
        XCTAssertEqual(prefixRanked.first?.fileID, 2)
        XCTAssertEqual(prefixRanked.last?.fileID, 3)

        // Even for exact query "budget", bounded bonus prevents weak match from overriding strong relevance.
        let exactRanked = try await history.rank([strong, weak], query: "budget")
        XCTAssertEqual(exactRanked.map(\.fileID), [1, 3])
    }
}
