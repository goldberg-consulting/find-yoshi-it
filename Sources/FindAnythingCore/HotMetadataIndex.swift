import Darwin
import Foundation
import os

public struct HotSourceEntry: Sendable, Equatable {
    public var id: String
    public var name: String
    public var path: String
    public var kind: SourceKind
    public var availability: SourceAvailability
    public var paused: Bool
    public var allowsOfflineContent: Bool

    public init(
        id: String,
        name: String,
        path: String,
        kind: SourceKind,
        availability: SourceAvailability,
        paused: Bool,
        allowsOfflineContent: Bool
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.kind = kind
        self.availability = availability
        self.paused = paused
        self.allowsOfflineContent = allowsOfflineContent
    }
}

public struct HotFileEntry: Sendable, Equatable {
    public var fileID: Int64
    public var sourceID: String
    public var relativePath: String
    public var lowerRelativePath: String
    public var foldedRelativePath: String
    public var name: String
    public var lowerName: String
    public var foldedName: String
    public var ext: String
    public var isDocument: Bool
    public var mtime: Double
    public var indexedAt: Double?
    public var indexedMtime: Double?
    public var status: ContentStatus
    public var detail: String?

    public init(
        fileID: Int64,
        sourceID: String,
        relativePath: String,
        name: String,
        ext: String,
        isDocument: Bool,
        mtime: Double,
        indexedAt: Double?,
        indexedMtime: Double?,
        status: ContentStatus,
        detail: String?
    ) {
        self.fileID = fileID
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.lowerRelativePath = relativePath.lowercased()
        self.foldedRelativePath = HotMetadataIndex.foldForMatching(self.lowerRelativePath)
        self.name = name
        self.lowerName = name.lowercased()
        self.foldedName = HotMetadataIndex.foldForMatching(self.lowerName)
        self.ext = ext.lowercased()
        self.isDocument = isDocument
        self.mtime = mtime
        self.indexedAt = indexedAt
        self.indexedMtime = indexedMtime
        self.status = status
        self.detail = detail
    }
}

public struct HotFolderEntry: Sendable, Equatable {
    public var sourceID: String
    public var relativePath: String
    public var lowerRelativePath: String
    public var name: String
    public var lowerName: String

    public init(sourceID: String, relativePath: String, name: String) {
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.lowerRelativePath = relativePath.lowercased()
        self.name = name
        self.lowerName = name.lowercased()
    }
}

struct HotFileStatusUpdate: Sendable {
    var fileID: Int64
    var status: ContentStatus
    var detail: String?
    var indexedAt: Double?
    var indexedMtime: Double?
    var mtime: Double?
}

struct HotCandidate: Sendable {
    var result: SearchResult
    var sourceKind: SourceKind
    var sourcePathLength: Int = 0
}

struct HotFileSearchOutput: Sendable {
    var candidates: [HotCandidate]
    var partialNameHitIDs: Set<Int64>
}

/// Small pool of SQLite WAL read-only connections so nonisolated fast-path filename and folder
/// queries run concurrently without touching SearchEngine's writer actor or holding millions of
/// strings in memory.
private final class ReadOnlyDatabasePool: @unchecked Sendable {
    private struct PoolState {
        var url: URL?
        var idle: [Database] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: PoolState())
    private let maxIdle = 4

    func configure(url: URL) {
        let stale: [Database] = state.withLock { pool in
            if pool.url == url { return [] }
            pool.url = url
            let old = pool.idle
            pool.idle.removeAll(keepingCapacity: false)
            return old
        }
        _ = stale
    }

    func releaseIdle() {
        let drained: [Database] = state.withLock { pool in
            let old = pool.idle
            pool.idle.removeAll(keepingCapacity: false)
            return old
        }
        _ = drained
    }

    func withConnection<T>(_ body: (Database) throws -> T) throws -> T {
        let borrowed: (Database?, URL?) = state.withLock { pool in
            if !pool.idle.isEmpty {
                return (pool.idle.removeLast(), pool.url)
            }
            return (nil, pool.url)
        }
        let db: Database
        if let existing = borrowed.0 {
            db = existing
        } else if let url = borrowed.1 {
            db = try Database(url: url, readOnly: true)
        } else {
            throw DatabaseError(message: "Index database is not yet loaded.")
        }

        do {
            let result = try body(db)
            returnToPool(db)
            return result
        } catch {
            returnToPool(db)
            throw error
        }
    }

    private func returnToPool(_ db: Database) {
        let discard: Database? = state.withLock { pool in
            guard pool.url == db.url, pool.idle.count < maxIdle else { return db }
            pool.idle.append(db)
            return nil
        }
        _ = discard
    }

    deinit {
        releaseIdle()
    }
}

/// Thread-safe lightweight metadata cache + pooled SQLite WAL FTS5 reader for filename and folder search.
/// Keeps only O(#sources) metadata and bounded verification/revocation caches in memory—never copying
/// millions of file/folder entries under a lock.
public final class HotMetadataIndex: @unchecked Sendable {
    private struct Snapshot {
        var sources: [String: HotSourceEntry] = [:]
        var fileCountsBySource: [String: Int] = [:]
        var folderCountsBySource: [String: Int] = [:]
        var revokedFiles: [Int64: Date] = [:]
        var isLoaded = false
        var lastDataVersion: Int64 = -1
    }

    private struct VerificationState {
        var validPaths: [String: ContinuousClock.Instant] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())
    private let verificationCache = OSAllocatedUnfairLock(initialState: VerificationState())
    private let readerPool = ReadOnlyDatabasePool()
    private let verificationTTL: Duration = .seconds(5)
    private let maxVerificationCacheEntries = 2048

    private static let hiddenSystemPrefixes = [
        "/.nofollow/",
        "/.resolve/",
        "/.vol/",
        "/System/",
        "/Library/",
        "/Applications/"
    ]

    public init() {}

    public var isLoaded: Bool {
        state.withLock { $0.isLoaded }
    }

    public var lastDataVersion: Int64 {
        state.withLock { $0.lastDataVersion }
    }

    public var fileCount: Int {
        state.withLock { $0.fileCountsBySource.values.reduce(0, +) }
    }

    public var folderCount: Int {
        state.withLock { $0.folderCountsBySource.values.reduce(0, +) }
    }

    public func sourceKind(for sourceID: String) -> SourceKind? {
        state.withLock { $0.sources[sourceID]?.kind }
    }

    static func foldForMatching(_ lowered: String) -> String {
        SearchQueryPlan.fold(lowered)
    }

