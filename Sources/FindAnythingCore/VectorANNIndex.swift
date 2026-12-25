import Foundation
import USearch

/// Disk-backed HNSW approximate nearest-neighbor index (USearch `i8`, cosine metric)
/// paired with SQLite's `vectors` table for two-stage retrieval (fast `i8` ANN candidates
/// followed by exact packed-vector rescoring). Confined to `SearchEngine`'s actor.
final class VectorANNIndex {
    private struct Metadata: Codable, Equatable {
        let formatVersion: Int
        let quantization: String
        let modelID: String
        let dimension: Int
        let count: Int
        let maxPassageID: Int64
        let vectorsRevision: Int64
        let vectorsDeletes: Int64
    }

    private struct DBVectorState: Equatable {
        let count: Int
        let revision: Int64
        let deletes: Int64
    }

    private static let formatVersion = 1
    private static let quantizationName = "i8"
    private static let connectivity: UInt32 = 16
    private static let flushThreshold = 4_096

    let databaseURL: URL
    let modelID: String
    let dimension: Int
    let readOnly: Bool
    let indexURL: URL
    let metaURL: URL

    private var index: USearchIndex?
    private var isReadOnlyView = false
    private var reservedCapacity = 0
    private var syncedRevision: Int64 = -1
    private var syncedDeletes: Int64 = -1
    private var syncedCount = 0
    private var syncedMaxPassageID: Int64 = 0
    private var unsavedInserts = 0

    init(databaseURL: URL, modelID: String, dimension: Int, readOnly: Bool) {
        self.databaseURL = databaseURL
        self.modelID = modelID
        self.dimension = dimension
        self.readOnly = readOnly
        let tag = Self.shortModelHash(modelID)
        let baseName = databaseURL.lastPathComponent
        let dir = databaseURL.deletingLastPathComponent()
        self.indexURL = dir.appendingPathComponent("\(baseName).\(tag).\(Self.quantizationName).usearch")
        self.metaURL = dir.appendingPathComponent("\(baseName).\(tag).\(Self.quantizationName).usearch.meta.json")
    }

    var currentCount: Int { syncedCount }

    /// Searches the USearch `i8` HNSW index for up to `count` approximate nearest passage IDs.
    /// Returns `nil` when the database lacks revision triggers or the index cannot be built,
    /// allowing the caller to fall back cleanly to `exactVectorCandidates`.
    func search(query: [Float], count: Int, database: Database) throws -> [Int64]? {
        guard dimension > 0, query.count == dimension, count > 0 else { return nil }
        guard let active = try ensureSynced(database: database) else {
            return syncedCount == 0 ? [] : nil
        }
        let targetCount = min(count, syncedCount)
        guard targetCount > 0 else { return [] }
        let start = Date()
        let (keys, _) = try active.search(vector: query, count: targetCount)
        database.recordTiming(
            stage: "vector ANN (USearch i8)",
            milliseconds: Date().timeIntervalSince(start) * 1000,
            rows: keys.count
        )
        return keys.map { Int64($0) }
    }

    /// Searches the USearch `i8` HNSW index while excluding a specific set of passage IDs
    /// (used to rescue other documents when one document's repeated passages crowd the top-K window).
    func filteredSearch(query: [Float], count: Int, excluding excludedIDs: Set<Int64>, database: Database) throws -> [Int64]? {
        guard dimension > 0, query.count == dimension, count > 0 else { return nil }
        guard let active = try ensureSynced(database: database) else {
            return syncedCount == 0 ? [] : nil
        }
        let targetCount = min(count, max(0, syncedCount - excludedIDs.count))
        guard targetCount > 0 else { return [] }
        let start = Date()
        let (keys, _) = try active.filteredSearch(vector: query, count: targetCount) { key in
            !excludedIDs.contains(Int64(key))
        }
        database.recordTiming(
            stage: "vector ANN filtered (USearch i8)",
            milliseconds: Date().timeIntervalSince(start) * 1000,
            rows: keys.count
        )
        return keys.map { Int64($0) }
    }

