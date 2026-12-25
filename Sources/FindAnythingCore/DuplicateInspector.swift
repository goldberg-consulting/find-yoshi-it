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

/// Summary report returned by `SearchEngine.inspectDuplicates`.
public struct DuplicateReport: Codable, Sendable, Equatable {
    public let scannedAt: Date
    public let options: DuplicateScanOptions
    public let groups: [DuplicateGroup]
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
    let isCloudPlaceholder: Bool
    let volumeID: UInt64?
    let inode: UInt64?
    let allocatedLocalBytes: Int64
    let firstPhysicalBlockOffset: Int64?
    let liveSize: Int64?
}

enum DuplicateInspector {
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

        let report = DuplicateReport(
            scannedAt: Date(),
            options: options,
            groups: Array(builtGroups.prefix(options.maxGroups)),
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
        let ranked = entries.sorted { survivorScore($0) > survivorScore($1) }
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

        // Probe live storage layout for every copy (read-only).
        var probesByPath: [String: StorageProbeResult] = [:]
        for entry in ranked {
            probesByPath[entry.path] = probeStorage(
                path: entry.path,
                sourceKind: entry.source.kind,
                inspectAPFSExtent: entry.source.kind != .network
            )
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
    static func survivorScore(_ entry: CanonicalDuplicateEntry) -> Int {
        var score = 0
        if !entry.isBackup { score += 10_000 }
        switch entry.source.kind {
        case .local: score += 3_000
        case .external: score += 1_500
        case .network: score += 500
        }

        let lowerPath = entry.path.lowercased()
        let lowerName = entry.filename.lowercased()
        let stem = (lowerName as NSString).deletingPathExtension

        if lowerPath.contains("/documents/") { score += 400 }
        if lowerPath.contains("/downloads/") { score -= 500 }
        if lowerPath.contains("/desktop/") { score -= 250 }
        if lowerPath.contains("/tmp/") || lowerPath.contains("/temp/") { score -= 800 }

        // Penalize copy-suffixed filenames like "report (1).pdf", "report copy.pdf", "report copy 2.pdf".
        if stem.hasSuffix(" copy")
            || stem.range(of: #" copy \d+$"#, options: .regularExpression) != nil
            || stem.range(of: #" \(\d+\)$"#, options: .regularExpression) != nil {
            score -= 400
        }

        // Mild preference for shallower, cleaner paths.
        let depth = entry.path.split(separator: "/").count
        score -= min(depth * 15, 300)

        return score
    }

    // MARK: - Low-level macOS Storage Probing & Hashing

    static func probeStorage(path: String, sourceKind: SourceKind, inspectAPFSExtent: Bool) -> StorageProbeResult {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return StorageProbeResult(
                exists: false,
                isCloudPlaceholder: false,
                volumeID: nil,
                inode: nil,
                allocatedLocalBytes: 0,
                firstPhysicalBlockOffset: nil,
                liveSize: nil
            )
        }

        let isDataless = (st.st_flags & datalessFlag) != 0
        var isCloudEvicted = isDataless
        if !isCloudEvicted && st.st_size > 0 && st.st_blocks == 0 && sourceKind == .local {
            let url = URL(fileURLWithPath: path)
            if let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
               values.ubiquitousItemDownloadingStatus == .notDownloaded {
                isCloudEvicted = true
            }
        }

        let allocatedBytes: Int64 = isCloudEvicted ? 0 : Int64(st.st_blocks) * 512
        var physicalOffset: Int64? = nil

        if inspectAPFSExtent && !isCloudEvicted && (st.st_mode & S_IFMT) == S_IFREG && st.st_size > 0 {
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
            isCloudPlaceholder: isCloudEvicted,
            volumeID: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino),
            allocatedLocalBytes: allocatedBytes,
            firstPhysicalBlockOffset: physicalOffset,
            liveSize: Int64(st.st_size)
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
