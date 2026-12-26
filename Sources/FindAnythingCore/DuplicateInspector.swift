import CryptoKit
import Darwin
import Foundation

/// High-level classification of a verified duplicate group.
public enum DuplicateDisposition: String, Codable, Sendable, CaseIterable {
    /// Two or more distinct physical copies exist in primary (non-backup) locations.
    case redundant
    /// Exactly one primary copy exists and the other copy/copies live in backup locations by design.
    case backedUpByDesign
    /// All copies live inside backup locations (two or more copies within backups).
    case backupOnlyRedundant
}

/// Physical storage relationship discovered via live read-only macOS `lstat` / `fcntl` probing.
public enum DuplicateStorageRelation: String, Codable, Sendable {
    /// Distinct physical blocks on disk; removing this copy reclaims real space.
    case independent
    /// Shares `(st_dev, st_ino)` with another kept copy; removing one link frees 0 bytes.
    case hardLink
    /// Distinct inode on the same APFS volume sharing physical extents (`F_LOG2PHYS_EXT`); removing frees 0 local bytes.
    case apfsClone
    /// Cloud-evicted / dataless placeholder (`SF_DATALESS`); occupies 0 local bytes (reclaims cloud quota instead).
    case cloudPlaceholder
    /// File was unreachable or source was offline during probing; logical size comes from the index.
    case unavailable
}

/// Informational Phase 1 preview of the safest reconciliation action for a copy (no mutations performed).
public enum DuplicateSuggestedAction: String, Codable, Sendable {
    case keepPrimary
    case keepBackup
    case trashRedundant
    case apfsCloneCandidate
    case noLocalSavings
}

/// One canonical file location within a verified duplicate group.
public struct DuplicateCopy: Identifiable, Codable, Sendable, Equatable {
    public var id: String { path }
    public let fileID: Int64
    public let sourceID: String
    public let sourceName: String
    public let sourceKind: SourceKind
    public let sourceRole: SourceRole
    public let path: String
    public let filename: String
    public let fileExtension: String
    public let logicalSize: Int64
    public let allocatedLocalBytes: Int64
    public let modifiedAt: Date
    public let isBackup: Bool
    public let isRecommendedSurvivor: Bool
    public let storageRelation: DuplicateStorageRelation
    public let volumeID: UInt64?
    public let inode: UInt64?
    public let firstPhysicalBlockOffset: Int64?
    public let suggestedAction: DuplicateSuggestedAction

    public init(
        fileID: Int64,
        sourceID: String,
        sourceName: String,
        sourceKind: SourceKind,
        sourceRole: SourceRole,
        path: String,
        filename: String,
        fileExtension: String,
        logicalSize: Int64,
        allocatedLocalBytes: Int64,
        modifiedAt: Date,
        isBackup: Bool,
        isRecommendedSurvivor: Bool,
        storageRelation: DuplicateStorageRelation,
        volumeID: UInt64? = nil,
        inode: UInt64? = nil,
        firstPhysicalBlockOffset: Int64? = nil,
        suggestedAction: DuplicateSuggestedAction
    ) {
        self.fileID = fileID
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.sourceKind = sourceKind
        self.sourceRole = sourceRole
        self.path = path
        self.filename = filename
        self.fileExtension = fileExtension
        self.logicalSize = logicalSize
        self.allocatedLocalBytes = allocatedLocalBytes
        self.modifiedAt = modifiedAt
        self.isBackup = isBackup
        self.isRecommendedSurvivor = isRecommendedSurvivor
        self.storageRelation = storageRelation
        self.volumeID = volumeID
        self.inode = inode
        self.firstPhysicalBlockOffset = firstPhysicalBlockOffset
        self.suggestedAction = suggestedAction
    }
}

/// A set of byte-identical files (verified by full SHA-256) with APFS/hardlink/backup-aware reclaim estimates.
public struct DuplicateGroup: Identifiable, Codable, Sendable, Equatable {
    public var id: String { fingerprint }
    public let fingerprint: String
    public let displayName: String
    public let fileExtension: String
    public let logicalFileSize: Int64
    public let copies: [DuplicateCopy]
    public let disposition: DuplicateDisposition
    public let primaryCopyCount: Int
    public let backupCopyCount: Int
    /// Logical bytes of redundant non-backup copies (or extra backup copies if backup-only).
    public let grossReclaimableBytes: Int64
    /// True local allocated bytes freed by removing redundant non-backup copies (excludes hard links, APFS clones, cloud placeholders, and network copies).
    public let localReclaimableBytes: Int64
    /// Logical bytes reclaimable on network shares or cloud-evicted placeholders.
    public let cloudOrNetworkReclaimableBytes: Int64
    public let apfsCloneCount: Int
    public let hardLinkCount: Int
    public let cloudPlaceholderCount: Int

    public var survivor: DuplicateCopy? { copies.first(where: \.isRecommendedSurvivor) ?? copies.first }
}

/// Configurable bounds for read-only duplicate analysis.
public struct DuplicateScanOptions: Codable, Sendable, Equatable {
    public var minimumFileSize: Int64
    public var includeUnfingerprintedFiles: Bool
    public var hashBudgetFiles: Int
    public var maxCandidateSizeBuckets: Int
    public var maxGroups: Int
    public var sourceID: String?
    public var skipCloudEvicted: Bool
    public var additionalBackupPathPrefixes: [String]

    public init(
        minimumFileSize: Int64 = 1_048_576,
        includeUnfingerprintedFiles: Bool = true,
        hashBudgetFiles: Int = 2_000,
        maxCandidateSizeBuckets: Int = 2_500,
        maxGroups: Int = 500,
        sourceID: String? = nil,
        skipCloudEvicted: Bool = true,
        additionalBackupPathPrefixes: [String] = []
    ) {
        self.minimumFileSize = max(1, minimumFileSize)
        self.includeUnfingerprintedFiles = includeUnfingerprintedFiles
        self.hashBudgetFiles = max(0, hashBudgetFiles)
        self.maxCandidateSizeBuckets = max(1, maxCandidateSizeBuckets)
        self.maxGroups = max(1, maxGroups)
        self.sourceID = sourceID
        self.skipCloudEvicted = skipCloudEvicted
        self.additionalBackupPathPrefixes = additionalBackupPathPrefixes
    }
}

/// Progress update emitted during duplicate analysis.
public struct DuplicateScanProgress: Sendable, Equatable {
    public let phase: String
    public let completed: Int
    public let total: Int

    public init(phase: String, completed: Int, total: Int) {
        self.phase = phase
        self.completed = completed
        self.total = total
    }

    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

/// A single duplicate file pair belonging to a `DuplicateFolderPair`.
public struct DuplicateFolderPairItem: Identifiable, Codable, Sendable, Equatable {
    public var id: String { "\(groupFingerprint)|\(redundantCopy.path)" }
    public let groupFingerprint: String
    public let displayName: String
    public let fileExtension: String
    public let keepCopy: DuplicateCopy
    public let redundantCopy: DuplicateCopy
    public let localReclaimableBytes: Int64
    public let grossReclaimableBytes: Int64
    public let cloudOrNetworkReclaimableBytes: Int64
    public let disposition: DuplicateDisposition