    /// Incrementally appends newly embedded passages right after they are committed to SQLite,
    /// avoiding a round-trip unpack from SQLite during Phase 3 backfill.
    func appendEncoded(_ items: [(id: Int64, vector: [Float])], database: Database) {
        guard !readOnly, dimension > 0, !items.isEmpty else { return }
        guard let state = try? readDBState(database: database) else { return }

        // If deletes or in-place updates occurred outside our view, defer to a clean rebuild on demand.
        if index != nil, (isReadOnlyView || syncedDeletes != state.deletes) {
            clearInMemory()
            return
        }

        do {
            if index == nil {
                // Fast start when indexing a fresh model from 0 vectors.
                guard state.count == items.count else { return }
                let fresh = try makeEmptyIndex()
                let cap = max(items.count, 1024)
                try fresh.reserve(UInt32(cap))
                var maxID: Int64 = 0
                for item in items where item.vector.count == dimension {
                    try fresh.add(key: UInt64(item.id), vector: item.vector)
                    if item.id > maxID { maxID = item.id }
                }
                self.index = fresh
                self.isReadOnlyView = false
                self.reservedCapacity = cap
                self.syncedRevision = state.revision
                self.syncedDeletes = state.deletes
                self.syncedCount = state.count
                self.syncedMaxPassageID = maxID
                self.unsavedInserts = items.count
                if unsavedInserts >= Self.flushThreshold {
                    try saveToDisk()
                }
                return
            }

            guard let active = index,
                  state.count == syncedCount + items.count else {
                clearInMemory()
                return
            }

            try ensureCapacity(forAdditional: items.count, on: active)
            var maxID = syncedMaxPassageID
            for item in items where item.vector.count == dimension {
                let key = UInt64(item.id)
                if try active.contains(key: key) {
                    _ = try active.remove(key: key)
                }
                try active.add(key: key, vector: item.vector)
                if item.id > maxID { maxID = item.id }
            }
            self.syncedRevision = state.revision
            self.syncedDeletes = state.deletes
            self.syncedCount = state.count
            self.syncedMaxPassageID = maxID
            self.unsavedInserts += items.count
            if unsavedInserts >= Self.flushThreshold {
                try saveToDisk()
            }
        } catch {
            clearInMemory()
        }
    }

    /// Persists any buffered incremental vector inserts to disk atomically.
    func flushIfDirty() {
        guard !readOnly, index != nil, !isReadOnlyView, unsavedInserts > 0 else { return }
        try? saveToDisk()
    }

    /// Removes the in-memory index and deletes sidecar files from disk immediately.
    /// Called on file/source revocation, removal, or exclusion purges so revoked vector data
    /// never lingers on disk.
    func purge() {
        clearInMemory()
        guard !readOnly else { return }
        removeSidecarFiles()
    }

    // MARK: - Sync & Persistence

    private func ensureSynced(database: Database) throws -> USearchIndex? {
        guard let state = try readDBState(database: database) else {
            return nil
        }
        if state.count == 0 {
            clearInMemory()
            syncedRevision = state.revision
            syncedDeletes = state.deletes
            syncedCount = 0
            syncedMaxPassageID = 0
            if !readOnly { removeSidecarFiles() }
            return nil
        }

        // Fast path: already in memory and aligned with SQLite triggers.
        if let active = index,
           syncedRevision == state.revision,
           syncedDeletes == state.deletes,
           syncedCount == state.count {
            return active
        }

        // Disk load / mmap path: reuse persisted sidecar when its metadata matches SQLite state.
        if let loaded = tryLoadMatchingSidecar(expected: state) {
            return loaded
        }

        // Incremental catch-up path: only new rows appended with higher passage IDs.
        if let active = index,
           !isReadOnlyView,
           syncedDeletes == state.deletes,
           state.revision > syncedRevision,
           state.count > syncedCount,
           try catchUpAppendOnly(active: active, target: state, database: database) {
            return active
        }

        // Full rebuild from SQLite `vectors` for the active modelID.
        return try rebuildFromSQLite(target: state, database: database)
    }

