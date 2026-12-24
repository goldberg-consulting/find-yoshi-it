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
}