    public init(
        groupFingerprint: String,
        displayName: String,
        fileExtension: String,
        keepCopy: DuplicateCopy,
        redundantCopy: DuplicateCopy,
        localReclaimableBytes: Int64,
        grossReclaimableBytes: Int64,
        cloudOrNetworkReclaimableBytes: Int64,
        disposition: DuplicateDisposition
    ) {
        self.groupFingerprint = groupFingerprint
        self.displayName = displayName
        self.fileExtension = fileExtension
        self.keepCopy = keepCopy
        self.redundantCopy = redundantCopy
        self.localReclaimableBytes = localReclaimableBytes
        self.grossReclaimableBytes = grossReclaimableBytes
        self.cloudOrNetworkReclaimableBytes = cloudOrNetworkReclaimableBytes
        self.disposition = disposition
    }
}

/// Aggregated duplicate folder pair (either an exact directory pair or a rolled-up duplicated subtree pair).
public struct DuplicateFolderPair: Identifiable, Codable, Sendable, Equatable {
    public var id: String { "\(keepFolder)|\(redundantFolder)" }
    public let keepFolder: String
    public let redundantFolder: String
    public let isSameFolder: Bool
    public let items: [DuplicateFolderPairItem]
    public let fileCount: Int
    public let groupCount: Int
    public let localReclaimableBytes: Int64
    public let grossReclaimableBytes: Int64
    public let cloudOrNetworkReclaimableBytes: Int64
    public let disposition: DuplicateDisposition
    public let apfsCloneCount: Int
    public let hardLinkCount: Int
    public let cloudPlaceholderCount: Int

    public init(
        keepFolder: String,
        redundantFolder: String,
        isSameFolder: Bool,
        items: [DuplicateFolderPairItem],
        fileCount: Int,
        groupCount: Int,
        localReclaimableBytes: Int64,
        grossReclaimableBytes: Int64,
        cloudOrNetworkReclaimableBytes: Int64,
        disposition: DuplicateDisposition,
        apfsCloneCount: Int,
        hardLinkCount: Int,
        cloudPlaceholderCount: Int
    ) {
        self.keepFolder = keepFolder
        self.redundantFolder = redundantFolder
        self.isSameFolder = isSameFolder
        self.items = items
        self.fileCount = fileCount
        self.groupCount = groupCount
        self.localReclaimableBytes = localReclaimableBytes
        self.grossReclaimableBytes = grossReclaimableBytes
        self.cloudOrNetworkReclaimableBytes = cloudOrNetworkReclaimableBytes
        self.disposition = disposition
        self.apfsCloneCount = apfsCloneCount
        self.hardLinkCount = hardLinkCount
        self.cloudPlaceholderCount = cloudPlaceholderCount
    }

    /// Safe default redundant file paths in this folder pair (excludes backups, non-primary, non-local, clones, hard links, cloud placeholders, unavailable, and recommended survivors).
    public var defaultRedundantPathsByGroup: [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for item in items {
            let copy = item.redundantCopy
            guard item.disposition == .redundant,
                  !copy.isRecommendedSurvivor,
                  !copy.isBackup,
                  copy.sourceRole == .primary,
                  copy.sourceKind == .local,
                  copy.storageRelation == .independent else { continue }
            result[item.groupFingerprint, default: []].insert(copy.path)
        }
        return result
    }
}

/// Summary report returned by `SearchEngine.inspectDuplicates`.
public struct DuplicateReport: Codable, Sendable, Equatable {
    public let scannedAt: Date
    public let options: DuplicateScanOptions
    public let groups: [DuplicateGroup]
    public let folderPairs: [DuplicateFolderPair]
    public let overlappingCatalogEntriesCollapsed: Int
    public let redundantGroupCount: Int
    public let backedUpByDesignGroupCount: Int
    public let backupOnlyGroupCount: Int
    public let totalGrossReclaimableBytes: Int64
    public let totalLocalReclaimableBytes: Int64
    public let totalCloudOrNetworkReclaimableBytes: Int64
    public let apfsCloneCopiesDetected: Int
    public let hardLinkCopiesDetected: Int
    public let cloudPlaceholdersSkipped: Int
    public let newlyHashedFiles: Int
    public let remainingUnhashedCandidates: Int
    public let skippedOfflineOrMissingFiles: Int
}

// MARK: - Internal Pipeline

struct DuplicateCatalogRow: Sendable {
    let fileID: Int64
    let sourceID: String
    let relativePath: String
    let name: String
    let ext: String
    let size: Int64
    let mtime: Double
    let fingerprint: String?
}

struct CanonicalDuplicateEntry: Sendable {
    let fileID: Int64
    let source: SourceRecord
    let path: String
    let filename: String
    let fileExtension: String
    let size: Int64
    let mtime: Double
    var fingerprint: String?
    var isBackup: Bool
}

struct NewlyComputedFingerprint: Sendable {
    let fileID: Int64
    let fingerprint: String
    let size: Int64
    let mtime: Double
}

struct DuplicateAnalysisOutput: Sendable {
    let report: DuplicateReport
    let newFingerprints: [NewlyComputedFingerprint]
}

struct StorageProbeResult: Sendable {
    let exists: Bool
    let isRegularFile: Bool
    let isCloudPlaceholder: Bool
    let volumeID: UInt64?
    let inode: UInt64?
    let allocatedLocalBytes: Int64
    let firstPhysicalBlockOffset: Int64?
    let liveSize: Int64?
    let liveMtime: Double?
}

public enum DuplicateInspector {
    private static let datalessFlag: UInt32 = 0x4000_0000 // SF_DATALESS in <sys/stat.h>
    private static let partialSampleSize = 64 * 1024
    private static let streamBufferSize = 1024 * 1024
    private static let automaticBackupMarkers = [
        "/backups.backupdb/",
        "/.mobilebackups/",
        "/timemachine/"
    ]

