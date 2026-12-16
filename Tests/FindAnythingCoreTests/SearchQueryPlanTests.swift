import XCTest
@testable import FindAnythingCore

final class SearchQueryPlanTests: XCTestCase {
    func testNaturalLanguageDropsFillerButRetainsSearchIntentAndAliases() {
        let plan = SearchQueryPlan("Please look for my CV")
        XCTAssertEqual(plan.groups, [["cv", "resume", "résumé", "curriculum vitae"]])
        XCTAssertEqual(SearchQueryPlan("Acme Care employment").groups.count, 3)
        XCTAssertTrue(SearchQueryPlan("quarterly budget").expression(allTerms: true).contains(" AND "))
        XCTAssertFalse(SearchQueryPlan("show me the budget").expression().contains("show"))
        XCTAssertFalse(SearchQueryPlan("It").groups.isEmpty, "Single literal terms must remain searchable")
    }

    func testNaturalRequestFindsResumeWithoutWeakFilenameFillerMatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Work experience".utf8).write(to: folder.appendingPathComponent("Jane Resume.md"))
        try Data("Unrelated".utf8).write(to: folder.appendingPathComponent("Look at my garden.md"))
        let engine = try SearchEngine(databaseURL: root.appendingPathComponent("index.sqlite"))
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)
        var request = SearchRequest(query: "Look for my CV", mode: .names)
        request.namesOnly = true
        let found = try await engine.search(request)
        XCTAssertEqual(found.map(\.filename), ["Jane Resume.md"])
        request.query = "CV"; request.mode = .exact
        let exact = try await engine.search(request)
        XCTAssertTrue(exact.isEmpty, "Exact mode must not expand CV to resume")
    }
}
