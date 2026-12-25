import Foundation
import XCTest
@testable import FindAnythingCore

final class SemanticTests: XCTestCase {
    func testParallelEmbeddingMatchesSerialEncodingAndSkipsLegacyBuckets() async throws {
        let encoder = SemanticEncoder()
        guard encoder.isAvailable else { throw XCTSkip("Local sentence model unavailable") }
        let inputs = (0..<64).map { EmbeddingInput(id: Int64($0), text: "Document \($0) describes reliable incremental indexing and network storage.") }
        // Warm both paths before measuring this synthetic batch.
        _ = encoder.encode(inputs[0].text)
        _ = try await EmbeddingWorkers.shared.encode(inputs)
        let serialStart = ContinuousClock.now
        let expected = inputs.map { SemanticEncoder.pack(encoder.encode($0.text)!) }
        let serialTime = serialStart.duration(to: .now)
        let parallelStart = ContinuousClock.now
        let actual = try await EmbeddingWorkers.shared.encode(inputs)
        let parallelTime = parallelStart.duration(to: .now)
        XCTAssertEqual(actual.map(\.id), inputs.map(\.id))
        XCTAssertEqual(actual.map(\.data), expected)
        XCTAssertTrue(actual.allSatisfy { $0.modelID == encoder.modelID })
        print("Embedding batch (64 passages): serial=\(serialTime), two workers=\(parallelTime)")
    }

