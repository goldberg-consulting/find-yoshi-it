import Foundation

private struct PendingExtractionJob: Sendable {
    let fileID: Int64
    let relativePath: String
    let original: URL
    let oldContentID: Int64?
    let oldFingerprint: String?
    let attempts: Int64
    let extractionFamily: String
    let extractor: String
    let ocr: Bool
    let root: URL
}

private struct ContentKey: Hashable, Sendable {
    let fingerprint: String
    let extractor: String
}

private enum ReadOutcome: Sendable {
    case read(ReadForIndexingResult)
    case failed(Error)
}

private enum ExtractionOutcome: Sendable {
    case extracted(ExtractionResult, FileStamp)
    case failed(Error)
}

private struct DirectoryListResult: Sendable {
    let relative: String
    let url: URL
    let outcome: Result<[DirectoryEntry]?, Error>
}

private struct ExistingFileInfo {
    let id: Int64
    let size: Int64
    let mtime: Double
    let ctime: Double
    let status: String
    let indexedAt: Double?
    let indexedMtime: Double?
    let detail: String?
    let extractor: String?
}

private struct PreparedFileEntry {
    let relative: String
    let url: URL
    let stamp: FileStamp?
}

private struct DiscoveryOutcome {
    let discovered: Int
    let complete: Bool
    let scanError: String?
    let generation: String
}

/// Off-actor helpers so bounded TaskGroups execute genuinely outside SearchEngine's actor.
private enum IndexingWorkers {
    static func listBatch(
        _ directories: [(relative: String, url: URL)],
        root: URL,
        matcher: ExclusionMatcher,
        noIndexCache: NoIndexDirectoryCache,
        concurrency: Int
    ) async throws -> [DirectoryListResult] {
        guard !directories.isEmpty else { return [] }
        if directories.count == 1 {
            let item = directories[0]
            let worker = Task.detached(priority: .utility) { () -> DirectoryListResult in
                do {
                    let entries = try LocalFiles.listRespectingNoIndex(
                        item.url,
                        root: root,
                        excluding: matcher,
                        relativePrefix: item.relative,
                        noIndexCache: noIndexCache
                    )
                    return DirectoryListResult(relative: item.relative, url: item.url, outcome: .success(entries))
                } catch {
                    return DirectoryListResult(relative: item.relative, url: item.url, outcome: .failure(error))
                }
            }
            return [await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })]
        }
        let limit = max(1, min(concurrency, directories.count))
        return try await withThrowingTaskGroup(of: (Int, DirectoryListResult).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < directories.count else { return }
                let index = nextIndex
                let item = directories[index]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let entries = try LocalFiles.listRespectingNoIndex(
                            item.url,
                            root: root,
                            excluding: matcher,
                            relativePrefix: item.relative,
                            noIndexCache: noIndexCache
                        )
                        return (index, DirectoryListResult(relative: item.relative, url: item.url, outcome: .success(entries)))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (index, DirectoryListResult(relative: item.relative, url: item.url, outcome: .failure(error)))
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var results = Array<DirectoryListResult?>(repeating: nil, count: directories.count)
            while let (index, outcome) = try await group.next() {
                results[index] = outcome
                submitNext()
            }
            return results.compactMap { $0 }
        }
    }

    static func readBatch(_ jobs: [PendingExtractionJob], concurrency: Int) async throws -> [Int64: ReadOutcome] {
        guard !jobs.isEmpty else { return [:] }
        let limit = max(1, min(concurrency, jobs.count))
        return try await withThrowingTaskGroup(of: (Int64, ReadOutcome).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < jobs.count else { return }
                let job = jobs[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let result = try LocalFiles.readForIndexing(job.original, root: job.root)
                        return (job.fileID, .read(result))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (job.fileID, .failed(error))
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var outcomes: [Int64: ReadOutcome] = [:]
            outcomes.reserveCapacity(jobs.count)
            while let (fileID, outcome) = try await group.next() {
                outcomes[fileID] = outcome
                submitNext()
            }
            return outcomes
        }
    }

    static func extractBatch(
        _ items: [(key: ContentKey, job: PendingExtractionJob, read: ReadForIndexingResult)],
        concurrency: Int
    ) async throws -> [ContentKey: ExtractionOutcome] {
        guard !items.isEmpty else { return [:] }
        let limit = max(1, min(concurrency, items.count))
        return try await withThrowingTaskGroup(of: (ContentKey, ExtractionOutcome).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < items.count else { return }
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let extractor = DocumentExtractor()
                        let result: ExtractionResult
                        let stamp: FileStamp
                        switch item.read.payload {
                        case .inMemory(let data):
                            result = try extractor.extract(data: data, fileName: item.job.original.lastPathComponent, performOCR: item.job.ocr)
                            stamp = item.read.stamp
                        case .streamed:
                            let snapshot = try LocalFiles.snapshot(item.job.original, root: item.job.root)
                            defer { try? FileManager.default.removeItem(at: snapshot.url.deletingLastPathComponent()) }
                            guard snapshot.hash == item.read.hash else {
                                throw DatabaseError(message: "File changed while preparing extraction; it will be retried.")
                            }
                            result = try extractor.extract(url: snapshot.url, performOCR: item.job.ocr)
                            stamp = snapshot.stamp
                        }
                        guard stamp == (try FileStamp.read(item.job.original)) else {
                            throw DatabaseError(message: "File changed during extraction; the existing indexed version was retained.")
                        }
                        return (item.key, .extracted(result, stamp))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (item.key, .failed(error))
                    }
                }
            }
            for _ in 0..<limit { submitNext() }
            var outcomes: [ContentKey: ExtractionOutcome] = [:]
            outcomes.reserveCapacity(items.count)
            while let (key, outcome) = try await group.next() {
                outcomes[key] = outcome
                submitNext()
            }
            return outcomes
        }
    }
}

