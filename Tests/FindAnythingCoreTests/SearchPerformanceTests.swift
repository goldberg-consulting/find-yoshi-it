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

    func testStatisticsAndSourceCountsUseCounterTablesWithoutFullTableScans() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("Alpha content for stats.".utf8).write(to: folder.appendingPathComponent("alpha.md"))
        try Data("Beta content for stats.".utf8).write(to: folder.appendingPathComponent("sub/beta.md"))
        try Data("binary".utf8).write(to: folder.appendingPathComponent("sub/raw.custom"))

        let dbURL = root.appendingPathComponent("index.sqlite")
        let modelA = "test-model-a"
        let modelB = "test-model-b"
        let encoderA = SemanticEncoder(backend: .appleNLEmbedding, modelID: modelA, dimension: 8, modelDescription: "Model A") { _, _ in
            [1, 0, 0, 0, 0, 0, 0, 0]
        }
        let engine = try SearchEngine(
            databaseURL: dbURL,
            encoder: encoderA,
            embeddingWorkers: EmbeddingWorkers(workerCount: 1, encoderFactory: { encoderA })
        )
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        let db = try Database(url: dbURL)
        func assertCountsMatchExactSQL(expectedModel: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let stats = try await engine.statistics()
            let exactFiles = Int(try db.rows("SELECT COUNT(*) AS n FROM files").first?.int("n") ?? -1)
            let exactPassages = Int(try db.rows("SELECT COUNT(*) AS n FROM passages").first?.int("n") ?? -1)
            let exactVectors = Int(try db.rows("SELECT COUNT(*) AS n FROM vectors WHERE model=?", [.text(expectedModel)]).first?.int("n") ?? -1)
            XCTAssertEqual(stats.files, exactFiles, file: file, line: line)
            XCTAssertEqual(stats.passages, exactPassages, file: file, line: line)
            XCTAssertEqual(stats.vectors, exactVectors, file: file, line: line)

            let sources = try await engine.sources(includeCounts: true)
            let src = try XCTUnwrap(sources.first, file: file, line: line)
            XCTAssertEqual(src.fileCount, exactFiles, file: file, line: line)
            let exactIndexed = Int(try db.rows("SELECT COUNT(*) AS n FROM files WHERE status IN ('indexed','partial','needsOCR')").first?.int("n") ?? -1)
            let exactUnsupported = Int(try db.rows("SELECT COUNT(*) AS n FROM files WHERE status='unsupported'").first?.int("n") ?? -1)
            XCTAssertEqual(src.indexedCount, exactIndexed, file: file, line: line)
            XCTAssertEqual(src.unsupportedCount, exactUnsupported, file: file, line: line)
        }

        try await assertCountsMatchExactSQL(expectedModel: modelA)

        // Verify EXPLAIN QUERY PLAN for stats & source counts does NOT scan files, passages, or vectors.
        let statsPlan = try db.rows("""
            EXPLAIN QUERY PLAN
            SELECT
                COALESCE((SELECT SUM(total) FROM source_stats), 0) AS files,
                COALESCE((SELECT count FROM table_stats WHERE name='passages'), 0) AS passages,
                COALESCE((SELECT count FROM vector_model_stats WHERE model=?), 0) AS vectors
            """, [.text(modelA)]).map { $0.string("detail") }.joined(separator: " ")
        XCTAssertFalse(statsPlan.contains("SCAN files"), "statistics() must not scan files: \(statsPlan)")
        XCTAssertFalse(statsPlan.contains("SCAN passages"), "statistics() must not scan passages: \(statsPlan)")
        XCTAssertFalse(statsPlan.contains("SCAN vectors"), "statistics() must not scan vectors: \(statsPlan)")

        let sourcePlan = try db.rows("""
            EXPLAIN QUERY PLAN
            SELECT s.*, COALESCE(st.total,0) AS files FROM sources s
            LEFT JOIN source_stats st ON st.source_id=s.id
            ORDER BY s.name COLLATE NOCASE
            """).map { $0.string("detail") }.joined(separator: " ")
        XCTAssertFalse(sourcePlan.contains("SCAN files"), "sources(includeCounts: true) must not scan files: \(sourcePlan)")

        // Model update on vectors keeps vector_model_stats exact.
        try db.execute("UPDATE vectors SET model=?", [.text(modelB)])
        try await assertCountsMatchExactSQL(expectedModel: modelA)
        let modelBCount = try db.rows("SELECT count FROM vector_model_stats WHERE model=?", [.text(modelB)]).first?.int("count")
        XCTAssertEqual(modelBCount, 2)

        // Deleting a file + orphan content cascades passage & vector counts cleanly.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("alpha.md"))
        try await engine.scan(sourceID: source.id)
        try await assertCountsMatchExactSQL(expectedModel: modelA)

        // Verify legacy DB migration rebuilds stats counters and folder FTS cleanly on reopen.
        try db.execute("DELETE FROM source_stats")
        try db.execute("DELETE FROM table_stats")
        try db.execute("DELETE FROM vector_model_stats")
        try db.execute("DELETE FROM settings WHERE key IN ('stats-counters-v1','folder-fts-v1')")
        let reopened = try SearchEngine(databaseURL: dbURL, encoder: encoderA)
        let rebuiltStats = try await reopened.statistics()
        XCTAssertEqual(rebuiltStats.files, 2)
        XCTAssertEqual(rebuiltStats.passages, 1)
        let rebuiltFolders = try await reopened.searchFolders(SearchRequest(query: "sub", mode: .names))
        XCTAssertEqual(rebuiltFolders.map(\.filename), ["sub"])
    }

    func testFastFilenameAndFolderSearchRespectTaskCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("CVs"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("CV body".utf8).write(to: folder.appendingPathComponent("CVs/eli-goldberg-cv.md"))

        let engine = try SearchEngine(databaseURL: root.appendingPathComponent("index.sqlite"))
        let source = try await engine.addSource(url: folder)
        try await engine.discover(sourceID: source.id)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let fastNames = engine.searchNamesFast(SearchRequest(query: "goldberg cv", mode: .names))
            let fastFolders = engine.searchFoldersFast(SearchRequest(query: "CVs", mode: .names))
            XCTAssertTrue(fastNames.isEmpty)
            XCTAssertTrue(fastFolders.isEmpty)
            do {
                _ = try await engine.search(SearchRequest(query: "goldberg cv", mode: .names))
                XCTFail("Expected CancellationError")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
        await task.value
    }

    func testSemanticSearchShortCircuitsWhenNoVectorsMatchActiveModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Sample passage for legacy vector.".utf8).write(to: folder.appendingPathComponent("note.md"))

        let dbURL = root.appendingPathComponent("index.sqlite")
        let legacyEncoder = SemanticEncoder(
            backend: .appleNLEmbedding,
            modelID: "apple-nl-sentence-en-r1-d8-Version 26.5",
            dimension: 8,
            modelDescription: "Legacy"
        ) { _, _ in [1, 0, 0, 0, 0, 0, 0, 0] }
        let legacyEngine = try SearchEngine(
            databaseURL: dbURL,
            encoder: legacyEncoder,
            embeddingWorkers: EmbeddingWorkers(workerCount: 1, encoderFactory: { legacyEncoder })
        )
        let source = try await legacyEngine.addSource(url: folder)
        try await legacyEngine.scan(sourceID: source.id)

        let activeEncoder = SemanticEncoder(
            backend: .appleNLEmbedding,
            modelID: "apple-nl-sentence-en-r1-d8-title-v1",
            dimension: 8,
            modelDescription: "Current"
        ) { _, _ in [1, 0, 0, 0, 0, 0, 0, 0] }
        let activeEngine = try SearchEngine(databaseURL: dbURL, readOnly: true, encoder: activeEncoder)
        let stats = try await activeEngine.statistics()
        XCTAssertEqual(stats.vectors, 0)
        let hits = try await activeEngine.search(SearchRequest(query: "sample passage", mode: .semantic))
        XCTAssertTrue(hits.isEmpty)
    }
}