    private func readDBState(database: Database) throws -> DBVectorState? {
        guard database.hasStatsCounters, database.hasVectorRevisionTriggers else { return nil }
        guard let row = try database.rows("""
            SELECT
                COALESCE((SELECT count FROM vector_model_stats WHERE model=?), 0) AS cnt,
                COALESCE((SELECT count FROM table_stats WHERE name='vectors_revision'), 0) AS rev,
                COALESCE((SELECT count FROM table_stats WHERE name='vectors_deletes'), 0) AS del
            """, [.text(modelID)]).first else {
            return nil
        }
        return DBVectorState(
            count: Int(row.int("cnt")),
            revision: row.int("rev"),
            deletes: row.int("del")
        )
    }

    private func tryLoadMatchingSidecar(expected: DBVectorState) -> USearchIndex? {
        guard FileManager.default.fileExists(atPath: indexURL.path),
              let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(Metadata.self, from: data),
              meta.formatVersion == Self.formatVersion,
              meta.quantization == Self.quantizationName,
              meta.modelID == modelID,
              meta.dimension == dimension,
              meta.count == expected.count,
              meta.vectorsRevision == expected.revision,
              meta.vectorsDeletes == expected.deletes else {
            return nil
        }

        do {
            let loaded = try makeEmptyIndex()
            if readOnly {
                try loaded.view(path: indexURL.path)
                self.isReadOnlyView = true
                self.reservedCapacity = meta.count
            } else {
                try loaded.load(path: indexURL.path)
                self.isReadOnlyView = false
                self.reservedCapacity = max(meta.count, try loaded.count)
            }
            self.index = loaded
            self.syncedRevision = meta.vectorsRevision
            self.syncedDeletes = meta.vectorsDeletes
            self.syncedCount = meta.count
            self.syncedMaxPassageID = meta.maxPassageID
            self.unsavedInserts = 0
            return loaded
        } catch {
            if !readOnly { removeSidecarFiles() }
            return nil
        }
    }

    private func catchUpAppendOnly(active: USearchIndex, target: DBVectorState, database: Database) throws -> Bool {
        let deltaExpected = target.count - syncedCount
        guard deltaExpected > 0 else { return false }

        var cursor = syncedMaxPassageID
        var fetched: [(Int64, [Float])] = []
        fetched.reserveCapacity(min(deltaExpected, 4096))

        while true {
            try Task.checkCancellation()
            let rows = try database.rows(
                "SELECT passage_id, vector FROM vectors WHERE model=? AND passage_id>? ORDER BY passage_id LIMIT 2048",
                [.text(modelID), .integer(cursor)]
            )
            if rows.isEmpty { break }
            for row in rows {
                let id = row.int("passage_id")
                cursor = id
                guard let blob = row.data("vector") else { continue }
                let unpacked = SemanticEncoder.unpack(blob)
                if unpacked.count == dimension {
                    fetched.append((id, unpacked))
                }
            }
            if rows.count < 2048 { break }
        }

        guard fetched.count == deltaExpected else {
            // An insertion occurred at a passage_id <= syncedMaxPassageID; rebuild cleanly.
            return false
        }

        try ensureCapacity(forAdditional: fetched.count, on: active)
        for (id, vec) in fetched {
            let key = UInt64(id)
            if try active.contains(key: key) {
                _ = try active.remove(key: key)
            }
            try active.add(key: key, vector: vec)
        }
        self.syncedRevision = target.revision
        self.syncedDeletes = target.deletes
        self.syncedCount = target.count
        self.syncedMaxPassageID = cursor
        self.unsavedInserts += fetched.count
        if !readOnly {
            try? saveToDisk()
        }
        return true
    }

