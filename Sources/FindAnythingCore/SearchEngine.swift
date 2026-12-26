import Foundation
import Darwin

public actor SearchEngine {
    let database: Database
    public nonisolated let hotIndex: HotMetadataIndex
    let usesSharedHotIndex: Bool
    let encoder: SemanticEncoder
    let embeddingWorkers: EmbeddingWorkers
    let vectorIndex: VectorANNIndex
    var retrievalEmbedding: RetrievalEmbedding? { encoder.bgeModel }
    func vectorSidecarURLs() -> (index: URL, meta: URL) { (vectorIndex.indexURL, vectorIndex.metaURL) }
    var activeScans = Set<String>()
    var pendingScanScopes: [String: [String]] = [:]
    var priorityScanScopes: [String: [String]] = [:]
    var scanExclusions: [String: [String]] = [:]
    let databaseURL: URL
    let onAccessRevoked: (@Sendable (Int64) -> Void)?
    var revokedFiles: [Int64: Date] = [:]

    public init(databaseURL: URL, readOnly: Bool = false, hotIndex: HotMetadataIndex? = nil, onAccessRevoked: (@Sendable (Int64) -> Void)? = nil) throws {
        try self.init(databaseURL: databaseURL, readOnly: readOnly, hotIndex: hotIndex, encoder: SemanticEncoder(), embeddingWorkers: .shared, onAccessRevoked: onAccessRevoked)
    }

    init(
        databaseURL: URL,
        readOnly: Bool = false,
        hotIndex: HotMetadataIndex? = nil,
        encoder: SemanticEncoder,
        embeddingWorkers: EmbeddingWorkers = .shared,
        onAccessRevoked: (@Sendable (Int64) -> Void)? = nil
    ) throws {
        self.onAccessRevoked = onAccessRevoked
        self.databaseURL = databaseURL
        self.encoder = encoder
        self.embeddingWorkers = embeddingWorkers
        self.database = try Database(url:databaseURL, readOnly: readOnly)
        self.vectorIndex = VectorANNIndex(
            databaseURL: databaseURL,
            modelID: encoder.modelID,
            dimension: encoder.dimension,
            readOnly: readOnly
        )
        if let hotIndex {
            self.hotIndex = hotIndex
            self.usesSharedHotIndex = true
            if !hotIndex.isLoaded {
                try hotIndex.load(from: self.database)
            }
        } else {
            let local = HotMetadataIndex()
            try local.load(from: self.database)
            self.hotIndex = local
            self.usesSharedHotIndex = false
        }
    }

    func syncHotIndexIfNeeded() throws {
        guard !usesSharedHotIndex else { return }
        let version = try database.dataVersion()
        if !hotIndex.isLoaded || version != hotIndex.lastDataVersion {
            try hotIndex.load(from: database)
        }
    }

    func hotSourceEntry(from row: SQLRow) -> HotSourceEntry {
        HotSourceEntry(
            id: row.string("id"),
            name: row.string("name"),
            path: row.string("path"),
            kind: SourceKind(rawValue: row.string("kind")) ?? .local,
            availability: SourceAvailability(rawValue: row.string("availability")) ?? .offline,
            paused: row.int("paused") != 0,
            allowsOfflineContent: row.int("offline_content") != 0
        )
    }

    func syncHotSource(_ sourceID: String) throws {
        guard let row = try database.rows("SELECT id,name,path,kind,availability,paused,offline_content FROM sources WHERE id=?", [.text(sourceID)]).first else {
            hotIndex.removeSource(sourceID, dataVersion: try? database.dataVersion())
            return
        }
        hotIndex.upsertSource(hotSourceEntry(from: row), dataVersion: try? database.dataVersion())
    }

    public func invalidateAccess(fileID: Int64) throws {
        try revokeFile(fileID)
    }

    public func sourceIsPaused(_ id: String) throws -> Bool {
        try rawSource(id).int("paused") != 0
    }

    public func sourceIsOnline(_ id: String) throws -> Bool {
        try rawSource(id).string("availability") == "online"
    }

    public func sources(includeCounts: Bool = true) throws -> [SourceRecord] {
        if includeCounts && database.hasStatsCounters {
            return try database.rows("""
                SELECT s.*,
                    COALESCE(st.total,0) AS files,
                    COALESCE(st.indexed,0) AS indexed,
                    COALESCE(st.pending,0) AS pending,
                    COALESCE(st.failed,0) AS failed,
                    COALESCE(st.unsupported,0) AS unsupported
                FROM sources s
                LEFT JOIN source_stats st ON st.source_id=s.id
                ORDER BY s.name COLLATE NOCASE
                """).map { row in
                SourceRecord(
                    id: row.string("id"),
                    name: row.string("name"),
                    path: row.string("path"),
                    kind: SourceKind(rawValue: row.string("kind")) ?? .local,
                    role: SourceRole(rawValue: row.optionalString("role") ?? "primary") ?? .primary,
                    availability: SourceAvailability(rawValue: row.string("availability")) ?? .offline,
                    lastScan: row.date("last_scan"),
                    lastError: row.optionalString("last_error"),
                    exclusions: decodeExclusions(row.string("exclusions")),
                    allowsOfflineContent: row.int("offline_content") != 0,
                    ocrEnabled: row.int("ocr") != 0,
                    fileCount: Int(row.int("files")),
                    indexedCount: Int(row.int("indexed")),
                    pendingCount: Int(row.int("pending")),
                    failedCount: Int(row.int("failed")),
                    unsupportedCount: Int(row.int("unsupported"))
                )
            }
        }
        let counts: [SQLRow] = includeCounts ? try database.rows("""
            SELECT source_id, COUNT(*) AS files,
                SUM(CASE WHEN status IN ('indexed','partial','needsOCR') THEN 1 ELSE 0 END) AS indexed,
                SUM(CASE WHEN status IN ('queued','needsOCR') THEN 1 ELSE 0 END) AS pending,
                SUM(CASE WHEN status IN ('failed','locked','denied','partial') THEN 1 ELSE 0 END) AS failed,
                SUM(CASE WHEN status='unsupported' THEN 1 ELSE 0 END) AS unsupported FROM files GROUP BY source_id
            """) : []
        let byID = Dictionary(uniqueKeysWithValues:counts.map { ($0.string("source_id"),$0) })
        return try database.rows("SELECT * FROM sources ORDER BY name COLLATE NOCASE").map { row in
            let counts = byID[row.string("id")]
            return SourceRecord(id:row.string("id"),name:row.string("name"),path:row.string("path"),kind:SourceKind(rawValue:row.string("kind")) ?? .local,role:SourceRole(rawValue:row.optionalString("role") ?? "primary") ?? .primary,availability:SourceAvailability(rawValue:row.string("availability")) ?? .offline,lastScan:row.date("last_scan"),lastError:row.optionalString("last_error"),exclusions:decodeExclusions(row.string("exclusions")),allowsOfflineContent:row.int("offline_content") != 0,ocrEnabled:row.int("ocr") != 0,fileCount:Int(counts?.int("files") ?? 0),indexedCount:Int(counts?.int("indexed") ?? 0),pendingCount:Int(counts?.int("pending") ?? 0),failedCount:Int(counts?.int("failed") ?? 0),unsupportedCount:Int(counts?.int("unsupported") ?? 0))
        }
    }

    /// Register an explicitly selected location, with bounded filesystem probing and cancellation.
    public func addSource(url: URL, expectedNetworkShare: MountedNetworkShare? = nil) async throws -> SourceRecord {
        try await addSource(url: url, expectedNetworkShare: expectedNetworkShare, registration: .shared)
    }

    func addSource(url: URL, expectedNetworkShare: MountedNetworkShare? = nil, registration: SourceRegistration) async throws -> SourceRecord {
        try Task.checkCancellation()
        if let expectedNetworkShare {
            guard url.path == expectedNetworkShare.path,
                  MountedNetworkShare.mounted().contains(expectedNetworkShare) else {
                throw DatabaseError(message: "This share disconnected or changed. Connect it again before adding it.")
            }
        }
        let inspected = try await registration.inspect(url)
        try Task.checkCancellation()
        let root = inspected.root
        let identity = inspected.identity
        if let expectedNetworkShare {
            guard identity.kind == .network, root.path == expectedNetworkShare.path,
                  MountedNetworkShare.mounted().contains(expectedNetworkShare) else {
                throw DatabaseError(message: "This share disconnected or changed. Connect it again before adding it.")
            }
        }
        // Adding a remounted share reuses its catalog and independent permission scope.
        if let existing = try database.rows("SELECT id FROM sources WHERE identity=?",[.text(identity.identity)]).first {
            let existingID = existing.string("id")
            try database.execute("UPDATE sources SET path=?,bookmark=?,availability='online',last_error=NULL WHERE id=?",[.text(root.path),bookmark(root),.text(existingID)])
            try syncHotSource(existingID)
            return try source(existingID)
        }
        let value = SourceRecord(name:root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent,path:root.path,kind:identity.kind)
        try database.execute("INSERT INTO sources(id,name,path,kind,availability,exclusions,identity,bookmark) VALUES(?,?,?,?,?,?,?,?)",[.text(value.id),.text(value.name),.text(value.path),.text(value.kind.rawValue),.text(value.availability.rawValue),.text(encodeExclusions(value.exclusions)),.text(identity.identity),bookmark(root)])
        try syncHotSource(value.id)
        return value
    }

    public func updateSource(_ source: SourceRecord) throws {
        let previous = try self.source(source.id)
        try database.execute("UPDATE sources SET name=?,role=?,exclusions=?,offline_content=?,ocr=? WHERE id=?",[.text(source.name),.text(source.role.rawValue),.text(encodeExclusions(source.exclusions)),.integer(source.allowsOfflineContent ? 1:0),.integer(source.ocrEnabled ? 1:0),.text(source.id)])
        if scanExclusions[source.id] != nil {
            scanExclusions[source.id] = source.exclusions
        }
        if previous.exclusions != source.exclusions {
            _ = try purgeExcludedEntries(forSourceID: source.id, exclusions: source.exclusions, finalize: true)
        } else {
            try syncHotSource(source.id)
        }
    }

    /// Removes already-indexed files and folders matching built-in `IgnoreRules` or per-source exclusions.
    /// Returns the total number of removed file rows.
    @discardableResult
    public func purgeIgnoredEntries(sourceID: String? = nil) throws -> Int {
        let targets: [SourceRecord]
        if let sourceID {
            targets = [try source(sourceID)]
        } else {
            targets = try sources()
        }
        var removedFiles = 0
        var touchedSources: [String] = []
        for target in targets {
            let removed = try purgeExcludedEntries(forSourceID: target.id, exclusions: target.exclusions, finalize: false)
            if removed.files > 0 || removed.folders > 0 {
                removedFiles += removed.files
                touchedSources.append(target.id)
            }
        }
        if !touchedSources.isEmpty {
            try cleanOrphans()
            vectorIndex.purge()
            hotIndex.releaseIdleConnections()
            try database.purgeDeletedText()
            for id in touchedSources {
                try hotIndex.reloadSource(id, from: database)
            }
        }
        return removedFiles
    }

    private func purgeExcludedEntries(forSourceID sourceID: String, exclusions: [String], finalize: Bool) throws -> (files: Int, folders: Int) {
        let matcher = ExclusionMatcher(patterns: exclusions)
        var removedFolders = 0
        let folderRows = try database.rows("SELECT relative_path FROM folders WHERE source_id=?", [.text(sourceID)])
        let excludedFolders = folderRows.map { $0.string("relative_path") }.filter { matcher.matchesRelativePath($0) }
        for start in stride(from: 0, to: excludedFolders.count, by: 1_000) {
            let slice = excludedFolders[start..<min(start + 1_000, excludedFolders.count)]
            try database.transaction {
                for path in slice {
                    try database.execute("DELETE FROM folders WHERE source_id=? AND relative_path=?", [.text(sourceID), .text(path)])
                }
            }
            removedFolders += slice.count
        }
        var removedFiles = 0
        var cursor: Int64 = 0
        while true {
            let batch = try database.rows("SELECT id,relative_path FROM files WHERE source_id=? AND id>? ORDER BY id LIMIT 2000", [.text(sourceID), .integer(cursor)])
            guard !batch.isEmpty else { break }
            let excludedIDs = batch.compactMap { file -> Int64? in
                matcher.matchesRelativePath(file.string("relative_path")) ? file.int("id") : nil
            }
            if !excludedIDs.isEmpty {
                try database.transaction {
                    for id in excludedIDs {
                        try database.execute("DELETE FROM files WHERE id=?", [.integer(id)])
                    }
                }
                removedFiles += excludedIDs.count
            }
            cursor = batch.last!.int("id")
        }
        if finalize {
            try cleanOrphans()
            vectorIndex.purge()
            hotIndex.releaseIdleConnections()
            try database.purgeDeletedText()
            try hotIndex.reloadSource(sourceID, from: database)
        }
        return (removedFiles, removedFolders)
    }

    public func removeSource(id: String) throws {
        try database.transaction {
            try database.execute("DELETE FROM sources WHERE id=?",[.text(id)])
            try cleanOrphans()
        }
        vectorIndex.purge()
        hotIndex.releaseIdleConnections()
        try database.purgeDeletedText()
        hotIndex.removeSource(id, dataVersion: try? database.dataVersion())
    }

    public func setSourcePaused(id: String, paused: Bool) throws {
        try database.execute("UPDATE sources SET paused=? WHERE id=?",[.integer(paused ? 1:0),.text(id)])
        _ = try probe(try rawSource(id))
        try syncHotSource(id)
    }

    /// Saved identities survive disconnects and restarts; paused scopes never reconnect.
    public func networkReconnectURLs() throws -> [URL] {
        let rows = try database.rows("SELECT identity FROM sources WHERE kind='network' AND paused=0")
        return Array(Set(rows.compactMap { row -> URL? in
            guard LocalFiles.networkRemounts(identity: row.string("identity")).isEmpty else { return nil }
            return RememberedNetworkShare.reconnectURL(identity: row.string("identity"))
        })).sorted { $0.absoluteString < $1.absoluteString }
    }

    public func refreshAvailability() async throws {
        let registration = SourceRegistration(timeout: .seconds(3)) { url in
            let identity = try FolderIdentity.read(url)
            guard access(url.path, R_OK | X_OK) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return RegisteredSource(root: url, identity: identity)
        }
        for row in try database.rows("SELECT * FROM sources") where !activeScans.contains(row.string("id")) {
            guard row.string("kind") == "network" else { _ = try probe(row); continue }
            let id = row.string("id")
            let candidates = LocalFiles.networkRemounts(identity: row.string("identity"))
            var available: URL?
            var denied = false
            for url in candidates {
                do {
                    let inspected = try await registration.inspect(url)
                    if inspected.identity.identity == row.string("identity") { available = url; break }
                } catch is CancellationError { throw CancellationError() }
                catch { denied = denied || LocalFiles.permissionError(error) }
            }
            // The actor was released during the bounded filesystem probe.
            guard !activeScans.contains(id),
                  let current = try database.rows("SELECT * FROM sources WHERE id=?", [.text(id)]).first,
                  current.string("identity") == row.string("identity") else { continue }
            if let available {
                try database.execute("UPDATE sources SET path=?,availability=?,last_error=NULL WHERE id=?", [.text(available.path), .text(current.int("paused") == 1 ? "paused" : "online"), .text(id)])
                try syncHotSource(id)
            } else {
                if denied { try revokeSource(id) }
                try database.execute("UPDATE sources SET availability=? WHERE id=?", [.text(current.int("paused") == 1 ? "paused" : "offline"), .text(id)])
                try syncHotSource(id)
            }
        }
    }

    public func statistics() throws -> IndexStatistics {
        let count: SQLRow
        if database.hasStatsCounters {
            count = try database.rows("""
                SELECT
                    COALESCE((SELECT SUM(total) FROM source_stats), 0) AS files,
                    COALESCE((SELECT count FROM table_stats WHERE name='passages'), 0) AS passages,
                    COALESCE((SELECT count FROM vector_model_stats WHERE model=?), 0) AS vectors
                """, [.text(encoder.modelID)]).first!
        } else {
            count = try database.rows("SELECT (SELECT COUNT(*) FROM files) AS files,(SELECT COUNT(*) FROM passages) AS passages,(SELECT COUNT(*) FROM vectors WHERE model=?) AS vectors", [.text(encoder.modelID)]).first!
        }
        var bytes: Int64 = 0
        for path in [databaseURL.path,databaseURL.path+"-wal",databaseURL.path+"-shm"] { bytes += ((try? FileManager.default.attributesOfItem(atPath:path)[.size]) as? NSNumber)?.int64Value ?? 0 }
        return IndexStatistics(files:Int(count.int("files")),passages:Int(count.int("passages")),vectors:Int(count.int("vectors")),databaseBytes:bytes,semanticAvailable:encoder.isAvailable,modelDescription:encoder.modelDescription)
    }

    func source(_ id: String) throws -> SourceRecord {
        let row = try rawSource(id)
        return SourceRecord(id:row.string("id"),name:row.string("name"),path:row.string("path"),kind:SourceKind(rawValue:row.string("kind")) ?? .local,role:SourceRole(rawValue:row.optionalString("role") ?? "primary") ?? .primary,availability:SourceAvailability(rawValue:row.string("availability")) ?? .offline,lastScan:row.date("last_scan"),lastError:row.optionalString("last_error"),exclusions:decodeExclusions(row.string("exclusions")),allowsOfflineContent:row.int("offline_content") != 0,ocrEnabled:row.int("ocr") != 0)
    }

    func rawSource(_ id: String) throws -> SQLRow {
        guard let value = try database.rows("SELECT * FROM sources WHERE id=?",[.text(id)]).first else { throw DatabaseError(message:"This source has been removed.") }
        return value
    }

    // This app is not sandboxed. Optional Foundation bookmarks can hang in FileProvider getxattr;
    // selected paths and verified filesystem identities are the authoritative source handles.
    func bookmark(_ url: URL) -> SQLValue { .null }
    func decodeExclusions(_ value: String) -> [String] { (try? JSONDecoder().decode([String].self,from:Data(value.utf8))) ?? [] }
    func encodeExclusions(_ value: [String]) -> String { String(data:(try? JSONEncoder().encode(value)) ?? Data("[]".utf8),encoding:.utf8) ?? "[]" }

    /// An existing mountpoint is insufficient: verify its volume/share identity before reconciling.
    func probe(_ row: SQLRow) throws -> URL? {
        var candidates = [URL(fileURLWithPath:row.string("path"),isDirectory:true)]
        if row.string("kind") == "network" {
            // Never touch a stale mountpoint or an unrelated local replacement.
            candidates = LocalFiles.networkRemounts(identity:row.string("identity"))
        }
        for url in candidates {
            do {
                let identity = try FolderIdentity.read(url)
                guard identity.identity == row.string("identity") else { continue }
                guard access(url.path,R_OK | X_OK) == 0 else {
                    if errno == EACCES || errno == EPERM { try revokeSource(row.string("id")) }
                    continue
                }
                try database.execute("UPDATE sources SET path=?,availability=?,last_error=NULL WHERE id=?",[.text(url.path),.text(row.int("paused") == 1 ? "paused":"online"),.text(row.string("id"))])
                try syncHotSource(row.string("id"))
                return url
            } catch {
                if LocalFiles.permissionError(error) { try revokeSource(row.string("id")) }
            }
        }
        try database.execute("UPDATE sources SET availability='offline' WHERE id=?",[.text(row.string("id"))])
        try syncHotSource(row.string("id"))
        return nil
    }

    func revokeSource(_ id: String) throws {
        try database.transaction {
            try database.execute("DELETE FROM folders WHERE source_id=?", [.text(id)])
            try database.execute("UPDATE files SET content_id=NULL,fingerprint=NULL,status='denied',detail='Access revoked; cached content removed.' WHERE source_id=?",[.text(id)])
            try database.execute("DELETE FROM jobs WHERE file_id IN (SELECT id FROM files WHERE source_id=?)",[.text(id)])
            try database.execute("UPDATE sources SET last_error='Access denied. Cached content has been removed.' WHERE id=?",[.text(id)])
            try cleanOrphans()
        }
        vectorIndex.purge()
        hotIndex.releaseIdleConnections()
        try database.purgeDeletedText()
        try hotIndex.reloadSource(id, from: database)
    }

    func cleanOrphans() throws { try database.execute("DELETE FROM contents WHERE NOT EXISTS(SELECT 1 FROM files WHERE files.content_id=contents.id)") }

    /// Performs a read-only duplicate analysis across cataloged sources, deduplicating overlapping
    /// source paths, respecting backup-role sources, lazily hashing unfingerprinted same-size
    /// candidates, and probing live macOS APFS clones, hard links, and cloud placeholders.
    public func inspectDuplicates(
        options: DuplicateScanOptions = DuplicateScanOptions(),
        onProgress: (@Sendable (DuplicateScanProgress) async -> Void)? = nil
    ) async throws -> DuplicateReport {
        await onProgress?(DuplicateScanProgress(phase: "Loading catalog candidates", completed: 0, total: 1))
        let allSources = try sources(includeCounts: false)

        let knownRows: [DuplicateCatalogRow] = try database.rows("""
            SELECT id, source_id, relative_path, name, ext, size, mtime, fingerprint
            FROM files
            WHERE size >= ?
              AND fingerprint IS NOT NULL AND fingerprint <> ''
              AND fingerprint IN (
                  SELECT fingerprint FROM files
                  WHERE size >= ? AND fingerprint IS NOT NULL AND fingerprint <> ''
                  GROUP BY fingerprint
                  HAVING COUNT(*) > 1
              )
            """, [.integer(options.minimumFileSize), .integer(options.minimumFileSize)]).map(Self.duplicateCatalogRow)

        let candidateRows: [DuplicateCatalogRow]
        if options.includeUnfingerprintedFiles {
            candidateRows = try database.rows("""
                WITH candidate_sizes AS (
                    SELECT size, COUNT(*) AS cnt,
                           SUM(CASE WHEN fingerprint IS NULL OR fingerprint = '' THEN 1 ELSE 0 END) AS missing_fp
                    FROM files
                    WHERE size >= ?
                    GROUP BY size
                    HAVING cnt > 1 AND missing_fp > 0
                    ORDER BY (cnt - 1) * size DESC
                    LIMIT ?
                )
                SELECT f.id, f.source_id, f.relative_path, f.name, f.ext, f.size, f.mtime, f.fingerprint
                FROM files f
                JOIN candidate_sizes cs ON cs.size = f.size
                ORDER BY f.size DESC
                """, [.integer(options.minimumFileSize), .integer(Int64(options.maxCandidateSizeBuckets))]).map(Self.duplicateCatalogRow)
        } else {
            candidateRows = []
        }

        // Run canonicalization, file hashing, and APFS/lstat probing off the actor so search stays responsive.
        let output = try await Task.detached(priority: .userInitiated) {
            try await DuplicateInspector.analyze(
                sources: allSources,
                knownFingerprintRows: knownRows,
                sizeCandidateRows: candidateRows,
                options: options,
                onProgress: onProgress
            )
        }.value

        if !output.newFingerprints.isEmpty {
            try? database.transaction {
                for item in output.newFingerprints {
                    try database.execute(
                        "UPDATE files SET fingerprint=? WHERE id=? AND size=? AND abs(mtime - ?) < 0.001 AND (fingerprint IS NULL OR fingerprint = '')",
                        [.text(item.fingerprint), .integer(item.fileID), .integer(item.size), .real(item.mtime)]
                    )
                }
            }
        }

        return output.report
    }

    /// Safely moves selected redundant duplicates to macOS Trash (never permanent deletion),
    /// removes trashed paths from Trove's index across all overlapping sources, and returns
    /// both the trash result (including an Undo batch) and an immediately refreshed `DuplicateReport`.
    public func trashDuplicates(
        selections: [DuplicateTrashSelection],
        in report: DuplicateReport
    ) async throws -> (result: DuplicateTrashResult, updatedReport: DuplicateReport) {
        try await trashDuplicates(selections: selections, in: report, fileSystem: .live)
    }

    func trashDuplicates(
        selections: [DuplicateTrashSelection],
        in report: DuplicateReport,
        fileSystem: DuplicateTrashFileSystem
    ) async throws -> (result: DuplicateTrashResult, updatedReport: DuplicateReport) {
        let groups = report.groups
        let result = try await Task.detached(priority: .userInitiated) {
            try await DuplicateTrashEngine.trashDuplicates(
                selections: selections,
                in: groups,
                fileSystem: fileSystem
            )
        }.value

        guard let batch = result.batch, !batch.items.isEmpty else {
            return (result, report)
        }

        let trashedPaths = Set(batch.items.map { $0.originalURL.standardizedFileURL.path })
        try removeIndexedPaths(trashedPaths)

        let updatedReport = await Task.detached(priority: .userInitiated) {
            DuplicateInspector.reportByRemovingTrashedPaths(trashedPaths, from: report)
        }.value

        return (result, updatedReport)
    }

    /// Restores files from a previous `DuplicateTrashBatch` (only where the original path is unoccupied)
    /// and immediately re-registers restored files in Trove's index across matching sources.
    public func undoDuplicateTrash(_ batch: DuplicateTrashBatch) async throws -> DuplicateUndoResult {
        try await undoDuplicateTrash(batch, fileSystem: .live)
    }

    func undoDuplicateTrash(
        _ batch: DuplicateTrashBatch,
        fileSystem: DuplicateTrashFileSystem
    ) async throws -> DuplicateUndoResult {
        let result = try await Task.detached(priority: .userInitiated) {
            try await DuplicateTrashEngine.undoTrashBatch(batch, fileSystem: fileSystem)
        }.value

        if !result.restored.isEmpty {
            try restoreIndexedRecords(result.restored)
        }

        return result
    }

    private func removeIndexedPaths(_ canonicalPaths: Set<String>) throws {
        guard !canonicalPaths.isEmpty else { return }
        let allSources = try sources(includeCounts: false)
        var touchedSourceIDs = Set<String>()
        var contentCountBefore: Int64 = 0
        var contentCountAfter: Int64 = 0

        try database.transaction {
            contentCountBefore = try database.rows("SELECT COUNT(*) AS cnt FROM contents").first?.int("cnt") ?? 0
            for path in canonicalPaths {
                for source in allSources {
                    guard let relative = Self.relativePath(of: path, inside: source.path) else { continue }
                    let matching = try database.rows(
                        "SELECT id FROM files WHERE source_id=? AND relative_path=?",
                        [.text(source.id), .text(relative)]
                    )
                    if !matching.isEmpty {
                        try database.execute(
                            "DELETE FROM files WHERE source_id=? AND relative_path=?",
                            [.text(source.id), .text(relative)]
                        )
                        touchedSourceIDs.insert(source.id)
                    }
                }
            }
            if !touchedSourceIDs.isEmpty {
                try cleanOrphans()
            }
            contentCountAfter = try database.rows("SELECT COUNT(*) AS cnt FROM contents").first?.int("cnt") ?? 0
        }

        if !touchedSourceIDs.isEmpty {
            if contentCountAfter < contentCountBefore {
                vectorIndex.purge()
                try database.purgeDeletedText()
            }
            hotIndex.releaseIdleConnections()
            for sourceID in touchedSourceIDs {
                try hotIndex.reloadSource(sourceID, from: database)
            }
        }
    }

    private func restoreIndexedRecords(_ records: [TrashedDuplicateRecord]) throws {
        guard !records.isEmpty else { return }
        let allSources = try sources(includeCounts: false)
        var touchedSourceIDs = Set<String>()
        let now = Date().timeIntervalSince1970

        try database.transaction {
            for record in records {
                guard let stamp = try? FileStamp.read(record.originalURL) else { continue }
                let canonicalPath = record.originalURL.standardizedFileURL.path
                let name = record.originalURL.lastPathComponent
                let ext = record.originalURL.pathExtension.lowercased()
                let isDocument = SearchPresentation.isDocument(extension: ext)
                let mtime = stamp.modified.timeIntervalSince1970
                let ctime = stamp.changed.timeIntervalSince1970
                let cachedContent = try database.rows(
                    "SELECT id, status, detail FROM contents WHERE fingerprint=? LIMIT 1",
                    [.text(record.sha256)]
                ).first

                for source in allSources {
                    guard let relative = Self.relativePath(of: canonicalPath, inside: source.path) else { continue }
                    if LocalFiles.excluded(relative, patterns: source.exclusions) { continue }
                    let supported = !SearchPresentation.isDependencyPath(relative)
                        && (DocumentExtractor.supportedExtensions.contains(ext)
                            || ["readme", "license", "makefile", "dockerfile", "gemfile", ".gitignore"].contains(name.lowercased()))
                    let status: String
                    let detail: String?
                    let contentID: SQLValue
                    let indexedAt: SQLValue
                    let indexedMtime: SQLValue
                    if let cachedContent {
                        status = cachedContent.string("status")
                        detail = cachedContent.optionalString("detail")
                        contentID = .integer(cachedContent.int("id"))
                        indexedAt = .real(now)
                        indexedMtime = .real(mtime)
                    } else {
                        status = supported ? "queued" : "unsupported"
                        detail = supported ? nil : "Content unsupported; filename and metadata are searchable."
                        contentID = .null
                        indexedAt = .null
                        indexedMtime = .null
                    }
                    let generation = try database.rows("SELECT scan_generation FROM sources WHERE id=?", [.text(source.id)])
                        .first?.optionalString("scan_generation") ?? UUID().uuidString

                    try database.execute("""
                        INSERT INTO files(source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status,detail,content_id,fingerprint,indexed_at,indexed_mtime)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        ON CONFLICT(source_id,relative_path) DO UPDATE SET
                            name=excluded.name,
                            ext=excluded.ext,
                            is_document=excluded.is_document,
                            size=excluded.size,
                            mtime=excluded.mtime,
                            ctime=excluded.ctime,
                            generation=excluded.generation,
                            status=excluded.status,
                            detail=excluded.detail,
                            content_id=excluded.content_id,
                            fingerprint=excluded.fingerprint,
                            indexed_at=excluded.indexed_at,
                            indexed_mtime=excluded.indexed_mtime
                        """, [
                            .text(source.id), .text(relative), .text(name), .text(ext), .integer(isDocument ? 1 : 0),
                            .integer(stamp.size), .real(mtime), .real(ctime), .text(generation), .text(status),
                            detail.map(SQLValue.text) ?? .null, contentID, .text(record.sha256), indexedAt, indexedMtime
                        ])
                    touchedSourceIDs.insert(source.id)
                }
            }
        }

        if !touchedSourceIDs.isEmpty {
            hotIndex.releaseIdleConnections()
            for sourceID in touchedSourceIDs {
                try hotIndex.reloadSource(sourceID, from: database)
            }
        }
    }

    private static func relativePath(of canonicalPath: String, inside rootPath: String) -> String? {
        let normalizedRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        let normalizedPath = URL(fileURLWithPath: canonicalPath).standardizedFileURL.path
        if normalizedRoot == "/" {
            let trimmed = normalizedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.isEmpty ? nil : trimmed
        }
        let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        guard normalizedPath.hasPrefix(prefix) else { return nil }
        let relative = String(normalizedPath.dropFirst(prefix.count))
        return relative.isEmpty ? nil : relative
    }

    private static func duplicateCatalogRow(_ row: SQLRow) -> DuplicateCatalogRow {
        DuplicateCatalogRow(
            fileID: row.int("id"),
            sourceID: row.string("source_id"),
            relativePath: row.string("relative_path"),
            name: row.string("name"),
            ext: row.string("ext"),
            size: row.int("size"),
            mtime: row.double("mtime"),
            fingerprint: row.optionalString("fingerprint")
        )
    }
}
