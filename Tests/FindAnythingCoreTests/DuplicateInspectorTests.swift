import Darwin
import FindAnythingCore
import Foundation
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
}