    static func isSlowOrRemotePath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path.contains("/Library/Mobile Documents/")
    }

    func releaseIdleConnections() {
        readerPool.releaseIdle()
    }

    // MARK: - Verification Cache

    func isPathCachedValid(_ path: String) -> Bool {
        let now = ContinuousClock.now
        return verificationCache.withLock { cache in
            guard let expiresAt = cache.validPaths[path] else { return false }
            if now < expiresAt { return true }
            cache.validPaths.removeValue(forKey: path)
            return false
        }
    }

    func recordPathValid(_ path: String) {
        let expiresAt = ContinuousClock.now.advanced(by: verificationTTL)
        verificationCache.withLock { cache in
            if cache.validPaths.count >= maxVerificationCacheEntries {
                cache.validPaths.removeAll(keepingCapacity: true)
            }
            cache.validPaths[path] = expiresAt
        }
    }

    func invalidateVerificationCache(pathPrefix: String? = nil) {
        verificationCache.withLock { cache in
            guard let prefix = pathPrefix else {
                cache.validPaths.removeAll(keepingCapacity: false)
                return
            }
            let normalized = prefix == "/" ? "/" : prefix + "/"
            cache.validPaths = cache.validPaths.filter { key, _ in
                key != prefix && !key.hasPrefix(normalized)
            }
        }
    }

    // MARK: - Loading & Lightweight O(1) Counter Sync

    func load(from database: Database) throws {
        readerPool.configure(url: database.url)
        let dataVersion = try database.dataVersion()
        let sourceRows = try database.rows("SELECT id,name,path,kind,availability,paused,offline_content FROM sources")
        var sources: [String: HotSourceEntry] = [:]
        sources.reserveCapacity(sourceRows.count)
        for row in sourceRows {
            let id = row.string("id")
            sources[id] = HotSourceEntry(
                id: id,
                name: row.string("name"),
                path: row.string("path"),
                kind: SourceKind(rawValue: row.string("kind")) ?? .local,
                availability: SourceAvailability(rawValue: row.string("availability")) ?? .offline,
                paused: row.int("paused") != 0,
                allowsOfflineContent: row.int("offline_content") != 0
            )
        }

        let (fileCounts, folderCounts) = try loadAllCounts(from: database)
        let loadedSources = sources
        state.withLock { snap in
            snap.sources = loadedSources
            snap.fileCountsBySource = fileCounts
            snap.folderCountsBySource = folderCounts
            snap.isLoaded = true
            snap.lastDataVersion = dataVersion
        }
    }

    func reloadSource(_ sourceID: String, from database: Database) throws {
        readerPool.configure(url: database.url)
        let dataVersion = try database.dataVersion()
        guard let sourceRow = try database.rows("SELECT id,name,path,kind,availability,paused,offline_content FROM sources WHERE id=?", [.text(sourceID)]).first else {
            removeSource(sourceID, dataVersion: dataVersion)
            return
        }
        let sourceEntry = HotSourceEntry(
            id: sourceID,
            name: sourceRow.string("name"),
            path: sourceRow.string("path"),
            kind: SourceKind(rawValue: sourceRow.string("kind")) ?? .local,
            availability: SourceAvailability(rawValue: sourceRow.string("availability")) ?? .offline,
            paused: sourceRow.int("paused") != 0,
            allowsOfflineContent: sourceRow.int("offline_content") != 0
        )
        let (files, folders) = try loadCounts(for: sourceID, from: database)
        state.withLock { snap in
            snap.sources[sourceID] = sourceEntry
            snap.fileCountsBySource[sourceID] = files
            snap.folderCountsBySource[sourceID] = folders
            snap.lastDataVersion = dataVersion
        }
        invalidateVerificationCache(pathPrefix: sourceEntry.path)
    }

    func refreshCounts(for sourceID: String, from database: Database, clearedRevokedIDs: [Int64] = []) {
        let dataVersion = try? database.dataVersion()
        guard let (files, folders) = try? loadCounts(for: sourceID, from: database) else { return }
        state.withLock { snap in
            snap.fileCountsBySource[sourceID] = files
            snap.folderCountsBySource[sourceID] = folders
            for id in clearedRevokedIDs {
                snap.revokedFiles.removeValue(forKey: id)
            }
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
    }

    func reloadCounts(from database: Database) {
        let dataVersion = try? database.dataVersion()
        guard let (fileCounts, folderCounts) = try? loadAllCounts(from: database) else { return }
        state.withLock { snap in
            snap.fileCountsBySource = fileCounts
            snap.folderCountsBySource = folderCounts
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
    }

    private func loadAllCounts(from database: Database) throws -> ([String: Int], [String: Int]) {
        var fileCounts: [String: Int] = [:]
        var folderCounts: [String: Int] = [:]
        if database.hasStatsCounters {
            for row in try database.rows("SELECT source_id, MAX(0, total - denied) AS files, folders FROM source_stats") {
                let id = row.string("source_id")
                fileCounts[id] = Int(row.int("files"))
                folderCounts[id] = Int(row.int("folders"))
            }
        } else {
            for row in try database.rows("SELECT source_id, COUNT(*) AS files FROM files WHERE status<>'denied' GROUP BY source_id") {
                fileCounts[row.string("source_id")] = Int(row.int("files"))
            }
            for row in try database.rows("SELECT source_id, COUNT(*) AS folders FROM folders GROUP BY source_id") {
                folderCounts[row.string("source_id")] = Int(row.int("folders"))
            }
        }
        return (fileCounts, folderCounts)
    }

    private func loadCounts(for sourceID: String, from database: Database) throws -> (Int, Int) {
        if database.hasStatsCounters {
            if let row = try database.rows("SELECT MAX(0, total - denied) AS files, folders FROM source_stats WHERE source_id=?", [.text(sourceID)]).first {
                return (Int(row.int("files")), Int(row.int("folders")))
            }
            return (0, 0)
        }
        let files = Int(try database.rows("SELECT COUNT(*) AS count FROM files WHERE source_id=? AND status<>'denied'", [.text(sourceID)]).first?.int("count") ?? 0)
        let folders = Int(try database.rows("SELECT COUNT(*) AS count FROM folders WHERE source_id=?", [.text(sourceID)]).first?.int("count") ?? 0)
        return (files, folders)
    }

    public func upsertSource(_ source: HotSourceEntry, dataVersion: Int64? = nil) {
        let oldPath: String? = state.withLock { snap in
            let prev = snap.sources[source.id]?.path
            snap.sources[source.id] = source
            if let dataVersion { snap.lastDataVersion = dataVersion }
            return prev
        }
        invalidateVerificationCache(pathPrefix: source.path)
        if let oldPath, oldPath != source.path {
            invalidateVerificationCache(pathPrefix: oldPath)
        }
    }

    public func removeSource(_ sourceID: String, dataVersion: Int64? = nil) {
        let oldPath: String? = state.withLock { snap in
            let path = snap.sources.removeValue(forKey: sourceID)?.path
            snap.fileCountsBySource.removeValue(forKey: sourceID)
            snap.folderCountsBySource.removeValue(forKey: sourceID)
            if let dataVersion { snap.lastDataVersion = dataVersion }
            return path
        }
        if let oldPath { invalidateVerificationCache(pathPrefix: oldPath) }
    }

    /// Lock-light metadata sync: clears revoked flags and updates per-source counters without
    /// storing or copy-on-write duplicating millions of file/folder entries in RAM.
    public func upsertDiscoveredBatch(
        sourceID: String,
        files: [HotFileEntry],
        folders: [HotFolderEntry],
        dataVersion: Int64? = nil
    ) {
        guard !files.isEmpty || !folders.isEmpty || dataVersion != nil else { return }
        state.withLock { snap in
            for file in files {
                snap.revokedFiles.removeValue(forKey: file.fileID)
            }
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
    }

    func updateFileStatuses(sourceID: String, updates: [HotFileStatusUpdate], dataVersion: Int64? = nil) {
        guard !updates.isEmpty || dataVersion != nil else { return }
        let newlyDenied = updates.reduce(0) { $0 + ($1.status == .denied ? 1 : 0) }
        state.withLock { snap in
            if newlyDenied > 0, let current = snap.fileCountsBySource[sourceID] {
                snap.fileCountsBySource[sourceID] = max(0, current - newlyDenied)
            }
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
    }

    public func markFileDenied(_ fileID: Int64, dataVersion: Int64? = nil) {
        state.withLock { snap in
            snap.revokedFiles.removeValue(forKey: fileID)
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
        invalidateVerificationCache()
    }

    func markFileRevoked(_ fileID: Int64, at date: Date = Date()) {
        state.withLock { snap in
            snap.revokedFiles[fileID] = date
        }
        invalidateVerificationCache()
    }

    func isFileRevoked(_ fileID: Int64, indexedAt: Date?) -> Bool {
        state.withLock { snap in
            guard let revokedAt = snap.revokedFiles[fileID] else { return false }
            if let indexedAt, indexedAt > revokedAt {
                snap.revokedFiles.removeValue(forKey: fileID)
                return false
            }
            return true
        }
    }

    // MARK: - Indexed FTS5 Folder Search

    public func searchFolders(_ request: SearchRequest) -> [SearchResult] {
        (try? searchFolders(request, using: nil)) ?? []
    }

    func searchFolders(_ request: SearchRequest, using database: Database?) throws -> [SearchResult] {
        guard request.includesFolders else { return [] }
        try Task.checkCancellation()
        let rawQuery = String(request.query.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
        let term = rawQuery.trimmingCharacters(in: CharacterSet(charactersIn: " \"")).lowercased()
        guard !term.isEmpty else { return [] }
        guard term.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }

        let limit = min(100, max(1, request.limit))
        let canExpand = request.mode != .exact && !rawQuery.contains("\"") && !rawQuery.contains("/")
        let plan = SearchQueryPlan(rawQuery)
        let foldedGroups: [[String]]
        if canExpand && !plan.foldedGroups.isEmpty {
            foldedGroups = plan.foldedGroups
        } else {
            let exactTokens = SearchQueryPlan.tokenizeIdentifier(term)
            foldedGroups = exactTokens.map { [$0] }
        }
        guard !foldedGroups.isEmpty else { return [] }
        let isMultiWord = foldedGroups.count > 1
        let normalizedQuery = SearchQueryPlan.normalizedPhrase(term)
        let folderPrefix = request.folderPrefix

        let hiddenDependencies = SearchPresentation.dependencyDirectories.filter {
            !SearchPresentation.explicitlyRequests($0, query: term)
        }
        let hiddenSystemPrefixes = Self.hiddenSystemPrefixes.filter {
            !term.contains($0.lowercased())
        }

        let executeOnDB: (Database) throws -> [SQLRow] = { db in
            try self.queryFolderCandidates(
                db: db,
                request: request,
                term: term,
                plan: plan,
                foldedGroups: foldedGroups,
                canExpand: canExpand,
                isMultiWord: isMultiWord,
                hiddenDependencies: hiddenDependencies,
                hiddenSystemPrefixes: hiddenSystemPrefixes,
                limit: limit
            )
        }

        let rows: [SQLRow]
        if let database {
            rows = try executeOnDB(database)
        } else {
            rows = try readerPool.withConnection { db in
                try db.withQueryBudget(seconds: 2) { try executeOnDB(db) }
            }
        }

        try Task.checkCancellation()

        struct RankedFolder {
            var fullPath: String
            var sourceID: String
            var sourceName: String
            var sourceKind: SourceKind
            var sourcePathLength: Int
            var availability: SourceAvailability
            var exactMatch: Bool
            var normalizedExact: Bool
            var allGroupsInName: Bool
            var matchOffset: Int
            var nameLength: Int
        }

        var bestByPath: [String: RankedFolder] = [:]
        bestByPath.reserveCapacity(rows.count)

        for row in rows {
            let sourceID = row.string("source_id")
            let sourcePath = row.string("source_path")
            let relativePath = row.string("relative_path")
            let name = row.string("name")
            let lowerName = name.lowercased()
            let lowerRelativePath = relativePath.lowercased()
            let basePath = sourcePath == "/" ? "" : sourcePath
            let fullPath = relativePath.isEmpty
                ? sourcePath
                : (basePath.isEmpty ? "/" + relativePath : basePath + "/" + relativePath)

            if let folderPrefix, !fullPath.hasPrefix(folderPrefix) { continue }
            if !hiddenDependencies.isEmpty && !lowerRelativePath.isEmpty {
                let wrapped = "/" + lowerRelativePath + "/"
                if hiddenDependencies.contains(where: { wrapped.contains("/" + $0 + "/") }) {
                    continue
                }
            }
            if !hiddenSystemPrefixes.isEmpty {
                if hiddenSystemPrefixes.contains(where: { fullPath.hasPrefix($0) }) {
                    continue
                }
            }

            let nameTokens = SearchQueryPlan.tokenizeIdentifier(name)
            let normalizedName = SearchQueryPlan.normalizedPhrase(name)
            var nameGroupHits = 0
            for group in foldedGroups {
                if SearchQueryPlan.tokensMatchGroup(nameTokens, normalizedText: normalizedName, group: group) {
                    nameGroupHits += 1
                }
            }

            let literalRange = lowerName.range(of: term)
            let normalizedRange = normalizedQuery.isEmpty ? nil : normalizedName.range(of: normalizedQuery)
            let exactMatch = lowerName == term
            let normalizedExact = !normalizedQuery.isEmpty && normalizedName == normalizedQuery
            let allGroupsInName = nameGroupHits == foldedGroups.count || literalRange != nil || normalizedRange != nil

            var matched = allGroupsInName
            if !matched && isMultiWord && nameGroupHits >= 1 {
                let pathTokens = SearchQueryPlan.tokenizeIdentifier(relativePath)
                let normalizedPath = SearchQueryPlan.normalizedPhrase(relativePath)
                var pathGroupHits = 0
                for group in foldedGroups {
                    if SearchQueryPlan.tokensMatchGroup(nameTokens, normalizedText: normalizedName, group: group)
                        || SearchQueryPlan.tokensMatchGroup(pathTokens, normalizedText: normalizedPath, group: group) {
                        pathGroupHits += 1
                    }
                }
                if pathGroupHits == foldedGroups.count {
                    matched = true
                }
            }
            guard matched else { continue }

            let matchOffset: Int
            if let literalRange {
                matchOffset = lowerName.distance(from: lowerName.startIndex, to: literalRange.lowerBound)
            } else if let normalizedRange {
                matchOffset = normalizedName.distance(from: normalizedName.startIndex, to: normalizedRange.lowerBound)
            } else if allGroupsInName {
                matchOffset = Self.firstTokenGroupOffset(in: lowerName, foldedGroups: foldedGroups)
            } else {
                matchOffset = name.count + 1
            }

            let candidate = RankedFolder(
                fullPath: fullPath,
                sourceID: sourceID,
                sourceName: row.string("source_name"),
                sourceKind: SourceKind(rawValue: row.string("source_kind")) ?? .local,
                sourcePathLength: sourcePath.count,
                availability: SourceAvailability(rawValue: row.string("availability")) ?? .offline,
                exactMatch: exactMatch,
                normalizedExact: normalizedExact,
                allGroupsInName: allGroupsInName,
                matchOffset: matchOffset,
                nameLength: name.count
            )

            if let existing = bestByPath[fullPath] {
                if candidate.sourcePathLength > existing.sourcePathLength {
                    bestByPath[fullPath] = candidate
                }
            } else {
                bestByPath[fullPath] = candidate
            }
        }

        var matches = Array(bestByPath.values)
        matches.sort { lhs, rhs in
            if lhs.exactMatch != rhs.exactMatch { return lhs.exactMatch }
            if lhs.normalizedExact != rhs.normalizedExact { return lhs.normalizedExact }
            if lhs.allGroupsInName != rhs.allGroupsInName { return lhs.allGroupsInName }
            if lhs.matchOffset != rhs.matchOffset { return lhs.matchOffset < rhs.matchOffset }
            if lhs.nameLength != rhs.nameLength { return lhs.nameLength < rhs.nameLength }
            return lhs.fullPath < rhs.fullPath
        }

        let visibleVerifyLimit = min(limit, 20)
        var results: [SearchResult] = []
        results.reserveCapacity(min(limit, matches.count))
        var liveChecks = 0

        for match in matches {
            try Task.checkCancellation()
            let canVerifyLocally = match.availability != .offline
                && match.sourceKind != .network
                && !Self.isSlowOrRemotePath(match.fullPath)
            if canVerifyLocally && results.count < visibleVerifyLimit && liveChecks < 40 {
                if !isPathCachedValid(match.fullPath) {
                    liveChecks += 1
                    let url = URL(fileURLWithPath: match.fullPath, isDirectory: true)
                    guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
                          access(match.fullPath, R_OK | X_OK) == 0,
                          let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                          values.isDirectory == true, values.isPackage != true else {
                        continue
                    }
                    recordPathValid(match.fullPath)
                }
            }
            results.append(.folder(
                path: match.fullPath,
                sourceID: match.sourceID,
                sourceName: match.sourceName,
                availability: match.availability,
                named: true
            ))
            if results.count >= limit { break }
        }
        return results
    }

    private func queryFolderCandidates(
        db: Database,
        request: SearchRequest,
        term: String,
        plan: SearchQueryPlan,
        foldedGroups: [[String]],
        canExpand: Bool,
        isMultiWord: Bool,
        hiddenDependencies: [String],
        hiddenSystemPrefixes: [String],
        limit: Int
    ) throws -> [SQLRow] {
        let folderColumns = "d.source_id,d.relative_path,d.name,s.name AS source_name,s.path AS source_path,s.kind AS source_kind,s.availability"
        var filterClauses = ["s.paused=0"]
        var filterArgs: [SQLValue] = []
        if let sourceID = request.sourceID {
            filterClauses.append("d.source_id=?")
            filterArgs.append(.text(sourceID))
        }
        if let prefix = request.folderPrefix {
            filterClauses.append("substr(CASE WHEN d.relative_path='' THEN s.path ELSE rtrim(s.path,'/') || '/' || d.relative_path END,1,length(?))=?")
            filterArgs += [.text(prefix), .text(prefix)]
        }
        for component in hiddenDependencies {
            filterClauses.append("instr('/' || lower(d.relative_path) || '/', ?)=0")
            filterArgs.append(.text("/" + component + "/"))
        }
        for prefix in hiddenSystemPrefixes {
            filterClauses.append("substr(replace(s.path || '/' || d.relative_path,'//','/'),1,length(?))<>?")
            filterArgs += [.text(prefix), .text(prefix)]
        }
        let whereSQL = filterClauses.joined(separator: " AND ")

        guard db.hasFolderFTS else {
            return try db.rows("""
                SELECT \(folderColumns) FROM folders d JOIN sources s ON s.id=d.source_id
                WHERE \(whereSQL)
                """, filterArgs)
        }

        var seenKeys = Set<String>()
        var collected: [SQLRow] = []
        let candidateCap = max(limit * 4, 240)

        func appendRows(_ batch: [SQLRow]) {
            for row in batch {
                let key = row.string("source_id") + "\0" + row.string("relative_path")
                if seenKeys.insert(key).inserted {
                    collected.append(row)
                }
            }
        }

        // 0. Exact folder name via folders_name_lower index (< 0.1 ms).
        appendRows(try db.rows("""
            SELECT \(folderColumns) FROM folders d JOIN sources s ON s.id=d.source_id
            WHERE lower(d.name)=? AND \(whereSQL) LIMIT 40
            """, [.text(term)] + filterArgs))

        try Task.checkCancellation()

        // 1. All-term FTS match on folder leaf name (e.g. goldberg-cv, Goldberg_CV, Atlas Archive).
        let nameExpr: String
        let pathExpr: String
        if canExpand && !plan.foldedGroups.isEmpty {
            nameExpr = plan.columnExpression("name", allTerms: true, prefix: true)
            pathExpr = plan.expression(allTerms: true, prefix: true)
        } else {
            let groupParts = foldedGroups.map { group in
                "(" + group.map { SearchQueryPlan.ftsTerm($0, prefix: request.mode != .exact) }.joined(separator: " OR ") + ")"
            }
            nameExpr = groupParts.map { "name : \($0)" }.joined(separator: " AND ")
            pathExpr = groupParts.joined(separator: " AND ")
        }

        if !nameExpr.isEmpty {
            appendRows(try db.rows("""
                SELECT \(folderColumns) FROM folder_fts
                JOIN folders d ON d.rowid=folder_fts.rowid
                JOIN sources s ON s.id=d.source_id
                WHERE folder_fts MATCH ? AND \(whereSQL)
                ORDER BY bm25(folder_fts) LIMIT ?
                """, [.text(nameExpr)] + filterArgs + [.integer(Int64(candidateCap))]))
        }

        try Task.checkCancellation()

        // 2. Trigram name match for camelCase and mid-word folder names (e.g. A05_CV_EliGoldberg).
        let trigramProbe = Self.selectTrigramProbe(literal: term, foldedGroups: foldedGroups)
        if let trigramProbe {
            appendRows(try db.rows("""
                SELECT \(folderColumns) FROM folder_name_grams
                JOIN folders d ON d.rowid=folder_name_grams.rowid
                JOIN sources s ON s.id=d.source_id
                WHERE folder_name_grams MATCH ? AND \(whereSQL)
                LIMIT ?
                """, [.text(SearchQueryPlan.ftsTerm(trigramProbe))] + filterArgs + [.integer(Int64(candidateCap))]))
        }

        try Task.checkCancellation()

        // 3. Multi-word path + name match (e.g. Goldberg Consulting/CVs) with leaf-name relevance filter.
        if isMultiWord, !pathExpr.isEmpty {
            appendRows(try db.rows("""
                SELECT \(folderColumns) FROM folder_fts
                JOIN folders d ON d.rowid=folder_fts.rowid
                JOIN sources s ON s.id=d.source_id
                WHERE folder_fts MATCH ? AND \(whereSQL)
                LIMIT ?
                """, [.text(pathExpr)] + filterArgs + [.integer(Int64(candidateCap))]))
        }

        return collected
    }

    // MARK: - Indexed FTS5 Filename & Path Search

    func searchFiles(_ request: SearchRequest, using database: Database? = nil) throws -> HotFileSearchOutput {
        try Task.checkCancellation()
        let query = String(request.query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512))
        let limit = max(1, min(100, request.limit))

        let runOnDB: (Database) throws -> HotFileSearchOutput = { db in
            try self.searchFilesOnDatabase(db, request: request, query: query, limit: limit)
        }

        if let database {
            return try runOnDB(database)
        }
        return try readerPool.withConnection { db in
            try db.withQueryBudget(seconds: request.namesOnly ? 2 : 15) {
                try runOnDB(db)
            }
        }
    }

    private func searchFilesOnDatabase(
        _ db: Database,
        request: SearchRequest,
        query: String,
        limit: Int
    ) throws -> HotFileSearchOutput {
        try Task.checkCancellation()

        let columns = "f.id,f.source_id,f.relative_path,f.name,f.ext,f.is_document,f.mtime,f.indexed_at,f.indexed_mtime,f.status,f.detail,s.name AS source_name,s.path AS source_path,s.kind AS source_kind,s.availability,s.offline_content"
        let (whereSQL, whereArgs) = fileFilterSQL(request, query: query)

        // Empty query: recent files ordered by mtime DESC via files_recent index (< 1 ms).
        // Excludes unsupported files and corrupt future timestamps (e.g. 2047-12-31 calendar exports)
        // so stale unsupported stubs cannot pin themselves to the top of Recently Indexed.
        if query.isEmpty {
            let cap = max(limit * 2, 40)
            let maxReasonableMtime = Date().timeIntervalSince1970 + 86_400
            let rows = try db.rows("""
                SELECT \(columns) FROM files f JOIN sources s ON s.id=f.source_id
                WHERE \(whereSQL)
                  AND f.status != 'unsupported'
                  AND f.mtime <= ?
                ORDER BY f.mtime DESC, f.id ASC
                LIMIT ?
                """, whereArgs + [.real(maxReasonableMtime), .integer(Int64(cap))])
            var candidates: [HotCandidate] = []
            candidates.reserveCapacity(rows.count)
            for row in rows {
                if let candidate = buildFileCandidate(row, score: 0, kind: "Text match", nameMatched: false) {
                    candidates.append(candidate)
                }
            }
            return HotFileSearchOutput(candidates: candidates, partialNameHitIDs: [])
        }

        if request.mode == .semantic {
            return HotFileSearchOutput(candidates: [], partialNameHitIDs: [])
        }

        let loweredQuery = query.lowercased()
        let literal = Self.unquoted(loweredQuery)
        guard literal.contains(where: { $0.isLetter || $0.isNumber }) else {
            return HotFileSearchOutput(candidates: [], partialNameHitIDs: [])
        }

        let canExpand = request.mode != .exact && !query.contains("\"") && !query.contains("/") && !query.contains(".")
        let plan = SearchQueryPlan(query)
        let foldedGroups = plan.foldedGroups
        let isMultiWord = canExpand && foldedGroups.count > 1
        let explicitPath = query.contains("/") || SearchPresentation.dependencyDirectories.contains {
            SearchPresentation.explicitlyRequests($0, query: loweredQuery)
        }
        let foldedLiteral = Self.foldForMatching(literal)
        let normalizedLiteral = SearchQueryPlan.normalizedPhrase(literal)
        let exactTokens = SearchQueryPlan.tokenizeIdentifier(literal)

        var seenFileIDs = Set<Int64>()
        var rawRows: [SQLRow] = []

        func appendRows(_ batch: [SQLRow]) {
            for row in batch {
                let id = row.int("id")
                if seenFileIDs.insert(id).inserted {
                    rawRows.append(row)
                }
            }
        }

        func queryFileFTS(matchExpr: String, orderByBM25: Bool, maxRows: Int, partitionByDocument: Bool) throws {
            guard !matchExpr.isEmpty else { return }
            try Task.checkCancellation()
            let orderClause = orderByBM25 ? "ORDER BY bm25(file_fts)" : ""
            if partitionByDocument && request.category == .all {
                let perCat = Int64(max(maxRows / 2, limit * 2, 60))
                for docFlag: Int64 in [1, 0] {
                    try Task.checkCancellation()
                    appendRows(try db.rows("""
                        SELECT \(columns) FROM file_fts
                        JOIN files f ON f.id=file_fts.rowid
                        JOIN sources s ON s.id=f.source_id
                        WHERE file_fts MATCH ? AND f.is_document=? AND \(whereSQL)
                        \(orderClause) LIMIT ?
                        """, [.text(matchExpr), .integer(docFlag)] + whereArgs + [.integer(perCat)]))
                }
            } else {
                appendRows(try db.rows("""
                    SELECT \(columns) FROM file_fts
                    JOIN files f ON f.id=file_fts.rowid
                    JOIN sources s ON s.id=f.source_id
                    WHERE file_fts MATCH ? AND \(whereSQL)
                    \(orderClause) LIMIT ?
                    """, [.text(matchExpr)] + whereArgs + [.integer(Int64(maxRows))]))
            }
        }

        func queryFileGrams(probe: String, maxRows: Int) throws {
            guard probe.count >= 3 else { return }
            try Task.checkCancellation()
            appendRows(try db.rows("""
                SELECT \(columns) FROM file_name_grams
                JOIN files f ON f.id=file_name_grams.rowid
                JOIN sources s ON s.id=f.source_id
                WHERE file_name_grams MATCH ? AND \(whereSQL)
                LIMIT ?
                """, [.text(SearchQueryPlan.ftsTerm(probe))] + whereArgs + [.integer(Int64(maxRows))]))
        }

        let nameCap = max(limit * 4, 240)
        let pathCap = max(limit * 4, 240)

        // Step 0: Exact filename lookup via files_name_lower index (< 0.1 ms).
        appendRows(try db.rows("""
            SELECT \(columns) FROM files f JOIN sources s ON s.id=f.source_id
            WHERE lower(f.name)=? AND \(whereSQL) LIMIT 40
            """, [.text(literal)] + whereArgs))

        if isMultiWord {
            // Pass A: All query groups in filename (fast, BM25-ranked, category-balanced).
            try queryFileFTS(
                matchExpr: plan.columnExpression("name", allTerms: true, prefix: true),
                orderByBM25: true,
                maxRows: nameCap,
                partitionByDocument: true
            )

            // Pass A2: Trigram rescue for camelCase filenames (e.g. EliGoldbergCV.pdf).
            if let probe = Self.selectTrigramProbe(literal: literal, foldedGroups: foldedGroups) {
                try queryFileGrams(probe: probe, maxRows: max(limit * 2, 120))
            }

            // Pass B: All query groups across filename + relative_path (e.g. finance/quarterly/summary.md).
            try queryFileFTS(
                matchExpr: plan.expression(allTerms: true, prefix: true),
                orderByBM25: true,
                maxRows: pathCap,
                partitionByDocument: false
            )

            // Pass C: Partial filename fallback ONLY when all-term matches did not fill the limit.
            if rawRows.count < max(limit, 60) {
                try queryFileFTS(
                    matchExpr: plan.columnExpression("name", allTerms: false, prefix: true),
                    orderByBM25: false,
                    maxRows: max(limit * 3, 180),
                    partitionByDocument: false
                )
            }
        } else if canExpand, !foldedGroups.isEmpty {
            // Pass A: Single group in filename (category-balanced).
            try queryFileFTS(
                matchExpr: plan.columnExpression("name", allTerms: true, prefix: true),
                orderByBM25: true,
                maxRows: nameCap,
                partitionByDocument: true
            )

            // Pass B: Trigram mid-word substring match in filename (e.g. "arterly" -> "quarterly-report.md").
            if literal.count >= 3 {
                try queryFileGrams(probe: literal, maxRows: max(limit * 3, 180))
            }

            // Pass C: Relative path match (bounded without global BM25 sort so common path tokens like
            // username components never sort hundreds of thousands of rows).
            if explicitPath || rawRows.count < max(limit * 2, 120) {
                try queryFileFTS(
                    matchExpr: plan.columnExpression("relative_path", allTerms: true, prefix: true),
                    orderByBM25: false,
                    maxRows: max(limit * 3, 180),
                    partitionByDocument: false
                )
            }
        } else if !exactTokens.isEmpty {
            let isPhrase = request.mode == .exact || (query.count >= 2 && query.first == "\"" && query.last == "\"")
            let nameExpr = Self.exactColumnFTSExpression(query: query, column: "name", phrase: isPhrase, prefix: !isPhrase)
            try queryFileFTS(
                matchExpr: nameExpr,
                orderByBM25: true,
                maxRows: nameCap,
                partitionByDocument: true
            )

            if literal.count >= 3 {
                try queryFileGrams(probe: literal, maxRows: max(limit * 3, 180))
            }

            if explicitPath || rawRows.count < max(limit * 2, 120) {
                let pathExpr = Self.exactColumnFTSExpression(query: query, column: "relative_path", phrase: isPhrase, prefix: !isPhrase)
                try queryFileFTS(
                    matchExpr: pathExpr,
                    orderByBM25: false,
                    maxRows: max(limit * 3, 180),
                    partitionByDocument: false
                )
            }
        }

        try Task.checkCancellation()

        // Score bounded candidate set in Swift (< 1 ms).
        let nowTimestamp = Date().timeIntervalSince1970
        var partialNameHitIDs = Set<Int64>()
        var bestByPath: [String: HotCandidate] = [:]
        bestByPath.reserveCapacity(rawRows.count)

        for row in rawRows {
            let fileID = row.int("id")
            let indexedAt = row.date("indexed_at")
            if isFileRevoked(fileID, indexedAt: indexedAt) { continue }

            let name = row.string("name")
            let relativePath = row.string("relative_path")
            let lowerName = name.lowercased()
            let lowerRel = relativePath.lowercased()
            let nameTokens = SearchQueryPlan.tokenizeIdentifier(name)
            let normalizedName = SearchQueryPlan.normalizedPhrase(name)

            var totalScore: Double = 0
            var promotesName = false
            var matchedKind = "Filename match"
            var matchedAny = false

            // 1. Exact filename / separator-agnostic phrase / literal substring match.
            if !literal.isEmpty {
                if lowerName == literal {
                    totalScore += 0.16 + 2.0 / 60.0
                    promotesName = true
                    matchedAny = true
                } else if isMultiWord {
                    // Normalize separators (-, _, ., spaces) so hyphenated/underscored local CVs
                    // (e.g. "eli-goldberg-cv.pdf") score on equal footing with space-separated backups.
                    let normalizedPhraseHit = !normalizedLiteral.isEmpty && (
                        normalizedName.contains(normalizedLiteral)
                        || SearchQueryPlan.containsOrderedPhrase(nameTokens, phrase: exactTokens)
                    )
                    if normalizedPhraseHit {
                        let prefixBonus = normalizedName.hasPrefix(normalizedLiteral) ? 0.015 : 0.0
                        let exactSeparatorTieBreaker = lowerName.contains(literal) ? 0.004 : 0.0
                        totalScore += 0.03 + 1.0 / 60.0 + prefixBonus + exactSeparatorTieBreaker
                        promotesName = true
                        matchedAny = true
                    } else if explicitPath && lowerRel.contains(literal) {
                        totalScore += 0.08 + 1.5 / 60.0
                        promotesName = true
                        matchedAny = true
                    }
                } else if lowerName.contains(literal) {
                    let prefixBonus = lowerName.hasPrefix(literal) ? 0.015 : 0.0
                    totalScore += 0.08 + 1.5 / 60.0 + prefixBonus
                    promotesName = true
                    matchedAny = true
                } else if explicitPath && lowerRel.contains(literal) {
                    totalScore += 0.08 + 1.5 / 60.0
                    promotesName = true
                    matchedAny = true
                }
            }

            // 2. Token / query-plan matching (camelCase + alias aware).
            if isMultiWord {
                var nameGroupHits = 0
                for group in foldedGroups {
                    if SearchQueryPlan.tokensMatchGroup(nameTokens, normalizedText: normalizedName, group: group) {
                        nameGroupHits += 1
                    }
                }

                if nameGroupHits == foldedGroups.count {
                    totalScore += 0.10 + 3.0 / 60.0
                    promotesName = true
                    matchedKind = "Filename match"
                    matchedAny = true
                } else {
                    let pathTokens = SearchQueryPlan.tokenizeIdentifier(relativePath)
                    let normalizedPath = SearchQueryPlan.normalizedPhrase(relativePath)
                    var pathGroupHits = 0
                    for group in foldedGroups {
                        if SearchQueryPlan.tokensMatchGroup(nameTokens, normalizedText: normalizedName, group: group)
                            || SearchQueryPlan.tokensMatchGroup(pathTokens, normalizedText: normalizedPath, group: group) {
                            pathGroupHits += 1
                        }
                    }
                    if pathGroupHits == foldedGroups.count {
                        totalScore += 0.07 + 2.0 / 60.0
                        promotesName = promotesName || explicitPath
                        if !promotesName { matchedKind = "Path match" }
                        matchedAny = true
                    } else if pathGroupHits > 0 {
                        if nameGroupHits > 0 {
                            partialNameHitIDs.insert(fileID)
                        }
                        let coverage = Double(pathGroupHits) / Double(foldedGroups.count)
                        totalScore += (1.2 / 60.0) * coverage
                        matchedAny = true
                    }
                }
            } else if canExpand, let group = foldedGroups.first {
                if SearchQueryPlan.tokensMatchGroup(nameTokens, normalizedText: normalizedName, group: group) {
                    totalScore += 0.10 + 3.0 / 60.0
                    promotesName = true
                    matchedKind = "Filename match"
                    matchedAny = true
                }
                if !promotesName {
                    let pathTokens = SearchQueryPlan.tokenizeIdentifier(relativePath)
                    let normalizedPath = SearchQueryPlan.normalizedPhrase(relativePath)
                    if SearchQueryPlan.tokensMatchGroup(pathTokens, normalizedText: normalizedPath, group: group) {
                        if explicitPath {
                            totalScore += 0.10 + 3.0 / 60.0
                            promotesName = true
                            matchedKind = "Filename match"
                        } else {
                            totalScore += 0.04 + 1.5 / 60.0
                            if !promotesName { matchedKind = "Path match" }
                        }
                        matchedAny = true
                    }
                }
            } else if !exactTokens.isEmpty {
                let isPhrase = request.mode == .exact || (query.count >= 2 && query.first == "\"" && query.last == "\"")
                let nameHit = isPhrase
                    ? SearchQueryPlan.containsOrderedPhrase(nameTokens, phrase: exactTokens)
                    : exactTokens.contains { tok in nameTokens.contains { $0.hasPrefix(tok) } }
                if nameHit {
                    totalScore += 0.10 + 3.0 / 60.0
                    promotesName = true
                    matchedKind = "Filename match"
                    matchedAny = true
                } else if !matchedAny {
                    let pathTokens = SearchQueryPlan.tokenizeIdentifier(relativePath)
                    let pathHit = isPhrase
                        ? SearchQueryPlan.containsOrderedPhrase(pathTokens, phrase: exactTokens)
                        : exactTokens.contains { tok in pathTokens.contains { $0.hasPrefix(tok) } }
                    if pathHit {
                        if explicitPath {
                            totalScore += 0.10 + 3.0 / 60.0
                            promotesName = true
                            matchedKind = "Filename match"
                        } else {
                            totalScore += 0.04 + 1.5 / 60.0
                            if !promotesName { matchedKind = "Path match" }
                        }
                        matchedAny = true
                    }
                }
            }

            // Fallback: folded literal check for diacritic queries.
            if !matchedAny && !foldedLiteral.isEmpty && Self.foldForMatching(lowerName).contains(foldedLiteral) {
                totalScore += 0.08 + 1.5 / 60.0
                promotesName = true
                matchedAny = true
            }

            guard matchedAny else { continue }

            // Mild recency tie-breaker for full filename matches so recent local files naturally
            // outrank multi-year-old backups without letting partial hits beat full-body content matches.
            let mtime = row.double("mtime")
            let recencyBonus: Double
            if promotesName && mtime > 0 {
                let ageDays = max(0.0, (nowTimestamp - mtime) / 86_400.0)
                recencyBonus = 0.012 / (1.0 + ageDays / 180.0)
            } else {
                recencyBonus = 0.0
            }
            let lengthBonus = 0.005 / Double(max(1, name.count))

            guard let candidate = buildFileCandidate(
                row,
                score: totalScore + recencyBonus + lengthBonus,
                kind: matchedKind,
                nameMatched: promotesName
            ) else { continue }

            let pathKey = candidate.result.path
            if let existing = bestByPath[pathKey] {
                if candidate.sourcePathLength > existing.sourcePathLength
                    || (candidate.sourcePathLength == existing.sourcePathLength && candidate.result.score > existing.result.score) {
                    bestByPath[pathKey] = candidate
                }
            } else {
                bestByPath[pathKey] = candidate
            }
        }

        var candidates = Array(bestByPath.values)
        candidates.sort { lhs, rhs in
            let lt = lhs.result.searchTier(query)
            let rt = rhs.result.searchTier(query)
            if lt != rt { return lt < rt }
            if abs(lhs.result.score - rhs.result.score) > 0.0000001 {
                return lhs.result.score > rhs.result.score
            }
            return lhs.result.fileID < rhs.result.fileID
        }

        let cap = request.namesOnly ? max(limit * 2, 60) : max(limit * 6, 360)
        if candidates.count > cap {
            candidates = Array(candidates.prefix(cap))
        }
        return HotFileSearchOutput(candidates: candidates, partialNameHitIDs: partialNameHitIDs)
    }

    // MARK: - SQL Filter & Candidate Helpers

    private func fileFilterSQL(_ request: SearchRequest, query: String) -> (String, [SQLValue]) {
        var clauses = ["f.status<>'denied'"]
        var arguments: [SQLValue] = []
        switch request.category {
        case .all: break
        case .documents: clauses.append("f.is_document=1")
        case .other: clauses.append("f.is_document=0")
        }
        let lowered = query.lowercased()
        let exactFilename = Self.unquoted(lowered)
        for component in SearchPresentation.dependencyDirectories where !SearchPresentation.explicitlyRequests(component, query: lowered) {
            clauses.append("(instr('/' || lower(f.relative_path) || '/', ?)=0 OR lower(f.name)=?)")
            arguments += [.text("/" + component + "/"), .text(exactFilename)]
        }
        if !SearchPresentation.explicitlyRequests(".node", query: lowered) {
            clauses.append("(f.ext<>'node' OR lower(f.name)=?)")
            arguments.append(.text(exactFilename))
        }
        for prefix in Self.hiddenSystemPrefixes where !lowered.contains(prefix.lowercased()) {
            clauses.append("(substr(replace(s.path || '/' || f.relative_path,'//','/'),1,length(?))<>? OR lower(f.name)=?)")
            arguments += [.text(prefix), .text(prefix), .text(exactFilename)]
        }
        if let prefix = request.folderPrefix {
            clauses.append("substr(rtrim(s.path,'/') || '/' || f.relative_path,1,length(?))=?")
            arguments += [.text(prefix), .text(prefix)]
        }
        if let ids = request.candidateFileIDs {
            clauses.append(ids.isEmpty ? "0" : "f.id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")")
            arguments += ids.map(SQLValue.integer)
        }
        if let id = request.sourceID {
            clauses.append("f.source_id=?")
            arguments.append(.text(id))
        }
        if let ext = request.fileExtension, !ext.isEmpty {
            clauses.append("f.ext=?")
            arguments.append(.text(ext.lowercased()))
        }
        if let after = request.modifiedAfter {
            clauses.append("f.mtime>=?")
            arguments.append(.real(after.timeIntervalSince1970))
        }
        return (clauses.joined(separator: " AND "), arguments)
    }

    private func buildFileCandidate(_ row: SQLRow, score: Double, kind: String, nameMatched: Bool) -> HotCandidate? {
        let fileID = row.int("id")
        let indexedAt = row.date("indexed_at")
        if isFileRevoked(fileID, indexedAt: indexedAt) { return nil }
        let sourcePath = row.string("source_path")
        let relativePath = row.string("relative_path")
        let basePath = sourcePath == "/" ? "" : sourcePath
        let fullPath = basePath.isEmpty ? "/" + relativePath : basePath + "/" + relativePath
        let mtime = row.double("mtime")
        let indexedMtime = row.date("indexed_mtime")?.timeIntervalSince1970
        let stale = indexedMtime.map { abs($0 - mtime) > 0.000001 } ?? false
        let availability = SourceAvailability(rawValue: row.string("availability")) ?? .offline
        let sourceKind = SourceKind(rawValue: row.string("source_kind")) ?? .local
        let offlineAllowed = row.int("offline_content") != 0

        var result = SearchResult(
            fileID: fileID,
            sourceID: row.string("source_id"),
            sourceName: row.string("source_name"),
            filename: row.string("name"),
            path: fullPath,
            fileExtension: row.string("ext").lowercased(),
            modifiedAt: Date(timeIntervalSince1970: mtime),
            indexedAt: indexedAt,
            availability: availability,
            status: ContentStatus(rawValue: row.string("status")) ?? .queued,
            detail: row.optionalString("detail"),
            passages: [],
            score: score,
            matchKind: kind,
            isStale: stale,
            offlineContentAllowed: offlineAllowed
        )
        result.nameMatched = nameMatched
        return HotCandidate(result: result, sourceKind: sourceKind, sourcePathLength: sourcePath.count)
    }

    private static func unquoted(_ value: String) -> String {
        if value.count >= 2, value.first == "\"", value.last == "\"" {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    private static func selectTrigramProbe(literal: String, foldedGroups: [[String]]) -> String? {
        if foldedGroups.count == 1 && literal.count >= 3 {
            return literal
        }
        // Pick the longest single-word primary term (>= 3 chars) for selective trigram lookup
        // (e.g. "goldberg" from "goldberg cv" finds camelCase "A05_CV_EliGoldberg").
        let candidates = foldedGroups.compactMap { $0.first }.filter { !$0.contains(" ") && $0.count >= 3 }
        if let best = candidates.max(by: { $0.count < $1.count }) {
            return best
        }
        return literal.count >= 3 && !literal.contains(" ") ? literal : nil
    }

    private static func firstTokenGroupOffset(in lowerName: String, foldedGroups: [[String]]) -> Int {
        var best = lowerName.count
        for group in foldedGroups {
            for term in group {
                if let range = lowerName.range(of: term) {
                    let offset = lowerName.distance(from: lowerName.startIndex, to: range.lowerBound)
                    if offset < best { best = offset }
                }
            }
        }
        return best
    }

    private static func exactColumnFTSExpression(query: String, column: String, phrase: Bool, prefix: Bool) -> String {
        let isPhrase = phrase || (query.count >= 2 && query.first == "\"" && query.last == "\"")
        let stripped = unquoted(query)
        guard stripped.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        if isPhrase {
            return "\(column) : \(SearchQueryPlan.ftsTerm(stripped, prefix: false))"
        }
        let regex = try! NSRegularExpression(pattern: "\"([^\"]+)\"|([^\\s]+)")
        let ns = stripped as NSString
        let terms = regex.matches(in: stripped, range: NSRange(location: 0, length: ns.length)).prefix(24).compactMap { match -> String? in
            let token = ns.substring(with: match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1))
            guard token.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return SearchQueryPlan.ftsTerm(token, prefix: prefix)
        }
        guard !terms.isEmpty else { return "" }
        return "\(column) : (" + terms.joined(separator: " OR ") + ")"
    }
}
