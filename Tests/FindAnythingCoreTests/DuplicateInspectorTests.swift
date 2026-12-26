import Darwin
@testable import FindAnythingCore
import Foundation
import os
import XCTest

final class DuplicateInspectorTests: XCTestCase {
    private func makeWorkspace() throws -> (root: URL, db: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TroveDuplicateTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, root.appendingPathComponent("Library.sqlite"))
    }

    func test_nestedOverlappingSources_collapseIdenticalCanonicalPathsWithoutFalseDuplicates() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let parentDir = root.appendingPathComponent("Parent", isDirectory: true)
        let childDir = parentDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: childDir, withIntermediateDirectories: true)
        let fileURL = childDir.appendingPathComponent("notes.txt")
        try Data(repeating: 0x41, count: 4096).write(to: fileURL)

        let engine = try SearchEngine(databaseURL: db)
        let parentSource = try await engine.addSource(url: parentDir)
        let childSource = try await engine.addSource(url: childDir)
        try await engine.scan(sourceID: parentSource.id)
        try await engine.scan(sourceID: childSource.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1))
        XCTAssertTrue(report.groups.isEmpty, "Identical canonical path indexed under two overlapping sources must not appear as a duplicate")
        XCTAssertGreaterThanOrEqual(report.overlappingCatalogEntriesCollapsed, 1)
        XCTAssertEqual(report.totalLocalReclaimableBytes, 0)
    }

    func test_backupRole_classifiesPrimaryPlusBackupAsByDesignAndPersistsRole() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let primaryDir = root.appendingPathComponent("Documents", isDirectory: true)
        let backupDir = root.appendingPathComponent("BackupDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

        let payload = Data((0..<8192).map { UInt8($0 % 251) })
        try payload.write(to: primaryDir.appendingPathComponent("report.txt"))
        try payload.write(to: backupDir.appendingPathComponent("report.txt"))

        let engine = try SearchEngine(databaseURL: db)
        let primarySource = try await engine.addSource(url: primaryDir)
        var backupSource = try await engine.addSource(url: backupDir)
        backupSource.role = .backup
        try await engine.updateSource(backupSource)

        let reloadedSources = try await engine.sources()
        XCTAssertEqual(reloadedSources.first(where: { $0.id == backupSource.id })?.role, .backup)

        try await engine.scan(sourceID: primarySource.id)
        try await engine.scan(sourceID: backupSource.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1))
        XCTAssertEqual(report.groups.count, 1)
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.disposition, .backedUpByDesign)
        XCTAssertEqual(group.primaryCopyCount, 1)
        XCTAssertEqual(group.backupCopyCount, 1)
        XCTAssertEqual(group.grossReclaimableBytes, 0)
        XCTAssertEqual(group.localReclaimableBytes, 0)
        XCTAssertEqual(report.backedUpByDesignGroupCount, 1)
        XCTAssertEqual(report.redundantGroupCount, 0)

        // Adding a second primary copy makes the group redundant, but only the 1 extra primary is reclaimable.
        try payload.write(to: primaryDir.appendingPathComponent("report (1).txt"))
        try await engine.scan(sourceID: primarySource.id)

        let secondReport = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1))
        let updatedGroup = try XCTUnwrap(secondReport.groups.first)
        XCTAssertEqual(updatedGroup.disposition, .redundant)
        XCTAssertEqual(updatedGroup.primaryCopyCount, 2)
        XCTAssertEqual(updatedGroup.backupCopyCount, 1)
        XCTAssertEqual(updatedGroup.grossReclaimableBytes, Int64(payload.count))
        XCTAssertGreaterThan(updatedGroup.localReclaimableBytes, 0)
        XCTAssertEqual(updatedGroup.survivor?.filename, "report.txt")
    }

    func test_unfingerprintedBinaryFiles_useTwoStageHashingAndCacheFingerprints() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let size = 16_384
        let matchingBytes = Data((0..<size).map { UInt8(($0 * 7) % 256) })
        var differentBytes = matchingBytes
        differentBytes[size / 2] ^= 0xFF // Same size, different middle byte

        try matchingBytes.write(to: dataDir.appendingPathComponent("clip_a.bin"))
        try matchingBytes.write(to: dataDir.appendingPathComponent("clip_b.bin"))
        try differentBytes.write(to: dataDir.appendingPathComponent("clip_unique.bin"))

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: dataDir)
        try await engine.scan(sourceID: source.id)

        let firstReport = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024, includeUnfingerprintedFiles: true))
        XCTAssertEqual(firstReport.groups.count, 1)
        XCTAssertEqual(firstReport.groups.first?.copies.count, 2)
        XCTAssertEqual(firstReport.newlyHashedFiles, 2)
        XCTAssertEqual(firstReport.groups.first?.grossReclaimableBytes, Int64(size))

        // Second scan should reuse cached SHA-256 fingerprints without re-hashing.
        let secondReport = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024, includeUnfingerprintedFiles: true))
        XCTAssertEqual(secondReport.groups.count, 1)
        XCTAssertEqual(secondReport.newlyHashedFiles, 0)
    }

    func test_hardLinks_reportZeroLocalReclaimableBytes() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let original = folder.appendingPathComponent("dataset.bin")
        let linked = folder.appendingPathComponent("dataset_hardlink.bin")
        try Data((0..<32_768).map { UInt8($0 % 239) }).write(to: original)
        XCTAssertEqual(link(original.path, linked.path), 0, "POSIX hard link creation failed")

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.copies.count, 2)
        XCTAssertEqual(group.hardLinkCount, 1)
        XCTAssertEqual(group.localReclaimableBytes, 0)
        XCTAssertEqual(report.hardLinkCopiesDetected, 1)
        XCTAssertEqual(report.totalLocalReclaimableBytes, 0)
    }

    func test_apfsClone_detectsSharedPhysicalExtentsAndReportsZeroLocalReclaimableBytes() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = root.appendingPathComponent("Clones", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let original = folder.appendingPathComponent("model.bin")
        let cloned = folder.appendingPathComponent("model_clone.bin")
        try Data((0..<131_072).map { UInt8(($0 * 13) % 256) }).write(to: original)

        let rc = clonefile(original.path, cloned.path, 0)
        guard rc == 0 else {
            throw XCTSkip("Temporary directory filesystem does not support APFS clonefile (errno=\(errno))")
        }

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.copies.count, 2)
        XCTAssertEqual(group.apfsCloneCount, 1)
        XCTAssertEqual(group.localReclaimableBytes, 0)
        XCTAssertEqual(report.apfsCloneCopiesDetected, 1)
        XCTAssertEqual(report.totalLocalReclaimableBytes, 0)
    }

    func test_survivorRanking_prefersDocumentsCleanNameOverDownloadsCopy() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

        let payload = Data(repeating: 0x55, count: 8192)
        try payload.write(to: docs.appendingPathComponent("paper.bin"))
        try payload.write(to: downloads.appendingPathComponent("paper (1).bin"))

        let engine = try SearchEngine(databaseURL: db)
        let docsSource = try await engine.addSource(url: docs)
        let downloadsSource = try await engine.addSource(url: downloads)
        try await engine.scan(sourceID: docsSource.id)
        try await engine.scan(sourceID: downloadsSource.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.survivor?.filename, "paper.bin")
        XCTAssertEqual(group.survivor?.sourceID, docsSource.id)
    }

    // MARK: - Phase 2: Safe Move-to-Trash, Safety Invariants, Undo, Smart Keep & Folder Pairs

    func test_trashDuplicates_refusesDeletingLastCopy_whenAllSelectedOrSurvivorMissingOrAltered() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = Data((0..<12_288).map { UInt8(($0 * 11) % 256) })
        let copyA = dir.appendingPathComponent("brief.bin")
        let copyB = dir.appendingPathComponent("brief (1).bin")
        try payload.write(to: copyA)
        try payload.write(to: copyB)

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)

        // 1. Selecting ALL copies must be refused completely.
        let (allResult, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [copyA.path, copyB.path])],
            in: report
        )
        XCTAssertEqual(allResult.trashedCount, 0)
        XCTAssertNil(allResult.batch)
        XCTAssertEqual(allResult.skipped.count, 2)
        XCTAssertTrue(allResult.skipped.allSatisfy { $0.reason == .lastSurvivingCopy })
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyB.path))

        // 2. Modifying the unchecked survivor so its hash no longer matches must refuse trashing copyB.
        var altered = payload
        altered[0] ^= 0xFF
        try altered.write(to: copyA)
        let (alteredSurvivorResult, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [copyB.path])],
            in: report
        )
        XCTAssertEqual(alteredSurvivorResult.trashedCount, 0)
        XCTAssertEqual(alteredSurvivorResult.skipped.first?.reason, .lastSurvivingCopy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyB.path))

        // 3. Deleting the unchecked survivor externally must refuse trashing copyB.
        try FileManager.default.removeItem(at: copyA)
        let (missingSurvivorResult, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [copyB.path])],
            in: report
        )
        XCTAssertEqual(missingSurvivorResult.trashedCount, 0)
        XCTAssertEqual(missingSurvivorResult.skipped.first?.reason, .lastSurvivingCopy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyB.path))
    }

    func test_trashDuplicates_refusesModifiedOrSymlinkTarget() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = Data((0..<16_384).map { UInt8(($0 * 17) % 256) })
        let keep = dir.appendingPathComponent("original.bin")
        let modifiedContent = dir.appendingPathComponent("modified_content.bin")
        let modifiedSize = dir.appendingPathComponent("modified_size.bin")
        let touched = dir.appendingPathComponent("touched.bin")
        let symlinked = dir.appendingPathComponent("symlinked.bin")

        for url in [keep, modifiedContent, modifiedSize, touched, symlinked] {
            try payload.write(to: url)
        }

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.copies.count, 5)

        // Mutate each target after scanning.
        var differentSameSize = payload
        differentSameSize[100] ^= 0xAA
        try differentSameSize.write(to: modifiedContent)
        // Even if mtime were somehow preserved, SHA-256 must catch it; keep original mtime to test content hash check directly.
        if let originalMtime = group.copies.first(where: { $0.path == modifiedContent.path })?.modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: originalMtime], ofItemAtPath: modifiedContent.path)
        }

        try (payload + Data([0x01, 0x02])).write(to: modifiedSize)

        let futureDate = Date().addingTimeInterval(120)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: touched.path)

        try FileManager.default.removeItem(at: symlinked)
        try FileManager.default.createSymbolicLink(at: symlinked, withDestinationURL: keep)

        let (result, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(
                groupFingerprint: group.fingerprint,
                targetPaths: [modifiedContent.path, modifiedSize.path, touched.path, symlinked.path]
            )],
            in: report
        )

        XCTAssertEqual(result.trashedCount, 0)
        XCTAssertNil(result.batch)
        let reasonsByPath = Dictionary(uniqueKeysWithValues: result.skipped.map { ($0.path, $0.reason) })
        XCTAssertEqual(reasonsByPath[modifiedContent.path], .modifiedSinceScan)
        XCTAssertEqual(reasonsByPath[modifiedSize.path], .modifiedSinceScan)
        XCTAssertEqual(reasonsByPath[touched.path], .modifiedSinceScan)
        XCTAssertEqual(reasonsByPath[symlinked.path], .notRegularFile)

        // All files must remain untouched on disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: modifiedContent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: modifiedSize.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: touched.path))
        var st = stat()
        XCTAssertEqual(lstat(symlinked.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
    }

    func test_trashDuplicates_refusesCloudDatalessPlaceholder_withoutTriggeringDownload() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("iCloudSim", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = Data((0..<8192).map { UInt8($0 % 211) })
        let localKeep = dir.appendingPathComponent("keep.bin")
        let cloudStub = dir.appendingPathComponent("stub.bin")
        try payload.write(to: localKeep)
        try payload.write(to: cloudStub)

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)
        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)

        let stubPath = cloudStub.standardizedFileURL.path
        let openedStub = OSAllocatedUnfairLock(initialState: false)
        let trashedStub = OSAllocatedUnfairLock(initialState: false)

        var fs = DuplicateTrashFileSystem.live
        fs.probe = { path, kind, inspect in
            let real = DuplicateInspector.probeStorage(path: path, sourceKind: kind, inspectAPFSExtent: inspect)
            if URL(fileURLWithPath: path).standardizedFileURL.path == stubPath {
                return StorageProbeResult(
                    exists: real.exists,
                    isRegularFile: real.isRegularFile,
                    isCloudPlaceholder: true,
                    volumeID: real.volumeID,
                    inode: real.inode,
                    allocatedLocalBytes: 0,
                    firstPhysicalBlockOffset: nil,
                    liveSize: real.liveSize,
                    liveMtime: real.liveMtime
                )
            }
            return real
        }
        fs.hashFile = { path in
            if URL(fileURLWithPath: path).standardizedFileURL.path == stubPath {
                openedStub.withLock { $0 = true }
            }
            return DuplicateInspector.computeFullSHA256(path: path)
        }
        fs.trashItem = { url in
            if url.standardizedFileURL.path == stubPath {
                trashedStub.withLock { $0 = true }
            }
            return try DuplicateTrashFileSystem.live.trashItem(url)
        }

        let (result, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [cloudStub.path])],
            in: report,
            fileSystem: fs
        )

        XCTAssertEqual(result.trashedCount, 0)
        XCTAssertEqual(result.skipped.first?.reason, .cloudPlaceholder)
        XCTAssertFalse(openedStub.withLock { $0 }, "Cloud placeholder must never be opened or hashed")
        XCTAssertFalse(trashedStub.withLock { $0 }, "Cloud placeholder must never be passed to trashItem")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloudStub.path))
    }

    func test_trashDuplicates_refusesHardLinkWhenAllSurvivorsShareInode() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("Links", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = Data((0..<32_768).map { UInt8(($0 * 5) % 256) })
        let original = dir.appendingPathComponent("data.bin")
        let hardLinked = dir.appendingPathComponent("data_link.bin")
        try payload.write(to: original)
        XCTAssertEqual(link(original.path, hardLinked.path), 0)

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)

        // Default selection must leave hard link unchecked and estimated savings must be 0.
        XCTAssertTrue(DuplicateInspector.defaultTrashSelection(for: group).isEmpty)
        XCTAssertEqual(DuplicateInspector.estimatedLocalReclaimableBytes(for: group, selectedPaths: [hardLinked.path]), 0)

        // Attempting to trash the hard link when the only survivor shares the same inode must be refused.
        let (result, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [hardLinked.path])],
            in: report
        )
        XCTAssertEqual(result.trashedCount, 0)
        XCTAssertEqual(result.reclaimedLocalBytes, 0)
        XCTAssertEqual(result.skipped.first?.reason, .onlySurvivorSharesInode)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hardLinked.path))
    }

    func test_trashDuplicates_refusesWhenVolumeDoesNotSupportTrash_withoutPermanentDelete() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("NoTrashVol", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let payload = Data((0..<8192).map { UInt8($0 % 199) })
        let keep = dir.appendingPathComponent("keep.bin")
        let extra = dir.appendingPathComponent("extra.bin")
        try payload.write(to: keep)
        try payload.write(to: extra)

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: dir)
        try await engine.scan(sourceID: source.id)
        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)

        var fs = DuplicateTrashFileSystem.live
        fs.trashItem = { _ in
            throw CocoaError(.featureUnsupported)
        }

        let (result, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [extra.path])],
            in: report,
            fileSystem: fs
        )

        XCTAssertEqual(result.trashedCount, 0)
        XCTAssertEqual(result.skipped.first?.reason, .trashUnsupported)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extra.path), "Must never fall back to permanent removeItem")
    }

    func test_trashDuplicates_backupGuard_protectsOnlyPrimaryLocalCopyUnlessExplicitlyConfirmed() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let primaryDir = root.appendingPathComponent("Documents", isDirectory: true)
        let backupDir = root.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

        let payload = Data((0..<10_240).map { UInt8($0 % 233) })
        let primaryFile = primaryDir.appendingPathComponent("archive.bin")
        let backupFile = backupDir.appendingPathComponent("archive.bin")
        try payload.write(to: primaryFile)
        try payload.write(to: backupFile)

        let engine = try SearchEngine(databaseURL: db)
        let primarySource = try await engine.addSource(url: primaryDir)
        var backupSource = try await engine.addSource(url: backupDir)
        backupSource.role = .backup
        try await engine.updateSource(backupSource)
        try await engine.scan(sourceID: primarySource.id)
        try await engine.scan(sourceID: backupSource.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.disposition, .backedUpByDesign)

        // Default selection must keep both primary and backup unchecked.
        XCTAssertTrue(DuplicateInspector.defaultTrashSelection(for: group).isEmpty)

        // Without explicit opt-in, trashing the only primary local copy is refused.
        let (refused, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(
                groupFingerprint: group.fingerprint,
                targetPaths: [primaryFile.path],
                allowRemovingLastPrimaryLocalCopy: false
            )],
            in: report
        )
        XCTAssertEqual(refused.trashedCount, 0)
        XCTAssertEqual(refused.skipped.first?.reason, .wouldRemoveLastPrimaryLocalCopy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryFile.path))

        // With explicit opt-in while the backup survives intact on disk, trashing succeeds and Undo restores it cleanly.
        let (allowed, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(
                groupFingerprint: group.fingerprint,
                targetPaths: [primaryFile.path],
                allowRemovingLastPrimaryLocalCopy: true
            )],
            in: report
        )
        XCTAssertEqual(allowed.trashedCount, 1)
        let batch = try XCTUnwrap(allowed.batch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: batch.items[0].trashedURL.path))

        // Immediately Undo so ~/.Trash stays completely clean after the test.
        let undo = try await engine.undoDuplicateTrash(batch)
        XCTAssertEqual(undo.restored.count, 1)
        XCTAssertTrue(undo.failed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryFile.path))
    }

    func test_trashDuplicates_realTrash_undoRestore_indexSync_andOccupiedDestinationGuard() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let parentDir = root.appendingPathComponent("Workspace", isDirectory: true)
        let docsDir = parentDir.appendingPathComponent("Documents", isDirectory: true)
        let downloadsDir = parentDir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

        let payload = Data((0..<24_576).map { UInt8(($0 * 29) % 256) })
        let keepFile = docsDir.appendingPathComponent("proposal.bin")
        let extraA = downloadsDir.appendingPathComponent("proposal (1).bin")
        let extraB = downloadsDir.appendingPathComponent("proposal copy.bin")
        try payload.write(to: keepFile)
        try payload.write(to: extraA)
        try payload.write(to: extraB)

        // Register overlapping parent + child sources so we verify index sync across overlapping sources.
        let engine = try SearchEngine(databaseURL: db)
        let parentSource = try await engine.addSource(url: parentDir)
        let downloadsSource = try await engine.addSource(url: downloadsDir)
        try await engine.scan(sourceID: parentSource.id)
        try await engine.scan(sourceID: downloadsSource.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.copies.count, 3)
        XCTAssertEqual(group.survivor?.path, keepFile.standardizedFileURL.path)

        let defaults = DuplicateInspector.defaultTrashSelection(for: group)
        XCTAssertEqual(defaults, Set([extraA.standardizedFileURL.path, extraB.standardizedFileURL.path]))

        // Move both redundant copies to real macOS Trash.
        let (trashResult, updatedReport) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: Array(defaults))],
            in: report
        )

        XCTAssertEqual(trashResult.trashedCount, 2)
        XCTAssertTrue(trashResult.skipped.isEmpty)
        XCTAssertGreaterThan(trashResult.reclaimedLocalBytes, 0)
        let batch = try XCTUnwrap(trashResult.batch)
        XCTAssertEqual(batch.items.count, 2)
        XCTAssertTrue(batch.items.allSatisfy { $0.sha256 == group.fingerprint && $0.byteSize == Int64(payload.count) })

        // Verify disk state: survivor intact, redundant copies moved to Trash.
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extraA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extraB.path))
        for item in batch.items {
            XCTAssertTrue(FileManager.default.fileExists(atPath: item.trashedURL.path))
        }

        // Verify live report and SearchEngine index updated immediately across both overlapping sources.
        XCTAssertTrue(updatedReport.groups.isEmpty)
        XCTAssertTrue(updatedReport.folderPairs.isEmpty)
        let postTrashScan = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024, includeUnfingerprintedFiles: false))
        XCTAssertTrue(postTrashScan.groups.isEmpty, "Trashed paths must be removed from Library.sqlite across all overlapping sources")

        // Occupy extraB's original path before Undo to verify Undo never overwrites occupied destinations.
        let blockerPayload = Data("new file occupying path".utf8)
        try blockerPayload.write(to: extraB)

        let firstUndo = try await engine.undoDuplicateTrash(batch)
        XCTAssertEqual(firstUndo.restored.count, 1)
        XCTAssertEqual(firstUndo.restored.first?.originalURL.standardizedFileURL.path, extraA.standardizedFileURL.path)
        XCTAssertEqual(firstUndo.failed.count, 1)
        XCTAssertEqual(firstUndo.failed.first?.originalURL.standardizedFileURL.path, extraB.standardizedFileURL.path)
        XCTAssertEqual(try Data(contentsOf: extraA), payload)
        XCTAssertEqual(try Data(contentsOf: extraB), blockerPayload, "Occupied destination must not be overwritten")

        // Verify restored file is immediately back in Trove's index & duplicate inspection.
        let afterFirstUndoReport = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024, includeUnfingerprintedFiles: false))
        XCTAssertEqual(afterFirstUndoReport.groups.count, 1)
        XCTAssertEqual(afterFirstUndoReport.groups.first?.copies.count, 2)

        // Remove blocker and restore extraB too so ~/.Trash stays completely clean.
        try FileManager.default.removeItem(at: extraB)
        let remainingItems = batch.items.filter { $0.originalURL.standardizedFileURL.path == extraB.standardizedFileURL.path }
        let secondUndo = try await engine.undoDuplicateTrash(DuplicateTrashBatch(items: remainingItems, reclaimedLocalBytes: 0))
        XCTAssertEqual(secondUndo.restored.count, 1)
        XCTAssertTrue(secondUndo.failed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: extraB), payload)

        let afterFullUndoReport = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024, includeUnfingerprintedFiles: false))
        XCTAssertEqual(afterFullUndoReport.groups.first?.copies.count, 3)
    }

    func test_smartKeepHeuristics_ranksPrimaryCleanPathsAboveDownloadsTmpAndCopySuffixes() {
        let cleanDocs = DuplicateInspector.survivorScore(
            path: "/Users/eli/Documents/project/disclosure.docx",
            filename: "disclosure.docx",
            sourceKind: .local,
            isBackup: false
        )
        let noSpaceParenCopy = DuplicateInspector.survivorScore(
            path: "/Users/eli/Documents/project/disclosure(1).docx",
            filename: "disclosure(1).docx",
            sourceKind: .local,
            isBackup: false
        )
        let downloadsClean = DuplicateInspector.survivorScore(
            path: "/Users/eli/Downloads/disclosure.docx",
            filename: "disclosure.docx",
            sourceKind: .local,
            isBackup: false
        )
        let tmpArchive = DuplicateInspector.survivorScore(
            path: "/private/tmp/vellum-inventory/disclosure.docx",
            filename: "disclosure.docx",
            sourceKind: .local,
            isBackup: false
        )
        let backupCopy = DuplicateInspector.survivorScore(
            path: "/Volumes/Backup/disclosure.docx",
            filename: "disclosure.docx",
            sourceKind: .network,
            isBackup: true
        )

        XCTAssertGreaterThan(cleanDocs, noSpaceParenCopy)
        XCTAssertGreaterThan(cleanDocs, downloadsClean)
        XCTAssertGreaterThan(downloadsClean, tmpArchive)
        XCTAssertGreaterThan(tmpArchive, backupCopy)

        // Copy-suffixed ancestor folders like "springflow-main 2" and "backup_sharelatex (1)" must score below clean folders.
        let cleanFolder = DuplicateInspector.survivorScore(
            path: "/Users/eli/Downloads/springflow-main/decks/deck.pdf",
            filename: "deck.pdf",
            sourceKind: .local,
            isBackup: false
        )
        let numberedFolder = DuplicateInspector.survivorScore(
            path: "/Users/eli/Downloads/springflow-main 2/decks/deck.pdf",
            filename: "deck.pdf",
            sourceKind: .local,
            isBackup: false
        )
        XCTAssertGreaterThan(cleanFolder, numberedFolder)

        let cleanBackupDir = DuplicateInspector.survivorScore(
            path: "/Users/eli/Documents/aware-archive/backup_sharelatex/fig.png",
            filename: "fig.png",
            sourceKind: .local,
            isBackup: false
        )
        let parenBackupDir = DuplicateInspector.survivorScore(
            path: "/Users/eli/Documents/aware-archive/backup_sharelatex (1)/fig.png",
            filename: "fig.png",
            sourceKind: .local,
            isBackup: false
        )
        XCTAssertGreaterThan(cleanBackupDir, parenBackupDir)
    }

    func test_folderPairAggregation_rollsUpSubtrees_preservesSingleFolderPairs_andSortsByLocalSavings() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Duplicated subtree with 2 distinct subfolder pairs (largest savings -> should roll up & sort first).
        let treeA1 = root.appendingPathComponent("Projects/springflow-main/decks", isDirectory: true)
        let treeA2 = root.appendingPathComponent("Projects/springflow-main/assets", isDirectory: true)
        let treeB1 = root.appendingPathComponent("Downloads/springflow-main 2/decks", isDirectory: true)
        let treeB2 = root.appendingPathComponent("Downloads/springflow-main 2/assets", isDirectory: true)

        // 2. Single exact folder pair (medium savings -> should preserve exact folder names).
        let patentKeep = root.appendingPathComponent("Documents/patent_application", isDirectory: true)
        let patentDup = root.appendingPathComponent("Downloads/patent_application", isDirectory: true)

        // 3. Same-folder duplicate (smallest savings -> isSameFolder == true).
        let looseDir = root.appendingPathComponent("Downloads/Loose", isDirectory: true)

        for d in [treeA1, treeA2, treeB1, treeB2, patentKeep, patentDup, looseDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let bigDeck = Data((0..<49_152).map { UInt8(($0 * 3) % 256) })
        let bigAsset = Data((0..<49_152).map { UInt8(($0 * 7) % 256) })
        let medPatent = Data((0..<24_576).map { UInt8(($0 * 13) % 256) })
        let smallLoose = Data((0..<8_192).map { UInt8(($0 * 19) % 256) })

        try bigDeck.write(to: treeA1.appendingPathComponent("deck.bin"))
        try bigDeck.write(to: treeB1.appendingPathComponent("deck.bin"))
        try bigAsset.write(to: treeA2.appendingPathComponent("asset.bin"))
        try bigAsset.write(to: treeB2.appendingPathComponent("asset.bin"))

        try medPatent.write(to: patentKeep.appendingPathComponent("disclosure.bin"))
        try medPatent.write(to: patentDup.appendingPathComponent("disclosure.bin"))

        try smallLoose.write(to: looseDir.appendingPathComponent("note.bin"))
        try smallLoose.write(to: looseDir.appendingPathComponent("note (1).bin"))

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: root)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        XCTAssertEqual(report.folderPairs.count, 3)

        // Verify sorted descending by localReclaimableBytes.
        XCTAssertGreaterThanOrEqual(report.folderPairs[0].localReclaimableBytes, report.folderPairs[1].localReclaimableBytes)
        XCTAssertGreaterThanOrEqual(report.folderPairs[1].localReclaimableBytes, report.folderPairs[2].localReclaimableBytes)

        // First pair: rolled-up springflow-main ↔ springflow-main 2 containing both files.
        let rolled = report.folderPairs[0]
        XCTAssertFalse(rolled.isSameFolder)
        XCTAssertEqual(rolled.keepFolder, root.appendingPathComponent("Projects/springflow-main").standardizedFileURL.path)
        XCTAssertEqual(rolled.redundantFolder, root.appendingPathComponent("Downloads/springflow-main 2").standardizedFileURL.path)
        XCTAssertEqual(rolled.fileCount, 2)
        XCTAssertEqual(rolled.defaultRedundantPathsByGroup.values.reduce(0) { $0 + $1.count }, 2)

        // Second pair: exact folder pair preserving "patent_application".
        let exact = report.folderPairs[1]
        XCTAssertFalse(exact.isSameFolder)
        XCTAssertEqual(exact.keepFolder, patentKeep.standardizedFileURL.path)
        XCTAssertEqual(exact.redundantFolder, patentDup.standardizedFileURL.path)
        XCTAssertEqual(exact.fileCount, 1)

        // Third pair: same-folder duplicates inside Downloads/Loose.
        let same = report.folderPairs[2]
        XCTAssertTrue(same.isSameFolder)
        XCTAssertEqual(same.keepFolder, looseDir.standardizedFileURL.path)
        XCTAssertEqual(same.redundantFolder, looseDir.standardizedFileURL.path)
        XCTAssertEqual(same.fileCount, 1)
    }

    func test_apfsClone_selectionAndTrash_reportZeroLocalReclaimedBytes() async throws {
        let (root, db) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = root.appendingPathComponent("CloneCleanup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let original = folder.appendingPathComponent("weights.bin")
        let cloned = folder.appendingPathComponent("weights_clone.bin")
        try Data((0..<131_072).map { UInt8(($0 * 23) % 256) }).write(to: original)

        guard clonefile(original.path, cloned.path, 0) == 0 else {
            throw XCTSkip("Temporary directory filesystem does not support APFS clonefile (errno=\(errno))")
        }

        let engine = try SearchEngine(databaseURL: db)
        let source = try await engine.addSource(url: folder)
        try await engine.scan(sourceID: source.id)

        let report = try await engine.inspectDuplicates(options: DuplicateScanOptions(minimumFileSize: 1024))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.apfsCloneCount, 1)

        // Default selection must keep APFS clone unchecked and estimate 0 local bytes saved.
        XCTAssertTrue(DuplicateInspector.defaultTrashSelection(for: group).isEmpty)
        XCTAssertEqual(DuplicateInspector.estimatedLocalReclaimableBytes(for: group, selectedPaths: [cloned.standardizedFileURL.path]), 0)

        // If user explicitly selects the APFS clone to trash, reclaimedLocalBytes must still be 0.
        let (result, _) = try await engine.trashDuplicates(
            selections: [DuplicateTrashSelection(groupFingerprint: group.fingerprint, targetPaths: [cloned.path])],
            in: report
        )
        XCTAssertEqual(result.trashedCount, 1)
        XCTAssertEqual(result.reclaimedLocalBytes, 0)

        // Restore immediately via Undo so ~/.Trash stays clean.
        if let batch = result.batch {
            let undo = try await engine.undoDuplicateTrash(batch)
            XCTAssertEqual(undo.restored.count, 1)
        }
    }
}
