import XCTest
@testable import FindAnythingCore

final class DocumentSearchTests: XCTestCase {
    func testTokenizerNormalizesAccentsSplitsPunctuationAndTruncates() {
        var vocab = Array(repeating: "", count: 104)
        vocab += ["cafe", "work", "##ing", "!", "acme"]
        let tokenizer = WordPieceTokenizer(vocabulary: vocab)
        XCTAssertEqual(tokenizer.encode("Café working!"), [101, 104, 105, 106, 107, 102])
        XCTAssertEqual(tokenizer.encode("unknown"), [101, 100, 102])
        XCTAssertEqual(tokenizer.encode("[CLS] Acme"), [101, 101, 108, 102])
        let long = tokenizer.encode(String(repeating: "work ", count: 600))
        XCTAssertEqual(long.count, 512)
        XCTAssertEqual(long.last, 102)
    }

    func testMissingAssetsUseFallback() {
        XCTAssertNil(RetrievalEmbedding(directory: URL(fileURLWithPath: "/nonexistent-model-" + UUID().uuidString)))
    }

    func testModelDirectoryEnvironmentPreferenceAndFallback() {
        XCTAssertNil(RetrievalEmbedding.configuredModelDirectory(environment: [:]))
        XCTAssertNil(RetrievalEmbedding.configuredModelDirectory(environment: ["TROVE_MODEL_DIR": "", "FINDYOSHI_MODEL_DIR": ""]))
        XCTAssertEqual(
            RetrievalEmbedding.configuredModelDirectory(environment: ["FINDYOSHI_MODEL_DIR": "/tmp/legacy-model"])?.path,
            "/tmp/legacy-model"
        )
        XCTAssertEqual(
            RetrievalEmbedding.configuredModelDirectory(environment: ["TROVE_MODEL_DIR": "", "FINDYOSHI_MODEL_DIR": "/tmp/legacy-model"])?.path,
            "/tmp/legacy-model"
        )
        XCTAssertEqual(
            RetrievalEmbedding.configuredModelDirectory(environment: [
                "TROVE_MODEL_DIR": "/tmp/trove-model",
                "FINDYOSHI_MODEL_DIR": "/tmp/legacy-model"
            ])?.path,
            "/tmp/trove-model"
        )
    }