    static func analyze(
        sources: [SourceRecord],
        knownFingerprintRows: [DuplicateCatalogRow],
        sizeCandidateRows: [DuplicateCatalogRow],
        options: DuplicateScanOptions,
        onProgress: (@Sendable (DuplicateScanProgress) async -> Void)? = nil
    ) async throws -> DuplicateAnalysisOutput {
        try Task.checkCancellation()
        let sourcesByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let backupPrefixes = buildBackupPrefixes(sources: sources, extra: options.additionalBackupPathPrefixes)

        await onProgress?(DuplicateScanProgress(phase: "Deduplicating overlapping source paths", completed: 0, total: 1))

        let allRows = knownFingerprintRows + sizeCandidateRows
        let (canonicalEntries, collapsedCount) = canonicalize(
            rows: allRows,
            sourcesByID: sourcesByID,
            backupPrefixes: backupPrefixes
        )

        var entriesByPath: [String: CanonicalDuplicateEntry] = Dictionary(
            uniqueKeysWithValues: canonicalEntries.map { ($0.path, $0) }
        )
        var newlyComputed: [NewlyComputedFingerprint] = []
        var cloudPlaceholdersSkipped = 0
        var skippedOfflineOrMissing = 0
        var remainingUnhashedCandidates = 0

        if options.includeUnfingerprintedFiles {
            try Task.checkCancellation()
            var bucketsBySize: [Int64: [CanonicalDuplicateEntry]] = [:]
            for entry in entriesByPath.values where entry.size >= options.minimumFileSize {
                bucketsBySize[entry.size, default: []].append(entry)
            }

            // Only examine size buckets with >= 2 distinct canonical paths and at least 1 missing fingerprint.
            let candidateBuckets = bucketsBySize.values
                .filter { $0.count > 1 && $0.contains(where: { ($0.fingerprint ?? "").isEmpty }) }
                .sorted { lhs, rhs in
                    let lhsPotential = Int64(lhs.count - 1) * (lhs.first?.size ?? 0)
                    let rhsPotential = Int64(rhs.count - 1) * (rhs.first?.size ?? 0)
                    return lhsPotential > rhsPotential
                }

            var partialCandidates: [CanonicalDuplicateEntry] = []
            for bucket in candidateBuckets {
                for entry in bucket where (entry.fingerprint ?? "").isEmpty {
                    partialCandidates.append(entry)
                }
            }

            let totalPartial = partialCandidates.count
            if totalPartial > 0 {
                await onProgress?(DuplicateScanProgress(phase: "Sampling same-size candidates", completed: 0, total: totalPartial))
            }

            // Stage A: Fast partial hash (head + middle + tail 64 KiB) eliminates coincidental size collisions.
            var fullHashTargets: [CanonicalDuplicateEntry] = []
            var processedPartial = 0
            for bucket in candidateBuckets {
                try Task.checkCancellation()
                var unreachableFingerprintedCount = 0
                var reachableUnhashed: [CanonicalDuplicateEntry] = []
                var partialGroups: [String: [CanonicalDuplicateEntry]] = [:]

                for entry in bucket {
                    let hasFingerprint = !(entry.fingerprint ?? "").isEmpty
                    let probe = probeStorage(path: entry.path, sourceKind: entry.source.kind, inspectAPFSExtent: false)
                    if !probe.exists {
                        if hasFingerprint { unreachableFingerprintedCount += 1 }
                        skippedOfflineOrMissing += 1
                        continue
                    }
                    if options.skipCloudEvicted && probe.isCloudPlaceholder {
                        if hasFingerprint { unreachableFingerprintedCount += 1 }
                        cloudPlaceholdersSkipped += 1
                        continue
                    }
                    if let partial = computePartialHash(path: entry.path, size: entry.size) {
                        partialGroups[partial, default: []].append(entry)
                        if !hasFingerprint { reachableUnhashed.append(entry) }
                    } else {
                        if hasFingerprint { unreachableFingerprintedCount += 1 }
                        skippedOfflineOrMissing += 1
                    }
                    if !hasFingerprint {
                        processedPartial += 1
                        if processedPartial % 50 == 0 || processedPartial == totalPartial {
                            await onProgress?(DuplicateScanProgress(
                                phase: "Sampling same-size candidates",
                                completed: processedPartial,
                                total: max(1, totalPartial)
                            ))
                        }
                    }
                }

                for (_, matching) in partialGroups where matching.count > 1 {
                    for entry in matching where (entry.fingerprint ?? "").isEmpty {
                        fullHashTargets.append(entry)
                    }
                }
                // If an offline/evicted copy already has a cached SHA-256 of this exact size,
                // still verify reachable unfingerprinted copies against it.
                if unreachableFingerprintedCount > 0 {
                    fullHashTargets.append(contentsOf: reachableUnhashed)
                }
            }

            // Deduplicate targets by path and enforce hash budget.
            var seenTargetPaths = Set<String>()
            let uniqueFullTargets = fullHashTargets.filter { seenTargetPaths.insert($0.path).inserted }
            let budgetedTargets: [CanonicalDuplicateEntry]
            if uniqueFullTargets.count > options.hashBudgetFiles {
                budgetedTargets = Array(uniqueFullTargets.prefix(options.hashBudgetFiles))
                remainingUnhashedCandidates = uniqueFullTargets.count - options.hashBudgetFiles
            } else {
                budgetedTargets = uniqueFullTargets
            }

            if !budgetedTargets.isEmpty {
                await onProgress?(DuplicateScanProgress(
                    phase: "Verifying candidate hashes (SHA-256)",
                    completed: 0,
                    total: budgetedTargets.count
                ))

                let hashedResults = try await hashFilesInParallel(
                    budgetedTargets,
                    maxConcurrency: 4,
                    onProgress: { done in
                        await onProgress?(DuplicateScanProgress(
                            phase: "Verifying candidate hashes (SHA-256)",
                            completed: done,
                            total: budgetedTargets.count
                        ))
                    }
                )

                for (entry, digest) in hashedResults {
                    guard let digest else {
                        skippedOfflineOrMissing += 1
                        continue
                    }
                    if var existing = entriesByPath[entry.path] {
                        existing.fingerprint = digest
                        entriesByPath[entry.path] = existing
                    }
                    newlyComputed.append(NewlyComputedFingerprint(
                        fileID: entry.fileID,
                        fingerprint: digest,
                        size: entry.size,
                        mtime: entry.mtime
                    ))
                }
            }
        }

        // Stage B: Group verified SHA-256 fingerprints with >= 2 distinct canonical paths.
        try Task.checkCancellation()
        var groupedByFingerprint: [String: [CanonicalDuplicateEntry]] = [:]
        for entry in entriesByPath.values {
            guard entry.size >= options.minimumFileSize,
                  let fp = entry.fingerprint, !fp.isEmpty else { continue }
            groupedByFingerprint[fp, default: []].append(entry)
        }

        let rawDuplicateGroups = groupedByFingerprint.filter { $0.value.count > 1 }
        await onProgress?(DuplicateScanProgress(
            phase: "Analyzing APFS clones, hard links, and savings",
            completed: 0,
            total: max(1, rawDuplicateGroups.count)
        ))

        var builtGroups: [DuplicateGroup] = []
        builtGroups.reserveCapacity(rawDuplicateGroups.count)

        var analyzedCount = 0
        for (fingerprint, entries) in rawDuplicateGroups {
            try Task.checkCancellation()
            if let filterSourceID = options.sourceID, !entries.contains(where: { $0.source.id == filterSourceID }) {
                continue
            }
            let group = buildDuplicateGroup(fingerprint: fingerprint, entries: entries)
            builtGroups.append(group)
            analyzedCount += 1
            if analyzedCount % 100 == 0 || analyzedCount == rawDuplicateGroups.count {
                await onProgress?(DuplicateScanProgress(
                    phase: "Analyzing APFS clones, hard links, and savings",
                    completed: analyzedCount,
                    total: max(1, rawDuplicateGroups.count)
                ))
            }
        }

        // Sort highest local savings first, then gross savings, then copy count.
        builtGroups.sort { lhs, rhs in
            if lhs.localReclaimableBytes != rhs.localReclaimableBytes {
                return lhs.localReclaimableBytes > rhs.localReclaimableBytes
            }
            if lhs.grossReclaimableBytes != rhs.grossReclaimableBytes {
                return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
            }
            if lhs.copies.count != rhs.copies.count {
                return lhs.copies.count > rhs.copies.count
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        let redundantCount = builtGroups.filter { $0.disposition == .redundant }.count
        let backedUpCount = builtGroups.filter { $0.disposition == .backedUpByDesign }.count
        let backupOnlyCount = builtGroups.filter { $0.disposition == .backupOnlyRedundant }.count
        let totalGross = builtGroups.reduce(Int64(0)) { $0 + $1.grossReclaimableBytes }
        let totalLocal = builtGroups.reduce(Int64(0)) { $0 + $1.localReclaimableBytes }
        let totalCloudOrNet = builtGroups.reduce(Int64(0)) { $0 + $1.cloudOrNetworkReclaimableBytes }
        let totalAPFSClones = builtGroups.reduce(0) { $0 + $1.apfsCloneCount }
        let totalHardLinks = builtGroups.reduce(0) { $0 + $1.hardLinkCount }

        let limitedGroups = Array(builtGroups.prefix(options.maxGroups))
        let folderPairs = buildFolderPairs(from: limitedGroups)

        let report = DuplicateReport(
            scannedAt: Date(),
            options: options,
            groups: limitedGroups,
            folderPairs: folderPairs,
            overlappingCatalogEntriesCollapsed: collapsedCount,
            redundantGroupCount: redundantCount,
            backedUpByDesignGroupCount: backedUpCount,
            backupOnlyGroupCount: backupOnlyCount,
            totalGrossReclaimableBytes: totalGross,
            totalLocalReclaimableBytes: totalLocal,
            totalCloudOrNetworkReclaimableBytes: totalCloudOrNet,
            apfsCloneCopiesDetected: totalAPFSClones,
            hardLinkCopiesDetected: totalHardLinks,
            cloudPlaceholdersSkipped: cloudPlaceholdersSkipped,
            newlyHashedFiles: newlyComputed.count,
            remainingUnhashedCandidates: remainingUnhashedCandidates,
            skippedOfflineOrMissingFiles: skippedOfflineOrMissing
        )

        return DuplicateAnalysisOutput(report: report, newFingerprints: newlyComputed)
    }

    // MARK: - Canonicalization & Backup Detection

    static func canonicalPath(rootPath: String, relativePath: String) -> String {
        let joined: String
        if rootPath == "/" {
            joined = "/" + relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            let trimmedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
            let trimmedRel = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            joined = trimmedRel.isEmpty ? trimmedRoot : trimmedRoot + "/" + trimmedRel
        }
        return URL(fileURLWithPath: joined).standardizedFileURL.path
    }

    private static func buildBackupPrefixes(sources: [SourceRecord], extra: [String]) -> [String] {
        var prefixes: [String] = []
        for source in sources where source.role == .backup {
            let normalized = URL(fileURLWithPath: source.path).standardizedFileURL.path
            prefixes.append(normalized)
        }
        for path in extra where !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prefixes.append(URL(fileURLWithPath: path).standardizedFileURL.path)
        }
        return prefixes
    }

    private static func isBackupPath(_ path: String, sourceRole: SourceRole, backupPrefixes: [String]) -> Bool {
        if sourceRole == .backup { return true }
        for prefix in backupPrefixes {
            if path == prefix || path.hasPrefix(prefix == "/" ? "/" : prefix + "/") {
                return true
            }
        }
        let lower = path.lowercased()
        return automaticBackupMarkers.contains { lower.contains($0) }
    }

    private static func canonicalize(
        rows: [DuplicateCatalogRow],
        sourcesByID: [String: SourceRecord],
        backupPrefixes: [String]
    ) -> (entries: [CanonicalDuplicateEntry], collapsedCount: Int) {
        var byPath: [String: CanonicalDuplicateEntry] = [:]
        var collapsed = 0

        for row in rows {
            guard let source = sourcesByID[row.sourceID] else { continue }
            let fullPath = canonicalPath(rootPath: source.path, relativePath: row.relativePath)
            let backup = isBackupPath(fullPath, sourceRole: source.role, backupPrefixes: backupPrefixes)
            let candidate = CanonicalDuplicateEntry(
                fileID: row.fileID,
                source: source,
                path: fullPath,
                filename: row.name,
                fileExtension: row.ext,
                size: row.size,
                mtime: row.mtime,
                fingerprint: (row.fingerprint?.isEmpty == false) ? row.fingerprint : nil,
                isBackup: backup
            )

            if let existing = byPath[fullPath] {
                collapsed += 1
                // Prefer the most specific source root (e.g., Documents over /, Personal-Drive over /),
                // while preserving any known fingerprint and any backup classification.
                let preferCandidate = candidate.source.path.count > existing.source.path.count
                var merged = preferCandidate ? candidate : existing
                merged.isBackup = existing.isBackup || candidate.isBackup
                if merged.fingerprint == nil {
                    merged.fingerprint = preferCandidate ? existing.fingerprint : candidate.fingerprint
                }
                byPath[fullPath] = merged
            } else {
                byPath[fullPath] = candidate
            }
        }

        return (Array(byPath.values), collapsed)
    }

    // MARK: - Group Construction, Survivor Scoring & Storage Probing

    private struct PhysicalExtentKey: Hashable {
        let volumeID: UInt64
        let blockOffset: Int64
    }

    private struct InodeKey: Hashable {
        let volumeID: UInt64
        let inode: UInt64
    }

    private static func buildDuplicateGroup(fingerprint: String, entries: [CanonicalDuplicateEntry]) -> DuplicateGroup {
        // Probe live storage layout for every copy (read-only) first so survivor ranking prefers live, non-cloud copies.
        var probesByPath: [String: StorageProbeResult] = [:]
        for entry in entries {
            probesByPath[entry.path] = probeStorage(
                path: entry.path,
                sourceKind: entry.source.kind,
                inspectAPFSExtent: entry.source.kind != .network
            )
        }

        let ranked = entries.sorted { lhs, rhs in
            let lhsProbe = probesByPath[lhs.path]
            let rhsProbe = probesByPath[rhs.path]
            let lhsScore = survivorScore(lhs, probe: lhsProbe)
            let rhsScore = survivorScore(rhs, probe: rhsProbe)
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return lhs.path < rhs.path
        }
        let logicalSize = ranked.map(\.size).max() ?? 0
        let primaryEntries = ranked.filter { !$0.isBackup }
        let backupEntries = ranked.filter { $0.isBackup }

        let disposition: DuplicateDisposition
        if primaryEntries.count >= 2 {
            disposition = .redundant
        } else if primaryEntries.count == 1 && !backupEntries.isEmpty {
            disposition = .backedUpByDesign
        } else {
            disposition = .backupOnlyRedundant
        }

        let survivorPath: String?
        if let topPrimary = primaryEntries.first {
            survivorPath = topPrimary.path
        } else {
            survivorPath = ranked.first?.path
        }

        // Seed kept physical identities from the survivor and any backup copies that live on the same volume
        // (since we never delete backups by design, blocks shared with a kept backup wouldn't be freed locally either).
        var keptInodes = Set<InodeKey>()
        var keptExtents = Set<PhysicalExtentKey>()

        func recordPhysicalIdentity(for entry: CanonicalDuplicateEntry) {
            guard let probe = probesByPath[entry.path], probe.exists, !probe.isCloudPlaceholder,
                  let vol = probe.volumeID else { return }
            if let ino = probe.inode {
                keptInodes.insert(InodeKey(volumeID: vol, inode: ino))
            }
            if let offset = probe.firstPhysicalBlockOffset, offset > 0 {
                keptExtents.insert(PhysicalExtentKey(volumeID: vol, blockOffset: offset))
            }
        }

        if let survivorPath, let survivorEntry = ranked.first(where: { $0.path == survivorPath }) {
            recordPhysicalIdentity(for: survivorEntry)
        }
        if disposition != .backupOnlyRedundant {
            for backup in backupEntries {
                recordPhysicalIdentity(for: backup)
            }
        }

        var copies: [DuplicateCopy] = []
        copies.reserveCapacity(ranked.count)
        var grossReclaimable: Int64 = 0
        var localReclaimable: Int64 = 0
        var cloudOrNetworkReclaimable: Int64 = 0
        var apfsCloneCount = 0
        var hardLinkCount = 0
        var cloudPlaceholderCount = 0

        // Track already-counted extra physical identities so two extra clones of each other only count once.
        var countedExtraInodes = Set<InodeKey>()
        var countedExtraExtents = Set<PhysicalExtentKey>()

        for entry in ranked {
            let probe = probesByPath[entry.path]
            let isSurvivor = (entry.path == survivorPath)
            let relation: DuplicateStorageRelation
            let allocatedBytes = probe?.allocatedLocalBytes ?? 0

            if let probe, !probe.exists {
                relation = .unavailable
            } else if let probe, probe.isCloudPlaceholder {
                relation = .cloudPlaceholder
                cloudPlaceholderCount += 1
            } else if !isSurvivor, let probe, let vol = probe.volumeID {
                if let ino = probe.inode, keptInodes.contains(InodeKey(volumeID: vol, inode: ino)) {
                    relation = .hardLink
                    hardLinkCount += 1
                } else if let offset = probe.firstPhysicalBlockOffset, offset > 0,
                          keptExtents.contains(PhysicalExtentKey(volumeID: vol, blockOffset: offset)) {
                    relation = .apfsClone
                    apfsCloneCount += 1
                } else {
                    relation = .independent
                }
            } else {
                relation = .independent
            }

            let isReclaimableCandidate: Bool
            switch disposition {
            case .redundant:
                isReclaimableCandidate = !isSurvivor && !entry.isBackup
            case .backedUpByDesign:
                isReclaimableCandidate = false
            case .backupOnlyRedundant:
                isReclaimableCandidate = !isSurvivor
            }

            let suggestedAction: DuplicateSuggestedAction
            if isSurvivor {
                suggestedAction = .keepPrimary
            } else if entry.isBackup && disposition != .backupOnlyRedundant {
                suggestedAction = .keepBackup
            } else if relation == .hardLink || relation == .apfsClone {
                suggestedAction = .noLocalSavings
            } else {
                let survivorVol = survivorPath.flatMap { probesByPath[$0]?.volumeID }
                if let vol = probe?.volumeID, vol == survivorVol, entry.source.kind == .local {
                    suggestedAction = .apfsCloneCandidate
                } else {
                    suggestedAction = .trashRedundant
                }
            }

            if isReclaimableCandidate {
                grossReclaimable += entry.size
                switch relation {
                case .hardLink, .apfsClone:
                    break // 0 local bytes freed
                case .cloudPlaceholder:
                    cloudOrNetworkReclaimable += entry.size
                case .unavailable:
                    if entry.source.kind == .network {
                        cloudOrNetworkReclaimable += entry.size
                    }
                case .independent:
                    if entry.source.kind == .network {
                        cloudOrNetworkReclaimable += entry.size
                    } else if let probe, let vol = probe.volumeID {
                        let inodeKey = probe.inode.map { InodeKey(volumeID: vol, inode: $0) }
                        let extentKey = probe.firstPhysicalBlockOffset.flatMap { $0 > 0 ? PhysicalExtentKey(volumeID: vol, blockOffset: $0) : nil }
                        let alreadyCountedInode = inodeKey.map { !countedExtraInodes.insert($0).inserted } ?? false
                        let alreadyCountedExtent = extentKey.map { !countedExtraExtents.insert($0).inserted } ?? false
                        if !alreadyCountedInode && !alreadyCountedExtent {
                            localReclaimable += allocatedBytes > 0 ? allocatedBytes : entry.size
                        }
                    } else {
                        localReclaimable += entry.size
                    }
                }
            }

            copies.append(DuplicateCopy(
                fileID: entry.fileID,
                sourceID: entry.source.id,
                sourceName: entry.source.name,
                sourceKind: entry.source.kind,
                sourceRole: entry.source.role,
                path: entry.path,
                filename: entry.filename,
                fileExtension: entry.fileExtension,
                logicalSize: entry.size,
                allocatedLocalBytes: allocatedBytes,
                modifiedAt: Date(timeIntervalSince1970: entry.mtime),
                isBackup: entry.isBackup,
                isRecommendedSurvivor: isSurvivor,
                storageRelation: relation,
                volumeID: probe?.volumeID,
                inode: probe?.inode,
                firstPhysicalBlockOffset: probe?.firstPhysicalBlockOffset,
                suggestedAction: suggestedAction
            ))
        }

        let displayName = copies.first(where: \.isRecommendedSurvivor)?.filename ?? copies.first?.filename ?? fingerprint
        let fileExt = copies.first(where: \.isRecommendedSurvivor)?.fileExtension ?? copies.first?.fileExtension ?? ""

        return DuplicateGroup(
            fingerprint: fingerprint,
            displayName: displayName,
            fileExtension: fileExt,
            logicalFileSize: logicalSize,
            copies: copies,
            disposition: disposition,
            primaryCopyCount: primaryEntries.count,
            backupCopyCount: backupEntries.count,
            grossReclaimableBytes: grossReclaimable,
            localReclaimableBytes: localReclaimable,
            cloudOrNetworkReclaimableBytes: cloudOrNetworkReclaimable,
            apfsCloneCount: apfsCloneCount,
            hardLinkCount: hardLinkCount,
            cloudPlaceholderCount: cloudPlaceholderCount
        )
    }

    /// Deterministic ranking to recommend which copy should be kept as the canonical survivor.
    static func survivorScore(_ entry: CanonicalDuplicateEntry, probe: StorageProbeResult? = nil) -> Int {
        var score = survivorScore(
            path: entry.path,
            filename: entry.filename,
            sourceKind: entry.source.kind,
            isBackup: entry.isBackup
        )
        if let probe {
            if !probe.exists {
                score -= 20_000
            } else if probe.isCloudPlaceholder {
                score -= 5_000
            }
        }
        return score
    }

    /// Public deterministic survivor score preferring primary local copies, clean non-Downloads/non-tmp paths,
    /// and filenames / ancestor folders without `(1)`/`(2)`/`copy` suffixes.
    public static func survivorScore(
        path: String,
        filename: String,
        sourceKind: SourceKind,
        isBackup: Bool
    ) -> Int {
        var score = 0
        if !isBackup { score += 10_000 }
        switch sourceKind {
        case .local: score += 3_000
        case .external: score += 1_500
        case .network: score += 500
        }

        let lowerPath = path.lowercased()
        let lowerName = filename.lowercased()
        let stem = (lowerName as NSString).deletingPathExtension

        if lowerPath.contains("/documents/") { score += 400 }
        if lowerPath.contains("/downloads/") { score -= 600 }
        if lowerPath.contains("/desktop/") { score -= 250 }
        if lowerPath.contains("/tmp/")
            || lowerPath.contains("/private/tmp/")
            || lowerPath.contains("/temp/")
            || lowerPath.contains("/var/folders/") {
            score -= 900
        }
        if lowerPath.contains("/caches/") || lowerPath.contains("/.work/") {
            score -= 500
        }

        // Penalize copy-suffixed filenames like "report (1).pdf", "report(1).pdf", "report copy.pdf",
        // "report copy 2.pdf", "report_copy.pdf", "report-copy.pdf", or "Copy of report.pdf".
        if hasCopySuffixInFilenameStem(stem) {
            score -= 450
        }

        // Penalize copy-suffixed ancestor folders like "springflow-main 2", "backup_sharelatex (1)",
        // "dropbox_backup_2016.2 (1).2", or "observable-dataframe 2".
        let components = path.split(separator: "/").dropLast()
        var copyFolderPenalty = 0
        for component in components {
            if hasCopySuffixInFolderName(String(component).lowercased()) {
                copyFolderPenalty += 450
            }
        }
        score -= min(copyFolderPenalty, 900)

        // Mild preference for shallower, cleaner paths.
        let depth = path.split(separator: "/").count
        score -= min(depth * 15, 300)

        return score
    }

    private static func hasCopySuffixInFilenameStem(_ lowerStem: String) -> Bool {
        if lowerStem.hasSuffix(" copy")
            || lowerStem.hasSuffix("_copy")
            || lowerStem.hasSuffix("-copy")
            || lowerStem.hasPrefix("copy of ") {
            return true
        }
        if lowerStem.range(of: #"\s+copy\s*\d+$"#, options: .regularExpression) != nil {
            return true
        }
        if lowerStem.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func hasCopySuffixInFolderName(_ lowerFolder: String) -> Bool {
        if lowerFolder.hasSuffix(" copy")
            || lowerFolder.hasSuffix("_copy")
            || lowerFolder.hasSuffix("-copy")
            || lowerFolder.hasPrefix("copy of ") {
            return true
        }
        if lowerFolder.range(of: #"\s+copy\s*\d+$"#, options: .regularExpression) != nil {
            return true
        }
        if lowerFolder.range(of: #"\(\d+\)"#, options: .regularExpression) != nil {
            return true
        }
        if lowerFolder.range(of: #"\s+\d{1,2}$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    // MARK: - Smart Default Selection, Selection Savings & Folder-Pair Aggregation

    /// Returns the smart-recommended copy to Keep in a duplicate group.
    public static func smartKeepCopy(in group: DuplicateGroup) -> DuplicateCopy? {
        if let marked = group.copies.first(where: \.isRecommendedSurvivor) {
            return marked
        }
        return group.copies.max { lhs, rhs in
            let lScore = survivorScore(path: lhs.path, filename: lhs.filename, sourceKind: lhs.sourceKind, isBackup: lhs.isBackup)
                - (lhs.storageRelation == .unavailable ? 20_000 : 0)
                - (lhs.storageRelation == .cloudPlaceholder ? 5_000 : 0)
            let rScore = survivorScore(path: rhs.path, filename: rhs.filename, sourceKind: rhs.sourceKind, isBackup: rhs.isBackup)
                - (rhs.storageRelation == .unavailable ? 20_000 : 0)
                - (rhs.storageRelation == .cloudPlaceholder ? 5_000 : 0)
            if lScore != rScore { return lScore < rScore }
            return lhs.path > rhs.path
        }
    }

    /// Safe default paths checked for Trash in a single group.
    /// Keeps the smart survivor, all `.backup` / non-primary copies, non-local copies, APFS clones,
    /// hard links, cloud placeholders, and unavailable copies unchecked by default.
    public static func defaultTrashSelection(for group: DuplicateGroup) -> Set<String> {
        guard group.disposition == .redundant else { return [] }
        let keepPath = smartKeepCopy(in: group)?.path
        var selected = Set<String>()
        for copy in group.copies {
            guard copy.path != keepPath,
                  !copy.isRecommendedSurvivor,
                  !copy.isBackup,
                  copy.sourceRole == .primary,
                  copy.sourceKind == .local,
                  copy.storageRelation == .independent else { continue }
            selected.insert(copy.path)
        }
        return selected
    }

    /// Safe default selections across all groups in a report.
    public static func defaultTrashSelection(for report: DuplicateReport) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for group in report.groups {
            let paths = defaultTrashSelection(for: group)
            if !paths.isEmpty {
                result[group.fingerprint] = paths
            }
        }
        return result
    }

    /// Accurately estimates true local disk bytes reclaimed by trashing `selectedPaths` from `group`,
    /// never counting hard links (`st_dev`/`st_ino`) or APFS CoW clones (`F_LOG2PHYS_EXT`) that share
    /// blocks with any surviving copy, and counting shared physical identities among trashed copies only once.
    public static func estimatedLocalReclaimableBytes(for group: DuplicateGroup, selectedPaths: Set<String>) -> Int64 {
        guard !selectedPaths.isEmpty else { return 0 }
        let surviving = group.copies.filter { !selectedPaths.contains($0.path) }
        guard !surviving.isEmpty else { return 0 }

        var survivingInodes = Set<InodeKey>()
        var survivingExtents = Set<PhysicalExtentKey>()
        for copy in surviving where copy.storageRelation != .unavailable && copy.storageRelation != .cloudPlaceholder {
            guard let vol = copy.volumeID else { continue }
            if let ino = copy.inode {
                survivingInodes.insert(InodeKey(volumeID: vol, inode: ino))
            }
            if let offset = copy.firstPhysicalBlockOffset, offset > 0 {
                survivingExtents.insert(PhysicalExtentKey(volumeID: vol, blockOffset: offset))
            }
        }

        var countedInodes = Set<InodeKey>()
        var countedExtents = Set<PhysicalExtentKey>()
        var reclaimed: Int64 = 0

        for copy in group.copies where selectedPaths.contains(copy.path) {
            guard copy.sourceKind != .network,
                  copy.storageRelation != .cloudPlaceholder,
                  copy.storageRelation != .unavailable else { continue }

            if let vol = copy.volumeID {
                let inodeKey = copy.inode.map { InodeKey(volumeID: vol, inode: $0) }
                let extentKey = copy.firstPhysicalBlockOffset.flatMap { $0 > 0 ? PhysicalExtentKey(volumeID: vol, blockOffset: $0) : nil }

                if let inodeKey, survivingInodes.contains(inodeKey) { continue }
                if let extentKey, survivingExtents.contains(extentKey) { continue }
                if let inodeKey, !countedInodes.insert(inodeKey).inserted { continue }
                if let extentKey, !countedExtents.insert(extentKey).inserted { continue }
            } else if copy.storageRelation == .hardLink || copy.storageRelation == .apfsClone {
                continue
            }

            reclaimed += copy.allocatedLocalBytes > 0 ? copy.allocatedLocalBytes : copy.logicalSize
        }

        return reclaimed
    }

    /// Aggregates duplicate file groups into folder pairs sorted by local reclaimable bytes.
    /// Automatically rolls up duplicated subtrees (e.g. `springflow-main/{decks,assets}` ↔ `springflow-main 2/{decks,assets}`)
    /// when two or more distinct subfolder pairs share the same parent root pair, while keeping exact directory pairs
    /// for single-folder duplicates.
    public static func buildFolderPairs(from groups: [DuplicateGroup]) -> [DuplicateFolderPair] {
        struct RawPairItem {
            let exactKeepDir: String
            let exactRedundantDir: String
            let item: DuplicateFolderPairItem
        }

        var rawItems: [RawPairItem] = []

        for group in groups {
            guard let survivor = smartKeepCopy(in: group) else { continue }
            var countedExtraInodes = Set<InodeKey>()
            var countedExtraExtents = Set<PhysicalExtentKey>()

            for copy in group.copies where copy.path != survivor.path {
                let isReclaimable: Bool
                switch group.disposition {
                case .redundant:
                    isReclaimable = !copy.isBackup
                case .backedUpByDesign:
                    isReclaimable = false
                case .backupOnlyRedundant:
                    isReclaimable = true
                }

                let grossBytes: Int64 = isReclaimable ? copy.logicalSize : 0
                var localBytes: Int64 = 0
                var cloudOrNetBytes: Int64 = 0

                if isReclaimable {
                    switch copy.storageRelation {
                    case .hardLink, .apfsClone:
                        break
                    case .cloudPlaceholder:
                        cloudOrNetBytes = copy.logicalSize
                    case .unavailable:
                        if copy.sourceKind == .network {
                            cloudOrNetBytes = copy.logicalSize
                        }
                    case .independent:
                        if copy.sourceKind == .network {
                            cloudOrNetBytes = copy.logicalSize
                        } else if let vol = copy.volumeID {
                            let inodeKey = copy.inode.map { InodeKey(volumeID: vol, inode: $0) }
                            let extentKey = copy.firstPhysicalBlockOffset.flatMap { $0 > 0 ? PhysicalExtentKey(volumeID: vol, blockOffset: $0) : nil }
                            let alreadyInode = inodeKey.map { !countedExtraInodes.insert($0).inserted } ?? false
                            let alreadyExtent = extentKey.map { !countedExtraExtents.insert($0).inserted } ?? false
                            if !alreadyInode && !alreadyExtent {
                                localBytes = copy.allocatedLocalBytes > 0 ? copy.allocatedLocalBytes : copy.logicalSize
                            }
                        } else {
                            localBytes = copy.allocatedLocalBytes > 0 ? copy.allocatedLocalBytes : copy.logicalSize
                        }
                    }
                }

                let keepDir = URL(fileURLWithPath: survivor.path).deletingLastPathComponent().standardizedFileURL.path
                let redundantDir = URL(fileURLWithPath: copy.path).deletingLastPathComponent().standardizedFileURL.path
                let item = DuplicateFolderPairItem(
                    groupFingerprint: group.fingerprint,
                    displayName: group.displayName,
                    fileExtension: group.fileExtension,
                    keepCopy: survivor,
                    redundantCopy: copy,
                    localReclaimableBytes: localBytes,
                    grossReclaimableBytes: grossBytes,
                    cloudOrNetworkReclaimableBytes: cloudOrNetBytes,
                    disposition: group.disposition
                )
                rawItems.append(RawPairItem(exactKeepDir: keepDir, exactRedundantDir: redundantDir, item: item))
            }
        }

        struct UnorderedFolderKey: Hashable {
            let first: String
            let second: String
            init(_ a: String, _ b: String) {
                if a <= b { first = a; second = b } else { first = b; second = a }
            }
        }

        // First pass: check which rolled-up root pairs combine >= 2 distinct exact directory pairs.
        var exactPairsPerRolledRoot: [UnorderedFolderKey: Set<UnorderedFolderKey>] = [:]
        for raw in rawItems {
            let exactKey = UnorderedFolderKey(raw.exactKeepDir, raw.exactRedundantDir)
            if let rolled = rolledUpRootPair(raw.exactKeepDir, raw.exactRedundantDir) {
                let rolledKey = UnorderedFolderKey(rolled.0, rolled.1)
                if rolledKey != exactKey {
                    exactPairsPerRolledRoot[rolledKey, default: []].insert(exactKey)
                }
            }
        }

        let qualifyingRolledRoots = Set(exactPairsPerRolledRoot.filter { $0.value.count >= 2 }.keys)

        // Second pass: bucket items by qualifying rolled-up root pair or exact directory pair.
        struct Bucket {
            var items: [DuplicateFolderPairItem] = []
            var keepVotes: [String: Int] = [:]
        }
        var buckets: [UnorderedFolderKey: Bucket] = [:]

        for raw in rawItems {
            let exactKey = UnorderedFolderKey(raw.exactKeepDir, raw.exactRedundantDir)
            let chosenKeepFolder: String
            let chosenRedundantFolder: String
            let key: UnorderedFolderKey
            if let rolled = rolledUpRootPair(raw.exactKeepDir, raw.exactRedundantDir) {
                let rolledKey = UnorderedFolderKey(rolled.0, rolled.1)
                if qualifyingRolledRoots.contains(rolledKey) {
                    key = rolledKey
                    chosenKeepFolder = rolled.0
                    chosenRedundantFolder = rolled.1
                } else {
                    key = exactKey
                    chosenKeepFolder = raw.exactKeepDir
                    chosenRedundantFolder = raw.exactRedundantDir
                }
            } else {
                key = exactKey
                chosenKeepFolder = raw.exactKeepDir
                chosenRedundantFolder = raw.exactRedundantDir
            }

            var bucket = buckets[key] ?? Bucket()
            bucket.items.append(raw.item)
            bucket.keepVotes[chosenKeepFolder, default: 0] += 1
            if chosenKeepFolder != chosenRedundantFolder {
                bucket.keepVotes[chosenRedundantFolder, default: 0] += 0
            }
            buckets[key] = bucket
        }

        var pairs: [DuplicateFolderPair] = []
        pairs.reserveCapacity(buckets.count)

        for (key, bucket) in buckets {
            let isSame = key.first == key.second
            let keepFolder: String
            let redundantFolder: String
            if isSame {
                keepFolder = key.first
                redundantFolder = key.second
            } else {
                let firstVotes = bucket.keepVotes[key.first] ?? 0
                let secondVotes = bucket.keepVotes[key.second] ?? 0
                if firstVotes > secondVotes {
                    keepFolder = key.first
                    redundantFolder = key.second
                } else if secondVotes > firstVotes {
                    keepFolder = key.second
                    redundantFolder = key.first
                } else {
                    let firstScore = survivorScore(path: key.first + "/file", filename: "file", sourceKind: .local, isBackup: false)
                    let secondScore = survivorScore(path: key.second + "/file", filename: "file", sourceKind: .local, isBackup: false)
                    if firstScore >= secondScore {
                        keepFolder = key.first
                        redundantFolder = key.second
                    } else {
                        keepFolder = key.second
                        redundantFolder = key.first
                    }
                }
            }

            let sortedItems = bucket.items.sorted { lhs, rhs in
                if lhs.localReclaimableBytes != rhs.localReclaimableBytes {
                    return lhs.localReclaimableBytes > rhs.localReclaimableBytes
                }
                if lhs.grossReclaimableBytes != rhs.grossReclaimableBytes {
                    return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
                }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }

            let localBytes = sortedItems.reduce(Int64(0)) { $0 + $1.localReclaimableBytes }
            let grossBytes = sortedItems.reduce(Int64(0)) { $0 + $1.grossReclaimableBytes }
            let cloudOrNetBytes = sortedItems.reduce(Int64(0)) { $0 + $1.cloudOrNetworkReclaimableBytes }
            let groupCount = Set(sortedItems.map(\.groupFingerprint)).count
            let cloneCount = sortedItems.filter { $0.redundantCopy.storageRelation == .apfsClone }.count
            let hardLinkCount = sortedItems.filter { $0.redundantCopy.storageRelation == .hardLink }.count
            let cloudCount = sortedItems.filter { $0.redundantCopy.storageRelation == .cloudPlaceholder }.count

            let disposition: DuplicateDisposition
            if sortedItems.contains(where: { $0.disposition == .redundant }) {
                disposition = .redundant
            } else if sortedItems.contains(where: { $0.disposition == .backedUpByDesign }) {
                disposition = .backedUpByDesign
            } else {
                disposition = .backupOnlyRedundant
            }

            pairs.append(DuplicateFolderPair(
                keepFolder: keepFolder,
                redundantFolder: redundantFolder,
                isSameFolder: isSame,
                items: sortedItems,
                fileCount: sortedItems.count,
                groupCount: groupCount,
                localReclaimableBytes: localBytes,
                grossReclaimableBytes: grossBytes,
                cloudOrNetworkReclaimableBytes: cloudOrNetBytes,
                disposition: disposition,
                apfsCloneCount: cloneCount,
                hardLinkCount: hardLinkCount,
                cloudPlaceholderCount: cloudCount
            ))
        }

        pairs.sort { lhs, rhs in
            if lhs.localReclaimableBytes != rhs.localReclaimableBytes {
                return lhs.localReclaimableBytes > rhs.localReclaimableBytes
            }
            if lhs.grossReclaimableBytes != rhs.grossReclaimableBytes {
                return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
            }
            if lhs.fileCount != rhs.fileCount {
                return lhs.fileCount > rhs.fileCount
            }
            return lhs.redundantFolder.localizedCaseInsensitiveCompare(rhs.redundantFolder) == .orderedAscending
        }

        return pairs
    }

    private static func rolledUpRootPair(_ dirA: String, _ dirB: String) -> (String, String)? {
        guard dirA != dirB else { return nil }
        var compsA = dirA.split(separator: "/").map(String.init)
        var compsB = dirB.split(separator: "/").map(String.init)
        var stripped = 0
        while compsA.count > 2 && compsB.count > 2,
              let lastA = compsA.last, let lastB = compsB.last,
              lastA == lastB {
            let candidateA = "/" + compsA.dropLast().joined(separator: "/")
            let candidateB = "/" + compsB.dropLast().joined(separator: "/")
            if isTooBroadRollupRoot(candidateA) || isTooBroadRollupRoot(candidateB) {
                break
            }
            compsA.removeLast()
            compsB.removeLast()
            stripped += 1
        }
        guard stripped > 0 else { return nil }
        return ("/" + compsA.joined(separator: "/"), "/" + compsB.joined(separator: "/"))
    }

    private static func isTooBroadRollupRoot(_ path: String) -> Bool {
        let comps = path.split(separator: "/").map(String.init)
        if comps.count <= 1 { return true }
        if comps.count == 2 && (comps[0] == "Users" || comps[0] == "Volumes" || comps[0] == "private") {
            return true
        }
        return false
    }

    /// Recomputes a `DuplicateReport` immediately after moving `trashedPaths` to Trash,
    /// pruning removed copies, recalculating group metrics and folder pairs, and dropping resolved groups.
    public static func reportByRemovingTrashedPaths(_ trashedPaths: Set<String>, from report: DuplicateReport) -> DuplicateReport {
        guard !trashedPaths.isEmpty else { return report }
        let standardized = Set(trashedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })

        var updatedGroups: [DuplicateGroup] = []
        updatedGroups.reserveCapacity(report.groups.count)

        for group in report.groups {
            let remainingCopies = group.copies.filter { !standardized.contains($0.path) }
            if remainingCopies.count == group.copies.count {
                updatedGroups.append(group)
                continue
            }
            guard remainingCopies.count > 1 else { continue }
            updatedGroups.append(rebuildGroup(fingerprint: group.fingerprint, copies: remainingCopies))
        }

        updatedGroups.sort { lhs, rhs in
            if lhs.localReclaimableBytes != rhs.localReclaimableBytes {
                return lhs.localReclaimableBytes > rhs.localReclaimableBytes
            }
            if lhs.grossReclaimableBytes != rhs.grossReclaimableBytes {
                return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
            }
            if lhs.copies.count != rhs.copies.count {
                return lhs.copies.count > rhs.copies.count
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        let folderPairs = buildFolderPairs(from: updatedGroups)
        let redundantCount = updatedGroups.filter { $0.disposition == .redundant }.count
        let backedUpCount = updatedGroups.filter { $0.disposition == .backedUpByDesign }.count
        let backupOnlyCount = updatedGroups.filter { $0.disposition == .backupOnlyRedundant }.count
        let totalGross = updatedGroups.reduce(Int64(0)) { $0 + $1.grossReclaimableBytes }
        let totalLocal = updatedGroups.reduce(Int64(0)) { $0 + $1.localReclaimableBytes }
        let totalCloudOrNet = updatedGroups.reduce(Int64(0)) { $0 + $1.cloudOrNetworkReclaimableBytes }
        let totalAPFSClones = updatedGroups.reduce(0) { $0 + $1.apfsCloneCount }
        let totalHardLinks = updatedGroups.reduce(0) { $0 + $1.hardLinkCount }

        return DuplicateReport(
            scannedAt: report.scannedAt,
            options: report.options,
            groups: updatedGroups,
            folderPairs: folderPairs,
            overlappingCatalogEntriesCollapsed: report.overlappingCatalogEntriesCollapsed,
            redundantGroupCount: redundantCount,
            backedUpByDesignGroupCount: backedUpCount,
            backupOnlyGroupCount: backupOnlyCount,
            totalGrossReclaimableBytes: totalGross,
            totalLocalReclaimableBytes: totalLocal,
            totalCloudOrNetworkReclaimableBytes: totalCloudOrNet,
            apfsCloneCopiesDetected: totalAPFSClones,
            hardLinkCopiesDetected: totalHardLinks,
            cloudPlaceholdersSkipped: report.cloudPlaceholdersSkipped,
            newlyHashedFiles: report.newlyHashedFiles,
            remainingUnhashedCandidates: report.remainingUnhashedCandidates,
            skippedOfflineOrMissingFiles: report.skippedOfflineOrMissingFiles
        )
    }

    private static func rebuildGroup(fingerprint: String, copies: [DuplicateCopy]) -> DuplicateGroup {
        let entries = copies.map { copy in
            CanonicalDuplicateEntry(
                fileID: copy.fileID,
                source: SourceRecord(
                    id: copy.sourceID,
                    name: copy.sourceName,
                    path: "/",
                    kind: copy.sourceKind,
                    role: copy.sourceRole
                ),
                path: copy.path,
                filename: copy.filename,
                fileExtension: copy.fileExtension,
                size: copy.logicalSize,
                mtime: copy.modifiedAt.timeIntervalSince1970,
                fingerprint: fingerprint,
                isBackup: copy.isBackup
            )
        }
        return buildDuplicateGroup(fingerprint: fingerprint, entries: entries)
    }

    // MARK: - Low-level macOS Storage Probing & Hashing

    static func probeStorage(path: String, sourceKind: SourceKind, inspectAPFSExtent: Bool) -> StorageProbeResult {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return StorageProbeResult(
                exists: false,
                isRegularFile: false,
                isCloudPlaceholder: false,
                volumeID: nil,
                inode: nil,
                allocatedLocalBytes: 0,
                firstPhysicalBlockOffset: nil,
                liveSize: nil,
                liveMtime: nil
            )
        }

        let isRegular = (st.st_mode & S_IFMT) == S_IFREG
        let liveMtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        let isDataless = (st.st_flags & datalessFlag) != 0
        var isCloudEvicted = isDataless
        if !isCloudEvicted && isRegular && st.st_size > 0 && st.st_blocks == 0 && sourceKind == .local {
            let url = URL(fileURLWithPath: path)
            if let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
               values.ubiquitousItemDownloadingStatus == .notDownloaded {
                isCloudEvicted = true
            }
        }

        let allocatedBytes: Int64 = isCloudEvicted ? 0 : Int64(st.st_blocks) * 512
        var physicalOffset: Int64? = nil

        if inspectAPFSExtent && !isCloudEvicted && isRegular && st.st_size > 0 {
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            if fd >= 0 {
                defer { close(fd) }
                var info = log2phys(l2p_flags: 0, l2p_contigbytes: 4096, l2p_devoffset: 0)
                if fcntl(fd, F_LOG2PHYS_EXT, &info) != -1, info.l2p_devoffset > 0 {
                    physicalOffset = Int64(info.l2p_devoffset)
                }
            }
        }

        return StorageProbeResult(
            exists: true,
            isRegularFile: isRegular,
            isCloudPlaceholder: isCloudEvicted,
            volumeID: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino),
            allocatedLocalBytes: allocatedBytes,
            firstPhysicalBlockOffset: physicalOffset,
            liveSize: Int64(st.st_size),
            liveMtime: liveMtime
        )
    }

    static func computePartialHash(path: String, size: Int64) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        var sizeLE = size.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        let sample = partialSampleSize
        do {
            if size <= Int64(sample * 3) {
                while let chunk = try handle.read(upToCount: sample), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
            } else {
                let offsets: [UInt64] = [
                    0,
                    UInt64(max(0, (size / 2) - Int64(sample / 2))),
                    UInt64(max(0, size - Int64(sample)))
                ]
                for offset in offsets {
                    try handle.seek(toOffset: offset)
                    if let chunk = try handle.read(upToCount: sample), !chunk.isEmpty {
                        hasher.update(data: chunk)
                    }
                }
            }
        } catch {
            return nil
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func computeFullSHA256(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        do {
            while true {
                if Task.isCancelled { return nil }
                guard let chunk = try handle.read(upToCount: streamBufferSize), !chunk.isEmpty else { break }
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hashFilesInParallel(
        _ entries: [CanonicalDuplicateEntry],
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (Int) async -> Void
    ) async throws -> [(CanonicalDuplicateEntry, String?)] {
        guard !entries.isEmpty else { return [] }
        let workers = max(1, min(maxConcurrency, entries.count))
        var results: [(CanonicalDuplicateEntry, String?)] = []
        results.reserveCapacity(entries.count)

        try await withThrowingTaskGroup(of: (CanonicalDuplicateEntry, String?).self) { group in
            var nextIndex = 0
            func enqueueNext() {
                guard nextIndex < entries.count else { return }
                let entry = entries[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    let digest = computeFullSHA256(path: entry.path)
                    return (entry, digest)
                }
            }

            for _ in 0..<workers { enqueueNext() }

            var completed = 0
            while let item = try await group.next() {
                results.append(item)
                completed += 1
                if completed % 10 == 0 || completed == entries.count {
                    await onProgress(completed)
                }
                enqueueNext()
            }
        }
        return results
    }
}
