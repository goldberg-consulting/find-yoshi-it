import XCTest
@testable import FindAnythingCore

final class SearchPresentationTests: XCTestCase {
    private var root: URL!
    private var folder: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SearchOrder-" + UUID().uuidString)
        folder = root.appendingPathComponent("documents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func write(_ name: String, text: String = "Example content") throws {
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func indexed(exclusions: [String]? = nil) async throws -> SearchEngine {
        let engine = try SearchEngine(databaseURL: root.appendingPathComponent("index/db.sqlite"))
        var source = try await engine.addSource(url: folder)
        if let exclusions {
            source.exclusions = exclusions
            try await engine.updateSource(source)
        }
        try await engine.scan(sourceID: source.id)
        return engine
    }

    func testDocumentsCannotBeCrowdedOutByOtherFilesBeforeLimit() async throws {
        for index in 0..<200 { try write("report-\(index).swift") }
        try write("report-summary.md")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "report", mode: .exact, limit: 3))
        XCTAssertEqual(results.first?.filename, "report-summary.md")
        XCTAssertEqual(results.count, 3)
        let docs = try await engine.search(SearchRequest(query: "report", category: .documents))
        XCTAssertEqual(docs.map(\.filename), ["report-summary.md"])
        let other = try await engine.search(SearchRequest(query: "report", category: .other))
        XCTAssertTrue(other.allSatisfy { $0.fileExtension == "swift" })
    }

    func testPhaseOnePrunesDefaultJunkDirectoriesUnlessAddedAsRoot() async throws {
        try write("src/app.md", text: "Application architecture notes")
        try write("docs/guide.md", text: "User guide")
        let junkPaths = [
            "node_modules/pkg/index.js",
            ".venv/lib/site.py",
            "venv/bin/activate",
            "target/debug/app.d",
            ".git/HEAD",
            ".hg/dirstate",
            ".svn/entries",
            "__pycache__/mod.pyc",
            ".build/debug.yaml",
            "DerivedData/ModuleCache/cache.pcm",
            ".next/static/chunk.js",
            "Pods/Alamofire/Source.swift",
            ".gradle/caches/build.bin",
            ".cargo/registry/crate.rs"
        ]
        for path in junkPaths { try write(path, text: "junkartifactmarker") }

        let engine = try await indexed()
        let stats = try await engine.statistics()
        XCTAssertEqual(stats.files, 2)
        XCTAssertEqual(engine.hotIndex.fileCount, 2)

        let junkHits = try await engine.search(SearchRequest(query: "junkartifactmarker", mode: .exact))
        XCTAssertTrue(junkHits.isEmpty)
        let nodeFolderHits = try await engine.searchFolders(SearchRequest(query: "node_modules"))
        XCTAssertTrue(nodeFolderHits.isEmpty)

        // Explicitly adding a dependency directory as its own source root must crawl and index it.
        let explicitRoot = folder.appendingPathComponent("node_modules")
        let explicitSource = try await engine.addSource(url: explicitRoot)
        try await engine.scan(sourceID: explicitSource.id)
        let explicitHits = try await engine.search(SearchRequest(query: "index.js", mode: .names, sourceID: explicitSource.id))
        XCTAssertEqual(explicitHits.map(\.filename), ["index.js"])
        let explicitContent = try await engine.search(SearchRequest(query: "junkartifactmarker", mode: .exact, sourceID: explicitSource.id))
        XCTAssertEqual(explicitContent.map(\.filename), ["index.js"])
    }

    func testDependencyDirectoriesHiddenUnlessExplicitlyRequested() async throws {
        try write("project.md")
        for path in [".venv/project.md", "venv/project.txt", "node_modules/project.md", ".node/project.md", "project.node"] { try write(path) }
        let engine = try await indexed(exclusions: [])
        let normal = try await engine.search(SearchRequest(query: "project", mode: .exact))
        XCTAssertEqual(normal.map(\.path), [folder.appendingPathComponent("project.md").path])
        let node = try await engine.search(SearchRequest(query: "node_modules", mode: .exact))
        XCTAssertEqual(node.map(\.path), [folder.appendingPathComponent("node_modules/project.md").path])
        let venv = try await engine.search(SearchRequest(query: ".venv", mode: .exact))
        XCTAssertEqual(venv.count, 1)
        XCTAssertTrue(venv.first?.path.contains("/.venv/") == true)
        let explicit = try await engine.search(SearchRequest(query: "project.node", mode: .exact))
        XCTAssertEqual(explicit.map(\.filename), ["project.node"])
        let recent = try await engine.search(SearchRequest(query: ""))
        XCTAssertEqual(recent.map(\.filename), ["project.md"])
    }

    func testExactDependencyFilenameIsAnExplicitRequest() async throws {
        try write(".venv/unique-module.py")
        let engine = try await indexed(exclusions: [])
        let broad = try await engine.search(SearchRequest(query: "unique"))
        XCTAssertTrue(broad.isEmpty)
        let explicit = try await engine.search(SearchRequest(query: "unique-module.py"))
        XCTAssertEqual(explicit.count, 1)
    }

    func testNameFirstSearchRanksNamesAheadOfContentFallback() async throws {
        try write("planning.md", text: "A matching document")
        try write("unrelated.md", text: "planning planning planning")
        try write("planning/notes.md", text: "planning")
        let engine = try await indexed()
        let names = try await engine.search(SearchRequest(query: "planning", mode: .names))
        XCTAssertEqual(names.first?.filename, "planning.md")
        XCTAssertEqual(names.count, 3)
        XCTAssertTrue(names.first?.nameMatched == true)
        XCTAssertTrue(names.dropFirst().allSatisfy { !$0.nameMatched })
        let broad = try await engine.search(SearchRequest(query: "planning", mode: .hybrid))
        XCTAssertEqual(broad.count, 3)
        let missing = try await engine.search(SearchRequest(query: "matching document", mode: .names))
        XCTAssertEqual(missing.map(\.filename), ["planning.md"])
    }

    func testContentsRefineNamesThenProvideFallback() async throws {
        try write("annual-a.md", text: "Travel arrangements")
        try write("annual-b.md", text: "The budget includes a revised budget forecast.")
        try write("unrelated.md", text: "annual budget annual budget")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "annual budget", mode: .names))
        XCTAssertEqual(Set(results.map(\.filename)), ["annual-a.md", "annual-b.md", "unrelated.md"])
        XCTAssertEqual(results.first?.filename, "annual-b.md")
        XCTAssertEqual(results[1].filename, "unrelated.md")
        XCTAssertEqual(results.last?.filename, "annual-a.md")
        XCTAssertTrue(results.first?.passages.first?.text.contains("budget") == true)
    }

    func testMultiWordPartialFilenameDoesNotOutrankFullBodyANDMatch() async throws {
        try write("forecast.md", text: "Weather outlook for the weekend.")
        try write("q3-summary.md", text: "The quarterly budget forecast indicates steady growth.")
        try write("quarterly-budget-forecast.md", text: "Overview")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "quarterly budget forecast", mode: .hybrid))
        XCTAssertEqual(results.map(\.filename), ["quarterly-budget-forecast.md", "q3-summary.md", "forecast.md"])
        XCTAssertTrue(results[0].nameMatched)
        XCTAssertFalse(results[2].nameMatched)
    }

    func testRelativePathFolderNamesHelpMatchMultiWordQueries() async throws {
        try write("finance/quarterly/summary.md", text: "Plain figures without keywords.")
        try write("misc/notes.md", text: "Unrelated text.")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "finance summary", mode: .names))
        XCTAssertEqual(results.first?.filename, "summary.md")
    }

    func testAllCategoryDoesNotStarveExactAndStrongOtherMatches() async throws {
        for index in 0..<80 {
            try write("doc-\(index).md", text: "General notes mentioning telemetry in passing.")
        }
        try write("telemetry.swift", text: "struct Telemetry {}")
        try write("telemetry-collector.py", text: "def collect(): pass")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "telemetry", mode: .names, limit: 20, category: .all))
        XCTAssertEqual(results.count, 20)
        XCTAssertEqual(Array(results.prefix(2).map(\.filename)), ["telemetry.swift", "telemetry-collector.py"])
        // Exact filename match takes tier 1 ahead of all document content hits.
        let exact = try await engine.search(SearchRequest(query: "telemetry.swift", mode: .names, limit: 20, category: .all))
        XCTAssertEqual(exact.first?.filename, "telemetry.swift")
    }

    func testANDContentMatchesClearlyBeatSingleTermORMatches() async throws {
        for index in 0..<25 {
            let repeated = Array(repeating: "kubernetes", count: 15).joined(separator: " ")
            try write("k8s-only-\(index).md", text: "Cluster guide \(index): \(repeated)")
        }
        try write("migration-plan.md", text: "Our kubernetes migration completed without downtime.")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "kubernetes migration", mode: .hybrid))
        XCTAssertEqual(results.first?.filename, "migration-plan.md")
    }

    func testPorterStemmingMatchesInflectionsAndMigratesLegacyDatabases() async throws {
        try write("billing.md", text: "We sent three invoices after running the automated migrations.")
        let engine = try await indexed()
        for query in ["invoice", "migrate", "run"] {
            let hits = try await engine.search(SearchRequest(query: query, mode: .hybrid))
            XCTAssertEqual(hits.map(\.filename), ["billing.md"], "Expected Porter stemming to match '\(query)'")
        }

        // Verify legacy non-porter FTS tables upgrade cleanly without losing indexed documents.
        let legacyPath = root.appendingPathComponent("legacy-porter.sqlite")
        do {
            let db = try Database(url: legacyPath)
            try db.executeScript("""
                DROP TRIGGER IF EXISTS passages_insert;
                DROP TRIGGER IF EXISTS passages_delete;
                DROP TABLE IF EXISTS passage_fts;
                CREATE VIRTUAL TABLE passage_fts USING fts5(text,content='passages',content_rowid='id',tokenize='unicode61 remove_diacritics 2');
                DROP TRIGGER IF EXISTS files_insert;
                DROP TRIGGER IF EXISTS files_delete;
                DROP TRIGGER IF EXISTS files_update;
                DROP TABLE IF EXISTS file_fts;
                CREATE VIRTUAL TABLE file_fts USING fts5(name,relative_path,content='files',content_rowid='id',tokenize='unicode61 remove_diacritics 2');
                DELETE FROM settings WHERE key='fts-porter-v1';
                """)
            try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('s1','Docs',?,'local','online','[]','id1')", [.text(folder.path)])
            try db.execute("INSERT INTO contents(id,fingerprint,extractor,status) VALUES(1,'fp1','1.0:md:text','indexed')")
            try db.execute("INSERT INTO files(id,source_id,relative_path,name,ext,size,mtime,ctime,generation,status,content_id,fingerprint) VALUES(1,'s1','billing.md','billing.md','md',10,1,1,'g1','indexed',1,'fp1')")
            try db.execute("INSERT INTO passages(id,content_id,ordinal,text,location) VALUES(1,1,0,'Quarterly invoices approved','Line 1')")
            try db.execute("INSERT INTO passage_fts(passage_fts) VALUES('rebuild')")
            try db.execute("INSERT INTO file_fts(file_fts) VALUES('rebuild')")
        }
        let migratedEngine = try SearchEngine(databaseURL: legacyPath)
        let migratedHits = try await migratedEngine.search(SearchRequest(query: "invoice", mode: .hybrid))
        XCTAssertEqual(migratedHits.map(\.filename), ["billing.md"])
        let verifyDB = try Database(url: legacyPath, readOnly: true)
        let schemas = try verifyDB.rows("SELECT sql FROM sqlite_master WHERE type='table' AND name IN ('passage_fts','file_fts')")
        XCTAssertEqual(schemas.count, 2)
        XCTAssertTrue(schemas.allSatisfy { $0.string("sql").contains("porter") })
    }

    func testAllCategorySinglePassPreservesBothDocumentsAndOtherContent() async throws {
        for index in 0..<25 {
            try write("notes-\(index).md", text: "Background reference mentioning quantumbridge once.")
        }
        try write("quantumbridge.swift", text: "struct QuantumBridge { let token = \"quantumbridge\" }")
        let engine = try await indexed()
        let results = try await engine.search(SearchRequest(query: "quantumbridge", mode: .exact, limit: 10, category: .all))
        XCTAssertEqual(results.first?.filename, "quantumbridge.swift")
        XCTAssertTrue(results.contains { $0.fileExtension == "md" })
    }

    func testNameModeStillAllowsExplicitDependencyPaths() async throws {
        try write("node_modules/example/index.js")
        let engine = try await indexed(exclusions: [])
        let results = try await engine.search(SearchRequest(query: "node_modules", mode: .names))
        XCTAssertEqual(results.map(\.filename), ["index.js"])
    }

    func testOnlyUncustomizedLegacyDefaultsAreUpgradedToPrunedDirectories() throws {
        let path = root.appendingPathComponent("migration.sqlite")
        do {
            let db = try Database(url: path)
            for (id, exclusions) in [
                ("old-v1", [".git", ".build", ".DS_Store"]),
                ("old-v0", [".git", "node_modules", ".build", ".DS_Store"]),
                ("custom", ["node_modules", "private"])
            ] {
                let json = String(decoding: try JSONEncoder().encode(exclusions), as: UTF8.self)
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES(?,?,?,'local','online',?,?)", [.text(id), .text(id), .text(folder.path), .text(json), .text(id)])
            }
            try db.execute("DELETE FROM settings WHERE key='default-pruned-dirs-v1'")
        }
        let reopened = try Database(url: path)
        for id in ["old-v1", "old-v0"] {
            let row = try XCTUnwrap(reopened.rows("SELECT exclusions FROM sources WHERE id=?", [.text(id)]).first)
            XCTAssertTrue(row.string("exclusions").contains("node_modules"))
            XCTAssertTrue(row.string("exclusions").contains(".venv"))
            XCTAssertTrue(row.string("exclusions").contains("DerivedData"))
        }
        let custom = try XCTUnwrap(reopened.rows("SELECT exclusions FROM sources WHERE id='custom'").first)
        XCTAssertTrue(custom.string("exclusions").contains("private"))
        XCTAssertFalse(custom.string("exclusions").contains("DerivedData"))
    }

    func testCommonDocumentClassification() {
        for ext in ["md", "DOCX", "pptx", "pdf", "xlsx", "pages", "txt"] { XCTAssertTrue(SearchPresentation.isDocument(extension: ext)) }
        for ext in ["swift", "py", "node", "so", "json", "png"] { XCTAssertFalse(SearchPresentation.isDocument(extension: ext)) }
    }

    func testGoldbergCVMatchesHyphenatedRecentCVAheadOfOldSpaceSeparatedBackups() async throws {
        try write("Desktop/Hiring Background/eli-goldberg-cv.pdf", text: "Recent PDF CV")
        try write("goldberg-cv/eli-goldberg-cv.md", text: "Recent markdown CV")
        try write("Eli's Drive/CVs/20250201 - Goldberg CV.pdf", text: "2025 CV")
        try write("Backups/2022.2.24 - Goldberg CV.docx", text: "2022 CV backup")
        try write("Archives/EliGoldbergCV.pdf", text: "CamelCase CV")

        let now = Date()
        let dates: [(String, TimeInterval)] = [
            ("Desktop/Hiring Background/eli-goldberg-cv.pdf", -86_400),          // 1 day ago
            ("goldberg-cv/eli-goldberg-cv.md", -10 * 86_400),                    // 10 days ago
            ("Eli's Drive/CVs/20250201 - Goldberg CV.pdf", -540 * 86_400),       // ~1.5 years ago
            ("Backups/2022.2.24 - Goldberg CV.docx", -1460 * 86_400),            // ~4 years ago
            ("Archives/EliGoldbergCV.pdf", -900 * 86_400)                        // ~2.5 years ago
        ]
        for (rel, offset) in dates {
            let fileURL = folder.appendingPathComponent(rel)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(offset)], ofItemAtPath: fileURL.path)
        }

        let engine = try await indexed()
        let fast = engine.searchNamesFast(SearchRequest(query: "goldberg cv", mode: .names))
        let names = fast.map(\.filename)
        XCTAssertTrue(names.contains("eli-goldberg-cv.pdf"), "Expected hyphenated local CV in results, got: \(names)")
        XCTAssertTrue(names.contains("eli-goldberg-cv.md"), "Expected markdown CV in results, got: \(names)")
        XCTAssertTrue(names.contains("20250201 - Goldberg CV.pdf"), "Expected 2025 CV in results, got: \(names)")
        XCTAssertTrue(names.contains("EliGoldbergCV.pdf"), "Expected camelCase CV in results, got: \(names)")

        let recentIdx = try XCTUnwrap(names.firstIndex(of: "eli-goldberg-cv.pdf"))
        let oldBackupIdx = try XCTUnwrap(names.firstIndex(of: "2022.2.24 - Goldberg CV.docx"))
        XCTAssertEqual(fast.first?.filename, "eli-goldberg-cv.pdf", "Most recent hyphenated CV should lead filename results; got: \(names)")
        XCTAssertLessThan(recentIdx, oldBackupIdx, "Recent hyphenated eli-goldberg-cv.pdf must outrank old 2022 space-separated backup; got: \(names)")

        let full = try await engine.search(SearchRequest(query: "goldberg cv", mode: .names))
        let fullNames = full.map(\.filename)
        XCTAssertEqual(Set(fullNames.prefix(2)), Set(["eli-goldberg-cv.pdf", "eli-goldberg-cv.md"]), "Recent local hyphenated CVs must lead full search results; got: \(fullNames)")
        let fullPdfIdx = try XCTUnwrap(fullNames.firstIndex(of: "eli-goldberg-cv.pdf"))
        let fullOldIdx = try XCTUnwrap(fullNames.firstIndex(of: "2022.2.24 - Goldberg CV.docx"))
        XCTAssertLessThan(fullPdfIdx, fullOldIdx)
    }

    func testGoldbergCVFolderSearchMatchesHyphenUnderscoreCamelCaseAndPathAssistedFolders() async throws {
        for rel in [
            "goldberg-cv",
            "Goldberg_CV",
            "Goldberg_CV__Copy_ (1)",
            "A05_CV_EliGoldberg",
            "Goldberg Consulting/CVs",
            "goldberg-cv/assets/icons"
        ] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(rel), withIntermediateDirectories: true)
        }

        let engine = try await indexed()
        let fastFolders = engine.searchFoldersFast(SearchRequest(query: "goldberg cv", mode: .names))
        let matchedNames = fastFolders.map(\.filename)

        XCTAssertTrue(matchedNames.contains("goldberg-cv"), "Expected hyphenated folder match, got: \(matchedNames)")
        XCTAssertTrue(matchedNames.contains("Goldberg_CV"), "Expected underscored folder match, got: \(matchedNames)")
        XCTAssertTrue(matchedNames.contains("Goldberg_CV__Copy_ (1)"), "Expected suffixed underscored folder match, got: \(matchedNames)")
        XCTAssertTrue(matchedNames.contains("A05_CV_EliGoldberg"), "Expected camelCase folder match, got: \(matchedNames)")
        XCTAssertTrue(matchedNames.contains("CVs"), "Expected path-assisted Goldberg Consulting/CVs match, got: \(matchedNames)")
        XCTAssertFalse(matchedNames.contains("icons"), "Nested unrelated subfolder under goldberg-cv must not flood folder results, got: \(matchedNames)")

        let goldbergCVIdx = try XCTUnwrap(matchedNames.firstIndex(of: "goldberg-cv"))
        let cvsIdx = try XCTUnwrap(matchedNames.firstIndex(of: "CVs"))
        XCTAssertLessThan(goldbergCVIdx, cvsIdx, "Direct full-name folder matches should rank ahead of path-assisted matches")

        let actorFolders = try await engine.searchFolders(SearchRequest(query: "goldberg cv", mode: .names))
        XCTAssertEqual(actorFolders.map(\.path), fastFolders.map(\.path))
    }
}