    private func rebuildFromSQLite(target: DBVectorState, database: Database) throws -> USearchIndex {
        let start = Date()
        let fresh = try makeEmptyIndex()
        var allocated = max(target.count, 16)
        try fresh.reserve(UInt32(allocated))

        var cursor: Int64 = 0
        var added = 0
        while true {
            try Task.checkCancellation()
            let rows = try database.rows(
                "SELECT passage_id, vector FROM vectors WHERE model=? AND passage_id>? ORDER BY passage_id LIMIT 2048",
                [.text(modelID), .integer(cursor)]
            )
            if rows.isEmpty { break }
            if added + rows.count > allocated {
                allocated = max(added + rows.count, allocated * 2)
                try fresh.reserve(UInt32(allocated))
            }
            for row in rows {
                let id = row.int("passage_id")
                cursor = id
                guard let blob = row.data("vector") else { continue }
                let unpacked = SemanticEncoder.unpack(blob)
                guard unpacked.count == dimension else { continue }
                try fresh.add(key: UInt64(id), vector: unpacked)
                added += 1
            }
            if rows.count < 2048 { break }
        }

        self.index = fresh
        self.isReadOnlyView = false
        self.reservedCapacity = max(allocated, added)
        self.syncedRevision = target.revision
        self.syncedDeletes = target.deletes
        self.syncedCount = target.count
        self.syncedMaxPassageID = cursor
        self.unsavedInserts = 0

        database.recordTiming(
            stage: "vector ANN build (USearch i8)",
            milliseconds: Date().timeIntervalSince(start) * 1000,
            rows: added
        )

        if !readOnly {
            try? saveToDisk()
        }
        return fresh
    }

    private func makeEmptyIndex() throws -> USearchIndex {
        try USearchIndex.make(
            metric: .cos,
            dimensions: UInt32(dimension),
            connectivity: Self.connectivity,
            quantization: .i8
        )
    }

    private func ensureCapacity(forAdditional incoming: Int, on active: USearchIndex) throws {
        let needed = try active.count + incoming
        if needed <= reservedCapacity { return }
        let next = max(needed, max(reservedCapacity * 2, 1024))
        try active.reserve(UInt32(next))
        reservedCapacity = next
    }

    private func saveToDisk() throws {
        guard !readOnly, let active = index, !isReadOnlyView else { return }
        let fm = FileManager.default
        let tmpIndexURL = indexURL.appendingPathExtension("tmp.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmpIndexURL) }

        try active.save(path: tmpIndexURL.path)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpIndexURL.path)
        if fm.fileExists(atPath: indexURL.path) {
            _ = try fm.replaceItemAt(indexURL, withItemAt: tmpIndexURL)
        } else {
            try fm.moveItem(at: tmpIndexURL, to: indexURL)
        }

        let meta = Metadata(
            formatVersion: Self.formatVersion,
            quantization: Self.quantizationName,
            modelID: modelID,
            dimension: dimension,
            count: syncedCount,
            maxPassageID: syncedMaxPassageID,
            vectorsRevision: syncedRevision,
            vectorsDeletes: syncedDeletes
        )
        let encoded = try JSONEncoder().encode(meta)
        try encoded.write(to: metaURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaURL.path)
        unsavedInserts = 0
    }

    private func clearInMemory() {
        index = nil
        isReadOnlyView = false
        reservedCapacity = 0
        syncedRevision = -1
        syncedDeletes = -1
        syncedCount = 0
        syncedMaxPassageID = 0
        unsavedInserts = 0
    }

    private func removeSidecarFiles() {
        let fm = FileManager.default
        try? fm.removeItem(at: metaURL)
        try? fm.removeItem(at: indexURL)
    }

    static func shortModelHash(_ value: String) -> String {
        // Deterministic FNV-1a 64-bit hash so sidecar filenames stay short and filesystem-safe.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
