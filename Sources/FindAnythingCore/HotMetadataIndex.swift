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
}

struct HotFileSearchOutput: Sendable {
    var candidates: [HotCandidate]
    var partialNameHitIDs: Set<Int64>
}

/// Thread-safe, lock-free-read in-memory catalog of indexed files and folders.
/// Readers copy a COW snapshot reference under an unfair lock (~50ns) and scan
/// entirely in RAM without contending on SQLite locks or SearchEngine's actor.
public final class HotMetadataIndex: @unchecked Sendable {
    private struct Snapshot {
        var sources: [String: HotSourceEntry] = [:]
        var filesBySource: [String: [HotFileEntry]] = [:]
        var filePositionsBySource: [String: [Int64: Int]] = [:]
        var foldersBySource: [String: [HotFolderEntry]] = [:]
        var folderPositionsBySource: [String: [String: Int]] = [:]
        var revokedFiles: [Int64: Date] = [:]
        var isLoaded = false
        var lastDataVersion: Int64 = -1
    }

    private struct VerificationState {
        var validPaths: [String: ContinuousClock.Instant] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())
    private let verificationCache = OSAllocatedUnfairLock(initialState: VerificationState())
    private let verificationTTL: Duration = .seconds(5)
    private let maxVerificationCacheEntries = 2048

    public init() {}

    public var isLoaded: Bool {
        state.withLock { $0.isLoaded }
    }

    public var lastDataVersion: Int64 {
        state.withLock { $0.lastDataVersion }
    }

    public var fileCount: Int {
        state.withLock { $0.filesBySource.values.reduce(0) { $0 + $1.count } }
    }

    public var folderCount: Int {
        state.withLock { $0.foldersBySource.values.reduce(0) { $0 + $1.count } }
    }

    public func sourceKind(for sourceID: String) -> SourceKind? {
        state.withLock { $0.sources[sourceID]?.kind }
    }