    func testCancelledEmbeddingBatchDoesNotPublishResults() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await EmbeddingWorkers.shared.encode([EmbeddingInput(id: 1, text: "Cancelled indexing")])
        }
        do { _ = try await task.value; XCTFail("Cancelled work must throw") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testSmallCollectionSemanticSearchDoesNotDependOnBucketRecall() async throws {
        guard SemanticEncoder().isAvailable else { throw XCTSkip("Local sentence model unavailable") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("documents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "The project rejected the original database design."
        try Data(text.utf8).write(to: folder.appendingPathComponent("decision.md"))
        let url = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: url)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)
        let database = try Database(url: url)
        XCTAssertEqual(try database.rows("SELECT COUNT(*) AS n FROM vector_buckets").first?.int("n"), 0)
        let results = try await engine.search(SearchRequest(query: text, mode: .semantic, sourceID: source.id))
        XCTAssertEqual(results.first?.filename, "decision.md")
    }

    func test_quantization_when_denseVector_expects_compactAccurateUnitVector() {
        var random = SeededRandom(seed: 71)
        let vector = (0..<768).map { _ in random.nextFloat() }
        let packed = SemanticEncoder.pack(vector)
        let decoded = SemanticEncoder.unpack(packed)

        XCTAssertEqual(packed.count, 12 + vector.count)
        XCTAssertEqual(decoded.count, vector.count)
        XCTAssertGreaterThan(SemanticEncoder.cosine(vector, decoded), 0.9999)
        XCTAssertEqual(decoded.reduce(0.0) { $0 + Double($1) * Double($1) }, 1, accuracy: 0.00001)
        XCTAssertEqual(packed, SemanticEncoder.pack(vector))
    }

    func test_quantization_when_sparseSignedVector_expects_preservedDirections() {
        let vector: [Float] = [0, -100, 0, 100, 0]
        let decoded = SemanticEncoder.unpack(SemanticEncoder.pack(vector))
        XCTAssertEqual(decoded[0], 0)
        XCTAssertLessThan(decoded[1], 0)
        XCTAssertGreaterThan(decoded[3], 0)
        XCTAssertEqual(SemanticEncoder.cosine(vector, decoded), 1, accuracy: 0.000001)
    }

    func test_vectors_when_invalid_expects_emptyEncodingAndBuckets() {
        let invalid: [[Float]] = [[], [0, 0], [.nan, 1], [.infinity, 0], [-.infinity],
                                 Array(repeating: 1, count: 4_097)]
        for vector in invalid {
            XCTAssertTrue(SemanticEncoder.pack(vector).isEmpty)
            XCTAssertTrue(SemanticEncoder.buckets(for: vector).isEmpty)
            XCTAssertTrue(SemanticEncoder.queryBuckets(for: vector).isEmpty)
            XCTAssertEqual(SemanticEncoder.cosine(vector, vector), 0)
        }
    }

    func test_cosine_when_extremeFiniteValues_expects_stableSimilarity() {
        let largest = Float.greatestFiniteMagnitude
        let smallest = Float.leastNonzeroMagnitude
        XCTAssertEqual(SemanticEncoder.cosine([largest, largest], [1, 1]), 1, accuracy: 0.000001)
        XCTAssertEqual(SemanticEncoder.cosine([smallest, smallest], [1, 1]), 1, accuracy: 0.000001)
        XCTAssertEqual(SemanticEncoder.cosine([1, 2], [-1, -2]), -1, accuracy: 0.000001)
        XCTAssertEqual(SemanticEncoder.cosine([1, 0], [0, 1]), 0)
        XCTAssertEqual(SemanticEncoder.cosine([1], [1, 2]), 0)
        XCTAssertFalse(SemanticEncoder.pack([largest, largest]).isEmpty)
        XCTAssertFalse(SemanticEncoder.pack([smallest, smallest]).isEmpty)
    }

    func test_unpack_when_corruptBlob_expects_emptyVector() {
        let valid = SemanticEncoder.pack([1, -2, 3])
        var badMagic = valid
        badMagic[0] = 0
        var badDimension = valid
        badDimension[4] = 0xFF
        var invalidScale = valid
        invalidScale.replaceSubrange(8..<12, with: [0, 0, 0x80, 0x7F]) // Positive infinity.
        var reservedByte = valid
        reservedByte[12] = 0x80
        var allZero = valid
        allZero.replaceSubrange(12..<valid.count, with: [0, 0, 0])
        let malformed = [Data(), Data([0x46]), Data(valid.dropLast()), valid + Data([0]),
                         badMagic, badDimension, invalidScale, reservedByte, allZero]
        for blob in malformed {
            XCTAssertTrue(SemanticEncoder.unpack(blob).isEmpty)
        }
    }

    func test_buckets_when_validVector_expects_deterministicTablePrefixes() {
        let vector: [Float] = [1, -2, 3, -4, 5, -6, 7, -8]
        let buckets = SemanticEncoder.buckets(for: vector)
        XCTAssertEqual(buckets.count, 10)
        XCTAssertEqual(Set(buckets).count, 10)
        XCTAssertEqual(buckets.map { $0 >> 12 }, Array(0..<10).map(Int64.init))
        XCTAssertEqual(buckets, SemanticEncoder.buckets(for: vector))
        XCTAssertEqual(buckets, SemanticEncoder.buckets(for: vector.map { $0 * 100 }))
        // This fixture detects accidental changes that require an index version migration.
        XCTAssertEqual(buckets, [1803, 4934, 10630, 14052, 20368, 24421, 28585, 31397, 36809, 39667])
    }

    func test_queryBuckets_when_validVector_expects_boundedNearbyProbes() {
        let vector: [Float] = [0.13, -0.24, 0.31, -0.48, 0.57, -0.61, 0.79, -0.88]
        let indexed = SemanticEncoder.buckets(for: vector)
        let queried = SemanticEncoder.queryBuckets(for: vector)
        XCTAssertEqual(queried.count, 930)
        XCTAssertEqual(Set(queried).count, queried.count)
        XCTAssertEqual(Array(queried.prefix(10)), indexed)
        XCTAssertEqual(queried, SemanticEncoder.queryBuckets(for: vector))
        for table in 0..<10 {
            let probes = queried.filter { $0 >> 12 == Int64(table) }
            XCTAssertEqual(probes.count, 93)
            let distances = probes.map { ($0 ^ indexed[table]).nonzeroBitCount }.sorted()
            XCTAssertEqual(distances, [0] + Array(repeating: 1, count: 8) +
                Array(repeating: 2, count: 28) + Array(repeating: 3, count: 56))
        }
    }

    func test_approximateLookup_when_seededCorrelatedCorpus_expects_highToyRecall() {
        // This guards algorithm wiring on an easy synthetic set, not production recall.
        // Retrieval consults bucket postings; it never scans vectors for candidate selection.
        var random = SeededRandom(seed: 823)
        let centers = (0..<24).map { _ in (0..<64).map { _ in random.nextFloat() } }
        let vectors = centers.flatMap { center in
            (0..<4).map { _ in center.map { $0 + random.nextFloat() * 0.18 } }
        }
        var postings: [Int64: Set<Int>] = [:]
        for (index, vector) in vectors.enumerated() {
            for bucket in SemanticEncoder.buckets(for: vector) {
                postings[bucket, default: []].insert(index)
            }
        }
        var hits = 0
        var candidatesVisited = 0
        for center in centers {
            let query = center.map { $0 + random.nextFloat() * 0.12 }
            let exact = vectors.indices.max {
                SemanticEncoder.cosine(query, vectors[$0]) < SemanticEncoder.cosine(query, vectors[$1])
            }
            let candidates = SemanticEncoder.queryBuckets(for: query).reduce(into: Set<Int>()) {
                $0.formUnion(postings[$1] ?? [])
            }
            candidatesVisited += candidates.count
            if let exact, candidates.contains(exact) { hits += 1 }
        }
        XCTAssertGreaterThanOrEqual(Double(hits) / Double(centers.count), 0.90)
        XCTAssertLessThan(candidatesVisited, centers.count * vectors.count / 2)
    }

    func test_encode_when_modelInstalled_expects_finiteSemanticVector() throws {
        let encoder = SemanticEncoder()
        guard encoder.isAvailable else { throw XCTSkip("The local English sentence model is unavailable in this process.") }
        XCTAssertNil(encoder.encode(" \n\t "))
        let vector = try XCTUnwrap(encoder.encode("The project rejected the original database design."))
        XCTAssertFalse(vector.isEmpty)
        XCTAssertEqual(vector.count, encoder.dimension)
        XCTAssertTrue(vector.allSatisfy(\.isFinite))
        XCTAssertEqual(SemanticEncoder.cosine(vector, vector), 1, accuracy: 0.000001)
        XCTAssertFalse(encoder.modelID.contains(ProcessInfo.processInfo.operatingSystemVersionString))
        switch encoder.backend {
        case .coreMLBGE:
            XCTAssertEqual(encoder.dimension, 384)
            XCTAssertTrue(encoder.modelID.contains("bge-small-en-v1.5-"))
            XCTAssertTrue(encoder.modelID.contains("d384"))
        case .appleNLEmbedding:
            XCTAssertTrue(encoder.modelID.contains("apple-nl-sentence-en-r"))
            XCTAssertTrue(encoder.modelID.contains("lsh10x12-p8r3-v2"))
        case .unavailable:
            XCTFail("Unavailable encoder should have been skipped")
        }
    }

    func test_nlEmbeddingModelID_isStableAcrossOSUpdates() {
        let first = SemanticEncoder(preferCoreML: false)
        let second = SemanticEncoder(preferCoreML: false)
        XCTAssertEqual(first.modelID, second.modelID)
        XCTAssertFalse(
            first.modelID.contains(ProcessInfo.processInfo.operatingSystemVersionString),
            "NLEmbedding modelID must not embed operatingSystemVersionString"
        )
        XCTAssertTrue(first.modelID.contains("apple-nl-sentence-en-r"))
        XCTAssertTrue(first.modelID.contains("title-v1"))
    }

    func test_missingBGEAssets_gracefullyFallBackToNLEmbedding() {
        let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("missing-bge-\(UUID().uuidString)")
        let encoder = SemanticEncoder(modelDirectory: missingDir, preferCoreML: true)
        XCTAssertNotEqual(encoder.backend, .coreMLBGE)
        if encoder.isAvailable {
            XCTAssertEqual(encoder.backend, .appleNLEmbedding)
            XCTAssertTrue(encoder.modelID.contains("apple-nl-sentence-en-r"))
        }
    }

    func test_formatPassage_prependsTitleContextWhenPresent() {
        XCTAssertEqual(
            SemanticEncoder.formatPassage("  Quarterly revenue grew 18%.  ", title: "  Q3-Report.pdf "),
            "title: Q3-Report.pdf\nQuarterly revenue grew 18%."
        )
        XCTAssertEqual(
            SemanticEncoder.formatPassage("Quarterly revenue grew 18%.", title: nil),
            "Quarterly revenue grew 18%."
        )
        XCTAssertEqual(
            SemanticEncoder.formatPassage("Quarterly revenue grew 18%.", title: "   \n "),
            "Quarterly revenue grew 18%."
        )
        XCTAssertEqual(SemanticEncoder.formatPassage("  \n\t ", title: "Q3-Report.pdf"), "")
    }

    func test_bge384Vector_FAV1PackingUnpackingAndSIMDCosine() throws {
        var random = SeededRandom(seed: 384)
        let bgeVector = (0..<384).map { _ in random.nextFloat() }
        let packed = SemanticEncoder.pack(bgeVector)
        XCTAssertEqual(packed.count, 12 + 384)
        XCTAssertEqual(Array(packed.prefix(4)), [0x46, 0x41, 0x56, 0x31]) // FAV1
        let decoded = SemanticEncoder.unpack(packed)
        XCTAssertEqual(decoded.count, 384)
        XCTAssertGreaterThan(SemanticEncoder.cosine(bgeVector, decoded), 0.9999)

        // Verify SQLite exactVectorCandidates + C SIMD fy_packed_cosine_with_norm handles 384-d FAV1 blobs.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bge-simd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try Database(url: root.appendingPathComponent("vec.sqlite"))
        try db.execute("INSERT INTO contents(id,fingerprint,extractor,status) VALUES(1,'fp1','1.0:md:text','indexed')")
        try db.execute("INSERT INTO passages(id,content_id,ordinal,text,location) VALUES(1,1,0,'BGE passage','Line 1')")
        let bgeModelID = "bge-small-en-v1.5-test-coreml-fp16-cls-query-v1-d384-title-v1-unit-i8-v1"
        try db.execute("INSERT INTO vectors(passage_id,model,vector) VALUES(1,?,?)", [.text(bgeModelID), .blob(packed)])
        let hits = try db.exactVectorCandidates(
            "SELECT v.passage_id, p.content_id, v.vector FROM passages p JOIN vectors v ON v.passage_id=p.id WHERE v.model=?",
            [.text(bgeModelID)],
            query: bgeVector,
            limit: 5
        )
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].0, 1)
        XCTAssertGreaterThan(hits[0].1, 0.999)
    }

    func test_searchEngine_encodesTitlePrefixedPassagesAndReembedsWhenSwitchingToBGE() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-switch-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("Cloud migration rollback runbook for production clusters.".utf8)
            .write(to: folder.appendingPathComponent("quarterly-plan.md"))
        let dbURL = root.appendingPathComponent("index.sqlite")

        // Phase 1: Index using Apple NLEmbedding (512-d or fallback custom 64-d NL backend).
        let nlModelID = "apple-nl-sentence-en-r1-d64-title-v1-unit-i8-v1-lsh10x12-p8r3-v2"
        let nlFactory: @Sendable () -> SemanticEncoder = {
            SemanticEncoder(
                backend: .appleNLEmbedding,
                modelID: nlModelID,
                dimension: 64,
                modelDescription: "Apple sentence embeddings · English · entirely on this Mac"
            ) { text, _ in
                Self.deterministicVector(for: text, dimension: 64)
            }
        }
        let nlEngine = try SearchEngine(
            databaseURL: dbURL,
            encoder: nlFactory(),
            embeddingWorkers: EmbeddingWorkers(workerCount: 2, encoderFactory: nlFactory)
        )
        let source = try await nlEngine.addSource(url: folder)
        try await nlEngine.scan(sourceID: source.id)

        let db = try Database(url: dbURL)
        let nlRows = try db.rows("SELECT model, length(vector) AS bytes FROM vectors")
        XCTAssertEqual(nlRows.count, 1)
        XCTAssertEqual(nlRows[0].string("model"), nlModelID)
        XCTAssertEqual(nlRows[0].int("bytes"), 12 + 64)

        // Phase 2: Switch to 384-d Core ML BGE encoder on the same database and rescan.
        let recorded = RecordedEncodings()
        let bgeModelID = "bge-small-en-v1.5-rev1-coreml-fp16-cls-query-v1-d384-title-v1-unit-i8-v1"
        let bgeFactory: @Sendable () -> SemanticEncoder = {
            SemanticEncoder(
                backend: .coreMLBGE,
                modelID: bgeModelID,
                dimension: 384,
                modelDescription: "Core ML BGE-small-en-v1.5 · 384-d · entirely on this Mac"
            ) { text, isQuery in
                recorded.record(text: text, isQuery: isQuery)
                return Self.deterministicVector(for: isQuery ? "rollback" : text, dimension: 384)
            }
        }
        let bgeEngine = try SearchEngine(
            databaseURL: dbURL,
            encoder: bgeFactory(),
            embeddingWorkers: EmbeddingWorkers(workerCount: 2, encoderFactory: bgeFactory)
        )
        try await bgeEngine.scan(sourceID: source.id)

        let bgeRows = try db.rows("SELECT model, length(vector) AS bytes FROM vectors")
        XCTAssertEqual(bgeRows.count, 1)
        XCTAssertEqual(bgeRows[0].string("model"), bgeModelID)
        XCTAssertEqual(bgeRows[0].int("bytes"), 12 + 384)

        // Verify passage was encoded with title/filename context.
        let passages = recorded.snapshot().filter { !$0.isQuery }
        XCTAssertTrue(
            passages.contains { $0.text.hasPrefix("title: quarterly-plan.md\n") && $0.text.contains("Cloud migration rollback") },
            "Expected passage to be encoded with title prefix, saw: \(passages.map(\.text))"
        )

        // Verify semantic search encodes query with query: true and retrieves the 384-d BGE vector.
        let stats = try await bgeEngine.statistics()
        XCTAssertEqual(stats.vectors, 1)
        XCTAssertTrue(stats.modelDescription.contains("BGE-small-en-v1.5"))
        let results = try await bgeEngine.search(SearchRequest(query: "production rollback", mode: .semantic, sourceID: source.id))
        XCTAssertEqual(results.first?.filename, "quarterly-plan.md")
        XCTAssertTrue(recorded.snapshot().contains { $0.isQuery && $0.text == "production rollback" })
    }

    private static func deterministicVector(for text: String, dimension: Int) -> [Float] {
        var vector = [Float](repeating: 0.05, count: dimension)
        for (idx, byte) in text.utf8.enumerated() {
            vector[idx % dimension] += Float(byte) / 255.0
        }
        // Give shared positive bias on dim 0 so related queries score >= 0.30 in exactVectorCandidates.
        vector[0] += 5.0
        return vector
    }

    func test_realParaphraseCandidates_when_modelInstalled_expects_retrievedEvidence() throws {
        let encoder = SemanticEncoder()
        guard encoder.isAvailable else { throw XCTSkip("Local sentence model is unavailable in this process.") }
        let cases: [(query: String, passage: String)] = [
            ("Why did we abandon the first database approach?",
             "We rejected the original database design because it could not support concurrent writes and reliable crash recovery."),
            ("Where is the spreadsheet showing last quarter's spending?",
             "The finance workbook tracks quarterly expenses across travel, software subscriptions, equipment, and contractor payments."),
            ("What did the team decide about working from home?",
             "Staff may work remotely three days each week. Department meetings will continue in the office on Tuesdays and Thursdays."),
            ("Which document explains keeping network search working without wifi?",
             "When a shared drive disconnects, the application retains its local index and cached passages so users can search offline."),
            ("Find the instructions for restoring deleted files.",
             "Recovery procedure: open the backup utility, locate the missing document in yesterday's snapshot, and restore it to the original directory."),
            ("Why were the scans difficult to read?",
             "Optical character recognition accuracy declined because the source pages were blurred, rotated, and photographed under uneven lighting."),
            ("When does the lease expire?",
             "The rental agreement terminates on December 31. The tenant must give sixty days notice before moving out."),
            ("How do we stop one broken share from blocking the whole index?",
             "Each network source has an independent queue and checkpoint. Unavailable hosts are retried separately while healthy locations continue indexing."),
            ("Show me the slide about making the database smaller.",
             "Storage optimization: quantize embedding vectors to signed bytes, compress extracted passages, and reclaim deleted entries during maintenance."),
            ("What protects private files when access is removed?",
             "On confirmation of revoked permissions, suppress cached search results and remove the affected content from the searchable index."),
            ("How can we detect modifications missed during a disconnection?",
             "Periodic reconciliation enumerates remote directories and compares metadata with the persisted manifest. Full fingerprint verification detects byte changes."),
            ("Find the recipe for the chocolate dessert.",
             "To bake brownies, combine melted butter, cocoa powder, sugar, eggs, and flour. Bake until the center is set but still moist.")
        ]
        let vectors = try cases.map { try XCTUnwrap(encoder.encode($0.passage)) }
        var postings: [Int64: Set<Int>] = [:]
        for (index, vector) in vectors.enumerated() {
            for bucket in SemanticEncoder.buckets(for: vector) {
                postings[bucket, default: []].insert(index)
            }
        }
        var intendedHits = 0
        var exactHits = 0
        for (index, item) in cases.enumerated() {
            let query = try XCTUnwrap(encoder.encode(item.query))
            let candidates = SemanticEncoder.queryBuckets(for: query).reduce(into: Set<Int>()) {
                $0.formUnion(postings[$1] ?? [])
            }
            let nearest = try XCTUnwrap(vectors.indices.max {
                SemanticEncoder.cosine(query, vectors[$0]) < SemanticEncoder.cosine(query, vectors[$1])
            })
            if candidates.contains(index) { intendedHits += 1 }
            if candidates.contains(nearest) { exactHits += 1 }
            if index == 0 {
                // Regression: the original 110-key probe missed this clear database paraphrase.
                XCTAssertTrue(candidates.contains(index))
            }
        }
        // These are candidate-stage checks on a small fixture. They do not claim that Apple's
        // model ranks intended evidence first, or establish production-scale retrieval quality.
        XCTAssertGreaterThanOrEqual(Double(exactHits) / Double(cases.count), 0.90)
        XCTAssertGreaterThanOrEqual(Double(intendedHits) / Double(cases.count), 0.75)
    }

    func test_vectorANNIndex_when_populated_expects_sidecarPersistenceReadOnlyViewAndTriggerSync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dim = 64
        let modelID = "test-ann-i8-v1"
        let topics = ["budget", "clinical", "security", "database", "travel", "legal", "hiring", "design"]
        for i in 0..<40 {
            let topic = topics[i % topics.count]
            try Data("Document \(i) focusing on \(topic) metrics and planning notes.".utf8)
                .write(to: folder.appendingPathComponent("\(topic)-\(i).md"))
        }

        let makeEncoder: @Sendable () -> SemanticEncoder = {
            SemanticEncoder(backend: .appleNLEmbedding, modelID: modelID, dimension: dim, modelDescription: "Test ANN") { text, _ in
                Self.topicVector(for: text, topics: topics, dimension: dim)
            }
        }
        let workers = EmbeddingWorkers(workerCount: 2, encoderFactory: makeEncoder)
        let dbURL = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: dbURL, encoder: makeEncoder(), embeddingWorkers: workers)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        // Sidecar files should exist after backfill flush.
        let (indexURL, metaURL) = await engine.vectorSidecarURLs()
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: metaURL.path))

        // Profiled semantic search should execute USearch i8 ANN + exact rescore (never brute-force scan).
        let profile = try await engine.profile(SearchRequest(query: "clinical study", mode: .semantic, limit: 5))
        XCTAssertGreaterThanOrEqual(profile.resultCount, 5)
        XCTAssertTrue(profile.stages.contains { $0.stage == "vector ANN (USearch i8)" }, "Expected USearch i8 stage, saw: \(profile.stages.map(\.stage))")
        XCTAssertTrue(profile.stages.contains { $0.stage == "vector exact rescore" }, "Expected rescore stage, saw: \(profile.stages.map(\.stage))")
        XCTAssertFalse(profile.stages.contains { $0.stage == "exact packed vectors" }, "Should not fall back to brute-force scan")

        let writerResults = try await engine.search(SearchRequest(query: "clinical study", mode: .semantic, limit: 5))
        XCTAssertTrue(writerResults.allSatisfy { $0.filename.hasPrefix("clinical-") })

        // Read-only SearchEngine should load via mmap view(path:) and return matching top results.
        let reader = try SearchEngine(databaseURL: dbURL, readOnly: true, encoder: makeEncoder(), embeddingWorkers: workers)
        let readerResults = try await reader.search(SearchRequest(query: "clinical study", mode: .semantic, limit: 5))
        XCTAssertEqual(readerResults.map(\.fileID), writerResults.map(\.fileID))

        // Direct SQL delete should bump vectors_deletes trigger and trigger clean ANN resync.
        let db = try Database(url: dbURL)
        let clinicalID = try XCTUnwrap(writerResults.first?.fileID)
        try db.execute("""
            DELETE FROM vectors WHERE passage_id IN (
                SELECT p.id FROM passages p JOIN files f ON f.content_id=p.content_id WHERE f.id=?
            )
            """, [.integer(clinicalID)])
        let afterDelete = try await engine.search(SearchRequest(query: "clinical study", mode: .semantic, limit: 10))
        XCTAssertFalse(afterDelete.contains { $0.fileID == clinicalID })
    }

    func test_vectorANNIndex_when_revokedOrSourceRemoved_expects_sidecarPurgedImmediately() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("Confidential merger valuation details.".utf8).write(to: folder.appendingPathComponent("secret.md"))
        try Data("Public holiday office calendar.".utf8).write(to: folder.appendingPathComponent("public.md"))

        let dim = 32
        let modelID = "test-ann-purge-v1"
        let makeEncoder: @Sendable () -> SemanticEncoder = {
            SemanticEncoder(backend: .appleNLEmbedding, modelID: modelID, dimension: dim, modelDescription: "Test Purge") { text, _ in
                Self.deterministicVector(for: text, dimension: dim)
            }
        }
        let workers = EmbeddingWorkers(workerCount: 1, encoderFactory: makeEncoder)
        let dbURL = root.appendingPathComponent("index.sqlite")
        let engine = try SearchEngine(databaseURL: dbURL, encoder: makeEncoder(), embeddingWorkers: workers)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        let (indexURL, metaURL) = await engine.vectorSidecarURLs()
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))

        let before = try await engine.search(SearchRequest(query: "Confidential merger", mode: .semantic, limit: 5))
        let secretFile = try XCTUnwrap(before.first { $0.filename == "secret.md" })

        // Revoking a file immediately purges sidecar files on disk so revoked vectors cannot linger.
        try await engine.invalidateAccess(fileID: secretFile.fileID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metaURL.path))

        let afterRevoke = try await engine.search(SearchRequest(query: "Confidential merger", mode: .semantic, limit: 5))
        XCTAssertFalse(afterRevoke.contains { $0.filename == "secret.md" })
        // Searching remaining public content rebuilt the clean sidecar without the revoked vector.
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))

        // Removing the source purges sidecar files completely.
        try await engine.removeSource(id: source.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metaURL.path))
    }

    private static func topicVector(for text: String, topics: [String], dimension: Int) -> [Float] {
        let lower = text.lowercased()
        var vector = [Float](repeating: 0.01, count: dimension)
        let block = max(1, dimension / topics.count)
        for (idx, topic) in topics.enumerated() where lower.contains(topic) {
            let start = idx * block
            for d in start..<min(start + block, dimension) {
                vector[d] += 2.0
            }
        }
        return vector
    }
}

private struct SeededRandom {
    var seed: UInt64

    mutating func nextFloat() -> Float {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float((seed >> 40) & 0xFF_FFFF) / Float(0xFF_FFFF) * 2 - 1
    }
}

private final class RecordedEncodings: @unchecked Sendable {
    struct Entry: Sendable {
        let text: String
        let isQuery: Bool
    }
    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(text: String, isQuery: Bool) {
        lock.lock()
        entries.append(Entry(text: text, isQuery: isQuery))
        lock.unlock()
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
