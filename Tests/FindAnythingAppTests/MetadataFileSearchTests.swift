import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class MetadataFileSearchTests: XCTestCase {
    @MainActor
    func testSlowFilesystemValidationDoesNotBlockMainActorOrHoldSearchOpen() async {
        var mainActorRan = false
        let start = ContinuousClock.now
        let results: [SearchResult] = await withCheckedContinuation { continuation in
            let gate = MetadataValidation(continuation)
            gate.start([("/slow-file", nil)], request: SearchRequest(query: "slow"), sources: [], validate: { _, _, _, _ in
                Thread.sleep(forTimeInterval: 1)
                return nil
            })
            Task { @MainActor in mainActorRan = true }
        }
        XCTAssertTrue(mainActorRan)
        XCTAssertTrue(results.isEmpty)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(900))
    }

    @MainActor
    func testRootSourceFindsFreshFilesAndKeepsContentBelowNames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("forecast.md")
        try Data("budget".utf8).write(to: file)
        let sources = [SourceRecord(name: "Mac", path: "/", exclusions: [])]
        let name = try XCTUnwrap(MetadataFileSearch.result(path: file.path, request: SearchRequest(query: "forecast"), sources: sources))
        let content = try XCTUnwrap(MetadataFileSearch.result(path: file.path, request: SearchRequest(query: "budget"), sources: sources))
        let title = try XCTUnwrap(MetadataFileSearch.result(path: file.path, request: SearchRequest(query: "budget"), sources: sources, title: "Budget outlook"))
        XCTAssertTrue(name.nameMatched)
        XCTAssertFalse(content.nameMatched)
        XCTAssertEqual(title.matchKind, "Title match")
        XCTAssertGreaterThan(name.score, content.score)
        var excluded = sources[0]; excluded.exclusions = ["*.md"]
        XCTAssertNil(MetadataFileSearch.result(path: file.path, request: SearchRequest(query: "forecast"), sources: [excluded]))
    }

    @MainActor
    func testSingleWordAndMultipleWordQueriesRunThroughMacOSWithoutException() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = [SourceRecord(name: "Test", path: root.path)]
        for query in ["samplenotes", "sample notes"] {
            _ = await MetadataFileSearch.search(SearchRequest(query: query, mode: .names), sources: sources)
        }
    }

    @MainActor
    func testMetadataRespectsExclusionsCategoryAndSourceScope() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        try Data("notes".utf8).write(to: file)
        var source = SourceRecord(name: "Test", path: root.path, exclusions: [])
        let request = SearchRequest(query: "notes", mode: .names, category: .documents)
        XCTAssertEqual(MetadataFileSearch.result(path: file.path, request: request, sources: [source])?.nameMatched, true)
        source.exclusions = ["*.md"]
        XCTAssertNil(MetadataFileSearch.result(path: file.path, request: request, sources: [source]))
        source.exclusions = []
        source.availability = .paused
        XCTAssertNil(MetadataFileSearch.result(path: file.path, request: request, sources: [source]))
        source.availability = .online
        XCTAssertNil(MetadataFileSearch.result(path: file.path, request: SearchRequest(query: "notes", sourceID: "different"), sources: [source]))
        XCTAssertNil(MetadataFileSearch.result(path: file.path, request: SearchRequest(query: "notes", category: .other), sources: [source]))
    }

    @MainActor
    func testMetadataFileSearchSkipsSourcesWithCompletedInitialScan() async {
        let scanned = SourceRecord(name: "Scanned", path: "/tmp/scanned", lastScan: Date())
        let fresh = SourceRecord(name: "Fresh", path: "/tmp/fresh", lastScan: nil)
        let network = SourceRecord(name: "NAS", path: "/Volumes/NAS", kind: .network, lastScan: nil)

        let eligible = MetadataFileSearch.eligibleSources(
            for: SearchRequest(query: "report", mode: .names),
            sources: [scanned, fresh, network]
        )
        XCTAssertEqual(eligible.map(\.id), [fresh.id])

        // When all sources already completed initial discovery, MetadataFileSearch returns immediately.
        let start = ContinuousClock.now
        let results = await MetadataFileSearch.search(
            SearchRequest(query: "report", mode: .names),
            sources: [scanned]
        )
        XCTAssertTrue(results.isEmpty)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(50))
    }
}