    static func foldForMatching(_ lowered: String) -> String {
        if lowered.utf8.allSatisfy({ $0 < 128 }) { return lowered }
        return lowered.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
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

    // MARK: - Loading & Incremental Sync

    func load(from database: Database) throws {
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

        let fileRows = try database.rows("""
            SELECT id,source_id,relative_path,name,ext,is_document,mtime,indexed_at,indexed_mtime,status,detail
            FROM files WHERE status<>'denied'
            """)
        var filesBySource: [String: [HotFileEntry]] = [:]
        var filePositionsBySource: [String: [Int64: Int]] = [:]
        for row in fileRows {
            let sourceID = row.string("source_id")
            let ext = row.string("ext").lowercased()
            let isDocument = row.int("is_document") != 0 || SearchPresentation.isDocument(extension: ext)
            let entry = HotFileEntry(
                fileID: row.int("id"),
                sourceID: sourceID,
                relativePath: row.string("relative_path"),
                name: row.string("name"),
                ext: ext,
                isDocument: isDocument,
                mtime: row.double("mtime"),
                indexedAt: row.date("indexed_at")?.timeIntervalSince1970,
                indexedMtime: row.date("indexed_mtime")?.timeIntervalSince1970,
                status: ContentStatus(rawValue: row.string("status")) ?? .queued,
                detail: row.optionalString("detail")
            )
            let pos = filesBySource[sourceID, default: []].count
            filesBySource[sourceID, default: []].append(entry)
            filePositionsBySource[sourceID, default: [:]][entry.fileID] = pos
        }

        let folderRows = try database.rows("SELECT source_id,relative_path,name FROM folders")
        var foldersBySource: [String: [HotFolderEntry]] = [:]
        var folderPositionsBySource: [String: [String: Int]] = [:]
        for row in folderRows {
            let sourceID = row.string("source_id")
            let entry = HotFolderEntry(
                sourceID: sourceID,
                relativePath: row.string("relative_path"),
                name: row.string("name")
            )
            let pos = foldersBySource[sourceID, default: []].count
            foldersBySource[sourceID, default: []].append(entry)
            folderPositionsBySource[sourceID, default: [:]][entry.relativePath] = pos
        }

        let loadedSources = sources
        let loadedFiles = filesBySource
        let loadedFilePositions = filePositionsBySource
        let loadedFolders = foldersBySource
        let loadedFolderPositions = folderPositionsBySource

        state.withLock { snap in
            snap.sources = loadedSources
            snap.filesBySource = loadedFiles
            snap.filePositionsBySource = loadedFilePositions
            snap.foldersBySource = loadedFolders
            snap.folderPositionsBySource = loadedFolderPositions
            snap.isLoaded = true
            snap.lastDataVersion = dataVersion
        }
    }

    func reloadSource(_ sourceID: String, from database: Database) throws {
        let dataVersion = try database.dataVersion()
        guard let sourceRow = try database.rows("SELECT id,name,path,kind,availability,paused,offline_content FROM sources WHERE id=?", [.text(sourceID)]).first else {
            removeSource(sourceID)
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

        let fileRows = try database.rows("""
            SELECT id,source_id,relative_path,name,ext,is_document,mtime,indexed_at,indexed_mtime,status,detail
            FROM files WHERE source_id=? AND status<>'denied'
            """, [.text(sourceID)])
        var files: [HotFileEntry] = []
        var filePositions: [Int64: Int] = [:]
        files.reserveCapacity(fileRows.count)
        filePositions.reserveCapacity(fileRows.count)
        for row in fileRows {
            let ext = row.string("ext").lowercased()
            let isDocument = row.int("is_document") != 0 || SearchPresentation.isDocument(extension: ext)
            let entry = HotFileEntry(
                fileID: row.int("id"),
                sourceID: sourceID,
                relativePath: row.string("relative_path"),
                name: row.string("name"),
                ext: ext,
                isDocument: isDocument,
                mtime: row.double("mtime"),
                indexedAt: row.date("indexed_at")?.timeIntervalSince1970,
                indexedMtime: row.date("indexed_mtime")?.timeIntervalSince1970,
                status: ContentStatus(rawValue: row.string("status")) ?? .queued,
                detail: row.optionalString("detail")
            )
            filePositions[entry.fileID] = files.count
            files.append(entry)
        }

        let folderRows = try database.rows("SELECT relative_path,name FROM folders WHERE source_id=?", [.text(sourceID)])
        var folders: [HotFolderEntry] = []
        var folderPositions: [String: Int] = [:]
        folders.reserveCapacity(folderRows.count)
        folderPositions.reserveCapacity(folderRows.count)
        for row in folderRows {
            let entry = HotFolderEntry(
                sourceID: sourceID,
                relativePath: row.string("relative_path"),
                name: row.string("name")
            )
            folderPositions[entry.relativePath] = folders.count
            folders.append(entry)
        }

        let loadedFiles = files
        let loadedFilePositions = filePositions
        let loadedFolders = folders
        let loadedFolderPositions = folderPositions

        state.withLock { snap in
            snap.sources[sourceID] = sourceEntry
            snap.filesBySource[sourceID] = loadedFiles
            snap.filePositionsBySource[sourceID] = loadedFilePositions
            snap.foldersBySource[sourceID] = loadedFolders
            snap.folderPositionsBySource[sourceID] = loadedFolderPositions
            snap.lastDataVersion = dataVersion
        }
        invalidateVerificationCache(pathPrefix: sourceEntry.path)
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
            snap.filesBySource.removeValue(forKey: sourceID)
            snap.filePositionsBySource.removeValue(forKey: sourceID)
            snap.foldersBySource.removeValue(forKey: sourceID)
            snap.folderPositionsBySource.removeValue(forKey: sourceID)
            if let dataVersion { snap.lastDataVersion = dataVersion }
            return path
        }
        if let oldPath { invalidateVerificationCache(pathPrefix: oldPath) }
    }

    public func upsertDiscoveredBatch(
        sourceID: String,
        files: [HotFileEntry],
        folders: [HotFolderEntry],
        dataVersion: Int64? = nil
    ) {
        guard !files.isEmpty || !folders.isEmpty else { return }
        state.withLock { snap in
            if !files.isEmpty {
                var list = snap.filesBySource[sourceID] ?? []
                var positions = snap.filePositionsBySource[sourceID] ?? [:]
                list.reserveCapacity(list.count + files.count)
                for file in files {
                    if let idx = positions[file.fileID], idx < list.count {
                        list[idx] = file
                    } else {
                        positions[file.fileID] = list.count
                        list.append(file)
                    }
                    snap.revokedFiles.removeValue(forKey: file.fileID)
                }
                snap.filesBySource[sourceID] = list
                snap.filePositionsBySource[sourceID] = positions
            }
            if !folders.isEmpty {
                var list = snap.foldersBySource[sourceID] ?? []
                var positions = snap.folderPositionsBySource[sourceID] ?? [:]
                list.reserveCapacity(list.count + folders.count)
                for folder in folders {
                    if let idx = positions[folder.relativePath], idx < list.count {
                        list[idx] = folder
                    } else {
                        positions[folder.relativePath] = list.count
                        list.append(folder)
                    }
                }
                snap.foldersBySource[sourceID] = list
                snap.folderPositionsBySource[sourceID] = positions
            }
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
    }

    func updateFileStatuses(sourceID: String, updates: [HotFileStatusUpdate], dataVersion: Int64? = nil) {
        guard !updates.isEmpty else { return }
        state.withLock { snap in
            guard var list = snap.filesBySource[sourceID],
                  var positions = snap.filePositionsBySource[sourceID] else { return }
            for update in updates {
                guard let idx = positions[update.fileID], idx < list.count else { continue }
                if update.status == .denied {
                    let lastIdx = list.count - 1
                    if idx != lastIdx {
                        let moved = list[lastIdx]
                        list[idx] = moved
                        positions[moved.fileID] = idx
                    }
                    list.removeLast()
                    positions.removeValue(forKey: update.fileID)
                } else {
                    list[idx].status = update.status
                    list[idx].detail = update.detail
                    if let indexedAt = update.indexedAt { list[idx].indexedAt = indexedAt }
                    if let indexedMtime = update.indexedMtime { list[idx].indexedMtime = indexedMtime }
                    if let mtime = update.mtime { list[idx].mtime = mtime }
                }
            }
            snap.filesBySource[sourceID] = list
            snap.filePositionsBySource[sourceID] = positions
            if let dataVersion { snap.lastDataVersion = dataVersion }
        }
    }

    public func markFileDenied(_ fileID: Int64, dataVersion: Int64? = nil) {
        state.withLock { snap in
            for sourceID in Array(snap.filePositionsBySource.keys) {
                guard var positions = snap.filePositionsBySource[sourceID],
                      let idx = positions.removeValue(forKey: fileID),
                      var list = snap.filesBySource[sourceID],
                      idx < list.count else { continue }
                let lastIdx = list.count - 1
                if idx != lastIdx {
                    let moved = list[lastIdx]
                    list[idx] = moved
                    positions[moved.fileID] = idx
                }
                list.removeLast()
                snap.filesBySource[sourceID] = list
                snap.filePositionsBySource[sourceID] = positions
                break
            }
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

    // MARK: - Sub-5ms Folder Search

    public func searchFolders(_ request: SearchRequest) -> [SearchResult] {
        guard request.includesFolders else { return [] }
        let term = String(request.query.prefix(512))
            .trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            .lowercased()
        guard !term.isEmpty else { return [] }

        let snapshot = state.withLock { $0 }
        let folderPrefix = request.folderPrefix
        let hiddenDependencies = SearchPresentation.dependencyDirectories.filter {
            !SearchPresentation.explicitlyRequests($0, query: term)
        }

        struct RankedFolder {
            var fullPath: String
            var sourceID: String
            var sourceName: String
            var sourceKind: SourceKind
            var availability: SourceAvailability
            var exactMatch: Bool
            var matchOffset: Int
            var nameLength: Int
        }

        var matches: [RankedFolder] = []
        let sourceIDs: [String]
        if let scoped = request.sourceID {
            sourceIDs = [scoped]
        } else {
            sourceIDs = Array(snapshot.sources.keys)
        }

        for sourceID in sourceIDs {
            guard let source = snapshot.sources[sourceID], !source.paused,
                  let folders = snapshot.foldersBySource[sourceID], !folders.isEmpty else { continue }
            let basePath = source.path == "/" ? "" : source.path
            for folder in folders {
                guard let range = folder.lowerName.range(of: term) else { continue }
                let fullPath = folder.relativePath.isEmpty
                    ? source.path
                    : (basePath.isEmpty ? "/" + folder.relativePath : basePath + "/" + folder.relativePath)
                if let folderPrefix, !fullPath.hasPrefix(folderPrefix) { continue }
                if !hiddenDependencies.isEmpty && !folder.lowerRelativePath.isEmpty {
                    let wrapped = "/" + folder.lowerRelativePath + "/"
                    if hiddenDependencies.contains(where: { wrapped.contains("/" + $0 + "/") }) {
                        continue
                    }
                }
                let exactMatch = folder.lowerName == term
                let offset = folder.lowerName.distance(from: folder.lowerName.startIndex, to: range.lowerBound)
                matches.append(RankedFolder(
                    fullPath: fullPath,
                    sourceID: source.id,
                    sourceName: source.name,
                    sourceKind: source.kind,
                    availability: source.availability,
                    exactMatch: exactMatch,
                    matchOffset: offset,
                    nameLength: folder.name.count
                ))
            }
        }

        matches.sort { lhs, rhs in
            if lhs.exactMatch != rhs.exactMatch { return lhs.exactMatch }
            if lhs.matchOffset != rhs.matchOffset { return lhs.matchOffset < rhs.matchOffset }
            if lhs.nameLength != rhs.nameLength { return lhs.nameLength < rhs.nameLength }
            return lhs.fullPath < rhs.fullPath
        }

        let limit = min(100, max(1, request.limit))
        let visibleVerifyLimit = min(limit, 20)
        var results: [SearchResult] = []
        results.reserveCapacity(min(limit, matches.count))
        var liveChecks = 0

        for match in matches {
            if match.availability != .offline && match.sourceKind != .network && results.count < visibleVerifyLimit && liveChecks < 40 {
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

    // MARK: - Sub-5ms Filename & Path Search

    func searchFiles(_ request: SearchRequest) -> HotFileSearchOutput {
        let query = String(request.query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512))
        let limit = max(1, min(100, request.limit))
        let snapshot = state.withLock { $0 }

        let loweredQuery = query.lowercased()
        let literal = Self.unquoted(loweredQuery)
        let folderPrefix = request.folderPrefix
        let extFilter = request.fileExtension.flatMap { $0.isEmpty ? nil : $0.lowercased() }
        let afterTimestamp = request.modifiedAfter?.timeIntervalSince1970
        let candidateIDSet = request.candidateFileIDs.map(Set.init)

        let hiddenDependencies = SearchPresentation.dependencyDirectories.filter {
            !SearchPresentation.explicitlyRequests($0, query: loweredQuery)
        }
        let hideDotNode = !SearchPresentation.explicitlyRequests(".node", query: loweredQuery)
        let hiddenSystemPrefixes = ["/.nofollow/", "/.resolve/", "/System/", "/Library/", "/Applications/"].filter {
            !loweredQuery.contains($0.lowercased())
        }

        let sourceIDs: [String]
        if let scoped = request.sourceID {
            sourceIDs = [scoped]
        } else {
            sourceIDs = Array(snapshot.sources.keys)
        }

        func passesFilters(_ entry: HotFileEntry, fullPath: String) -> Bool {
            if entry.status == .denied { return false }
            if let revokedAt = snapshot.revokedFiles[entry.fileID] {
                if let indexedAt = entry.indexedAt, indexedAt > revokedAt.timeIntervalSince1970 {
                    // Re-indexed after revocation.
                } else {
                    return false
                }
            }
            switch request.category {
            case .all: break
            case .documents: if !entry.isDocument { return false }
            case .other: if entry.isDocument { return false }
            }
            if let extFilter, entry.ext != extFilter { return false }
            if let afterTimestamp, entry.mtime < afterTimestamp { return false }
            if let candidateIDSet, !candidateIDSet.contains(entry.fileID) { return false }
            if let folderPrefix, !fullPath.hasPrefix(folderPrefix) { return false }

            let isExactFilename = !literal.isEmpty && entry.lowerName == literal
            if !isExactFilename {
                if hideDotNode && entry.ext == "node" { return false }
                if !hiddenDependencies.isEmpty {
                    let wrapped = "/" + entry.lowerRelativePath + "/"
                    for component in hiddenDependencies where wrapped.contains("/" + component + "/") {
                        return false
                    }
                }
                if !hiddenSystemPrefixes.isEmpty {
                    for prefix in hiddenSystemPrefixes where fullPath.hasPrefix(prefix) {
                        return false
                    }
                }
            }
            return true
        }

        func makeCandidate(_ entry: HotFileEntry, source: HotSourceEntry, fullPath: String, score: Double, kind: String, nameMatched: Bool) -> HotCandidate {
            let stale = entry.indexedMtime.map { abs($0 - entry.mtime) > 0.000001 } ?? false
            var result = SearchResult(
                fileID: entry.fileID,
                sourceID: source.id,
                sourceName: source.name,
                filename: entry.name,
                path: fullPath,
                fileExtension: entry.ext,
                modifiedAt: Date(timeIntervalSince1970: entry.mtime),
                indexedAt: entry.indexedAt.map { Date(timeIntervalSince1970: $0) },
                availability: source.availability,
                status: entry.status,
                detail: entry.detail,
                passages: [],
                score: score,
                matchKind: kind,
                isStale: stale,
                offlineContentAllowed: source.allowsOfflineContent
            )
            result.nameMatched = nameMatched
            return HotCandidate(result: result, sourceKind: source.kind)
        }

        // Empty query: recent files ordered by mtime DESC.
        if query.isEmpty {
            var recent: [(HotFileEntry, HotSourceEntry, String)] = []
            for sourceID in sourceIDs {
                guard let source = snapshot.sources[sourceID],
                      let files = snapshot.filesBySource[sourceID] else { continue }
                let basePath = source.path == "/" ? "" : source.path
                for entry in files {
                    let fullPath = basePath.isEmpty ? "/" + entry.relativePath : basePath + "/" + entry.relativePath
                    if passesFilters(entry, fullPath: fullPath) {
                        recent.append((entry, source, fullPath))
                    }
                }
            }
            recent.sort { lhs, rhs in
                if lhs.0.mtime != rhs.0.mtime { return lhs.0.mtime > rhs.0.mtime }
                return lhs.0.fileID < rhs.0.fileID
            }
            let cap = max(limit * 2, 40)
            let candidates = recent.prefix(cap).map { makeCandidate($0.0, source: $0.1, fullPath: $0.2, score: 0, kind: "Text match", nameMatched: false) }
            return HotFileSearchOutput(candidates: candidates, partialNameHitIDs: [])
        }

        if request.mode == .semantic {
            return HotFileSearchOutput(candidates: [], partialNameHitIDs: [])
        }

        let canExpand = request.mode != .exact && !query.contains("\"") && !query.contains("/") && !query.contains(".")
        let plan = SearchQueryPlan(query)
        let isMultiWord = canExpand && plan.groups.count > 1
        let explicitPath = query.contains("/") || SearchPresentation.dependencyDirectories.contains {
            SearchPresentation.explicitlyRequests($0, query: loweredQuery)
        }
        let foldedLiteral = Self.foldForMatching(literal)
        let exactTokens = Self.tokenize(foldedLiteral)
        let foldedGroups: [[String]] = plan.groups.map { group in
            group.map { Self.foldForMatching($0) }
        }
        let groupNeedles: [String] = foldedGroups.flatMap { group in
            group.map { term in
                let stem = Self.simpleStem(term)
                return stem.count >= 3 ? stem : term
            }
        }
        let exactNeedles = exactTokens.map(String.init)
        let hasAlphanumeric = literal.contains(where: { $0.isLetter || $0.isNumber })
        guard hasAlphanumeric else {
            return HotFileSearchOutput(candidates: [], partialNameHitIDs: [])
        }

        var candidates: [HotCandidate] = []
        var partialNameHitIDs = Set<Int64>()

        for sourceID in sourceIDs {
            guard let source = snapshot.sources[sourceID],
                  let files = snapshot.filesBySource[sourceID], !files.isEmpty else { continue }
            let basePath = source.path == "/" ? "" : source.path

            for entry in files {
                var totalScore: Double = 0
                var promotesName = false
                var matchedKind = "Filename match"
                var matchedAny = false

                // 1. Literal substring / exact filename match (preserves punctuation & mid-word substrings).
                if !literal.isEmpty {
                    if entry.lowerName == literal {
                        totalScore += 0.16 + 2.0 / 60.0
                        promotesName = true
                        matchedAny = true
                    } else if entry.lowerName.contains(literal) {
                        let prefixBonus = entry.lowerName.hasPrefix(literal) ? 0.015 : 0.0
                        totalScore += 0.08 + 1.5 / 60.0 + prefixBonus
                        promotesName = true
                        matchedAny = true
                    } else if explicitPath && entry.lowerRelativePath.contains(literal) {
                        totalScore += 0.08 + 1.5 / 60.0
                        promotesName = true
                        matchedAny = true
                    }
                }

                // 2. Token / query-plan matching (with zero-allocation quick pre-filter).
                if isMultiWord {
                    let mayMatch = matchedAny || groupNeedles.contains {
                        entry.foldedName.contains($0) || entry.foldedRelativePath.contains($0)
                    }
                    if mayMatch {
                        let nameTokens = Self.tokenize(entry.foldedName)
                        var nameGroupHits = 0
                        for group in foldedGroups {
                            if Self.tokensMatchGroup(nameTokens, fullText: entry.foldedName, group: group) {
                                nameGroupHits += 1
                            }
                        }

                        if nameGroupHits == foldedGroups.count {
                            totalScore += 0.10 + 3.0 / 60.0
                            promotesName = true
                            matchedKind = "Filename match"
                            matchedAny = true
                        } else {
                            let pathTokens = Self.tokenize(entry.foldedRelativePath)
                            var pathGroupHits = 0
                            for group in foldedGroups {
                                if Self.tokensMatchGroup(nameTokens, fullText: entry.foldedName, group: group)
                                    || Self.tokensMatchGroup(pathTokens, fullText: entry.foldedRelativePath, group: group) {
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
                                    partialNameHitIDs.insert(entry.fileID)
                                }
                                let coverage = Double(pathGroupHits) / Double(foldedGroups.count)
                                totalScore += (1.2 / 60.0) * coverage
                                matchedAny = true
                            }
                        }
                    }
                } else if canExpand, let group = foldedGroups.first {
                    let mayMatchName = groupNeedles.contains { entry.foldedName.contains($0) }
                    let mayMatchPath = !mayMatchName && groupNeedles.contains { entry.foldedRelativePath.contains($0) }
                    if mayMatchName {
                        let nameTokens = Self.tokenize(entry.foldedName)
                        if Self.tokensMatchGroup(nameTokens, fullText: entry.foldedName, group: group) {
                            totalScore += 0.10 + 3.0 / 60.0
                            promotesName = true
                            matchedKind = "Filename match"
                            matchedAny = true
                        }
                    }
                    if !promotesName && (mayMatchName || mayMatchPath) {
                        let pathTokens = Self.tokenize(entry.foldedRelativePath)
                        if Self.tokensMatchGroup(pathTokens, fullText: entry.foldedRelativePath, group: group) {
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
                    let mayMatch = matchedAny || exactNeedles.contains {
                        entry.foldedName.contains($0) || entry.foldedRelativePath.contains($0)
                    }
                    if mayMatch {
                        // Exact mode or punctuated/quoted query: check phrase/token match without synonym expansion.
                        let isPhrase = request.mode == .exact || (query.count >= 2 && query.first == "\"" && query.last == "\"")
                        let nameTokens = Self.tokenize(entry.foldedName)
                        let nameHit = isPhrase
                            ? Self.containsOrderedPhrase(nameTokens, phrase: exactTokens)
                            : exactTokens.contains { tok in nameTokens.contains { $0.hasPrefix(tok) } }
                        if nameHit {
                            totalScore += 0.10 + 3.0 / 60.0
                            promotesName = true
                            matchedKind = "Filename match"
                            matchedAny = true
                        } else {
                            let pathTokens = Self.tokenize(entry.foldedRelativePath)
                            let pathHit = isPhrase
                                ? Self.containsOrderedPhrase(pathTokens, phrase: exactTokens)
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
                }

                guard matchedAny else { continue }
                let fullPath = basePath.isEmpty ? "/" + entry.relativePath : basePath + "/" + entry.relativePath
                guard passesFilters(entry, fullPath: fullPath) else { continue }

                // Small tie-breaker favoring shorter filenames so exact/tight matches float cleanly.
                let lengthBonus = 0.005 / Double(max(1, entry.name.count))
                candidates.append(makeCandidate(
                    entry,
                    source: source,
                    fullPath: fullPath,
                    score: totalScore + lengthBonus,
                    kind: matchedKind,
                    nameMatched: promotesName
                ))
            }
        }

        candidates.sort { lhs, rhs in
            let lt = lhs.result.searchTier(query)
            let rt = rhs.result.searchTier(query)
            if lt != rt { return lt < rt }
            if abs(lhs.result.score - rhs.result.score) > 0.0000001 {
                return lhs.result.score > rhs.result.score
            }
            return lhs.result.fileID < rhs.result.fileID
        }

        // Preserve enough candidates for both namesOnly and multi-word content promotion.
        let cap = request.namesOnly ? max(limit * 2, 60) : max(limit * 6, 360)
        if candidates.count > cap {
            candidates = Array(candidates.prefix(cap))
        }
        return HotFileSearchOutput(candidates: candidates, partialNameHitIDs: partialNameHitIDs)
    }

    // MARK: - Tokenization Helpers

    private static func unquoted(_ value: String) -> String {
        if value.count >= 2, value.first == "\"", value.last == "\"" {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    private static func tokenize(_ text: String) -> [Substring] {
        text.split { !$0.isLetter && !$0.isNumber }
    }

    private static func tokensMatchGroup(_ tokens: [Substring], fullText: String, group: [String]) -> Bool {
        for term in group {
            if term.contains(" ") {
                if fullText.contains(term) { return true }
                continue
            }
            let stem = simpleStem(term)
            for token in tokens {
                if token.hasPrefix(term) { return true }
                if stem.count >= 3 && token.hasPrefix(stem) { return true }
            }
        }
        return false
    }

    private static func simpleStem(_ term: String) -> String {
        if term.count > 5 && term.hasSuffix("ing") { return String(term.dropLast(3)) }
        if term.count > 4 && term.hasSuffix("ies") { return String(term.dropLast(3)) + "y" }
        if term.count > 4 && term.hasSuffix("es") { return String(term.dropLast(2)) }
        if term.count > 4 && term.hasSuffix("ed") { return String(term.dropLast(2)) }
        if term.count > 4 && term.hasSuffix("s") { return String(term.dropLast(1)) }
        return term
    }

    private static func containsOrderedPhrase(_ tokens: [Substring], phrase: [Substring]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        if phrase.count == 1 {
            let target = phrase[0]
            return tokens.contains { $0 == target }
        }
        let maxStart = tokens.count - phrase.count
        for start in 0...maxStart {
            var allMatch = true
            for offset in 0..<phrase.count {
                if tokens[start + offset] != phrase[offset] {
                    allMatch = false
                    break
                }
            }
            if allMatch { return true }
        }
        return false
    }
}