    func testNativeModelAndTokenizerParityWhenInstalled() throws {
        guard let root = RetrievalEmbedding.configuredModelDirectory()?.path else { throw XCTSkip("Optional local model assets not configured") }
        let model = try XCTUnwrap(RetrievalEmbedding())
        let vocab = try String(contentsOfFile: root + "/vocab.txt", encoding: .utf8)
        let tokenizer = WordPieceTokenizer(vocabulary: vocab.components(separatedBy: .newlines))
        XCTAssertEqual(tokenizer.encode("Café résumé — 2020–2024"), [101, 7668, 13746, 1517, 12609, 1516, 16798, 2549, 102])
        XCTAssertEqual(tokenizer.encode("合同中文"), [101, 1792, 1794, 1746, 1861, 102])
        let query = try XCTUnwrap(model.encode("When did I work at Acme?", query: true))
        let role = try XCTUnwrap(model.encode("Acme | Engineer | 2019–2022"))
        let food = try XCTUnwrap(model.encode("Chocolate cake with butter and eggs."))
        XCTAssertEqual(query.count, 384)
        XCTAssertTrue(query.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(SemanticEncoder.cosine(query, role), SemanticEncoder.cosine(query, food))
        XCTAssertEqual(role, model.encode("Acme | Engineer | 2019–2022"))
    }

    func testScopedSearchNeverReturnsOtherDocumentsOrDeniedContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("# Experience\n\nAcme Care | Engineer | 2019–2022".utf8).write(to: folder.appendingPathComponent("CV.md"))
        try Data("Acme Care | Engineer | 2001–2004".utf8).write(to: folder.appendingPathComponent("other.md"))
        let databaseURL = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: databaseURL)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)
        var request = SearchRequest(query: "CV")
        request.namesOnly = true
        let files = try await engine.search(request)
        let file = try XCTUnwrap(files.first)
        let found = try await engine.searchDocument(fileID: file.fileID, query: "What dates did I work there?", topic: "Acme Care")
        XCTAssertTrue(found.passages.contains { $0.text.contains("2019–2022") })
        XCTAssertFalse(found.passages.contains { $0.text.contains("2001–2004") })
        let db = try Database(url: databaseURL)
        try db.execute("UPDATE files SET status='denied' WHERE id=?", [.integer(file.fileID)])
        let denied = try await engine.searchDocument(fileID: file.fileID, query: "Acme Care")
        XCTAssertTrue(denied.passages.isEmpty)
    }

    func testBGERerankFusionCombinesSemanticAndLexicalRanksViaRRF() throws {
        let a = SearchResult(fileID: 1, sourceID: "s", sourceName: "s", filename: "a.md", path: "/a.md", fileExtension: "md", modifiedAt: Date(), score: 0.11)
        let b = SearchResult(fileID: 2, sourceID: "s", sourceName: "s", filename: "b.md", path: "/b.md", fileExtension: "md", modifiedAt: Date(), score: 0.09)
        let c = SearchResult(fileID: 3, sourceID: "s", sourceName: "s", filename: "c.md", path: "/c.md", fileExtension: "md", modifiedAt: Date(), score: 0.03)
        let d = SearchResult(fileID: 4, sourceID: "s", sourceName: "s", filename: "d.md", path: "/d.md", fileExtension: "md", modifiedAt: Date(), score: 0.02)
        // Candidate `a` is lexical #0 and semantic #1; `d` is lexical #3 and semantic #0.
        // RRF preserves lexical rank so `a` stays #1 instead of letting raw semantic overwrite it,
        // while `d` (semantic #0) still rises above `c` (lexical #2, semantic #3).
        let fused = SearchEngine.fuseRerankScores(
            candidates: [a, b, c, d],
            semanticSimilarities: [1: 0.85, 2: 0.60, 3: 0.20, 4: 0.88]
        )
        XCTAssertEqual(fused.first?.fileID, 1)
        let indexD = try XCTUnwrap(fused.firstIndex { $0.fileID == 4 })
        let indexC = try XCTUnwrap(fused.firstIndex { $0.fileID == 3 })
        XCTAssertLessThan(indexD, indexC)
        XCTAssertEqual(fused.last?.fileID, 3)

        // Filename-matched candidates stay ahead of content-only candidates after fusion.
        var named = c
        named.nameMatched = true
        let fusedWithName = SearchEngine.fuseRerankScores(
            candidates: [named, a, d],
            semanticSimilarities: [3: 0.20, 1: 0.85, 4: 0.90]
        )
        XCTAssertEqual(fusedWithName.first?.fileID, 3)
    }

    func testTokenizerASCIIFastPathHandlesPunctuationControlsSpecialsAndLongWords() {
        var vocab = Array(repeating: "", count: 104)
        vocab += ["hello", ",", "world", "!", "test", "##ing", "cafe", "中", "文"]
        let tokenizer = WordPieceTokenizer(vocabulary: vocab)

        // ASCII uppercase, tabs/newlines, control char, punctuation, whole-word and subword hits.
        XCTAssertEqual(tokenizer.encode("HELLO,\tWorld!\u{0007}\nTesting"), [101, 104, 105, 106, 107, 108, 109, 102])
        // Special tokens inside ASCII text.
        XCTAssertEqual(tokenizer.encode("hello [SEP] world [MASK]"), [101, 104, 102, 106, 103, 102])
        // Non-ASCII diacritics + CJK fallback path.
        XCTAssertEqual(tokenizer.encode("Café 中文!"), [101, 110, 111, 112, 107, 102])
        // Words > 100 chars map to [UNK] (100).
        let huge = String(repeating: "a", count: 105)
        XCTAssertEqual(tokenizer.encode("hello \(huge) world"), [101, 104, 100, 106, 102])
    }

    func testRerankReusesStoredVectorsAndOnlyBatchEncodesUnindexedPassages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("Quarterly forecast revenue growth.".utf8).write(to: folder.appendingPathComponent("stored.md"))
        try Data("Unindexed memo on hiring.".utf8).write(to: folder.appendingPathComponent("uncached.md"))

        let modelID = "test-rerank-stored-v1"
        let queryVec: [Float] = [1, 0, 0, 0, 0, 0, 0, 0]
        let storedVec: [Float] = [0.99, 0.14, 0, 0, 0, 0, 0, 0]
        let lowVec: [Float] = [0.1, 0.99, 0, 0, 0, 0, 0, 0]

        let encoder = SemanticEncoder(backend: .appleNLEmbedding, modelID: modelID, dimension: 8, modelDescription: "Test") { _, _ in nil }
        let workers = EmbeddingWorkers(workerCount: 1, encoderFactory: {
            SemanticEncoder(backend: .appleNLEmbedding, modelID: modelID, dimension: 8, modelDescription: "Test") { _, _ in nil }
        })
        let dbURL = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: dbURL, encoder: encoder, embeddingWorkers: workers)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        // Attach a stored vector ONLY for stored.md's passage; leave uncached.md unindexed.
        let db = try Database(url: dbURL)
        let rows = try db.rows("""
            SELECT f.id AS fid, f.name, p.id AS pid, p.text, p.location
            FROM files f JOIN passages p ON p.content_id=f.content_id
            ORDER BY f.name
            """)
        XCTAssertEqual(rows.count, 2)
        let storedRow = try XCTUnwrap(rows.first { $0.string("name") == "stored.md" })
        let uncachedRow = try XCTUnwrap(rows.first { $0.string("name") == "uncached.md" })
        try db.execute(
            "INSERT INTO vectors(passage_id, model, vector) VALUES(?,?,?)",
            [.integer(storedRow.int("pid")), .text(modelID), .blob(SemanticEncoder.pack(storedVec))]
        )

        let candUncached = SearchResult(
            fileID: uncachedRow.int("fid"),
            sourceID: source.id,
            sourceName: source.name,
            filename: "uncached.md",
            path: folder.appendingPathComponent("uncached.md").path,
            fileExtension: "md",
            modifiedAt: Date(),
            passages: [Passage(id: uncachedRow.int("pid"), text: uncachedRow.string("text"), location: uncachedRow.string("location"))],
            score: 0.10
        )
        let candStored = SearchResult(
            fileID: storedRow.int("fid"),
            sourceID: source.id,
            sourceName: source.name,
            filename: "stored.md",
            path: folder.appendingPathComponent("stored.md").path,
            fileExtension: "md",
            modifiedAt: Date(),
            passages: [Passage(id: storedRow.int("pid"), text: storedRow.string("text"), location: storedRow.string("location"))],
            score: 0.05
        )

        var encodedBatches: [[String]] = []
        let reranked = try await engine.rerank([candUncached, candStored], queryVector: queryVec) { texts in
            encodedBatches.append(texts)
            return texts.map { _ in lowVec }
        }

        // Only uncached.md should have been passed to the encoder; stored.md reused its SQLite vector.
        XCTAssertEqual(encodedBatches.count, 1)
        XCTAssertEqual(encodedBatches[0].count, 1)
        XCTAssertTrue(encodedBatches[0][0].contains("uncached.md"))
        XCTAssertFalse(encodedBatches[0][0].contains("stored.md"))
        XCTAssertEqual(reranked.count, 2)
    }
}
