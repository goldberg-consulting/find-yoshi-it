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

    func test_computationalAndNodeInstallableDirectoriesAndArtifacts_areIgnoredWithoutFalsePositives() {
        let ignoredPaths = [
            // Node / JS / TS / Bun / Deno installables & build caches
            "repo/node_modules/lodash/index.js",
            "Users/eli/.npm/_cacache/content-v2/sha512/abc",
            "Users/eli/.pnpm-store/v3/files/pkg.js",
            "Users/eli/.yarn/cache/react.zip",
            "Users/eli/.nvm/versions/node/v22.0.0/bin/node",
            "Users/eli/.bun/install/cache/pkg.js",
            "Users/eli/.deno/deps/https/mod.ts",
            "web/bower_components/jquery/jquery.js",
            "web/.next/static/chunks/main.js",
            "web/.vite/deps/chunk.js",
            "web/dist/_npm/@observablehq/plot.js",
            "docs/.observablehq/cache/data.json",
            "repo/bun.lock",
            "repo/bun.lockb",
            "repo/.pnp.cjs",
            "repo/dist/app.bundle.js",
            "repo/dist/123.chunk.js",
            "repo/dist/index.min.mjs",
            "repo/dist/index.d.ts.map",
            "repo/tsconfig.tsbuildinfo",

            // Python / Conda / Jupyter / Data Science installables
            "proj/.venv/lib/python3.12/site-packages/numpy/__init__.py",
            "proj/.venv-docx/lib/python3.14/site-packages/docx/api.py",
            "proj/venv-3.12/bin/python",
            "proj/venv_ml/lib/python3.11/site-packages/torch.py",
            "custom_env/lib/python3.12/site-packages/pandas/core.py",
            "proj/__pycache__/model.cpython-312.pyc",
            "proj/model.pyc",
            "dist/pkg-1.0.0-py3-none-any.whl",
            "proj/pkg.egg-info/PKG-INFO",
            "proj/pkg-1.0.dist-info/METADATA",
            "proj/.ruff_cache/0.8.0/abc",
            "proj/.ipynb_checkpoints/analysis-checkpoint.ipynb",
            "Users/eli/miniconda3/envs/ds/lib/python3.12/os.py",
            "Users/eli/.pyenv/versions/3.12.1/lib/site.py",
            "Users/eli/.uv/cache/wheels/pkg.whl",
            "proj/uv.lock",

            // R / Julia / Rust / Go / JVM / .NET / Homebrew / macOS caches
            "rproj/renv/library/R-4.4/aarch64/dplyr/R/dplyr",
            "rproj/.Rproj.user/shared/notebooks/note.nb.html",
            "rproj/renv.lock",
            "Users/eli/.julia/packages/DataFrames/src/DataFrames.jl",
            "Users/eli/.cargo/registry/src/crate/lib.rs",
            "Users/eli/.rustup/toolchains/stable/lib/core.rs",
            "go/pkg/mod/github.com/foo/bar@v1.0.0/bar.go",
            "Users/eli/.m2/repository/org/apache/pom.xml",
            "Users/eli/.nuget/packages/newtonsoft.json/lib.dll",
            "opt/homebrew/Cellar/go/1.26.2/libexec/src/fmt/print.go",
            "opt/homebrew/Caskroom/cursor/1.0/info.txt",
            "Users/eli/Library/Caches/pip/http/entry",
            "Users/eli/Library/Developer/Xcode/DerivedData/App/Build/main.o",
            "ios/Pods/Alamofire/Source/Session.swift",
            "ios/App.app.dSYM/Contents/Info.plist"
        ]
        for path in ignoredPaths {
            XCTAssertTrue(
                IgnoreRules.shouldIgnore(relativePath: path) || IgnoreRules.shouldIgnoreDirectoryPath(path),
                "Expected '\(path)' to match IgnoreRules hygiene"
            )
            XCTAssertTrue(
                SearchPresentation.isExcluded(path, patterns: SourceRecord.defaultExclusions),
                "Expected '\(path)' to be excluded by SourceRecord.defaultExclusions"
            )
        }

        // User source files and ordinary personal folders must remain searchable.
        let allowedPaths = [
            "observable-dataframe/src/index.js",
            "measured.one.business/src/roiInterpretation.js",
            "components-g/components/cohort/companion-funnels.js",
            "analysis/model.py",
            "analysis/notebook.ipynb",
            "rproj/analysis.R",
            "rproj/renv-notes.md",
            "Documents/venv-setup-guide.md",
            "Documents/venv_migration.py",
            "Documents/pods/podcast-notes.md",
            "Documents/cellar/wine-inventory.md",
            "Documents/Target/Q4-budget.xlsx"
        ]
        for path in allowedPaths {
            XCTAssertFalse(IgnoreRules.shouldIgnore(relativePath: path), "Did not expect '\(path)' to be unconditionally ignored")
            XCTAssertFalse(IgnoreRules.shouldIgnoreDirectoryPath(path), "Did not expect '\(path)' to match ignored installable directories")
            XCTAssertFalse(
                SearchPresentation.isExcluded(path, patterns: SourceRecord.defaultExclusions),
                "Did not expect '\(path)' to be excluded by SourceRecord.defaultExclusions"
            )
        }
    }

    func test_searchEngineScan_skipsInstallablesWithDefaultsAndMarkerEnvironmentsAlways() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("InstallableScan-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = workspace.appendingPathComponent("workspace", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        func write(_ rel: String, _ content: String) throws {
            let url = sourceDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }

        // Real user source and docs that MUST be indexed.
        try write("src/roiInterpretation.js", "export function roiSignal() { return 'userjskeep'; }")
        try write("src/forecast.py", "def run_forecast(): return 'userpykeep'")
        try write("docs/venv-setup-guide.md", "How to configure python virtualenvs: userdockeep.")

        // Named installable directories that MUST be skipped under default exclusions.
        try write("node_modules/pkg/index.js", "nodemodulessecret")
        try write(".npm/cache/entry.json", "npmcachesecret")
        try write(".venv-docx/lib/python3.14/site-packages/docx.py", "venvdocxsecret")
        try write("opt/homebrew/Cellar/tool/README.md", "homebrewsecret")
        try write("rproj/renv/library/pkg/index.R", "renvlibsecret")
        try write("Users/eli/Library/Caches/tool/data.txt", "libcachesecret")

        // Custom-named virtualenvs and caches detected via markers with zero extra syscalls.
        try write("staging_env/pyvenv.cfg", "home = /usr/bin\n")
        try write("staging_env/lib/custom_pkg.py", "pyvenvmarkersecret")
        try write("ds_conda_env/conda-meta/history", "==> 2026-01-01 <==\n")
        try write("ds_conda_env/lib/conda_pkg.py", "condamarkersecret")
        try write("custom_tool_cache/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try write("custom_tool_cache/entry.txt", "cachedirtagsecret")

        // Compiled/lockfile/bundle artifacts.
        try write("uv.lock", "uvlocksecret")
        try write("bun.lock", "bunlocksecret")
        try write("src/module.pyc", "pycsecret")
        try write("dist/app.bundle.js", "bundlejssecret")

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceDir)
        try await engine.scan(sourceID: source.id)

        let stats = try await engine.statistics()
        XCTAssertEqual(stats.files, 3)

        for secret in [
            "nodemodulessecret", "npmcachesecret", "venvdocxsecret", "homebrewsecret",
            "renvlibsecret", "libcachesecret", "pyvenvmarkersecret", "condamarkersecret",
            "cachedirtagsecret", "uvlocksecret", "bunlocksecret", "pycsecret", "bundlejssecret"
        ] {
            let hits = try await engine.search(SearchRequest(query: secret, mode: .exact))
            XCTAssertTrue(hits.isEmpty, "Expected ignored installable token '\(secret)' to return no hits")
        }

        for expected in ["userjskeep", "userpykeep", "userdockeep"] {
            let hits = try await engine.search(SearchRequest(query: expected, mode: .exact))
            XCTAssertEqual(hits.count, 1, "Expected user source token '\(expected)' to remain searchable")
        }

        // Even when a source clears per-source exclusions, marker-detected environments
        // (pyvenv.cfg, conda-meta, CACHEDIR.TAG) and compiled/lockfile/bundle artifacts stay ignored.
        var emptyExclusionsSource = source
        emptyExclusionsSource.exclusions = []
        try await engine.updateSource(emptyExclusionsSource)
        try await engine.scan(sourceID: source.id)

        for unconditionalSecret in [
            "pyvenvmarkersecret", "condamarkersecret", "cachedirtagsecret",
            "uvlocksecret", "bunlocksecret", "pycsecret", "bundlejssecret"
        ] {
            let hits = try await engine.search(SearchRequest(query: unconditionalSecret, mode: .exact))
            XCTAssertTrue(hits.isEmpty, "Expected unconditionally ignored token '\(unconditionalSecret)' to return no hits")
        }
    }

    func test_resumedFrontierAndPurgeIgnoredEntries_removeInstallableNoise() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("InstallablePurge-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = workspace.appendingPathComponent("root", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: sourceDir.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceDir.appendingPathComponent("opt/homebrew/Cellar/tool"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        try Data("Keep me searchable".utf8).write(to: sourceDir.appendingPathComponent("keep.md"))
        try Data("NodeFrontierSecret".utf8).write(to: sourceDir.appendingPathComponent("node_modules/pkg/index.js"))
        try Data("BrewFrontierSecret".utf8).write(to: sourceDir.appendingPathComponent("opt/homebrew/Cellar/tool/info.txt"))

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceDir)

        // Seed stale persisted frontier entries AND pre-existing indexed noise rows (simulating upgrade).
        let db = try Database(url: indexURL)
        try db.transaction {
            try db.execute("UPDATE sources SET scan_generation='resumed-gen',scan_scopes=NULL,scan_incomplete=0 WHERE id=?", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'',0)", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'node_modules/pkg',0)", [.text(source.id)])
            try db.execute("INSERT INTO scan_directories(source_id,relative_path,done) VALUES(?,'opt/homebrew/Cellar/tool',0)", [.text(source.id)])
            try db.execute("INSERT INTO folders(source_id,relative_path,name,generation) VALUES(?,'node_modules/pkg','pkg','old')", [.text(source.id)])
            try db.execute("INSERT INTO files(source_id,relative_path,name,ext,size,mtime,ctime,status,generation,is_document) VALUES(?,'node_modules/pkg/index.js','index.js','js',18,1,1,'indexed','old',0)", [.text(source.id)])
            try db.execute("INSERT INTO files(source_id,relative_path,name,ext,size,mtime,ctime,status,generation,is_document) VALUES(?,'keep.md','keep.md','md',18,1,1,'indexed','old',1)", [.text(source.id)])
        }

        // Explicit purge removes pre-existing ignored rows without touching valid files.
        let purged = try await engine.purgeIgnoredEntries(sourceID: source.id)
        XCTAssertEqual(purged, 1)
        let statsAfterPurge = try await engine.statistics()
        XCTAssertEqual(statsAfterPurge.files, 1)

        // Resumed scan prunes stale installable directories from scan_directories and indexes only keep.md.
        try await engine.scan(sourceID: source.id)
        let statsAfterScan = try await engine.statistics()
        XCTAssertEqual(statsAfterScan.files, 1)
        let leakedNode = try await engine.search(SearchRequest(query: "NodeFrontierSecret", mode: .exact))
        let leakedBrew = try await engine.search(SearchRequest(query: "BrewFrontierSecret", mode: .exact))
        XCTAssertTrue(leakedNode.isEmpty)
        XCTAssertTrue(leakedBrew.isEmpty)
        let kept = try await engine.search(SearchRequest(query: "Keep me searchable", mode: .exact))
        XCTAssertEqual(kept.map(\.filename), ["keep.md"])
    }

    func test_databaseMigration_upgradesV1DefaultExclusionsWhilePreservingCustomExclusions() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ExclusionMig-\(UUID().uuidString)", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let v1Defaults = [
            ".git", ".hg", ".svn",
            "node_modules", ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache",
            "target", ".build", ".swiftpm", "DerivedData",
            ".next", ".nuxt", ".turbo", ".parcel-cache",
            "Pods", ".gradle", ".cargo", ".terraform", ".cache",
            ".DS_Store"
        ]
        let customExclusions = [".git", "my-custom-archive"]

        do {
            let db = try Database(url: indexURL)
            let v1JSON = String(decoding: try JSONEncoder().encode(v1Defaults), as: UTF8.self)
            let customJSON = String(decoding: try JSONEncoder().encode(customExclusions), as: UTF8.self)
            try db.transaction {
                try db.execute("DELETE FROM settings WHERE key='default-pruned-dirs-v2'")
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('src-default','Default','/tmp/a','local','online',?,'src-default')", [.text(v1JSON)])
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('src-custom','Custom','/tmp/b','local','online',?,'src-custom')", [.text(customJSON)])
            }
        }

        // Re-opening Database triggers default-pruned-dirs-v2 migration.
        let reopened = try Database(url: indexURL)
        let defaultRow = try reopened.rows("SELECT exclusions FROM sources WHERE id='src-default'").first!
        let customRow = try reopened.rows("SELECT exclusions FROM sources WHERE id='src-custom'").first!
        let migratedDefault = try JSONDecoder().decode([String].self, from: Data(defaultRow.string("exclusions").utf8))
        let preservedCustom = try JSONDecoder().decode([String].self, from: Data(customRow.string("exclusions").utf8))

        XCTAssertEqual(migratedDefault, SourceRecord.defaultExclusions)
        XCTAssertEqual(preservedCustom, customExclusions)
    }

    func test_exclusionPresets_toggleOnAndOffCleanlyAndMatchOutlookSystemAndLibraryPaths() {
        var exclusions = SourceRecord.defaultExclusions
        for preset in ExclusionPreset.allCases {
            XCTAssertTrue(preset.isEnabled(in: exclusions), "Expected preset '\(preset.rawValue)' to be enabled by default")
        }

        // Outlook dumps, calendar invites, email archives, macOS system subtrees, and ~/Library internals are excluded by default.
        let defaultExcluded = [
            "Desktop/dump/com.microsoft.__Messages/Inbox/com.microsoft.__Attachments/abc@google.com.ics",
            "Desktop/dump/com.microsoft.__Messages/Inbox/message_001.xml",
            "Desktop/dump/com.microsoft.__Messages/Inbox/com.microsoft.__Attachments/foo@google.com_0000",
            "Mail/archive.pst",
            "Mail/export.eml",
            "Mail/export.MBOX",
            "Mail/contact.vcf",
            "Mail/invite.ICS",
            "System/Library/CoreServices/Finder.app/Contents/Info.plist",
            "System/Volumes/Data/something.txt",
            "usr/share/man/man1/ls.1",
            "private/var/db/diagnostics/Persist/0001.tracev3",
            "private/var/db/mediaanalysis/report.madanalytics",
            "Library/Audio/Plug-Ins/Components/synth.txt",
            "Users/eli/Library/TinyTeX/texmf-dist/tex/latex/base/article.cls",
            "Users/eli/Library/Application Support/SomeApp/state.json",
            "Users/eli/Library/Logs/app.log",
            "Users/eli/Library/Preferences/com.apple.finder.plist"
        ]
        for path in defaultExcluded {
            XCTAssertTrue(
                SearchPresentation.isExcluded(path, patterns: exclusions),
                "Expected '\(path)' to be excluded by default presets"
            )
        }

        // iCloud Drive (Mobile Documents), personal System/Library folders, and Cursor/Codex transcripts stay indexed.
        let mustRemainIndexed = [
            "Users/eli/Library/Mobile Documents/com~apple~CloudDocs/Notes/plan.md",
            "Documents/System/architecture.md",
            "Documents/Library/reading-list.pdf",
            "Users/eli/.cursor/agents/swift-developer.md",
            "Users/eli/.cursor/rules/style.mdc",
            "Users/eli/.codex/sessions/2026/10/01/rollout-transcript.jsonl"
        ]
        for path in mustRemainIndexed {
            XCTAssertFalse(
                SearchPresentation.isExcluded(path, patterns: exclusions),
                "Did not expect '\(path)' to be excluded by default presets"
            )
        }

        // Turning off Email & Calendar re-enables email/calendar files without affecting other presets or custom patterns.
        exclusions.append("my-custom-folder")
        ExclusionPreset.emailAndCalendar.setEnabled(false, in: &exclusions)
        XCTAssertFalse(ExclusionPreset.emailAndCalendar.isEnabled(in: exclusions))
        XCTAssertTrue(ExclusionPreset.computationalInstallables.isEnabled(in: exclusions))
        XCTAssertTrue(ExclusionPreset.macOSSystem.isEnabled(in: exclusions))
        XCTAssertTrue(ExclusionPreset.userLibraryAndTeX.isEnabled(in: exclusions))
        XCTAssertTrue(exclusions.contains("my-custom-folder"))
        XCTAssertFalse(SearchPresentation.isExcluded("Mail/export.eml", patterns: exclusions))
        XCTAssertFalse(SearchPresentation.isExcluded("Mail/invite.ics", patterns: exclusions))
        XCTAssertTrue(SearchPresentation.isExcluded("Users/eli/Library/TinyTeX/pkg.sty", patterns: exclusions))

        // Turning Email & Calendar back on restores it cleanly.
        ExclusionPreset.emailAndCalendar.setEnabled(true, in: &exclusions)
        XCTAssertTrue(ExclusionPreset.emailAndCalendar.isEnabled(in: exclusions))
        XCTAssertTrue(SearchPresentation.isExcluded("Mail/export.eml", patterns: exclusions))
        XCTAssertTrue(SearchPresentation.isExcluded("Mail/invite.ics", patterns: exclusions))
    }

    func test_databaseMigrationV3_upgradesV2DefaultExclusionsWhilePreservingCustomExclusions() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ExclusionMigV3-\(UUID().uuidString)", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let v2Defaults = [".git", ".hg", ".svn", "target", ".build"] + IgnoreRules.defaultInstallableDirectoryExclusions + [".DS_Store"]
        let customExclusions = [".git", "my-only-rule"]

        do {
            let db = try Database(url: indexURL)
            let v2JSON = String(decoding: try JSONEncoder().encode(v2Defaults), as: UTF8.self)
            let customJSON = String(decoding: try JSONEncoder().encode(customExclusions), as: UTF8.self)
            try db.transaction {
                try db.execute("DELETE FROM settings WHERE key='default-pruned-dirs-v3'")
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('src-v2','V2','/tmp/a','local','online',?,'src-v2')", [.text(v2JSON)])
                try db.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity) VALUES('src-custom','Custom','/tmp/b','local','online',?,'src-custom')", [.text(customJSON)])
            }
        }

        let reopened = try Database(url: indexURL)
        let v2Row = try reopened.rows("SELECT exclusions FROM sources WHERE id='src-v2'").first!
        let customRow = try reopened.rows("SELECT exclusions FROM sources WHERE id='src-custom'").first!
        let migratedV2 = try JSONDecoder().decode([String].self, from: Data(v2Row.string("exclusions").utf8))
        let preservedCustom = try JSONDecoder().decode([String].self, from: Data(customRow.string("exclusions").utf8))

        XCTAssertEqual(migratedV2, SourceRecord.defaultExclusions)
        XCTAssertEqual(preservedCustom, customExclusions)
    }

    func test_recentlyIndexed_excludesUnsupportedFilesAndCorruptFutureTimestamps() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("RecentFix-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = workspace.appendingPathComponent("docs", isDirectory: true)
        let indexURL = workspace.appendingPathComponent("index/catalog.sqlite")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let normalURL = sourceDir.appendingPathComponent("normal.md")
        let futureDocURL = sourceDir.appendingPathComponent("future-corrupt.md")
        let unsupportedURL = sourceDir.appendingPathComponent("stale-stub.bin")
        try Data("Normal recent note".utf8).write(to: normalURL)
        try Data("Corrupt future dated note".utf8).write(to: futureDocURL)
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: unsupportedURL)

        // Pin future-corrupt.md to 2047-12-31 like corrupt Outlook .ics exports.
        let futureDate = Date(timeIntervalSince1970: 2_461_363_200)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: futureDocURL.path)

        let engine = try SearchEngine(databaseURL: indexURL)
        let source = try await engine.addSource(url: sourceDir)
        try await engine.scan(sourceID: source.id)

        let recent = try await engine.search(SearchRequest(query: ""))
        XCTAssertEqual(recent.map(\.filename), ["normal.md"])

        // Future-dated normal text files remain searchable when explicitly queried.
        let explicit = try await engine.search(SearchRequest(query: "Corrupt future dated note", mode: .exact))
        XCTAssertEqual(explicit.map(\.filename), ["future-corrupt.md"])
    }
}
