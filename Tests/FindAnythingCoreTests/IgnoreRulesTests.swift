import Foundation
import XCTest
@testable import FindAnythingCore

final class IgnoreRulesTests: XCTestCase {
    func test_icloudPlaceholders_areIgnored() {
        for name in [".Report.pdf.icloud", "notes.md.icloud", ".Budget 2026.xlsx.ICLOUD", "archive.icloud"] {
            XCTAssertTrue(IgnoreRules.shouldIgnoreFile(name: name), "Expected iCloud stub '\(name)' to be ignored")
            XCTAssertTrue(IgnoreRules.shouldIgnore(relativePath: "Documents/sub/\(name)"))
        }
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "icloud-notes.md"))
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "report.pdf"))
    }

    func test_officeTempAndLockFiles_areIgnored() {
        for name in ["~$Report.docx", "~$Budget.xlsx", "~$Slides.pptx", ".~lock.document.odt#", ".~lock.budget.ods#"] {
            XCTAssertTrue(IgnoreRules.shouldIgnoreFile(name: name), "Expected Office temp/lock '\(name)' to be ignored")
            XCTAssertTrue(IgnoreRules.shouldIgnore(relativePath: "Office/\(name)"))
        }
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "Report.docx"))
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "lock-notes.txt"))
    }

    func test_lockfiles_areIgnored() {
        let lockfiles = [
            "package-lock.json",
            "yarn.lock",
            "pnpm-lock.yaml",
            "Cargo.lock",
            "Podfile.lock",
            "Package.resolved",
            "poetry.lock",
            "composer.lock"
        ]
        for name in lockfiles {
            XCTAssertTrue(IgnoreRules.shouldIgnoreFile(name: name), "Expected lockfile '\(name)' to be ignored")
            XCTAssertTrue(IgnoreRules.shouldIgnoreFile(name: name.uppercased()))
            XCTAssertTrue(IgnoreRules.shouldIgnore(relativePath: "repo/\(name)"))
        }
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "package.json"))
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "Cargo.toml"))
        XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: "Package.swift"))
    }

    func test_minifiedAndSourceMapBundles_areIgnored() {
        for name in ["app.min.js", "vendor.min.css", "bundle.js.map", "styles.css.map", "APP.MIN.JS"] {
            XCTAssertTrue(IgnoreRules.shouldIgnoreFile(name: name), "Expected bundle/map '\(name)' to be ignored")
        }
        for allowed in ["app.js", "styles.css", "min.js", "map.txt", "roadmap.md"] {
            XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: allowed), "Did not expect '\(allowed)' to be ignored")
        }
    }

    func test_sensitivePrivateKeys_areIgnored() {
        let sensitive = [
            "server.pem",
            "private.key",
            "TLS-CERT.PEM",
            "client.p12",
            "archive.pfx",
            "id_rsa",
            "id_ed25519",
            "id_ecdsa",
            "ID_ED25519"
        ]
        for name in sensitive {
            XCTAssertTrue(IgnoreRules.shouldIgnoreFile(name: name), "Expected sensitive key '\(name)' to be ignored")
            XCTAssertTrue(IgnoreRules.shouldIgnore(relativePath: ".ssh/\(name)"))
        }
        for allowed in ["id_rsa.pub", "id_ed25519.pub", "key-decisions.md", "key", "pem-guide.txt"] {
            XCTAssertFalse(IgnoreRules.shouldIgnoreFile(name: allowed), "Did not expect '\(allowed)' to be ignored")
        }
    }

    func test_noIndexMarkerDetection_checksDirectAndAncestorDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("IgnoreRules-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appendingPathComponent("cache/nested/deep", isDirectory: true)
        let allowed = root.appendingPathComponent("notes/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: allowed, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("cache/.noindex"))

        XCTAssertTrue(IgnoreRules.containsNoIndexMarker(entryNames: ["a.txt", ".noindex", "b.md"]))
        XCTAssertFalse(IgnoreRules.containsNoIndexMarker(entryNames: ["a.txt", "b.md"]))
        XCTAssertTrue(IgnoreRules.directoryHasNoIndexMarker(root.appendingPathComponent("cache")))
        XCTAssertFalse(IgnoreRules.directoryHasNoIndexMarker(root.appendingPathComponent("notes")))
        XCTAssertTrue(IgnoreRules.hasNoIndexAncestor(relativePath: "cache/nested/deep", root: root))
        XCTAssertFalse(IgnoreRules.hasNoIndexAncestor(relativePath: "notes/sub", root: root))
    }

    func test_searchEngineScan_skipsIgnoredFilesAndNoIndexDirectories() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("IgnoreScan-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = workspace.appendingPathComponent("docs", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        func write(_ rel: String, _ content: String) throws {
            let url = sourceDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }

        try write("visible.md", "Visible searchable hygiene note.")
        try write("team/roadmap.md", "Team roadmap milestone.")
        try write(".cloud-report.pdf.icloud", "iCloud placeholder should never be indexed")
        try write("~$visible.docx", "Office lock temporary content")
        try write(".~lock.sheet.ods#", "LibreOffice lock content")
        try write("package-lock.json", "{\"lockfileVersion\": 3, \"needle\": \"locksecret\"}")
        try write("Cargo.lock", "locksecret cargo")
        try write("dist/app.min.js", "function minifiedsecret(){}")
        try write("dist/app.js.map", "{\"mappings\":\"mapsecret\"}")
        try write("certs/server.pem", "-----BEGIN PRIVATE KEY----- pemsecret")
        try write("certs/private.key", "keysecret")
        try write("ssh/id_rsa", "rsasecret")
        try write("ssh/id_ed25519", "ed25519secret")
        try write("skipdir/.noindex", "")
        try write("skipdir/hidden.md", "Noindexdirsecret should not be discovered")
        try write("skipdir/sub/deep.md", "Noindexdeepsecret should not be discovered")

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceDir)
        try await engine.scan(sourceID: source.id)

        let stats = try await engine.statistics()
        XCTAssertEqual(stats.files, 2)

        for hiddenQuery in ["locksecret", "minifiedsecret", "mapsecret", "pemsecret", "keysecret", "rsasecret", "ed25519secret", "Noindexdirsecret", "Noindexdeepsecret", "package-lock.json", "id_rsa", "server.pem"] {
            let hits = try await engine.search(SearchRequest(query: hiddenQuery, mode: .exact))
            XCTAssertTrue(hits.isEmpty, "Expected ignored query '\(hiddenQuery)' to return no hits")
        }

        let visible = try await engine.search(SearchRequest(query: "Visible searchable hygiene", mode: .exact))
        XCTAssertEqual(visible.map(\.filename), ["visible.md"])

        // Adding .noindex to a previously indexed folder must be routed by FileChangeRouting
        // and remove previously indexed files on the next scoped scan.
        try write("team/.noindex", "")
        let routedScope = FileChangeRouting.scope(
            path: sourceDir.appendingPathComponent("team/.noindex").path,
            flags: 0,
            root: sourceDir.path,
            exclusions: source.exclusions
        )
        XCTAssertEqual(routedScope, "team")

        try await engine.scan(sourceID: source.id, scopes: ["team"])
        let removedRoadmap = try await engine.search(SearchRequest(query: "milestone", mode: .exact))
        XCTAssertTrue(removedRoadmap.isEmpty)
        let updatedStats = try await engine.statistics()
        XCTAssertEqual(updatedStats.files, 1)
    }

    func test_skippedSystemPaths_matchesNoFollowAnywhereAndPrunesResumedFrontier() async throws {
        for skipped in ["/.nofollow", "/.nofollow/usr/bin", ".nofollow", ".nofollow/Users/eli", "nested/.nofollow/sub", "/.resolve/foo", ".vol/12345"] {
            XCTAssertTrue(IgnoreRules.isSkippedSystemPath(skipped), "Expected '\(skipped)' to be skipped")
        }
        for allowed in ["", "Documents/CVs", "/Users/elisgoldberg/goldberg-cv", "notes/nofollow-guide.md"] {
            XCTAssertFalse(IgnoreRules.isSkippedSystemPath(allowed), "Did not expect '\(allowed)' to be skipped")
        }

        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("NoFollowScan-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = workspace.appendingPathComponent("root", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: sourceDir.appendingPathComponent(".nofollow/nested/deep"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        try Data("Visible document".utf8).write(to: sourceDir.appendingPathComponent("visible.md"))
        try Data("NoFollowMirrorSecret".utf8).write(to: sourceDir.appendingPathComponent(".nofollow/nested/deep/mirror.md"))

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceDir)

        // Simulate an interrupted scan whose persisted scan_directories frontier already contains nested .nofollow entries.
        let db = try Database(url: indexURL)
        try db.transaction {
            try db.execute("UPDATE sources SET scan_generation='resumed-gen',scan_scopes=NULL,scan_incomplete=0 WHERE id=?", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'',0)", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'.nofollow/nested',0)", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'.nofollow/nested/deep',0)", [.text(source.id)])
        }

        try await engine.scan(sourceID: source.id)

        let stats = try await engine.statistics()
        XCTAssertEqual(stats.files, 1)
        let leaked = try await engine.search(SearchRequest(query: "NoFollowMirrorSecret", mode: .exact))
        XCTAssertTrue(leaked.isEmpty)
        let visible = try await engine.search(SearchRequest(query: "Visible document", mode: .exact))
        XCTAssertEqual(visible.map(\.filename), ["visible.md"])
    }

    func test_noIndexDirectoryCache_avoidsRedundantAncestorProbes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NoIndexCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for rel in ["a/b/c/d/e1", "a/b/c/d/e2", "a/b/c/d/e3", "blocked/sub/leaf"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(rel), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent("blocked/.noindex"))

        let cache = NoIndexDirectoryCache()
        // First deep check probes root + a + a/b + a/b/c + a/b/c/d + a/b/c/d/e1 = 6 unique directories.
        XCTAssertFalse(IgnoreRules.hasNoIndexAncestor(relativePath: "a/b/c/d/e1", root: root, cache: cache))
        XCTAssertEqual(cache.probeCount, 6)

        // Sibling checks reuse all 5 cached ancestors and only probe their own leaf (1 probe each).
        XCTAssertFalse(IgnoreRules.hasNoIndexAncestor(relativePath: "a/b/c/d/e2", root: root, cache: cache))
        XCTAssertEqual(cache.probeCount, 7)
        XCTAssertFalse(IgnoreRules.hasNoIndexAncestor(relativePath: "a/b/c/d/e3", root: root, cache: cache))
        XCTAssertEqual(cache.probeCount, 8)

        // Recording a directory from contentsOfDirectory avoids any lstat probe for that directory.
        cache.record(relativePath: "a/b/c/d/e4", hasMarker: false)
        XCTAssertFalse(IgnoreRules.hasNoIndexAncestor(relativePath: "a/b/c/d/e4", root: root, cache: cache))
        XCTAssertEqual(cache.probeCount, 8)

        // Blocked subtree short-circuits on the cached .noindex ancestor without probing descendants.
        XCTAssertTrue(IgnoreRules.hasNoIndexAncestor(relativePath: "blocked/sub/leaf", root: root, cache: cache))
        let probesAfterBlocked = cache.probeCount
        XCTAssertEqual(probesAfterBlocked, 9) // Only probed "blocked" (root was already cached).
        XCTAssertTrue(IgnoreRules.hasNoIndexAncestor(relativePath: "blocked/sub/leaf", root: root, cache: cache))
        XCTAssertEqual(cache.probeCount, probesAfterBlocked)
    }
}
