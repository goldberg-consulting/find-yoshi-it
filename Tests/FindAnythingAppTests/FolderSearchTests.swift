import AppKit
import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class FolderSearchTests: XCTestCase {
    func testFolderIndexScopeAndReconciliation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Docs")
        for path in ["Atlas", "Atlas Archive", "Atlas/Atlas Empty", "node_modules/Atlas"] {
            try FileManager.default.createDirectory(at: source.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        for path in ["Atlas/notes.md", "Atlas Archive/notes.md"] {
            try Data("report".utf8).write(to: source.appendingPathComponent(path))
        }
        let engine = try SearchEngine(databaseURL: root.appendingPathComponent("index/db.sqlite"))
        let record = try await engine.addSource(url: source)
        let missing = try await engine.sourcesMissingFolderIndex()
        XCTAssertEqual(missing, [record.id])
        try await engine.scan(sourceID: record.id)
        let ready = try await engine.sourcesMissingFolderIndex()
        XCTAssertTrue(ready.isEmpty)
        var request = SearchRequest(query: "atlas", mode: .names)
        let folders = try await engine.searchFolders(request)
        XCTAssertEqual(folders.map(\.filename), ["Atlas", "Atlas Empty", "Atlas Archive"])
        let scope = source.appendingPathComponent("Atlas")
        request.folderPath = scope.path
        let nested = try await engine.searchFolders(request)
        XCTAssertEqual(nested.map(\.filename), ["Atlas Empty"])
        request.query = "notes"
        let files = try await engine.search(request)
        XCTAssertEqual(files.map(\.path), [scope.appendingPathComponent("notes.md").path])
        XCTAssertNil(MetadataFileSearch.result(path: source.appendingPathComponent("Atlas Archive/notes.md").path, request: request, sources: [record]))
        try FileManager.default.removeItem(at: scope.appendingPathComponent("Atlas Empty"))
        try await engine.scan(sourceID: record.id, scopes: ["Atlas"])
        let after = try await engine.searchFolders(SearchRequest(query: "atlas"))
        XCTAssertEqual(after.map(\.filename), ["Atlas", "Atlas Archive"])
        var updated = record
        updated.exclusions.append("Atlas Archive")
        try await engine.updateSource(updated)
        let filtered = try await engine.searchFolders(SearchRequest(query: "atlas"))
        XCTAssertEqual(filtered.map(\.filename), ["Atlas"])
    }

    @MainActor
    func testFolderRankingDistinctChildrenAndHistory() async throws {
        let folders = ["Atlas Archive", "Atlas"].map {
            SearchResult.folder(path: "/docs/" + $0, sourceID: "s", sourceName: "Docs", availability: .online, named: true)
        }
        let hits = (1...3).map {
            SearchResult(fileID: Int64($0), sourceID: "s", sourceName: "Docs", filename: "\($0).md",
                         path: "/docs/Research/\($0).md", fileExtension: "md", modifiedAt: Date())
        }
        var file = hits[0]
        file.filename = "Atlas.md"
        file.path = "/docs/Atlas.md"
        file.fileID = 10
        file.nameMatched = true
        let named = file
        let pipeline = FileSearchPipeline(names: { _ in [named] }, content: { _ in hits },
                                          metadata: { _ in [hits[0], folders[1]] }, folders: { _ in folders })
        let results = try await pipeline.search(SearchRequest(query: "atlas"))
        XCTAssertEqual(results.prefix(4).map(\.filename), ["Atlas", "Atlas Archive", "Atlas.md", "Research"])
        XCTAssertEqual(results[3].matchKind, "Folder · 3 matching files")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let history = try SearchHistory(url: temp.appendingPathComponent("db.sqlite"))
        try await history.record(query: "atlas", path: hits[0].path)
        let ranked = try await history.rank(results, query: "atlas")
        XCTAssertEqual(ranked.first?.filename, "Atlas")
        let apps = [ApplicationRecord(path: "/Atlas Tools.app", name: "Atlas Tools"), ApplicationRecord(path: "/Atlas.app", name: "Atlas")]
        let rows = SearchRow.ordered(apps, ranked, query: "atlas")
        XCTAssertEqual(rows.prefix(2).map(\.id), ["app:/Atlas.app", "/docs/Atlas"])
    }

    @MainActor
    func testQuickFolderKeyboardRouting() throws {
        _ = NSApplication.shared
        let window = QuickSearchWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
        }
        var reveals = 0
        window.revealSelected = { reveals += 1 }
        window.scopeSelected = { false }
        XCTAssertFalse(window.handleFolderKey(try event(48)))
        window.scopeSelected = { true }
        XCTAssertTrue(window.handleFolderKey(try event(48)))
        XCTAssertFalse(window.handleFolderKey(try event(48, .shift)))
        XCTAssertFalse(window.handleFolderKey(try event(36)))
        XCTAssertTrue(window.handleFolderKey(try event(36, .command)))
        XCTAssertEqual(reveals, 1)
    }

    @MainActor
    func testContainingFolderSynthesisSurfacesQueryMatchingFoldersWithOneOrTwoFiles() async throws {
        var nasCV1 = SearchResult(
            fileID: 1, sourceID: "nas", sourceName: "Personal-Drive",
            filename: "20250201 - Goldberg CV.pdf",
            path: "/Volumes/Personal-Drive/Eli's Drive/CVs/20250201 - Goldberg CV.pdf",
            fileExtension: "pdf", modifiedAt: Date(), score: 0.20, matchKind: "Filename match"
        )
        nasCV1.nameMatched = true
        var nasCV2 = SearchResult(
            fileID: 2, sourceID: "nas", sourceName: "Personal-Drive",
            filename: "20250201 - Goldberg CV.docx",
            path: "/Volumes/Personal-Drive/Eli's Drive/CVs/20250201 - Goldberg CV.docx",
            fileExtension: "docx", modifiedAt: Date(), score: 0.19, matchKind: "Filename match"
        )
        nasCV2.nameMatched = true
        var localCV1 = SearchResult(
            fileID: 3, sourceID: "local", sourceName: "Home",
            filename: "eli-goldberg-cv.pdf",
            path: "/Users/elisgoldberg/goldberg-cv/eli-goldberg-cv.pdf",
            fileExtension: "pdf", modifiedAt: Date(), score: 0.21, matchKind: "Filename match"
        )
        localCV1.nameMatched = true
        var localCV2 = SearchResult(
            fileID: 4, sourceID: "local", sourceName: "Home",
            filename: "eli-goldberg-cv.md",
            path: "/Users/elisgoldberg/goldberg-cv/eli-goldberg-cv.md",
            fileExtension: "md", modifiedAt: Date(), score: 0.205, matchKind: "Filename match"
        )
        localCV2.nameMatched = true
        var desktopCV = SearchResult(
            fileID: 5, sourceID: "desktop", sourceName: "Desktop",
            filename: "eli-goldberg-cv.pdf",
            path: "/Users/elisgoldberg/Desktop/Hiring Background/eli-goldberg-cv.pdf",
            fileExtension: "pdf", modifiedAt: Date(), score: 0.22, matchKind: "Filename match"
        )
        desktopCV.nameMatched = true

        let directFolder = SearchResult.folder(
            path: "/Users/elisgoldberg/goldberg-cv",
            sourceID: "local",
            sourceName: "Home",
            availability: .online,
            named: true
        )

        let pipeline = FileSearchPipeline(
            names: { _ in [nasCV1, nasCV2, localCV1, localCV2, desktopCV] },
            content: { _ in [] },
            metadata: { _ in [] },
            folders: { _ in [directFolder] }
        )

        let results = try await pipeline.search(SearchRequest(query: "goldberg cv", mode: .names))
        let folderByPath = Dictionary(uniqueKeysWithValues: results.filter(\.isFolder).map { ($0.path, $0) })

        let cvsFolder = try XCTUnwrap(folderByPath["/Volumes/Personal-Drive/Eli's Drive/CVs"], "Expected Eli's Drive/CVs to surface with 2 matching files")
        XCTAssertEqual(cvsFolder.matchKind, "Folder · 2 matching files")
        XCTAssertTrue(cvsFolder.nameMatched)

        let goldbergCVFolder = try XCTUnwrap(folderByPath["/Users/elisgoldberg/goldberg-cv"], "Expected goldberg-cv to surface with child count")
        XCTAssertEqual(goldbergCVFolder.matchKind, "Folder · 2 matching files")
        XCTAssertTrue(goldbergCVFolder.nameMatched)

        XCTAssertNil(folderByPath["/Users/elisgoldberg/Desktop/Hiring Background"], "Single-file folder whose own name does not match query tokens must not be synthesized")
    }

    @MainActor
    func testFileSearchPipelineAvoidsDuplicateFilenameScanOnContentChannel() async throws {
        var sawNamesOnly = false
        var sawContentOnly = false
        let item = SearchResult(fileID: 1, sourceID: "s", sourceName: "Docs", filename: "eli-goldberg-cv.pdf", path: "/docs/eli-goldberg-cv.pdf", fileExtension: "pdf", modifiedAt: Date())
        let pipeline = FileSearchPipeline(
            names: { req in
                await MainActor.run { sawNamesOnly = req.namesOnly && !req.contentOnly }
                return [item]
            },
            content: { req in
                await MainActor.run { sawContentOnly = req.contentOnly && !req.namesOnly }
                return []
            },
            metadata: { _ in [] }
        )
        _ = try await pipeline.search(SearchRequest(query: "goldberg cv", mode: .names))
        XCTAssertTrue(sawNamesOnly)
        XCTAssertTrue(sawContentOnly)
    }
}
