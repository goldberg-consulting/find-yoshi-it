import Darwin
import Foundation

/// A user-confirmed selection of duplicate file paths to move to Trash for one duplicate group.
public struct DuplicateTrashSelection: Codable, Sendable, Equatable {
    public let groupFingerprint: String
    public let targetPaths: [String]
    /// Must be explicitly `true` to allow trashing a primary local copy when no other primary local copy
    /// survives (only permitted when at least one other verified copy, such as a backup or secondary copy, survives on disk).
    public let allowRemovingLastPrimaryLocalCopy: Bool

    public init(
        groupFingerprint: String,
        targetPaths: [String],
        allowRemovingLastPrimaryLocalCopy: Bool = false
    ) {
        self.groupFingerprint = groupFingerprint
        self.targetPaths = targetPaths
        self.allowRemovingLastPrimaryLocalCopy = allowRemovingLastPrimaryLocalCopy
    }
}

/// Recorded metadata for a single file moved to Trash, enabling Undo restoration.
public struct TrashedDuplicateRecord: Identifiable, Codable, Sendable, Equatable {
    public var id: String { originalURL.path }
    public let originalURL: URL
    public let trashedURL: URL
    public let byteSize: Int64
    public let allocatedLocalBytes: Int64
    public let sha256: String
    public let sourceID: String

    public init(
        originalURL: URL,
        trashedURL: URL,
        byteSize: Int64,
        allocatedLocalBytes: Int64,
        sha256: String,
        sourceID: String
    ) {
        self.originalURL = originalURL
        self.trashedURL = trashedURL
        self.byteSize = byteSize
        self.allocatedLocalBytes = allocatedLocalBytes
        self.sha256 = sha256
        self.sourceID = sourceID
    }
}

/// One Move-to-Trash batch recorded for **Undo Last Trash**.
public struct DuplicateTrashBatch: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let items: [TrashedDuplicateRecord]
    public let reclaimedLocalBytes: Int64

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        items: [TrashedDuplicateRecord],
        reclaimedLocalBytes: Int64
    ) {
        self.id = id
        self.createdAt = createdAt
        self.items = items
        self.reclaimedLocalBytes = reclaimedLocalBytes
    }

    public var totalLogicalBytes: Int64 {
        items.reduce(Int64(0)) { $0 + $1.byteSize }
    }
}

/// Reason a selected duplicate file was refused or skipped rather than moved to Trash.
public enum DuplicateTrashSkipReason: String, Codable, Sendable, Equatable {
    case lastSurvivingCopy
    case onlySurvivorSharesInode
    case wouldRemoveLastPrimaryLocalCopy
    case missing
    case notRegularFile
    case cloudPlaceholder
    case modifiedSinceScan
    case trashUnsupported
    case trashFailed
    case notInGroup

    public var displayLabel: String {
        switch self {
        case .lastSurvivingCopy:
            return "Last surviving copy protected"
        case .onlySurvivorSharesInode:
            return "Hard-linked to sole surviving copy"
        case .wouldRemoveLastPrimaryLocalCopy:
            return "Only primary local copy protected"
        case .missing:
            return "File no longer exists"
        case .notRegularFile:
            return "Not a regular file"
        case .cloudPlaceholder:
            return "Cloud-only placeholder (SF_DATALESS)"
        case .modifiedSinceScan:
            return "File changed since scan"
        case .trashUnsupported:
            return "Volume does not support Trash"
        case .trashFailed:
            return "Could not move to Trash"
        case .notInGroup:
            return "Not in duplicate group"
        }
    }
}

/// Details of one file that was safely skipped or refused during a Move-to-Trash operation.
public struct DuplicateTrashSkippedItem: Identifiable, Codable, Sendable, Equatable {
    public var id: String { "\(groupFingerprint)|\(path)" }
    public let path: String
    public let groupFingerprint: String
    public let reason: DuplicateTrashSkipReason
    public let detail: String

    public init(path: String, groupFingerprint: String, reason: DuplicateTrashSkipReason, detail: String) {
        self.path = path
        self.groupFingerprint = groupFingerprint
        self.reason = reason
        self.detail = detail
    }
}

/// Outcome returned by `DuplicateTrashEngine.trashDuplicates` and `SearchEngine.trashDuplicates`.
public struct DuplicateTrashResult: Sendable, Equatable {
    public let batch: DuplicateTrashBatch?
    public let skipped: [DuplicateTrashSkippedItem]
    public let trashedCount: Int
    public let reclaimedLocalBytes: Int64