extension SearchEngine {
    /// Full scan (Phase 1 discovery + Phase 2 text/OCR extraction + Phase 3 vector backfill).
    @discardableResult
    public func scan(sourceID: String, verifyAll: Bool = false, scopes requestedScopes: [String]? = nil, progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async throws -> Bool {
        guard !activeScans.contains(sourceID) else { return false }
        let row = try rawSource(sourceID)
        guard row.int("paused") == 0 else { return false }
        guard let root = try probe(row) else { throw DatabaseError(message: "The source is offline or inaccessible. Its existing index has been retained.") }
        activeScans.insert(sourceID)
        scanExclusions[sourceID] = decodeExclusions(row.string("exclusions"))
        defer {
            activeScans.remove(sourceID)
            scanExclusions.removeValue(forKey: sourceID)
            pendingScanScopes.removeValue(forKey: sourceID)
            priorityScanScopes.removeValue(forKey: sourceID)
        }
        do {
            let discovery = try await runDiscoveryPhase(
                sourceID: sourceID,
                row: row,
                root: root,
                verifyAll: verifyAll,
                requestedScopes: requestedScopes,
                progress: progress
            )
            let processed = try await runEnrichmentPhase(
                sourceID: sourceID,
                root: root,
                generation: discovery.generation,
                discovered: discovery.discovered,
                progress: progress
            )
            try finalizeSource(
                sourceID: sourceID,
                complete: discovery.complete,
                scanError: discovery.scanError
            )
            await progress(IndexProgress(sourceID: sourceID, phase: discovery.complete ? "Up to date" : "Scan incomplete", discovered: discovery.discovered, processed: processed))
        } catch {
            handleScanError(sourceID: sourceID, error: error)
            throw error
        }
        return true
    }

    /// Phase 1 only: fast metadata-only directory discovery & reconciliation so filenames and folders
    /// across multiple sources become searchable immediately before Phase 2/3 extraction & embeddings run.
    @discardableResult
    public func discover(sourceID: String, verifyAll: Bool = false, scopes requestedScopes: [String]? = nil, progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async throws -> Bool {
        guard !activeScans.contains(sourceID) else { return false }
        let row = try rawSource(sourceID)
        guard row.int("paused") == 0 else { return false }
        guard let root = try probe(row) else { throw DatabaseError(message: "The source is offline or inaccessible. Its existing index has been retained.") }
        activeScans.insert(sourceID)
        scanExclusions[sourceID] = decodeExclusions(row.string("exclusions"))
        defer {
            activeScans.remove(sourceID)
            scanExclusions.removeValue(forKey: sourceID)
            pendingScanScopes.removeValue(forKey: sourceID)
            priorityScanScopes.removeValue(forKey: sourceID)
        }
        do {
            let discovery = try await runDiscoveryPhase(
                sourceID: sourceID,
                row: row,
                root: root,
                verifyAll: verifyAll,
                requestedScopes: requestedScopes,
                progress: progress
            )
            try database.transaction {
                try database.execute("DELETE FROM scan_directories WHERE source_id=?", [.text(sourceID)])
                try database.execute(
                    "UPDATE sources SET scan_generation=NULL,scan_scopes=NULL,scan_incomplete=?,last_error=? WHERE id=?",
                    [.integer(discovery.complete ? 0 : 1), discovery.complete ? .null : .text(discovery.scanError ?? "The scan was incomplete; missing files were retained."), .text(sourceID)]
                )
            }
            try syncHotSource(sourceID)
        } catch {
            handleScanError(sourceID: sourceID, error: error)
            throw error
        }
        return true
    }

    /// Phase 2 & 3 only: runs queued text extraction, OCR, and vector backfill for an already-discovered source.
    @discardableResult
    public func enrich(sourceID: String, progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async throws -> Bool {
        guard !activeScans.contains(sourceID) else { return false }
        let row = try rawSource(sourceID)
        guard row.int("paused") == 0 else { return false }
        guard let root = try probe(row) else { throw DatabaseError(message: "The source is offline or inaccessible. Its existing index has been retained.") }
        activeScans.insert(sourceID)
        scanExclusions[sourceID] = decodeExclusions(row.string("exclusions"))
        defer {
            activeScans.remove(sourceID)
            scanExclusions.removeValue(forKey: sourceID)
        }
        let wasIncomplete = row.int("scan_incomplete") != 0
        let priorError = row.optionalString("last_error")
        let discovered = Int(try database.rows("SELECT COUNT(*) AS count FROM files WHERE source_id=?", [.text(sourceID)]).first?.int("count") ?? 0)
        do {
            try database.execute("UPDATE sources SET availability='scanning' WHERE id=?", [.text(sourceID)])
            try syncHotSource(sourceID)
            let processed = try await runEnrichmentPhase(
                sourceID: sourceID,
                root: root,
                generation: nil,
                discovered: discovered,
                progress: progress
            )
            try finalizeSource(sourceID: sourceID, complete: !wasIncomplete, scanError: priorError)
            await progress(IndexProgress(sourceID: sourceID, phase: !wasIncomplete ? "Up to date" : "Scan incomplete", discovered: discovered, processed: processed))
        } catch {
            handleScanError(sourceID: sourceID, error: error)
            throw error
        }
        return true
    }

    private func handleScanError(sourceID: String, error: Error) {
        if let row = try? rawSource(sourceID) {
            if error is CancellationError {
                try? database.execute("UPDATE sources SET availability='paused',paused=1 WHERE id=?", [.text(sourceID)])
            } else if row.string("availability") != "offline" {
                try? database.execute("UPDATE sources SET availability='error',last_error=? WHERE id=?", [.text(error.localizedDescription), .text(sourceID)])
            }
            try? syncHotSource(sourceID)
        }
    }

    private func finalizeSource(sourceID: String, complete: Bool, scanError: String?) throws {
        let fresh = try rawSource(sourceID)
        try database.transaction {
            if complete {
                try database.execute(
                    "UPDATE sources SET availability=?,last_scan=?,last_error=NULL,scan_generation=NULL,scan_scopes=NULL,scan_incomplete=0 WHERE id=?",
                    [.text(fresh.int("paused") == 1 ? "paused" : "online"), .real(Date().timeIntervalSince1970), .text(sourceID)]
                )
            } else {
                try database.execute(
                    "UPDATE sources SET availability='error',last_error=?,scan_generation=NULL,scan_scopes=NULL,scan_incomplete=0 WHERE id=?",
                    [.text(scanError ?? "The scan was incomplete; missing files were retained."), .text(sourceID)]
                )
            }
            try database.execute("DELETE FROM scan_directories WHERE source_id=?", [.text(sourceID)])
        }
        try syncHotSource(sourceID)
    }

    private func runDiscoveryPhase(
        sourceID: String,
        row: SQLRow,
        root: URL,
        verifyAll: Bool,
        requestedScopes: [String]?,
        progress: @escaping @Sendable (IndexProgress) async -> Void
    ) async throws -> DiscoveryOutcome {
        // Interrupted scoped scans restart as a full reconciliation; full scans retain their durable frontier.
        let interruptedScopedScan = row.optionalString("scan_scopes") != nil
        var scopes = ChangeJournal.minimalScopes((verifyAll || interruptedScopedScan || row.optionalString("scan_generation") != nil) ? [""] : (requestedScopes ?? [""]))
        if scopes != [""] {
            scopes = ChangeJournal.minimalScopes(scopes.map { scope in
                var candidate = scope
                while !candidate.isEmpty {
                    var directory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: root.appendingPathComponent(candidate).path, isDirectory: &directory), directory.boolValue { break }
                    candidate = (candidate as NSString).deletingLastPathComponent
                }
                return candidate
            })
        }
        let generation = (verifyAll || interruptedScopedScan || requestedScopes != nil ? nil : row.optionalString("scan_generation")) ?? UUID().uuidString
        let continuing = row.optionalString("scan_generation") == generation
        var discovered = continuing ? Int(try database.rows("SELECT COUNT(*) AS count FROM files WHERE source_id=? AND generation=?", [.text(sourceID), .text(generation)]).first?.int("count") ?? 0) : 0
        var complete = !continuing || row.int("scan_incomplete") == 0
        var scanError: String?
        let indexRoot = databaseURL.deletingLastPathComponent().standardizedFileURL.path
        let sourceHasExistingFiles = try !database.rows("SELECT 1 FROM files WHERE source_id=? LIMIT 1", [.text(sourceID)]).isEmpty
        let listConcurrency = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))

        try database.transaction {
            try database.execute("UPDATE sources SET availability='scanning',last_error=NULL WHERE id=?", [.text(sourceID)])
            if !continuing {
                try database.execute("DELETE FROM scan_directories WHERE source_id=?", [.text(sourceID)])
                for scope in scopes where !IgnoreRules.isSkippedSystemPath(scope) && !IgnoreRules.shouldIgnore(relativePath: scope) {
                    try database.execute("INSERT INTO scan_directories(source_id,relative_path) VALUES(?,?)", [.text(sourceID), .text(scope)])
                }
                try database.execute("UPDATE sources SET scan_scopes=?,scan_generation=?,scan_incomplete=0 WHERE id=?", [scopes == [""] ? .null : .text("scoped"), .text(generation), .text(sourceID)])
            } else {
                // Prune any skipped system, installable/cache, or excluded directories left behind in a resumed frontier.
                let resumeMatcher = ExclusionMatcher(patterns: try cachedExclusions(sourceID))
                let pending = try database.rows("SELECT relative_path FROM scan_directories WHERE source_id=? AND done=0", [.text(sourceID)])
                for pendingRow in pending {
                    let relative = pendingRow.string("relative_path")
                    if IgnoreRules.isSkippedSystemPath(relative) || resumeMatcher.matchesRelativePath(relative) {
                        try database.execute("DELETE FROM scan_directories WHERE source_id=? AND relative_path=?", [.text(sourceID), .text(relative)])
                    }
                }
            }
        }
        try syncHotSource(sourceID)

        let skippedBundleExtensions: Set<String> = ["app", "framework", "bundle", "xpc", "appex"]
        let noIndexCache = NoIndexDirectoryCache()

        // Phase 1: Batched parallel directory discovery with a single SQLite commit per batch.
        while true {
            try checkScan(sourceID)
            let batchDirs = try nextScanDirectories(sourceID, limit: 16)
            guard !batchDirs.isEmpty else { break }

            let exclusions = try cachedExclusions(sourceID)
            let matcher = ExclusionMatcher(patterns: exclusions)
            var skippedDirs: [String] = []
            var dirItems: [(relative: String, url: URL)] = []
            dirItems.reserveCapacity(batchDirs.count)
            for relative in batchDirs {
                let url = relative.isEmpty ? root : root.appendingPathComponent(relative, isDirectory: true)
                if IgnoreRules.isSkippedSystemPath(relative)
                    || IgnoreRules.isSkippedSystemPath(url.path)
                    || matcher.matchesRelativePath(relative) {
                    skippedDirs.append(relative)
                } else {
                    dirItems.append((relative: relative, url: url))
                }
            }

            let listed = try await IndexingWorkers.listBatch(
                dirItems,
                root: root,
                matcher: matcher,
                noIndexCache: noIndexCache,
                concurrency: listConcurrency
            )
            try checkScan(sourceID)

            // Re-read exclusions in case settings changed while off-actor listing ran.
            let currentExclusions = try cachedExclusions(sourceID)
            let currentMatcher = currentExclusions == exclusions ? matcher : ExclusionMatcher(patterns: currentExclusions)

            var foldersToUpsert: [(relative: String, name: String)] = []
            var subdirsToQueue: [String] = []
            var filesToObserve: [PreparedFileEntry] = []
            var completedDirs: [String] = skippedDirs
            var failedDirs: [(relative: String, error: Error)] = []

            for item in listed {
                switch item.outcome {
                case .failure(let error):
                    if error is CancellationError { throw CancellationError() }
                    failedDirs.append((item.relative, error))
                    completedDirs.append(item.relative)
                case .success(let entries):
                    guard let entries else {
                        completedDirs.append(item.relative)
                        continue
                    }
                    if !currentMatcher.matchesRelativePath(item.relative) {
                        foldersToUpsert.append((item.relative, item.url.lastPathComponent))
                    }
                    for entry in entries {
                        let name = entry.url.lastPathComponent
                        let path = item.relative.isEmpty ? name : item.relative + "/" + name
                        guard !entry.isSymlink,
                              !IgnoreRules.isSkippedSystemPath(path),
                              !IgnoreRules.isSkippedSystemPath(entry.url.path),
                              !currentMatcher.matchesChild(name: name, relativePath: path) else { continue }
                        // Never index the app's own database, WAL or caches when its parent is selected.
                        if entry.url.path == indexRoot || entry.url.path.hasPrefix(indexRoot + "/") { continue }
                        if entry.isDirectory {
                            let ext = entry.url.pathExtension.lowercased()
                            guard !skippedBundleExtensions.contains(ext) else { continue }
                            subdirsToQueue.append(path)
                        } else if entry.isRegular {
                            filesToObserve.append(PreparedFileEntry(relative: path, url: entry.url, stamp: entry.stamp))
                        }
                    }
                    completedDirs.append(item.relative)
                }
            }

            // Handle any directory enumeration errors cleanly.
            for failure in failedDirs {
                complete = false
                try database.execute("UPDATE sources SET scan_incomplete=1 WHERE id=?", [.text(sourceID)])
                scanError = "Could not enumerate \(failure.relative.isEmpty ? root.lastPathComponent : failure.relative): \(failure.error.localizedDescription)"
                if LocalFiles.permissionError(failure.error) {
                    if failure.relative.isEmpty { try revokeSource(sourceID) }
                    else { try revokeScope(sourceID, relative: failure.relative) }
                }
            }

            // Batch-prefetch existing file metadata in chunks of 400 (0 SELECTs for initial scans).
            var existingByPath: [String: ExistingFileInfo] = [:]
            if sourceHasExistingFiles && !filesToObserve.isEmpty {
                existingByPath.reserveCapacity(filesToObserve.count)
                for start in stride(from: 0, to: filesToObserve.count, by: 400) {
                    let slice = filesToObserve[start..<min(start + 400, filesToObserve.count)]
                    let placeholders = slice.map { _ in "?" }.joined(separator: ",")
                    let args: [SQLValue] = [.text(sourceID)] + slice.map { .text($0.relative) }
                    let rows = try database.rows("""
                        SELECT f.id,f.relative_path,f.size,f.mtime,f.ctime,f.status,f.indexed_at,f.indexed_mtime,f.detail,c.extractor
                        FROM files f LEFT JOIN contents c ON c.id=f.content_id
                        WHERE f.source_id=? AND f.relative_path IN (\(placeholders))
                        """, args)
                    for r in rows {
                        existingByPath[r.string("relative_path")] = ExistingFileInfo(
                            id: r.int("id"),
                            size: r.int("size"),
                            mtime: r.double("mtime"),
                            ctime: r.double("ctime"),
                            status: r.string("status"),
                            indexedAt: r.date("indexed_at")?.timeIntervalSince1970,
                            indexedMtime: r.date("indexed_mtime")?.timeIntervalSince1970,
                            detail: r.optionalString("detail"),
                            extractor: r.optionalString("extractor")
                        )
                    }
                }
            }

            // Commit folders, new subdirectories, observed files, and done=1 marks in batched transactions (<= 1,000 files per commit).
            let chunkSize = 1000
            let totalFileChunks = max(1, (filesToObserve.count + chunkSize - 1) / chunkSize)
            var discoveredFileIDs: [Int64] = []
            discoveredFileIDs.reserveCapacity(filesToObserve.count)

            for chunkIndex in 0..<totalFileChunks {
                try checkScan(sourceID)
                let start = chunkIndex * chunkSize
                let end = min(start + chunkSize, filesToObserve.count)
                let isFirstChunk = chunkIndex == 0
                let isLastChunk = chunkIndex == totalFileChunks - 1

                try database.transaction {
                    if isFirstChunk {
                        for folder in foldersToUpsert {
                            try database.execute("""
                                INSERT INTO folders(source_id,relative_path,name,generation) VALUES(?,?,?,?)
                                ON CONFLICT(source_id,relative_path) DO UPDATE SET generation=excluded.generation,name=excluded.name
                                """, [.text(sourceID), .text(folder.relative), .text(folder.name), .text(generation)])
                        }
                        for subdir in subdirsToQueue {
                            try database.execute("INSERT OR IGNORE INTO scan_directories(source_id,relative_path) VALUES(?,?)", [.text(sourceID), .text(subdir)])
                        }
                    }

                    if start < end {
                        for item in filesToObserve[start..<end] {
                            do {
                                let fileID = try observeInTransaction(
                                    item.url,
                                    stamp: item.stamp,
                                    relative: item.relative,
                                    sourceID: sourceID,
                                    generation: generation,
                                    verifyAll: verifyAll,
                                    existing: existingByPath[item.relative]
                                )
                                discoveredFileIDs.append(fileID)
                                discovered += 1
                            } catch {
                                complete = false
                                scanError = error.localizedDescription
                                try database.execute("UPDATE sources SET scan_incomplete=1 WHERE id=?", [.text(sourceID)])
                            }
                        }
                    }

                    if isLastChunk {
                        for doneRelative in completedDirs {
                            try database.execute("UPDATE scan_directories SET done=1 WHERE source_id=? AND relative_path=?", [.text(sourceID), .text(doneRelative)])
                        }
                    }
                }
            }

            hotIndex.refreshCounts(for: sourceID, from: database, clearedRevokedIDs: discoveredFileIDs)

            let reportedPath = batchDirs.first ?? ""
            await progress(IndexProgress(sourceID: sourceID, phase: "Discovering files", discovered: discovered, processed: 0, currentPath: reportedPath))
            await Task.yield()
        }

        try checkScan(sourceID)
        // A failed or partial enumeration cannot turn into deletion, even when a mount remains present.
        if complete {
            guard let _ = try probe(try rawSource(sourceID)) else { throw DatabaseError(message: "Source disconnected during reconciliation. Nothing was deleted.") }
            try database.transaction {
                for scope in scopes {
                    try database.execute("DELETE FROM folders WHERE source_id=? AND generation<>? AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(generation), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")])
                    try database.execute("DELETE FROM files WHERE source_id=? AND generation<>? AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(generation), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")])
                }
                try cleanOrphans()
            }
            try database.execute("UPDATE sources SET availability='scanning' WHERE id=?", [.text(sourceID)])
            try hotIndex.reloadSource(sourceID, from: database)
        }
        return DiscoveryOutcome(discovered: discovered, complete: complete, scanError: scanError, generation: generation)
    }

    private func runEnrichmentPhase(
        sourceID: String,
        root: URL,
        generation: String?,
        discovered: Int,
        progress: @escaping @Sendable (IndexProgress) async -> Void
    ) async throws -> Int {
        var processed = 0
        // Phase 2: Parallel extraction outside the actor with batched SQLite commits. OCR is its own lower-priority pass.
        let processorCount = ProcessInfo.processInfo.activeProcessorCount
        for phase in ["text", "ocr"] {
            let isOCR = phase == "ocr"
            if isOCR, !(try source(sourceID).ocrEnabled) { continue }
            let batchSize = isOCR ? 10 : 25
            let workerCount = isOCR ? min(3, max(2, processorCount / 4)) : min(6, max(4, processorCount / 2))
            var cursor: Int64 = 0
            while true {
                try checkScan(sourceID)
                let batch: [SQLRow]
                if let generation {
                    batch = try database.rows("""
                        SELECT f.*,j.phase,j.attempts FROM jobs j JOIN files f ON f.id=j.file_id
                        WHERE f.source_id=? AND j.phase=? AND j.retry_at<=? AND f.generation=? AND f.id>?
                        ORDER BY f.id LIMIT ?
                        """, [.text(sourceID), .text(phase), .real(Date().timeIntervalSince1970), .text(generation), .integer(cursor), .integer(Int64(batchSize))])
                } else {
                    batch = try database.rows("""
                        SELECT f.*,j.phase,j.attempts FROM jobs j JOIN files f ON f.id=j.file_id
                        WHERE f.source_id=? AND j.phase=? AND j.retry_at<=? AND f.id>?
                        ORDER BY f.id LIMIT ?
                        """, [.text(sourceID), .text(phase), .real(Date().timeIntervalSince1970), .integer(cursor), .integer(Int64(batchSize))])
                }
                guard !batch.isEmpty else { break }
                cursor = batch.last!.int("id")
                let currentPath = batch.first?.string("relative_path") ?? ""
                await progress(IndexProgress(sourceID: sourceID, phase: isOCR ? "Recognizing scanned text" : "Indexing documents", discovered: discovered, processed: processed, currentPath: currentPath))
                processed += try await processBatch(batch, root: root, sourceID: sourceID, ocr: isOCR, concurrency: workerCount)
                await Task.yield()
            }
        }
        // Phase 3: Decoupled cross-file vector embedding pass with no artificial throttling.
        try await backfillVectors(sourceID: sourceID, progress: progress, discovered: discovered, processed: processed)
        return processed
    }

    /// Move changed subtrees ahead of an active full scan, including folders it
    /// already visited. The durable change journal remains authoritative until
    /// a completed reconciliation acknowledges its batch.
    public func prioritizeScanScopes(sourceID: String, scopes: [String]) throws {
        guard activeScans.contains(sourceID), try rawSource(sourceID).optionalString("scan_scopes") == nil else { return }
        pendingScanScopes[sourceID] = ChangeJournal.minimalScopes((pendingScanScopes[sourceID] ?? []) + scopes)
    }

    private func cachedExclusions(_ sourceID: String) throws -> [String] {
        if let cached = scanExclusions[sourceID] { return cached }
        let exclusions = try source(sourceID).exclusions
        scanExclusions[sourceID] = exclusions
        return exclusions
    }

    private func nextScanDirectories(_ sourceID: String, limit: Int) throws -> [String] {
        if let changed = pendingScanScopes.removeValue(forKey: sourceID) {
            try database.transaction {
                for scope in changed {
                    try database.execute("UPDATE scan_directories SET done=0 WHERE source_id=? AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")])
                    try database.execute("INSERT OR IGNORE INTO scan_directories(source_id,relative_path) VALUES(?,?)", [.text(sourceID), .text(scope)])
                }
            }
            priorityScanScopes[sourceID] = ChangeJournal.minimalScopes((priorityScanScopes[sourceID] ?? []) + changed)
        }
        while let scope = priorityScanScopes[sourceID]?.first {
            if let next = try database.rows("SELECT relative_path FROM scan_directories WHERE source_id=? AND done=0 AND (?='' OR relative_path=? OR substr(relative_path,1,length(?))=?) ORDER BY length(relative_path),relative_path LIMIT 1", [.text(sourceID), .text(scope), .text(scope), .text(scope + "/"), .text(scope + "/")]).first {
                return [next.string("relative_path")]
            }
            priorityScanScopes[sourceID]?.removeFirst()
        }
        let rows = try database.rows(
            "SELECT relative_path FROM scan_directories WHERE source_id=? AND done=0 ORDER BY CASE WHEN relative_path='Documents' OR relative_path LIKE 'Documents/%' THEN 0 WHEN relative_path='Desktop' OR relative_path LIKE 'Desktop/%' THEN 1 ELSE 2 END,length(relative_path),relative_path LIMIT ?",
            [.text(sourceID), .integer(Int64(max(1, limit)))]
        )
        return rows.map { $0.string("relative_path") }
    }

    func checkScan(_ id: String) throws {
        try Task.checkCancellation()
        if try rawSource(id).int("paused") == 1 { throw CancellationError() }
    }

    private func observeInTransaction(
        _ url: URL,
        stamp cachedStamp: FileStamp?,
        relative: String,
        sourceID: String,
        generation: String,
        verifyAll: Bool,
        existing: ExistingFileInfo?
    ) throws -> Int64 {
        let stamp = try cachedStamp ?? FileStamp.read(url)
        let mtime = stamp.modified.timeIntervalSince1970
        let ctime = stamp.changed.timeIntervalSince1970
        let ext = url.pathExtension.lowercased()
        let isDocument = SearchPresentation.isDocument(extension: ext)
        let name = url.lastPathComponent
        let supported = !SearchPresentation.isDependencyPath(relative) && (DocumentExtractor.supportedExtensions.contains(ext) || ["readme", "license", "makefile", "dockerfile", "gemfile", ".gitignore"].contains(name.lowercased()))
        let changed = existing == nil || existing!.size != stamp.size || abs(existing!.mtime - mtime) > 0.000001 || abs(existing!.ctime - ctime) > 0.000001
        let needsRetry = ["failed", "denied", "queued"].contains(existing?.status ?? "") || (supported && existing?.status == "unsupported")
        let versionChanged = existing?.extractor.map { !$0.hasPrefix(DocumentExtractor.version + ":" + ext + ":") } ?? false

        if let existing, !changed && !verifyAll && !needsRetry && !versionChanged {
            // Fast path: unchanged file only updates its generation stamp without firing FTS triggers.
            try database.execute("UPDATE files SET generation=?,is_document=? WHERE id=?", [.text(generation), .integer(isDocument ? 1 : 0), .integer(existing.id)])
            if existing.status == "needsOCR" {
                try database.execute("INSERT OR IGNORE INTO jobs(file_id,phase) VALUES(?,'ocr')", [.integer(existing.id)])
            }
            return existing.id
        }

        let initialStatus = supported ? "queued" : "unsupported"
        let initialDetail: String? = supported ? nil : "Content unsupported; filename and metadata are searchable."
        try database.execute("""
            INSERT INTO files(source_id,relative_path,name,ext,is_document,size,mtime,ctime,generation,status,detail) VALUES(?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(source_id,relative_path) DO UPDATE SET is_document=excluded.is_document,size=excluded.size,mtime=excluded.mtime,ctime=excluded.ctime,generation=excluded.generation
            """, [
                .text(sourceID), .text(relative), .text(name), .text(ext), .integer(isDocument ? 1 : 0),
                .integer(stamp.size), .real(mtime), .real(ctime), .text(generation), .text(initialStatus),
                initialDetail.map(SQLValue.text) ?? .null
            ])
        let fileID = existing?.id ?? database.lastID
        if supported && (changed || verifyAll || needsRetry || versionChanged) {
            if changed || verifyAll || existing?.status == "unsupported" {
                try database.execute("UPDATE files SET status='queued',detail=NULL WHERE id=?", [.integer(fileID)])
            }
            try database.execute(
                "INSERT INTO jobs(file_id,phase) VALUES(?,'text') ON CONFLICT(file_id) DO UPDATE SET phase=CASE WHEN ?=1 THEN 'text' ELSE jobs.phase END,retry_at=CASE WHEN ?=1 THEN 0 ELSE jobs.retry_at END",
                [.integer(fileID), .integer(changed || verifyAll ? 1 : 0), .integer(changed || verifyAll ? 1 : 0)]
            )
        } else if existing?.status == "needsOCR" {
            try database.execute("INSERT OR IGNORE INTO jobs(file_id,phase) VALUES(?,'ocr')", [.integer(fileID)])
        }

        return fileID
    }

    private func processBatch(_ rows: [SQLRow], root: URL, sourceID: String, ocr: Bool, concurrency: Int) async throws -> Int {
        let initialExclusions = try cachedExclusions(sourceID)
        var jobs: [PendingExtractionJob] = []
        jobs.reserveCapacity(rows.count)
        var excludedIDs: [Int64] = []
        for row in rows {
            let fileID = row.int("id")
            let relative = row.string("relative_path")
            if LocalFiles.excluded(relative, patterns: initialExclusions) {
                excludedIDs.append(fileID)
                continue
            }
            let original = root.appendingPathComponent(relative)
            let family = DocumentExtractor.version + ":" + original.pathExtension.lowercased() + ":"
            jobs.append(PendingExtractionJob(
                fileID: fileID,
                relativePath: relative,
                original: original,
                oldContentID: row.optionalInt("content_id").map(Int64.init),
                oldFingerprint: row.optionalString("fingerprint"),
                attempts: row.int("attempts"),
                extractionFamily: family,
                extractor: family + (ocr ? "ocr" : "text"),
                ocr: ocr,
                root: root
            ))
        }
        if !excludedIDs.isEmpty {
            try database.transaction {
                for id in excludedIDs {
                    try database.execute("DELETE FROM files WHERE id=?", [.integer(id)])
                }
            }
            for id in excludedIDs { hotIndex.markFileDenied(id) }
            hotIndex.refreshCounts(for: sourceID, from: database)
        }
        guard !jobs.isEmpty else { return rows.count }

        // Stage A: Stream and SHA-256 hash files in parallel outside the actor (in memory for <= 8 MiB).
        let readOutcomes = try await IndexingWorkers.readBatch(jobs, concurrency: concurrency)
        try checkScan(sourceID)

        // Stage B: Resolve fingerprint cache hits on the actor before extracting or creating any temp files.
        enum PlannedAction {
            case unchanged(status: String, detail: String?, stamp: FileStamp)
            case cached(contentID: Int64, status: String, detail: String?, hash: String, stamp: FileStamp)
            case extract(key: ContentKey, read: ReadForIndexingResult)
            case failed(Error)
        }

        var actions: [Int64: PlannedAction] = [:]
        actions.reserveCapacity(jobs.count)
        var uniqueToExtract: [(key: ContentKey, job: PendingExtractionJob, read: ReadForIndexingResult)] = []
        var queuedKeys = Set<ContentKey>()

        for job in jobs {
            guard let outcome = readOutcomes[job.fileID] else { continue }
            switch outcome {
            case .failed(let error):
                actions[job.fileID] = .failed(error)
            case .read(let readResult):
                // Preserve an already OCR-enriched version when a full byte verification finds no changes.
                if !ocr, readResult.hash == job.oldFingerprint, let oldContentID = job.oldContentID,
                   let old = try database.rows("SELECT status,detail,extractor FROM contents WHERE id=?", [.integer(oldContentID)]).first,
                   old.string("extractor").hasPrefix(job.extractionFamily) {
                    actions[job.fileID] = .unchanged(status: old.string("status"), detail: old.optionalString("detail"), stamp: readResult.stamp)
                    continue
                }
                if let cached = try database.rows("SELECT id,status,detail FROM contents WHERE fingerprint=? AND extractor=?", [.text(readResult.hash), .text(job.extractor)]).first {
                    actions[job.fileID] = .cached(
                        contentID: cached.int("id"),
                        status: cached.string("status"),
                        detail: cached.optionalString("detail"),
                        hash: readResult.hash,
                        stamp: readResult.stamp
                    )
                    continue
                }
                let key = ContentKey(fingerprint: readResult.hash, extractor: job.extractor)
                actions[job.fileID] = .extract(key: key, read: readResult)
                if queuedKeys.insert(key).inserted {
                    uniqueToExtract.append((key: key, job: job, read: readResult))
                }
            }
        }

        // Stage C: Extract uncached unique documents in parallel off the actor.
        let extractionOutcomes = try await IndexingWorkers.extractBatch(uniqueToExtract, concurrency: concurrency)
        try checkScan(sourceID)

        // Stage D: Commit the entire batch in a single SQLite transaction.
        let currentExclusions = try cachedExclusions(sourceID)
        var permissionDeniedIDs: [Int64] = []
        var hotUpdates: [HotFileStatusUpdate] = []
        hotUpdates.reserveCapacity(jobs.count)
        let now = Date().timeIntervalSince1970

        try database.transaction {
            for job in jobs {
                guard let action = actions[job.fileID] else { continue }
                // Source settings may change while extraction runs; never resurrect excluded or removed content.
                guard !LocalFiles.excluded(job.relativePath, patterns: currentExclusions),
                      try !database.rows("SELECT id FROM files WHERE id=?", [.integer(job.fileID)]).isEmpty else {
                    continue
                }

                func recordFailure(_ error: Error) throws {
                    if LocalFiles.permissionError(error) {
                        permissionDeniedIDs.append(job.fileID)
                    } else {
                        let delay = min(86400.0, 30 * pow(2, Double(min(12, job.attempts))))
                        try database.execute("UPDATE files SET status='failed',detail=? WHERE id=?", [.text(error.localizedDescription), .integer(job.fileID)])
                        try database.execute("UPDATE jobs SET attempts=attempts+1,retry_at=? WHERE file_id=?", [.real(now + delay), .integer(job.fileID)])
                        hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: .failed, detail: error.localizedDescription))
                    }
                }

                switch action {
                case .failed(let error):
                    try recordFailure(error)

                case .unchanged(let status, let detail, let stamp):
                    let mtime = stamp.modified.timeIntervalSince1970
                    try database.execute(
                        "UPDATE files SET status=?,detail=?,mtime=?,indexed_mtime=? WHERE id=?",
                        [.text(status), detail.map(SQLValue.text) ?? .null, .real(mtime), .real(mtime), .integer(job.fileID)]
                    )
                    if status == "needsOCR" {
                        try database.execute("UPDATE jobs SET phase='ocr',attempts=0,retry_at=0 WHERE file_id=?", [.integer(job.fileID)])
                    } else {
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                    }
                    hotUpdates.append(HotFileStatusUpdate(
                        fileID: job.fileID,
                        status: ContentStatus(rawValue: status) ?? .indexed,
                        detail: detail,
                        indexedMtime: mtime,
                        mtime: mtime
                    ))

                case .cached(let contentID, let status, let detail, let hash, let stamp):
                    // Confirm cached content row still exists inside this transaction.
                    guard try !database.rows("SELECT id FROM contents WHERE id=?", [.integer(contentID)]).isEmpty else {
                        try recordFailure(DatabaseError(message: "Cached content changed during indexing; retrying."))
                        continue
                    }
                    let mtime = stamp.modified.timeIntervalSince1970
                    try database.execute(
                        "UPDATE files SET content_id=?,fingerprint=?,status=?,detail=?,indexed_at=?,indexed_mtime=?,mtime=?,size=? WHERE id=?",
                        [.integer(contentID), .text(hash), .text(status), detail.map(SQLValue.text) ?? .null, .real(now), .real(mtime), .real(mtime), .integer(stamp.size), .integer(job.fileID)]
                    )
                    if status == "needsOCR" && !ocr {
                        try database.execute("UPDATE jobs SET phase='ocr',attempts=0,retry_at=0 WHERE file_id=?", [.integer(job.fileID)])
                    } else {
                        try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                    }
                    if let previousID = job.oldContentID, previousID != contentID {
                        try database.execute("DELETE FROM contents WHERE id=? AND NOT EXISTS(SELECT 1 FROM files WHERE content_id=?)", [.integer(previousID), .integer(previousID)])
                    }
                    hotUpdates.append(HotFileStatusUpdate(
                        fileID: job.fileID,
                        status: ContentStatus(rawValue: status) ?? .indexed,
                        detail: detail,
                        indexedAt: now,
                        indexedMtime: mtime,
                        mtime: mtime
                    ))

                case .extract(let key, let readResult):
                    guard let extracted = extractionOutcomes[key] else { continue }
                    switch extracted {
                    case .failed(let error):
                        try recordFailure(error)
                    case .extracted(let result, let stamp):
                        if result.status == .failed || result.status == .locked {
                            try database.execute("UPDATE files SET status=?,detail=? WHERE id=?", [.text(result.status.rawValue), result.detail.map(SQLValue.text) ?? .null, .integer(job.fileID)])
                            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                            hotUpdates.append(HotFileStatusUpdate(fileID: job.fileID, status: result.status, detail: result.detail))
                            continue
                        }
                        let contentID: Int64
                        if let current = try database.rows("SELECT id FROM contents WHERE fingerprint=? AND extractor=?", [.text(readResult.hash), .text(job.extractor)]).first {
                            contentID = current.int("id")
                        } else {
                            try database.execute("INSERT INTO contents(fingerprint,extractor,status,detail) VALUES(?,?,?,?)", [.text(readResult.hash), .text(job.extractor), .text(result.status.rawValue), result.detail.map(SQLValue.text) ?? .null])
                            contentID = database.lastID
                            for (ordinal, passage) in result.passages.enumerated() {
                                try database.execute(
                                    "INSERT INTO passages(content_id,ordinal,text,location,page,line,sheet,cell) VALUES(?,?,?,?,?,?,?,?)",
                                    [.integer(contentID), .integer(Int64(ordinal)), .text(passage.text), .text(passage.location), passage.page.map { .integer(Int64($0)) } ?? .null, passage.line.map { .integer(Int64($0)) } ?? .null, passage.sheet.map(SQLValue.text) ?? .null, passage.cell.map(SQLValue.text) ?? .null]
                                )
                            }
                        }
                        let mtime = stamp.modified.timeIntervalSince1970
                        try database.execute(
                            "UPDATE files SET content_id=?,fingerprint=?,status=?,detail=?,indexed_at=?,indexed_mtime=?,mtime=?,size=? WHERE id=?",
                            [.integer(contentID), .text(readResult.hash), .text(result.status.rawValue), result.detail.map(SQLValue.text) ?? .null, .real(now), .real(mtime), .real(mtime), .integer(stamp.size), .integer(job.fileID)]
                        )
                        if result.status == .needsOCR && !ocr {
                            try database.execute("UPDATE jobs SET phase='ocr',attempts=0,retry_at=0 WHERE file_id=?", [.integer(job.fileID)])
                        } else {
                            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(job.fileID)])
                        }
                        if let previousID = job.oldContentID, previousID != contentID {
                            try database.execute("DELETE FROM contents WHERE id=? AND NOT EXISTS(SELECT 1 FROM files WHERE content_id=?)", [.integer(previousID), .integer(previousID)])
                        }
                        hotUpdates.append(HotFileStatusUpdate(
                            fileID: job.fileID,
                            status: result.status,
                            detail: result.detail,
                            indexedAt: now,
                            indexedMtime: mtime,
                            mtime: mtime
                        ))
                    }
                }
            }
        }

        hotIndex.updateFileStatuses(sourceID: sourceID, updates: hotUpdates, dataVersion: try? database.dataVersion())
        hotIndex.refreshCounts(for: sourceID, from: database)

        for deniedID in permissionDeniedIDs {
            try revokeFile(deniedID)
        }
        return rows.count
    }

    private func backfillVectors(sourceID: String, progress: @escaping @Sendable (IndexProgress) async -> Void, discovered: Int, processed: Int) async throws {
        guard encoder.isAvailable else { return }
        defer { vectorIndex.flushIfDirty() }
        var cursor: Int64 = 0
        var count = 0
        while true {
            try checkScan(sourceID)
            let batch = try database.rows("""
                SELECT p.id, p.text,
                    (SELECT f.name FROM files f WHERE f.content_id=p.content_id AND f.source_id=? AND f.status<>'denied' ORDER BY f.id LIMIT 1) AS file_name
                FROM passages p WHERE p.id>? AND EXISTS(SELECT 1 FROM files f WHERE f.content_id=p.content_id AND f.source_id=? AND f.status<>'denied')
                AND NOT EXISTS(SELECT 1 FROM vectors v WHERE v.passage_id=p.id AND v.model=?) ORDER BY p.id LIMIT 256
                """, [.text(sourceID), .integer(cursor), .text(sourceID), .text(encoder.modelID)])
            guard !batch.isEmpty else { break }
            let inputs = batch.map { EmbeddingInput(id: $0.int("id"), text: $0.string("text"), title: $0.optionalString("file_name")) }
            let encoded = try await embeddingWorkers.encode(inputs, preferBoundedCoreMLConcurrency: encoder.backend == .coreMLBGE)
            try checkScan(sourceID)
            // Content can be removed or access revoked while workers run. Validate
            // ownership for the entire batch in one query before attaching vectors.
            let matching = encoded.filter { $0.modelID == encoder.modelID }
            var committedForANN: [(id: Int64, vector: [Float])] = []
            if !matching.isEmpty {
                committedForANN.reserveCapacity(matching.count)
                try database.transaction {
                    let placeholders = matching.map { _ in "?" }.joined(separator: ",")
                    let idArgs = matching.map { SQLValue.integer($0.id) }
                    let validRows = try database.rows("""
                        SELECT DISTINCT p.id FROM passages p
                        JOIN files f ON f.content_id=p.content_id
                        WHERE f.source_id=? AND f.status<>'denied' AND p.id IN (\(placeholders))
                        """, [.text(sourceID)] + idArgs)
                    let validIDs = Set(validRows.map { $0.int("id") })
                    for passage in matching where validIDs.contains(passage.id) {
                        try database.execute("""
                            INSERT INTO vectors(passage_id,model,vector) VALUES(?,?,?)
                            ON CONFLICT(passage_id) DO UPDATE SET model=excluded.model,vector=excluded.vector
                            """, [.integer(passage.id), .text(passage.modelID), .blob(passage.data)])
                        committedForANN.append((id: passage.id, vector: passage.vector))
                        count += 1
                    }
                }
                if !committedForANN.isEmpty {
                    vectorIndex.appendEncoded(committedForANN, database: database)
                }
            }
            cursor = batch.last!.int("id")
            await progress(IndexProgress(sourceID: sourceID, phase: "Indexing meaning · \(count) passages", discovered: discovered, processed: processed))
            await Task.yield()
        }
    }

    func revokeFile(_ fileID: Int64) throws {
        try database.transaction {
            try database.execute("UPDATE files SET content_id=NULL,fingerprint=NULL,status='denied',detail='Access revoked; cached content removed.' WHERE id=?", [.integer(fileID)])
            try database.execute("DELETE FROM jobs WHERE file_id=?", [.integer(fileID)])
            try cleanOrphans()
        }
        vectorIndex.purge()
        hotIndex.releaseIdleConnections()
        try database.purgeDeletedText()
        hotIndex.markFileDenied(fileID, dataVersion: try? database.dataVersion())
        hotIndex.reloadCounts(from: database)
    }

    private func revokeScope(_ sourceID: String, relative: String) throws {
        try database.transaction {
            try database.execute("DELETE FROM folders WHERE source_id=? AND (relative_path=? OR substr(relative_path,1,length(?))=?)", [.text(sourceID), .text(relative), .text(relative + "/"), .text(relative + "/")])
            try database.execute("UPDATE files SET content_id=NULL,fingerprint=NULL,status='denied',detail='Access revoked; cached content removed.' WHERE source_id=? AND substr(relative_path,1,length(?))=?", [.text(sourceID), .text(relative + "/"), .text(relative + "/")])
            try database.execute("DELETE FROM jobs WHERE file_id IN (SELECT id FROM files WHERE source_id=? AND status='denied')", [.text(sourceID)])
            try cleanOrphans()
        }
        vectorIndex.purge()
        hotIndex.releaseIdleConnections()
        try database.purgeDeletedText()
        try hotIndex.reloadSource(sourceID, from: database)
    }
}
