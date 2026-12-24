import XCTest
import VectorMath
@testable import FindAnythingCore

final class SearchPerformanceTests: XCTestCase {
    func testQueryTimeoutIsTypedAndConnectionRecovers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try Database(url: root.appendingPathComponent("index.sqlite"))
        XCTAssertThrowsError(try database.withQueryBudget(seconds: -1) {
            try database.rows("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000) SELECT sum(x) FROM n")
        }) { XCTAssertEqual($0 as? SearchInterruption, .timedOut) }
        let rows = try database.withQueryBudget(seconds: 1) { try database.rows("SELECT 42 AS value") }
        XCTAssertEqual(rows.first?.int("value"), 42)
        XCTAssertThrowsError(try database.withQueryBudget(seconds: 1) { try database.rows("SELECT * FROM nonexistent_table") }) {
            XCTAssertTrue($0 is DatabaseError, "Real database failures must not become timeouts")
        }
    }

    func testCanceledBudgetProducesCancellationAndClearsHandler() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let database = try Database(url: root.appendingPathComponent("index.sqlite"))
            XCTAssertThrowsError(try database.withQueryBudget(seconds: 10) { try database.rows("SELECT 1") }) {
                XCTAssertTrue($0 is CancellationError)
            }
            XCTAssertEqual(try database.rows("SELECT 42 AS value").first?.int("value"), 42)
        }
        try await task.value
    }

    func testPackedScoringAgreesWithReferenceAndRejectsMalformedVectors() {
        let query: [Float] = (0..<512).map { sin(Float($0)) }
        for offset in 0..<12 {
            let vector: [Float] = (0..<512).map { cos(Float($0 + offset)) }
            let packed = SemanticEncoder.pack(vector)
            let expected = SemanticEncoder.cosine(query, SemanticEncoder.unpack(packed))
            let actual = packed.withUnsafeBytes { bytes in query.withUnsafeBufferPointer { q in
                fy_packed_cosine(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, q.baseAddress, q.count)
            }}
            XCTAssertEqual(actual, expected, accuracy: 0.000001)
        }
        let bad = Data(repeating: 0, count: 524)
        let actual = bad.withUnsafeBytes { bytes in query.withUnsafeBufferPointer { q in
            fy_packed_cosine(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, q.baseAddress, q.count)
        }}
        XCTAssertEqual(actual, -2)
    }

    func testRepeatedPassagesCannotCrowdOtherDocumentsOutOfSemanticResults() async throws {
        let encoder = SemanticEncoder()
        guard let query = encoder.encode("The quarterly budget forecast") else { throw XCTSkip("Local embedding unavailable") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Long document".utf8).write(to: folder.appendingPathComponent("long.md"))
        try Data("Short document".utf8).write(to: folder.appendingPathComponent("short.md"))
        let url = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: url)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)
        let db = try Database(url: url)
        let files = try db.rows("SELECT name,content_id FROM files ORDER BY name")
        try db.transaction {
            try db.execute("DELETE FROM vectors")
            try db.execute("DELETE FROM passages")
            for (index, file) in files.enumerated() {
                let count = index == 0 ? 250 : 1
                for ordinal in 0..<count {
                    try db.execute("INSERT INTO passages(content_id,ordinal,text,location) VALUES(?,?,?,?)", [.integer(file.int("content_id")), .integer(Int64(ordinal)), .text("Budget forecast"), .text("Test")])
                    var vector = query
                    if index == 1 { vector[0] += 0.01 }
                    try db.execute("INSERT INTO vectors VALUES(?,?,?)", [.integer(db.lastID), .text(encoder.modelID), .blob(SemanticEncoder.pack(vector))])
                }
            }
        }
        let results = try await engine.search(SearchRequest(query: "The quarterly budget forecast", mode: .semantic, limit: 2))
        XCTAssertEqual(Set(results.map(\.filename)), Set(["long.md", "short.md"]))
    }

    func testReadOnlyPermissionFailureRequestsPersistentCacheRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("private-report.md")
        try Data("Confidential synthetic test marker".utf8).write(to: file)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let url = root.appendingPathComponent("index.sqlite")
        let writer = try SearchEngine(databaseURL: url)
        let source = try await writer.addSource(url: folder)
        try await writer.scan(sourceID: source.id)
        let purged = expectation(description: "Writer purges revoked content")
        let reader = try SearchEngine(databaseURL: url, readOnly: true, onAccessRevoked: { id in
            Task { try await writer.invalidateAccess(fileID: id); purged.fulfill() }
        })
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let results = try await reader.search(SearchRequest(query: "private-report", mode: .names))
        XCTAssertTrue(results.isEmpty)
        await fulfillment(of: [purged], timeout: 3)
        let db = try Database(url: url, readOnly: true)
        XCTAssertEqual(try db.rows("SELECT status FROM files").first?.string("status"), "denied")
        XCTAssertTrue(try db.rows("SELECT id FROM passages").isEmpty)
    }

    func testReadOnlySearchDoesNotResetWriterStateAndNamesSkipContents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Financial details".utf8).write(to: folder.appendingPathComponent("quarterly-report.md"))
        try Data("quarterly report appears only inside this file".utf8).write(to: folder.appendingPathComponent("unrelated.md"))
        let dbURL = root.appendingPathComponent("index.sqlite")
        let writer = try SearchEngine(databaseURL: dbURL)
        let source = try await writer.addSource(url: folder)
        try await writer.scan(sourceID: source.id)
        let db = try Database(url: dbURL)
        try db.execute("UPDATE sources SET availability='scanning' WHERE id=?", [.text(source.id)])
        let reader = try SearchEngine(databaseURL: dbURL, readOnly: true)
        XCTAssertEqual(try db.rows("SELECT availability FROM sources").first?.string("availability"), "scanning")
        var fast = SearchRequest(query: "arterly", mode: .names)
        fast.namesOnly = true
        let names = try await reader.search(fast)
        XCTAssertEqual(names.map(\.filename), ["quarterly-report.md"])
        XCTAssertTrue(names.allSatisfy { $0.passages.isEmpty })
        // WAL readers see committed rows while a writer holds an uncommitted update.
        try db.execute("BEGIN IMMEDIATE")
        try db.execute("UPDATE files SET name='uncommitted.md' WHERE name='quarterly-report.md'")
        let whileWriting = try await reader.search(fast)
        XCTAssertEqual(whileWriting.map(\.filename), ["quarterly-report.md"])
        try db.execute("ROLLBACK")
    }

    func testScanDirectoriesCompositeIndexExistsAndUsedByQueryPlan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try Database(url: root.appendingPathComponent("index.sqlite"))
        let indexes = try db.rows("SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='scan_directories'")
        XCTAssertTrue(indexes.contains { $0.string("name") == "idx_scan_directories_source_done" })

        let plan = try db.rows("""
            EXPLAIN QUERY PLAN
            SELECT relative_path FROM scan_directories
            WHERE source_id='s1' AND done=0
            ORDER BY CASE WHEN relative_path='Documents' OR relative_path LIKE 'Documents/%' THEN 0 ELSE 2 END, length(relative_path), relative_path
            LIMIT 16
            """)
        let details = plan.map { $0.string("detail") }.joined(separator: " ")
        XCTAssertTrue(details.contains("idx_scan_directories_source_done"), "Expected query plan to use idx_scan_directories_source_done, got: \(details)")
    }

    func testHotMetadataIndexSyncsIncrementallyAndSearchesFast() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Finance/Q4"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 0..<250 {
            try Data("Note \(i)".utf8).write(to: folder.appendingPathComponent("Finance/Q4/memo-\(i).md"))
        }
        try Data("Budget summary".utf8).write(to: folder.appendingPathComponent("Finance/Q4/quarterly-budget.md"))

        let dbURL = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: dbURL)
        let source = try await engine.addSource(url: folder)
        try await engine.discover(sourceID: source.id)

        XCTAssertEqual(engine.hotIndex.fileCount, 251)
        XCTAssertGreaterThanOrEqual(engine.hotIndex.folderCount, 3)

        let start = ContinuousClock.now
        let nameHits = engine.searchNamesFast(SearchRequest(query: "quarterly-budget", mode: .names))
        let folderHits = engine.searchFoldersFast(SearchRequest(query: "Finance", mode: .names))
        let elapsed = start.duration(to: .now)

        XCTAssertEqual(nameHits.first?.filename, "quarterly-budget.md")
        XCTAssertEqual(folderHits.first?.filename, "Finance")
        XCTAssertLessThan(elapsed, .milliseconds(50))

        // Reopening loads the hot index from SQLite automatically.
        let reopened = try SearchEngine(databaseURL: dbURL, readOnly: true)
        XCTAssertEqual(reopened.hotIndex.fileCount, 251)
        let persistedNames = reopened.searchNamesFast(SearchRequest(query: "quarterly-budget", mode: .names))
        XCTAssertEqual(persistedNames.first?.filename, "quarterly-budget.md")

        // Removing the source removes its entries from the hot index immediately.
        try await engine.removeSource(id: source.id)
        XCTAssertEqual(engine.hotIndex.fileCount, 0)
        XCTAssertEqual(engine.hotIndex.folderCount, 0)
    }

    func testNamesModeGatesOutBGERerankingWhileHybridAndSemanticKeepIt() {
        let twoWord = "quarterly budget"
        let oneWord = "quarterly"

        XCTAssertFalse(SearchEngine.shouldRerank(SearchRequest(query: twoWord, mode: .names), query: twoWord, hasEmbedding: true))
        XCTAssertFalse(SearchEngine.shouldRerank(SearchRequest(query: twoWord, mode: .exact), query: twoWord, hasEmbedding: true))
        XCTAssertTrue(SearchEngine.shouldRerank(SearchRequest(query: twoWord, mode: .hybrid), query: twoWord, hasEmbedding: true))
        XCTAssertTrue(SearchEngine.shouldRerank(SearchRequest(query: twoWord, mode: .semantic), query: twoWord, hasEmbedding: true))

        var namesOnlyHybrid = SearchRequest(query: twoWord, mode: .hybrid)
        namesOnlyHybrid.namesOnly = true
        XCTAssertFalse(SearchEngine.shouldRerank(namesOnlyHybrid, query: twoWord, hasEmbedding: true))
        XCTAssertFalse(SearchEngine.shouldRerank(SearchRequest(query: oneWord, mode: .hybrid), query: oneWord, hasEmbedding: true))
        XCTAssertFalse(SearchEngine.shouldRerank(SearchRequest(query: twoWord, mode: .hybrid), query: twoWord, hasEmbedding: false))
    }

    func testNetworkSourceSearchSkipsSynchronousFilesystemChecks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("index.sqlite")
        do {
            let db = try Database(url: dbURL)
            try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('nas1','Office NAS','/Volumes/UnreachableNAS','network','online','[]','smbfs|nas|share')")
            try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES('nas1','Reports','Reports','g1')")
            try db.execute("INSERT INTO files(id,source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status) VALUES(1,'nas1','Reports/nas-plan.md','nas-plan.md','md',1,42,1000,1000,'g1','indexed')")
        }
        let engine = try SearchEngine(databaseURL: dbURL)
        let files = try await engine.search(SearchRequest(query: "nas-plan", mode: .names))
        XCTAssertEqual(files.map(\.filename), ["nas-plan.md"])
        XCTAssertEqual(files.first?.availability, .online, "Network search must not stall on or downgrade via synchronous access()")
        let folders = try await engine.searchFolders(SearchRequest(query: "Reports", mode: .names))
        XCTAssertEqual(folders.map(\.filename), ["Reports"])
    }
}