    public init(
        batch: DuplicateTrashBatch?,
        skipped: [DuplicateTrashSkippedItem],
        trashedCount: Int,
        reclaimedLocalBytes: Int64
    ) {
        self.batch = batch
        self.skipped = skipped
        self.trashedCount = trashedCount
        self.reclaimedLocalBytes = reclaimedLocalBytes
    }
}

/// Details of a file that could not be restored during Undo.
public struct DuplicateUndoFailure: Identifiable, Codable, Sendable, Equatable {
    public var id: String { originalURL.path }
    public let originalURL: URL
    public let trashedURL: URL
    public let reason: String

    public init(originalURL: URL, trashedURL: URL, reason: String) {
        self.originalURL = originalURL
        self.trashedURL = trashedURL
        self.reason = reason
    }
}

/// Outcome returned by `DuplicateTrashEngine.undoTrashBatch` and `SearchEngine.undoDuplicateTrash`.
public struct DuplicateUndoResult: Sendable, Equatable {
    public let restored: [TrashedDuplicateRecord]
    public let failed: [DuplicateUndoFailure]

    public init(restored: [TrashedDuplicateRecord], failed: [DuplicateUndoFailure]) {
        self.restored = restored
        self.failed = failed
    }
}

/// Internal filesystem adapter so production exclusively uses `FileManager.default.trashItem(at:resultingItemURL:)`
/// (never `removeItem`), while unit tests can deterministically exercise `SF_DATALESS` and Trash-unsupported volumes.
struct DuplicateTrashFileSystem: Sendable {
    var probe: @Sendable (String, SourceKind, Bool) -> StorageProbeResult
    var hashFile: @Sendable (String) -> String?
    var trashItem: @Sendable (URL) throws -> URL
    var restoreItem: @Sendable (URL, URL) throws -> Void
    var pathExistsLstat: @Sendable (String) -> Bool

    static let live = DuplicateTrashFileSystem(
        probe: { path, sourceKind, inspectExtent in
            DuplicateInspector.probeStorage(path: path, sourceKind: sourceKind, inspectAPFSExtent: inspectExtent)
        },
        hashFile: { path in
            DuplicateInspector.computeFullSHA256(path: path)
        },
        trashItem: { url in
            var resulting: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            guard let trashedURL = resulting as URL? else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSLocalizedDescriptionKey: "macOS Trash did not report a resulting URL for \(url.lastPathComponent)."
                ])
            }
            return trashedURL
        },
        restoreItem: { trashedURL, originalURL in
            let parentDir = originalURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parentDir.path) {
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            try FileManager.default.moveItem(at: trashedURL, to: originalURL)
        },
        pathExistsLstat: { path in
            var st = stat()
            return lstat(path, &st) == 0
        }
    )
}

/// Safe Move-to-Trash and Undo engine for verified duplicate files.
/// Enforces Trash-only deletion, last-copy protection, freshness verification, cloud-placeholder protection,
/// hard-link inode protection, APFS clone accounting, and primary-local copy protection.
public enum DuplicateTrashEngine {
    private static let mtimeToleranceSeconds: Double = 0.001

    private struct InodeIdentity: Hashable {
        let volumeID: UInt64
        let inode: UInt64
    }

    private struct ExtentIdentity: Hashable {
        let volumeID: UInt64
        let blockOffset: Int64
    }

    private struct VerifiedSurvivor {
        let copy: DuplicateCopy
        let probe: StorageProbeResult
        var inodeIdentity: InodeIdentity? {
            guard let vol = probe.volumeID, let ino = probe.inode else { return nil }
            return InodeIdentity(volumeID: vol, inode: ino)
        }
        var isPrimaryLocal: Bool {
            !copy.isBackup && copy.sourceRole == .primary && copy.sourceKind == .local
        }
    }

    /// Moves selected redundant duplicate files to macOS Trash after verifying all core safety invariants.
    public static func trashDuplicates(
        selections: [DuplicateTrashSelection],
        in groups: [DuplicateGroup]
    ) async throws -> DuplicateTrashResult {
        try await trashDuplicates(selections: selections, in: groups, fileSystem: .live)
    }

