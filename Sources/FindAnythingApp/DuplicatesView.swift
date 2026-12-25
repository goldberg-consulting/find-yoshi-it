import FindAnythingCore
import SwiftUI

struct DuplicatesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var filter: DuplicateFilter = .redundant
    @State private var sortOrder: DuplicateSort = .localSavings
    @State private var searchText = ""
    @State private var expandedGroups = Set<String>()

    enum DuplicateFilter: String, CaseIterable, Identifiable {
        case redundant = "Redundant"
        case backedUpByDesign = "Backed up by design"
        case backupOnly = "Inside backups"
        case all = "All"

        var id: String { rawValue }
    }

    enum DuplicateSort: String, CaseIterable, Identifiable {
        case localSavings = "Local savings"
        case grossSavings = "Logical savings"
        case copies = "Copy count"
        case name = "Name"

        var id: String { rawValue }
    }

    private static let sizePresets: [(label: String, bytes: Int64)] = [
        ("All sizes", 1),
        ("≥ 100 KB", 100 * 1024),
        ("≥ 1 MB", 1_048_576),
        ("≥ 10 MB", 10 * 1_048_576),
        ("≥ 100 MB", 100 * 1_048_576)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                controlsCard
                backupSourcesBar

                if model.isScanningDuplicates, let progress = model.duplicateProgress {
                    progressBanner(progress)
                }

                if let error = model.duplicateError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.orange)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }

                if let report = model.duplicateReport {
                    summaryCards(report)
                    reportNotices(report)
                    groupFilterBar(report)
                    groupList(report)
                } else if !model.isScanningDuplicates {
                    emptyState
                }
            }
            .padding(32)
        }
        .background(Palette.canvas)
    }

    // MARK: - Header & Controls

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                SectionEyebrow(text: "Storage analysis · Read-only")
                Text("Duplicate Inspector")
                    .font(.system(size: 24, weight: .semibold))
                Text("Find byte-identical files, separate intentional backups, and estimate true local space reclaimable on APFS.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.isScanningDuplicates {
                Button { model.stopDuplicateScan() } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(QuietButtonStyle())
                .padding(.top, 8)
            } else {
                Button { model.scanDuplicates() } label: {
                    Label(model.duplicateReport == nil ? "Scan for Duplicates" : "Rescan", systemImage: "doc.on.doc")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.ready || model.sources.isEmpty)
                .padding(.top, 8)
            }
        }
    }

    private var controlsCard: some View {
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Text("Minimum size")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Minimum size", selection: $model.duplicateOptions.minimumFileSize) {
                    ForEach(Self.sizePresets, id: \.bytes) { preset in
                        Text(preset.label).tag(preset.bytes)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
            }

            Toggle("Hash large unfingerprinted files", isOn: $model.duplicateOptions.includeUnfingerprintedFiles)
                .font(.system(size: 12))
                .help("Runs a fast head/middle/tail partial hash first, then full SHA-256 only on collisions. Skips cloud-evicted placeholders.")

            Spacer()

            Label("No files modified", systemImage: "lock.shield")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Palette.accent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 10))
    }

    private var backupSourcesBar: some View {
        let backupSources = model.sources.filter { $0.role == .backup }
        return HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.accent)
            if backupSources.isEmpty {
                Text("No backup locations marked yet — mark a drive or NAS as a backup source so copies there count as intentional backups.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Text("Backup locations:")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                ForEach(backupSources) { source in
                    Text(source.name)
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Palette.accent.opacity(0.12), in: Capsule())
                        .foregroundStyle(Palette.accent)
                }
            }
            Spacer()
            Menu {
                ForEach(model.sources) { source in
                    Button {
                        model.toggleBackupRole(source)
                    } label: {
                        Label(
                            source.name,
                            systemImage: source.role == .backup ? "checkmark.circle.fill" : "circle"
                        )
                    }
                }
            } label: {
                Text("Backup sources…")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.sources.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 10))
    }

    private func progressBanner(_ progress: DuplicateScanProgress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if progress.fraction == nil {
                    ProgressView().controlSize(.small)
                }
                Text(progress.phase)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if progress.total > 1 {
                    Text("\(progress.completed.formatted()) / \(progress.total.formatted())")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            if let fraction = progress.fraction {
                ProgressView(value: fraction, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(Palette.accent)
            }
        }
        .padding(16)
        .background(Palette.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Summary Cards & Notices

    private func summaryCards(_ report: DuplicateReport) -> some View {
        HStack(spacing: 14) {
            metricCard(
                label: "Local reclaimable",
                value: formatBytes(report.totalLocalReclaimableBytes),
                detail: report.totalGrossReclaimableBytes != report.totalLocalReclaimableBytes
                    ? "Logical: \(formatBytes(report.totalGrossReclaimableBytes))"
                    : "True APFS / disk bytes",
                symbol: "internaldrive"
            )
            metricCard(
                label: "Cloud & NAS reclaimable",
                value: formatBytes(report.totalCloudOrNetworkReclaimableBytes),
                detail: "Network shares & evicted copies",
                symbol: "network"
            )
            metricCard(
                label: "Redundant groups",
                value: report.redundantGroupCount.formatted(),
                detail: "2+ primary copies",
                symbol: "doc.on.doc"
            )
            metricCard(
                label: "Backed up by design",
                value: report.backedUpByDesignGroupCount.formatted(),
                detail: "Protected backup copies",
                symbol: "externaldrive.badge.checkmark"
            )
        }
    }

    private func metricCard(label: String, value: String, detail: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(label).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: symbol).foregroundStyle(Palette.accent)
            }
            Text(value).font(.system(size: 24, weight: .semibold)).monospacedDigit()
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func reportNotices(_ report: DuplicateReport) -> some View {
        let notices = buildNotices(report)
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(notices, id: \.self) { note in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.accent)
                            .padding(.top, 1)
                        Text(note)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.paper, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func buildNotices(_ report: DuplicateReport) -> [String] {
        var notes: [String] = []
        if report.overlappingCatalogEntriesCollapsed > 0 {
            notes.append("Collapsed \(report.overlappingCatalogEntriesCollapsed.formatted()) overlapping catalog entries from nested sources (for example `/` and `Documents`) so the same file on disk is never counted as a duplicate.")
        }
        if report.apfsCloneCopiesDetected > 0 || report.hardLinkCopiesDetected > 0 {
            var parts: [String] = []
            if report.apfsCloneCopiesDetected > 0 {
                parts.append("\(report.apfsCloneCopiesDetected.formatted()) APFS Copy-on-Write clone\(report.apfsCloneCopiesDetected == 1 ? "" : "s")")
            }
            if report.hardLinkCopiesDetected > 0 {
                parts.append("\(report.hardLinkCopiesDetected.formatted()) hard link\(report.hardLinkCopiesDetected == 1 ? "" : "s")")
            }
            notes.append("Detected \(parts.joined(separator: " and ")) sharing physical disk blocks — excluded from local reclaimable space (0 local bytes freed).")
        }
        if report.cloudPlaceholdersSkipped > 0 {
            notes.append("Skipped \(report.cloudPlaceholdersSkipped.formatted()) cloud-evicted placeholder\(report.cloudPlaceholdersSkipped == 1 ? "" : "s") without triggering downloads.")
        }
        if report.newlyHashedFiles > 0 {
            var msg = "Verified and cached SHA-256 hashes for \(report.newlyHashedFiles.formatted()) previously unfingerprinted candidate file\(report.newlyHashedFiles == 1 ? "" : "s")."
            if report.remainingUnhashedCandidates > 0 {
                msg += " \(report.remainingUnhashedCandidates.formatted()) more candidate files remain; click Rescan to continue."
            }
            notes.append(msg)
        }
        return notes
    }

    // MARK: - Filter & Group List

    private func groupFilterBar(_ report: DuplicateReport) -> some View {
        HStack(spacing: 10) {
            ForEach(DuplicateFilter.allCases) { item in
                let count = countForFilter(item, in: report)
                Button {
                    filter = item
                } label: {
                    HStack(spacing: 5) {
                        Text(item.rawValue)
                        Text(count.formatted())
                            .monospacedDigit()
                            .foregroundStyle(filter == item ? Palette.accent : .secondary)
                    }
                    .font(.system(size: 11.5, weight: filter == item ? .semibold : .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        filter == item ? Palette.accent.opacity(0.14) : Palette.paper,
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .foregroundStyle(filter == item ? Palette.accent : .primary)
                }
                .buttonStyle(.plain)
            }

            Spacer()

            TextField("Filter by filename or path…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .frame(width: 210)

            Picker("Sort", selection: $sortOrder) {
                ForEach(DuplicateSort.allCases) { order in
                    Text(order.rawValue).tag(order)
                }
            }
            .labelsHidden()
            .frame(width: 130)
        }
    }

    private func countForFilter(_ item: DuplicateFilter, in report: DuplicateReport) -> Int {
        switch item {
        case .redundant: return report.groups.filter { $0.disposition == .redundant }.count
        case .backedUpByDesign: return report.groups.filter { $0.disposition == .backedUpByDesign }.count
        case .backupOnly: return report.groups.filter { $0.disposition == .backupOnlyRedundant }.count
        case .all: return report.groups.count
        }
    }

    private func filteredGroups(_ report: DuplicateReport) -> [DuplicateGroup] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = report.groups.filter { group in
            let matchesTab: Bool
            switch filter {
            case .redundant: matchesTab = group.disposition == .redundant
            case .backedUpByDesign: matchesTab = group.disposition == .backedUpByDesign
            case .backupOnly: matchesTab = group.disposition == .backupOnlyRedundant
            case .all: matchesTab = true
            }
            guard matchesTab else { return false }
            guard !needle.isEmpty else { return true }
            return group.displayName.lowercased().contains(needle)
                || group.copies.contains { $0.path.lowercased().contains(needle) }
        }

        return matching.sorted { lhs, rhs in
            switch sortOrder {
            case .localSavings:
                if lhs.localReclaimableBytes != rhs.localReclaimableBytes { return lhs.localReclaimableBytes > rhs.localReclaimableBytes }
                return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
            case .grossSavings:
                return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
            case .copies:
                if lhs.copies.count != rhs.copies.count { return lhs.copies.count > rhs.copies.count }
                return lhs.logicalFileSize > rhs.logicalFileSize
            case .name:
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
        }
    }

    @ViewBuilder
    private func groupList(_ report: DuplicateReport) -> some View {
        let groups = filteredGroups(report)
        if groups.isEmpty {
            VStack(spacing: 8) {
                Text("No duplicate groups match this filter.")
                    .font(.system(size: 13.5, weight: .medium))
                Text("Try switching tabs, lowering the minimum file size, or rescanning with unfingerprinted hashing enabled.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
            .background(Palette.paper, in: RoundedRectangle(cornerRadius: 12))
        } else {
            LazyVStack(spacing: 10) {
                ForEach(groups) { group in
                    duplicateGroupCard(group)
                }
            }
        }
    }

    private func duplicateGroupCard(_ group: DuplicateGroup) -> some View {
        let isExpanded = expandedGroups.contains(group.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded { expandedGroups.remove(group.id) }
                else { expandedGroups.insert(group.id) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)

                    FileIconView(
                        path: group.survivor?.path ?? "",
                        isFolder: false,
                        fileExtension: group.fileExtension,
                        isOffline: group.survivor?.storageRelation == .unavailable,
                        size: 28
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(group.displayName)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            pill("\(group.copies.count) copies", color: .secondary)
                            if group.disposition == .backedUpByDesign {
                                pill("Backed up by design", color: Palette.accent)
                            } else if group.apfsCloneCount > 0 {
                                pill("\(group.apfsCloneCount) APFS clone", color: .blue)
                            } else if group.hardLinkCount > 0 {
                                pill("\(group.hardLinkCount) hard link", color: .blue)
                            }
                        }
                        Text("\(formatBytes(group.logicalFileSize)) each · SHA-256 \(group.fingerprint.prefix(12))…")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        if group.localReclaimableBytes > 0 {
                            Text("Save \(formatBytes(group.localReclaimableBytes)) local")
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(Palette.accent)
                        } else if group.cloudOrNetworkReclaimableBytes > 0 {
                            Text("Save \(formatBytes(group.cloudOrNetworkReclaimableBytes)) remote")
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.orange)
                        } else {
                            Text("0 B local savings")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        if group.grossReclaimableBytes > group.localReclaimableBytes && group.localReclaimableBytes > 0 {
                            Text("Logical \(formatBytes(group.grossReclaimableBytes))")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider().overlay(Palette.line)
                VStack(spacing: 0) {
                    ForEach(group.copies) { copy in
                        duplicateCopyRow(copy)
                        if copy.id != group.copies.last?.id {
                            Divider().overlay(Palette.line).padding(.leading, 44)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 11))
    }

    private func duplicateCopyRow(_ copy: DuplicateCopy) -> some View {
        HStack(spacing: 12) {
            Image(systemName: copy.isRecommendedSurvivor ? "checkmark.seal.fill" : (copy.isBackup ? "externaldrive.badge.checkmark" : "doc.on.doc"))
                .font(.system(size: 13))
                .foregroundStyle(copy.isRecommendedSurvivor ? Palette.accent : (copy.isBackup ? .blue : .secondary))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(copy.sourceName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    copyBadge(copy)
                }
                Text(copy.path)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(copy.storageRelation == .cloudPlaceholder ? "0 B local" : formatBytes(copy.allocatedLocalBytes > 0 ? copy.allocatedLocalBytes : copy.logicalSize))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(copy.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                Button { model.revealPath(copy.path) } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
                .buttonStyle(QuietButtonStyle())
                .help("Reveal in Finder")

                Button { model.openPath(copy.path) } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 12))
                }
                .buttonStyle(QuietButtonStyle())
                .help("Open file")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func copyBadge(_ copy: DuplicateCopy) -> some View {
        if copy.isRecommendedSurvivor {
            pill("Keep (recommended)", color: Palette.accent)
        } else if copy.isBackup {
            pill("Backup (by design)", color: .blue)
        } else {
            switch copy.storageRelation {
            case .apfsClone:
                pill("APFS clone · 0 B local", color: .blue)
            case .hardLink:
                pill("Hard link · 0 B local", color: .blue)
            case .cloudPlaceholder:
                pill("Cloud placeholder", color: .orange)
            case .unavailable:
                pill("Offline / missing", color: .secondary)
            case .independent:
                pill(copy.suggestedAction == .apfsCloneCandidate ? "Duplicate (APFS cloneable)" : "Duplicate copy", color: .orange)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Palette.accent)
            Text("Inspect duplicate files safely")
                .font(.system(size: 15, weight: .semibold))
            Text("Scans your catalog for byte-identical copies, collapses overlapping sources, respects backup locations, and detects APFS clones and hard links so reclaim estimates reflect real disk space.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button { model.scanDuplicates() } label: {
                Label("Scan for Duplicates", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.ready || model.sources.isEmpty)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 12))
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .foregroundStyle(color)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