    static func trashDuplicates(
        selections: [DuplicateTrashSelection],
        in groups: [DuplicateGroup],
        fileSystem: DuplicateTrashFileSystem
    ) async throws -> DuplicateTrashResult {
        let groupsByFingerprint = Dictionary(uniqueKeysWithValues: groups.map { ($0.fingerprint, $0) })

        var trashedRecords: [TrashedDuplicateRecord] = []
        var skippedItems: [DuplicateTrashSkippedItem] = []
        var totalReclaimedLocalBytes: Int64 = 0
        var globallyTrashedPaths = Set<String>()

        for selection in selections {
            try Task.checkCancellation()
            let canonicalTargets = deduplicatePaths(selection.targetPaths)
            guard !canonicalTargets.isEmpty else { continue }

            guard let group = groupsByFingerprint[selection.groupFingerprint] else {
                for path in canonicalTargets {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: path,
                        groupFingerprint: selection.groupFingerprint,
                        reason: .notInGroup,
                        detail: "Duplicate group is no longer present in the current scan."
                    ))
                }
                continue
            }

            let copiesByPath = Dictionary(uniqueKeysWithValues: group.copies.map { ($0.path, $0) })
            var validTargetCopies: [DuplicateCopy] = []
            for path in canonicalTargets {
                if globallyTrashedPaths.contains(path) { continue }
                if let copy = copiesByPath[path] {
                    validTargetCopies.append(copy)
                } else {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: path,
                        groupFingerprint: group.fingerprint,
                        reason: .notInGroup,
                        detail: "File path is not a member of duplicate group \(group.displayName)."
                    ))
                }
            }
            guard !validTargetCopies.isEmpty else { continue }

            let targetPathSet = Set(validTargetCopies.map(\.path))
            let nonSelectedCopies = group.copies.filter { !targetPathSet.contains($0.path) && !globallyTrashedPaths.contains($0.path) }

            // Invariant 1 (Never delete the last copy): refuse if all copies in the group were selected.
            guard !nonSelectedCopies.isEmpty else {
                for copy in validTargetCopies {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: copy.path,
                        groupFingerprint: group.fingerprint,
                        reason: .lastSurvivingCopy,
                        detail: "Refused to trash all copies of \(group.displayName); at least one copy must remain."
                    ))
                }
                continue
            }

            // Live-verify surviving non-selected copies on disk (exists, regular file, non-dataless, matching size & SHA-256).
            var verifiedSurvivors: [VerifiedSurvivor] = []
            for candidate in nonSelectedCopies {
                try Task.checkCancellation()
                let probe = fileSystem.probe(candidate.path, candidate.sourceKind, candidate.sourceKind != .network)
                guard probe.exists,
                      probe.isRegularFile,
                      !probe.isCloudPlaceholder,
                      probe.liveSize == group.logicalFileSize else {
                    continue
                }
                guard let digest = fileSystem.hashFile(candidate.path), digest == group.fingerprint else {
                    continue
                }
                verifiedSurvivors.append(VerifiedSurvivor(copy: candidate, probe: probe))
            }

            // Invariant 1 (live): refuse if zero unchecked copies could be verified alive and intact on disk.
            guard !verifiedSurvivors.isEmpty else {
                for copy in validTargetCopies {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: copy.path,
                        groupFingerprint: group.fingerprint,
                        reason: .lastSurvivingCopy,
                        detail: "No surviving copy of \(group.displayName) could be verified intact on disk."
                    ))
                }
                continue
            }

            let hasSurvivingPrimaryLocal = verifiedSurvivors.contains(where: \.isPrimaryLocal)
            var trashedInGroup: [(copy: DuplicateCopy, probe: StorageProbeResult, trashedURL: URL)] = []

            for target in validTargetCopies {
                try Task.checkCancellation()

                // Invariant 5 (Backup / primary-local guard): never accidentally delete the last primary local copy
                // unless explicitly requested while another verified copy survives.
                let targetIsPrimaryLocal = !target.isBackup && target.sourceRole == .primary && target.sourceKind == .local
                if targetIsPrimaryLocal && !hasSurvivingPrimaryLocal && !selection.allowRemovingLastPrimaryLocalCopy {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .wouldRemoveLastPrimaryLocalCopy,
                        detail: "Kept \(target.filename) because it is the only remaining primary local copy (only backup or secondary copies survive)."
                    ))
                    continue
                }

                // Invariant 2 & 3 (Freshness via live lstat + SF_DATALESS cloud guard before opening/hashing).
                let probe = fileSystem.probe(target.path, target.sourceKind, target.sourceKind != .network)
                guard probe.exists else {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .missing,
                        detail: "File is no longer present on disk."
                    ))
                    continue
                }
                guard probe.isRegularFile else {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .notRegularFile,
                        detail: "Path is no longer a regular file (e.g. symlink or directory)."
                    ))
                    continue
                }
                if probe.isCloudPlaceholder {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .cloudPlaceholder,
                        detail: "Refused to trash cloud-only SF_DATALESS placeholder without downloading."
                    ))
                    continue
                }

                if probe.liveSize != target.logicalSize || probe.liveSize != group.logicalFileSize {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .modifiedSinceScan,
                        detail: "File size changed since scanning (expected \(target.logicalSize) B, found \(probe.liveSize ?? -1) B)."
                    ))
                    continue
                }

                if let liveMtime = probe.liveMtime,
                   abs(liveMtime - target.modifiedAt.timeIntervalSince1970) > mtimeToleranceSeconds {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .modifiedSinceScan,
                        detail: "File modification timestamp changed since scanning."
                    ))
                    continue
                }

                // Invariant 4 (Hard-link guard) + live re-check that a distinct-inode verified survivor still exists.
                let targetInode: InodeIdentity? = {
                    guard let vol = probe.volumeID, let ino = probe.inode else { return nil }
                    return InodeIdentity(volumeID: vol, inode: ino)
                }()

                let liveSurvivors = verifiedSurvivors.filter { survivor in
                    fileSystem.pathExistsLstat(survivor.copy.path)
                }
                guard !liveSurvivors.isEmpty else {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .lastSurvivingCopy,
                        detail: "Surviving copy disappeared before trashing \(target.filename)."
                    ))
                    continue
                }

                if let targetInode {
                    let hasDistinctInodeSurvivor = liveSurvivors.contains { survivor in
                        guard let survivorInode = survivor.inodeIdentity else { return true }
                        return survivorInode != targetInode
                    }
                    if !hasDistinctInodeSurvivor {
                        skippedItems.append(DuplicateTrashSkippedItem(
                            path: target.path,
                            groupFingerprint: group.fingerprint,
                            reason: .onlySurvivorSharesInode,
                            detail: "Refused to trash because all surviving copies share the same underlying inode (hard link)."
                        ))
                        continue
                    }
                }

                // Final freshness check: verify live content hash still matches the scanned SHA-256.
                guard let liveDigest = fileSystem.hashFile(target.path), liveDigest == group.fingerprint else {
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: .modifiedSinceScan,
                        detail: "File content hash (SHA-256) changed since scanning."
                    ))
                    continue
                }

                // Safe Move-to-Trash ONLY (never removeItem).
                let originalURL = URL(fileURLWithPath: target.path)
                do {
                    let trashedURL = try fileSystem.trashItem(originalURL)
                    globallyTrashedPaths.insert(target.path)
                    trashedInGroup.append((copy: target, probe: probe, trashedURL: trashedURL))
                } catch {
                    let reason: DuplicateTrashSkipReason = isTrashUnsupportedError(error) ? .trashUnsupported : .trashFailed
                    let detail = reason == .trashUnsupported
                        ? "This volume does not support macOS Trash; permanent deletion is disabled for safety."
                        : "Could not move to Trash: \(error.localizedDescription)"
                    skippedItems.append(DuplicateTrashSkippedItem(
                        path: target.path,
                        groupFingerprint: group.fingerprint,
                        reason: reason,
                        detail: detail
                    ))
                }
            }

            // Compute exact local reclaimed bytes for this group, excluding hard links and APFS clones
            // that share physical blocks with any remaining (non-trashed) copy in the group.
            if !trashedInGroup.isEmpty {
                let trashedSet = Set(trashedInGroup.map { $0.copy.path })
                var remainingInodes = Set<InodeIdentity>()
                var remainingExtents = Set<ExtentIdentity>()

                // Include verified survivors and any skipped targets that remain on disk.
                for survivor in verifiedSurvivors {
                    if let vol = survivor.probe.volumeID {
                        if let ino = survivor.probe.inode {
                            remainingInodes.insert(InodeIdentity(volumeID: vol, inode: ino))
                        }
                        if let off = survivor.probe.firstPhysicalBlockOffset, off > 0 {
                            remainingExtents.insert(ExtentIdentity(volumeID: vol, blockOffset: off))
                        }
                    }
                }
                for copy in group.copies where !trashedSet.contains(copy.path) {
                    if let vol = copy.volumeID {
                        if let ino = copy.inode {
                            remainingInodes.insert(InodeIdentity(volumeID: vol, inode: ino))
                        }
                        if let off = copy.firstPhysicalBlockOffset, off > 0 {
                            remainingExtents.insert(ExtentIdentity(volumeID: vol, blockOffset: off))
                        }
                    }
                }

                var countedInodes = Set<InodeIdentity>()
                var countedExtents = Set<ExtentIdentity>()

                for item in trashedInGroup {
                    var itemReclaimed: Int64 = 0
                    if item.copy.sourceKind != .network && !item.probe.isCloudPlaceholder {
                        if let vol = item.probe.volumeID {
                            let inodeKey = item.probe.inode.map { InodeIdentity(volumeID: vol, inode: $0) }
                            let extentKey = item.probe.firstPhysicalBlockOffset.flatMap { $0 > 0 ? ExtentIdentity(volumeID: vol, blockOffset: $0) : nil }
                            let sharedWithRemaining = (inodeKey.map { remainingInodes.contains($0) } ?? false)
                                || (extentKey.map { remainingExtents.contains($0) } ?? false)
                            let alreadyCounted = (inodeKey.map { !countedInodes.insert($0).inserted } ?? false)
                                || (extentKey.map { !countedExtents.insert($0).inserted } ?? false)
                            if !sharedWithRemaining && !alreadyCounted {
                                itemReclaimed = item.probe.allocatedLocalBytes > 0 ? item.probe.allocatedLocalBytes : item.copy.logicalSize
                            }
                        } else if item.copy.storageRelation == .independent {
                            itemReclaimed = item.probe.allocatedLocalBytes > 0 ? item.probe.allocatedLocalBytes : item.copy.logicalSize
                        }
                    }

                    totalReclaimedLocalBytes += itemReclaimed
                    trashedRecords.append(TrashedDuplicateRecord(
                        originalURL: URL(fileURLWithPath: item.copy.path),
                        trashedURL: item.trashedURL,
                        byteSize: item.copy.logicalSize,
                        allocatedLocalBytes: itemReclaimed,
                        sha256: group.fingerprint,
                        sourceID: item.copy.sourceID
                    ))
                }
            }
        }

        let batch: DuplicateTrashBatch? = trashedRecords.isEmpty
            ? nil
            : DuplicateTrashBatch(items: trashedRecords, reclaimedLocalBytes: totalReclaimedLocalBytes)

        return DuplicateTrashResult(
            batch: batch,
            skipped: skippedItems,
            trashedCount: trashedRecords.count,
            reclaimedLocalBytes: totalReclaimedLocalBytes
        )
    }

    /// Restores each item in a `DuplicateTrashBatch` by moving `trashedURL` back to `originalURL` if unoccupied.
    public static func undoTrashBatch(_ batch: DuplicateTrashBatch) async throws -> DuplicateUndoResult {
        try await undoTrashBatch(batch, fileSystem: .live)
    }

    static func undoTrashBatch(
        _ batch: DuplicateTrashBatch,
        fileSystem: DuplicateTrashFileSystem
    ) async throws -> DuplicateUndoResult {
        var restored: [TrashedDuplicateRecord] = []
        var failed: [DuplicateUndoFailure] = []

        for record in batch.items {
            try Task.checkCancellation()
            guard fileSystem.pathExistsLstat(record.trashedURL.path) else {
                failed.append(DuplicateUndoFailure(
                    originalURL: record.originalURL,
                    trashedURL: record.trashedURL,
                    reason: "File is no longer present in Trash."
                ))
                continue
            }
            guard !fileSystem.pathExistsLstat(record.originalURL.path) else {
                failed.append(DuplicateUndoFailure(
                    originalURL: record.originalURL,
                    trashedURL: record.trashedURL,
                    reason: "Original path is already occupied; refused to overwrite."
                ))
                continue
            }
            do {
                try fileSystem.restoreItem(record.trashedURL, record.originalURL)
                restored.append(record)
            } catch {
                failed.append(DuplicateUndoFailure(
                    originalURL: record.originalURL,
                    trashedURL: record.trashedURL,
                    reason: error.localizedDescription
                ))
            }
        }

        return DuplicateUndoResult(restored: restored, failed: failed)
    }

    private static func deduplicatePaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in paths {
            let standardized = URL(fileURLWithPath: raw).standardizedFileURL.path
            if seen.insert(standardized).inserted {
                result.append(standardized)
            }
        }
        return result
    }

    private static func isTrashUnsupportedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFeatureUnsupportedError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(ENOTSUP) || nsError.code == Int(EOPNOTSUPP)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain == NSPOSIXErrorDomain && (underlying.code == Int(ENOTSUP) || underlying.code == Int(EOPNOTSUPP)) {
                return true
            }
        }
        let message = nsError.localizedDescription.lowercased()
        return message.contains("trash") && (message.contains("not support") || message.contains("unsupported") || message.contains("doesn't have a trash"))
    }
}
