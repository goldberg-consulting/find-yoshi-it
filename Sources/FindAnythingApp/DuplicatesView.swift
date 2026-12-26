import FindAnythingCore
import SwiftUI

struct DuplicatesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var viewMode: DuplicateViewMode = .files
    @State private var filter: DuplicateFilter = .redundant
    @State private var sortOrder: DuplicateSort = .localSavings
    @State private var folderSortOrder: FolderPairSort = .localSavings
    @State private var searchText = ""
    @State private var expandedGroups = Set<String>()
    @State private var expandedFolderPairs = Set<String>()
    @State private var selectedPathsByGroup: [String: Set<String>] = [:]
    @State private var lastInitializedScanDate: Date?
    @State private var showTrashConfirmation = false

    enum DuplicateViewMode: String, CaseIterable, Identifiable {
        case files = "Files"
        case folderPairs = "Folder Pairs"

        var id: String { rawValue }
    }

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

    enum FolderPairSort: String, CaseIterable, Identifiable {
        case localSavings = "Local savings"
        case fileCount = "File count"
        case folderName = "Folder name"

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
            VStack(alignment: .leading, spacing: 20) {
                header
                controlsCard
                backupSourcesBar

                if model.isScanningDuplicates, let progress = model.duplicateProgress {
                    progressBanner(progress)
                }

                if model.isTrashingDuplicates {
                    trashingProgressBanner
                }

                if let error = model.duplicateError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.orange)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }

                if let trashResult = model.lastTrashResult {
                    trashOutcomeBanner(trashResult)
                } else if let undoResult = model.lastUndoResult {
                    undoOutcomeBanner(undoResult)
                }

                if let report = model.duplicateReport {
                    summaryCards(report)
                    reportNotices(report)
                    modeAndActionBar(report)
                    filterBar(report)
                    if viewMode == .files {
                        groupList(report)
                    } else {
                        folderPairList(report)
                    }
                } else if !model.isScanningDuplicates {
                    emptyState
                }
            }
            .padding(32)
        }
        .background(Palette.canvas)
        .onAppear {
            if let report = model.duplicateReport {
                syncSelectionState(with: report)
            }
        }
        .onChange(of: model.duplicateReport) { _, newReport in
            if let newReport {
                syncSelectionState(with: newReport)
            } else {
                selectedPathsByGroup.removeAll()
                lastInitializedScanDate = nil
            }
        }
        .sheet(isPresented: $showTrashConfirmation) {
            if let report = model.duplicateReport {
                let plan = buildConfirmationPlan(for: report)
                DuplicateTrashConfirmationSheet(
                    plan: plan,
                    isTrashing: model.isTrashingDuplicates,
                    onCancel: { showTrashConfirmation = false },
                    onConfirm: {
                        showTrashConfirmation = false
                        let selections = plan.selections
                        Task {
                            _ = await model.trashSelectedDuplicates(selections)
                        }
                    }
                )
            }
        }
    }

    // MARK: - Selection State Management

    private func syncSelectionState(with report: DuplicateReport) {
        if lastInitializedScanDate != report.scannedAt {
            selectedPathsByGroup = DuplicateInspector.defaultTrashSelection(for: report)
            lastInitializedScanDate = report.scannedAt
            return
        }
        let validByFingerprint = Dictionary(
            uniqueKeysWithValues: report.groups.map { ($0.fingerprint, Set($0.copies.map(\.path))) }
        )
        var pruned: [String: Set<String>] = [:]
        for (fingerprint, paths) in selectedPathsByGroup {
            guard let validPaths = validByFingerprint[fingerprint] else { continue }
            let remaining = paths.intersection(validPaths)
            if !remaining.isEmpty {
                pruned[fingerprint] = remaining
            }
        }
        selectedPathsByGroup = pruned
    }

    private func selectedPaths(for group: DuplicateGroup) -> Set<String> {
        selectedPathsByGroup[group.fingerprint] ?? []
    }

    private func isCopySelected(_ copy: DuplicateCopy, in group: DuplicateGroup) -> Bool {
        selectedPaths(for: group).contains(copy.path)
    }

    private func liveSelectableCopies(in group: DuplicateGroup) -> [DuplicateCopy] {
        group.copies.filter { $0.storageRelation != .cloudPlaceholder && $0.storageRelation != .unavailable }
    }

    private func canToggleSelection(of copy: DuplicateCopy, in group: DuplicateGroup) -> Bool {
        if copy.storageRelation == .cloudPlaceholder || copy.storageRelation == .unavailable {
            return false
        }
        let current = selectedPaths(for: group)
        if current.contains(copy.path) {
            return true
        }
        // Never allow checking the last remaining live copy in a group.
        let remainingUnselectedLive = liveSelectableCopies(in: group).filter {
            $0.path != copy.path && !current.contains($0.path)
        }
        return !remainingUnselectedLive.isEmpty
    }

    private func toggleSelection(of copy: DuplicateCopy, in group: DuplicateGroup) {
        guard canToggleSelection(of: copy, in: group) else { return }
        var current = selectedPaths(for: group)
        if current.contains(copy.path) {
            current.remove(copy.path)
        } else {
            current.insert(copy.path)
        }
        if current.isEmpty {
            selectedPathsByGroup.removeValue(forKey: group.fingerprint)
        } else {
            selectedPathsByGroup[group.fingerprint] = current
        }
    }

    private func chooseCopyToKeep(_ keepCopy: DuplicateCopy, in group: DuplicateGroup) {
        guard keepCopy.storageRelation != .cloudPlaceholder && keepCopy.storageRelation != .unavailable else { return }
        var next = Set<String>()
        for copy in group.copies where copy.path != keepCopy.path {
            if !copy.isBackup && copy.sourceRole == .primary && copy.sourceKind == .local && copy.storageRelation == .independent {
                next.insert(copy.path)
            }
        }
        if next.isEmpty {
            selectedPathsByGroup.removeValue(forKey: group.fingerprint)
        } else {
            selectedPathsByGroup[group.fingerprint] = next
        }
    }

    private func selectSmartDefaults(for report: DuplicateReport) {
        selectedPathsByGroup = DuplicateInspector.defaultTrashSelection(for: report)
    }

    private func toggleGroupSmartSelection(_ group: DuplicateGroup) {
        let current = selectedPaths(for: group)
        if !current.isEmpty {
            selectedPathsByGroup.removeValue(forKey: group.fingerprint)
        } else {
            let defaults = DuplicateInspector.defaultTrashSelection(for: group)
            if !defaults.isEmpty {
                selectedPathsByGroup[group.fingerprint] = defaults
            }
        }
    }

    private func isFolderPairFullySelected(_ pair: DuplicateFolderPair) -> Bool {
        let defaults = pair.defaultRedundantPathsByGroup
        guard !defaults.isEmpty else { return false }
        for (fp, paths) in defaults {
            let current = selectedPathsByGroup[fp] ?? []
            if !paths.isSubset(of: current) { return false }
        }
        return true
    }

    private func toggleFolderPairSelection(_ pair: DuplicateFolderPair, exclusive: Bool = false) {
        let defaults = pair.defaultRedundantPathsByGroup
        guard !defaults.isEmpty else { return }
        if exclusive {
            selectedPathsByGroup = defaults
            return
        }
        if isFolderPairFullySelected(pair) {
            for (fp, paths) in defaults {
                var current = selectedPathsByGroup[fp] ?? []
                current.subtract(paths)
                if current.isEmpty {
                    selectedPathsByGroup.removeValue(forKey: fp)
                } else {
                    selectedPathsByGroup[fp] = current
                }
            }
        } else {
            for (fp, paths) in defaults {
                var current = selectedPathsByGroup[fp] ?? []
                current.formUnion(paths)
                selectedPathsByGroup[fp] = current
            }
        }
    }

    private func selectionSummary(for report: DuplicateReport) -> (count: Int, localBytes: Int64, groupCount: Int) {
        var count = 0
        var localBytes: Int64 = 0
        var groupCount = 0
        for group in report.groups {
            let selected = selectedPaths(for: group)
            guard !selected.isEmpty else { continue }
            count += selected.count
            groupCount += 1
            localBytes += DuplicateInspector.estimatedLocalReclaimableBytes(for: group, selectedPaths: selected)
        }
        return (count, localBytes, groupCount)
    }

    private func buildConfirmationPlan(for report: DuplicateReport) -> DuplicateTrashConfirmationPlan {
        var groupPlans: [DuplicateTrashGroupPlan] = []
        var selections: [DuplicateTrashSelection] = []
        var totalFiles = 0
        var totalKept = 0
        var totalLocalBytes: Int64 = 0
        var hasZeroSavingsCloneOrLink = false
        var removesLastPrimaryLocalCount = 0

        for group in report.groups {
            let selected = selectedPaths(for: group)
            guard !selected.isEmpty else { continue }

            let trashedCopies = group.copies.filter { selected.contains($0.path) }
            let keptCopies = group.copies.filter { !selected.contains($0.path) }
            guard !trashedCopies.isEmpty else { continue }

            let localBytes = DuplicateInspector.estimatedLocalReclaimableBytes(for: group, selectedPaths: selected)
            let hasKeptPrimaryLocal = keptCopies.contains {
                !$0.isBackup && $0.sourceRole == .primary && $0.sourceKind == .local
                    && $0.storageRelation != .unavailable && $0.storageRelation != .cloudPlaceholder
            }
            let targetsPrimaryLocal = trashedCopies.contains {
                !$0.isBackup && $0.sourceRole == .primary && $0.sourceKind == .local
            }
            let allowRemovingLastPrimary = targetsPrimaryLocal && !hasKeptPrimaryLocal
            if allowRemovingLastPrimary {
                removesLastPrimaryLocalCount += 1
            }
            if trashedCopies.contains(where: { $0.storageRelation == .apfsClone || $0.storageRelation == .hardLink }) {
                hasZeroSavingsCloneOrLink = true
            }

            totalFiles += trashedCopies.count
            totalKept += keptCopies.count
            totalLocalBytes += localBytes

            selections.append(DuplicateTrashSelection(
                groupFingerprint: group.fingerprint,
                targetPaths: trashedCopies.map(\.path),
                allowRemovingLastPrimaryLocalCopy: allowRemovingLastPrimary
            ))
            groupPlans.append(DuplicateTrashGroupPlan(
                id: group.fingerprint,
                displayName: group.displayName,
                keptCopies: keptCopies,
                trashedCopies: trashedCopies,
                estimatedLocalBytes: localBytes,
                removesLastPrimaryLocal: allowRemovingLastPrimary
            ))
        }

        return DuplicateTrashConfirmationPlan(
            groups: groupPlans,
            selections: selections,
            totalFilesToTrash: totalFiles,
            totalKeptCopies: totalKept,
            estimatedLocalBytes: totalLocalBytes,
            hasZeroSavingsCloneOrLink: hasZeroSavingsCloneOrLink,
            removesLastPrimaryLocalCount: removesLastPrimaryLocalCount
        )
    }

    // MARK: - Header & Controls

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                SectionEyebrow(text: "Storage analysis · Safe Trash cleanup")
                Text("Duplicate Inspector")
                    .font(.system(size: 24, weight: .semibold))
                Text("Find byte-identical files, inspect duplicated folder pairs, and safely move redundant local copies to Trash with Undo.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                if let batch = model.lastTrashBatch, !batch.items.isEmpty {
                    Button {
                        Task { await model.undoLastDuplicateTrash() }
                    } label: {
                        Label("Undo Last Trash (\(batch.items.count))", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(model.isTrashingDuplicates || model.isScanningDuplicates)
                }

                if model.isScanningDuplicates {
                    Button { model.stopDuplicateScan() } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(QuietButtonStyle())
                } else {
                    Button { model.scanDuplicates() } label: {
                        Label(model.duplicateReport == nil ? "Scan for Duplicates" : "Rescan", systemImage: "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.ready || model.sources.isEmpty || model.isTrashingDuplicates)
                }
            }
            .padding(.top, 8)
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

            Label("Trash only · Never deletes last copy", systemImage: "lock.shield")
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
                Text("No backup locations marked yet — mark a drive or NAS as a backup source so copies there stay protected and unchecked by default.")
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

    private var trashingProgressBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Verifying files on disk and updating macOS Trash…")
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
        }
        .padding(14)
        .background(Palette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Post-Action Banners (Trash & Undo)

    private func trashOutcomeBanner(_ result: DuplicateTrashResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: result.trashedCount > 0 ? "trash.circle.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(result.trashedCount > 0 ? Palette.accent : .orange)

                VStack(alignment: .leading, spacing: 2) {
                    if result.trashedCount > 0 {
                        Text("Moved \(result.trashedCount.formatted()) \(result.trashedCount == 1 ? "file" : "files") to Trash · Reclaimed \(formatBytes(result.reclaimedLocalBytes)) local")
                            .font(.system(size: 13, weight: .semibold))
                    } else {
                        Text("No files were moved to Trash")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    if !result.skipped.isEmpty {
                        Text("\(result.skipped.count.formatted()) \(result.skipped.count == 1 ? "item was" : "items were") safely skipped or refused by pre-trash verification.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if let batch = model.lastTrashBatch, !batch.items.isEmpty {
                    Button {
                        Task { await model.undoLastDuplicateTrash() }
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isTrashingDuplicates)
                }

                Button {
                    model.dismissDuplicateActionBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(QuietButtonStyle())
                .help("Dismiss")
            }

            if !result.skipped.isEmpty {
                Divider().overlay(Palette.line)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(result.skipped.prefix(12))) { item in
                        HStack(alignment: .top, spacing: 8) {
                            pill(item.reason.displayLabel, color: .orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(abbreviatePath(item.path))
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(item.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if result.skipped.count > 12 {
                        Text("And \((result.skipped.count - 12).formatted()) more skipped items.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .background(
            (result.trashedCount > 0 ? Palette.accent : Color.orange).opacity(0.08),
            in: RoundedRectangle(cornerRadius: 11)
        )
    }

    private func undoOutcomeBanner(_ result: DuplicateUndoResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: result.failed.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(result.failed.isEmpty ? Palette.accent : .orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Restored \(result.restored.count.formatted()) \(result.restored.count == 1 ? "file" : "files") from Trash")
                        .font(.system(size: 13, weight: .semibold))
                    if !result.failed.isEmpty {
                        Text("\(result.failed.count.formatted()) \(result.failed.count == 1 ? "file" : "files") could not be restored.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    model.dismissDuplicateActionBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(QuietButtonStyle())
            }

            if !result.failed.isEmpty {
                Divider().overlay(Palette.line)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(result.failed.prefix(8)) { failure in
                        Text("\(abbreviatePath(failure.originalURL.path)): \(failure.reason)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(14)
        .background(Palette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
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
                detail: "\(report.folderPairs.filter { $0.disposition == .redundant }.count.formatted()) folder pairs",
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
            notes.append("Detected \(parts.joined(separator: " and ")) sharing physical disk blocks — excluded from local reclaimable space (0 local bytes freed) and left unchecked by default.")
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

    // MARK: - Mode Toggle & Cleanup Action Bar

    private func modeAndActionBar(_ report: DuplicateReport) -> some View {
        let summary = selectionSummary(for: report)
        return HStack(spacing: 12) {
            // Files / Folder Pairs segmented toggle
            HStack(spacing: 3) {
                ForEach(DuplicateViewMode.allCases) { mode in
                    let count = mode == .files ? report.groups.count : report.folderPairs.count
                    let active = viewMode == mode
                    Button {
                        viewMode = mode
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: mode == .files ? "doc.on.doc" : "folder.badge.gearshape")
                                .font(.system(size: 11))
                            Text(mode.rawValue)
                            Text(count.formatted())
                                .monospacedDigit()
                                .foregroundStyle(active ? Palette.accent : .secondary)
                        }
                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            active ? Palette.accent.opacity(0.15) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                        .foregroundStyle(active ? Palette.accent : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Palette.paper, in: RoundedRectangle(cornerRadius: 9))

            Spacer()

            Button {
                selectSmartDefaults(for: report)
            } label: {
                Text("Smart select")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(QuietButtonStyle())
            .help("Select redundant local primary copies while keeping the smart survivor, backups, clones, hard links, and cloud placeholders unchecked.")

            if summary.count > 0 {
                Button {
                    selectedPathsByGroup.removeAll()
                } label: {
                    Text("Clear")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(QuietButtonStyle())

                HStack(spacing: 6) {
                    Text("\(summary.count.formatted()) selected")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("Save \(formatBytes(summary.localBytes)) local")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Palette.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Palette.paper, in: RoundedRectangle(cornerRadius: 8))
            }

            Button {
                showTrashConfirmation = true
            } label: {
                Label("Move Selected to Trash…", systemImage: "trash")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(summary.count == 0 || model.isTrashingDuplicates || model.isScanningDuplicates)
        }
    }

    // MARK: - Filter Bar

    private func filterBar(_ report: DuplicateReport) -> some View {
        HStack(spacing: 10) {
            ForEach(DuplicateFilter.allCases) { item in
                let count = viewMode == .files
                    ? countForFilter(item, in: report)
                    : folderPairCountForFilter(item, in: report)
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

            TextField(viewMode == .files ? "Filter by filename or path…" : "Filter by folder or filename…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .frame(width: 220)

            if viewMode == .files {
                Picker("Sort", selection: $sortOrder) {
                    ForEach(DuplicateSort.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
            } else {
                Picker("Sort", selection: $folderSortOrder) {
                    ForEach(FolderPairSort.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
            }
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

    private func folderPairCountForFilter(_ item: DuplicateFilter, in report: DuplicateReport) -> Int {
        switch item {
        case .redundant: return report.folderPairs.filter { $0.disposition == .redundant }.count
        case .backedUpByDesign: return report.folderPairs.filter { $0.disposition == .backedUpByDesign }.count
        case .backupOnly: return report.folderPairs.filter { $0.disposition == .backupOnlyRedundant }.count
        case .all: return report.folderPairs.count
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

    private func filteredFolderPairs(_ report: DuplicateReport) -> [DuplicateFolderPair] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = report.folderPairs.filter { pair in
            let matchesTab: Bool
            switch filter {
            case .redundant: matchesTab = pair.disposition == .redundant
            case .backedUpByDesign: matchesTab = pair.disposition == .backedUpByDesign
            case .backupOnly: matchesTab = pair.disposition == .backupOnlyRedundant
            case .all: matchesTab = true
            }
            guard matchesTab else { return false }
            guard !needle.isEmpty else { return true }
            return pair.keepFolder.lowercased().contains(needle)
                || pair.redundantFolder.lowercased().contains(needle)
                || pair.items.contains {
                    $0.displayName.lowercased().contains(needle)
                        || $0.redundantCopy.path.lowercased().contains(needle)
                        || $0.keepCopy.path.lowercased().contains(needle)
                }
        }

        return matching.sorted { lhs, rhs in
            switch folderSortOrder {
            case .localSavings:
                if lhs.localReclaimableBytes != rhs.localReclaimableBytes { return lhs.localReclaimableBytes > rhs.localReclaimableBytes }
                return lhs.grossReclaimableBytes > rhs.grossReclaimableBytes
            case .fileCount:
                if lhs.fileCount != rhs.fileCount { return lhs.fileCount > rhs.fileCount }
                return lhs.localReclaimableBytes > rhs.localReclaimableBytes
            case .folderName:
                return lhs.redundantFolder.localizedCaseInsensitiveCompare(rhs.redundantFolder) == .orderedAscending
            }
        }
    }

    // MARK: - Files Mode List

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
        let groupSelection = selectedPaths(for: group)
        let defaultCount = DuplicateInspector.defaultTrashSelection(for: group).count

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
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
                                if !groupSelection.isEmpty {
                                    pill("\(groupSelection.count) marked for Trash", color: .red)
                                }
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
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if defaultCount > 0 || !groupSelection.isEmpty {
                    Button {
                        toggleGroupSmartSelection(group)
                    } label: {
                        Text(groupSelection.isEmpty ? "Select \(defaultCount)" : "Unselect")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(QuietButtonStyle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if isExpanded {
                Divider().overlay(Palette.line)
                VStack(spacing: 0) {
                    ForEach(group.copies) { copy in
                        duplicateCopyRow(copy, in: group)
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

    private func duplicateCopyRow(_ copy: DuplicateCopy, in group: DuplicateGroup) -> some View {
        let isChecked = isCopySelected(copy, in: group)
        let canToggle = canToggleSelection(of: copy, in: group)
        let isKept = !isChecked && (copy.storageRelation != .unavailable && copy.storageRelation != .cloudPlaceholder)
        let rowTint: Color = isChecked
            ? Color.red.opacity(0.05)
            : (copy.isRecommendedSurvivor && !isChecked ? Palette.accent.opacity(0.06) : Color.clear)

        return HStack(spacing: 12) {
            Button {
                toggleSelection(of: copy, in: group)
            } label: {
                Image(systemName: checkboxSymbol(isChecked: isChecked, canToggle: canToggle, copy: copy))
                    .font(.system(size: 14))
                    .foregroundStyle(checkboxColor(isChecked: isChecked, canToggle: canToggle, copy: copy))
                    .frame(width: 20)
            }
            .buttonStyle(.plain)
            .disabled(!canToggle)
            .help(checkboxTooltip(isChecked: isChecked, canToggle: canToggle, copy: copy))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(copy.sourceName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    copyBadge(copy, isChecked: isChecked, isKept: isKept)
                }
                Text(abbreviatePath(copy.path))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(isChecked ? .secondary : .primary)
                    .strikethrough(isChecked, color: .red.opacity(0.6))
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
                if isChecked && copy.storageRelation != .unavailable && copy.storageRelation != .cloudPlaceholder {
                    Button {
                        chooseCopyToKeep(copy, in: group)
                    } label: {
                        Text("Keep this")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(QuietButtonStyle())
                    .help("Keep this copy and mark other redundant primary local copies for Trash")
                }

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
        .background(rowTint)
    }

    private func checkboxSymbol(isChecked: Bool, canToggle: Bool, copy: DuplicateCopy) -> String {
        if isChecked { return "checkmark.square.fill" }
        if copy.storageRelation == .cloudPlaceholder { return "icloud.slash" }
        if copy.storageRelation == .unavailable { return "exclamationmark.circle" }
        if !canToggle { return "lock.fill" }
        return "square"
    }

    private func checkboxColor(isChecked: Bool, canToggle: Bool, copy: DuplicateCopy) -> Color {
        if isChecked { return .red }
        if copy.storageRelation == .cloudPlaceholder { return .orange }
        if !canToggle { return Palette.accent }
        return .secondary
    }

    private func checkboxTooltip(isChecked: Bool, canToggle: Bool, copy: DuplicateCopy) -> String {
        if isChecked { return "Checked to move to Trash — click to keep" }
        if copy.storageRelation == .cloudPlaceholder { return "Cloud-only placeholder (SF_DATALESS) — protected from Trash without downloading" }
        if copy.storageRelation == .unavailable { return "File is offline or missing" }
        if !canToggle { return "Protected — at least one live copy in this group must remain on disk" }
        return "Check to move this copy to Trash"
    }

    @ViewBuilder
    private func copyBadge(_ copy: DuplicateCopy, isChecked: Bool, isKept: Bool) -> some View {
        if isChecked {
            pill("Move to Trash", color: .red)
            if copy.storageRelation == .apfsClone {
                pill("APFS clone · 0 B local", color: .blue)
            } else if copy.storageRelation == .hardLink {
                pill("Hard link · 0 B local", color: .blue)
            } else if copy.isBackup {
                pill("Backup copy", color: .orange)
            }
        } else if copy.isRecommendedSurvivor {
            pill("Keep (Smart default)", color: Palette.accent)
        } else if copy.isBackup {
            pill("Backup (protected)", color: .blue)
        } else {
            switch copy.storageRelation {
            case .apfsClone:
                pill("APFS clone · 0 B local", color: .blue)
            case .hardLink:
                pill("Hard link · 0 B local", color: .blue)
            case .cloudPlaceholder:
                pill("Cloud placeholder · protected", color: .orange)
            case .unavailable:
                pill("Offline / missing", color: .secondary)
            case .independent:
                pill(isKept ? "Keep" : "Duplicate copy", color: isKept ? Palette.accent : .orange)
            }
        }
    }

    // MARK: - Folder Pairs Mode List

    @ViewBuilder
    private func folderPairList(_ report: DuplicateReport) -> some View {
        let pairs = filteredFolderPairs(report)
        let groupsByFP = Dictionary(uniqueKeysWithValues: report.groups.map { ($0.fingerprint, $0) })

        if pairs.isEmpty {
            VStack(spacing: 8) {
                Text("No duplicate folder pairs match this filter.")
                    .font(.system(size: 13.5, weight: .medium))
                Text("Try switching filter tabs or rescanning.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
            .background(Palette.paper, in: RoundedRectangle(cornerRadius: 12))
        } else {
            LazyVStack(spacing: 10) {
                ForEach(pairs) { pair in
                    folderPairCard(pair, groupsByFingerprint: groupsByFP)
                }
            }
        }
    }

    private func folderPairCard(
        _ pair: DuplicateFolderPair,
        groupsByFingerprint: [String: DuplicateGroup]
    ) -> some View {
        let isExpanded = expandedFolderPairs.contains(pair.id)
        let defaultMap = pair.defaultRedundantPathsByGroup
        let safeSelectableCount = defaultMap.values.reduce(0) { $0 + $1.count }
        let selectedInPair = pair.items.filter { item in
            (selectedPathsByGroup[item.groupFingerprint] ?? []).contains(item.redundantCopy.path)
        }.count
        let allSelected = isFolderPairFullySelected(pair)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    if isExpanded { expandedFolderPairs.remove(pair.id) }
                    else { expandedFolderPairs.insert(pair.id) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)

                        Image(systemName: pair.isSameFolder ? "folder.badge.questionmark" : "folder.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(Palette.accent)
                            .frame(width: 28)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                pill("Keep", color: Palette.accent)
                                Text(abbreviatePath(pair.keepFolder))
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            HStack(spacing: 6) {
                                if pair.isSameFolder {
                                    pill("Same folder copies", color: .orange)
                                } else {
                                    pill("Redundant", color: .orange)
                                    Text(abbreviatePath(pair.redundantFolder))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            HStack(spacing: 6) {
                                Text("\(pair.fileCount.formatted()) duplicate \(pair.fileCount == 1 ? "file" : "files")")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                if selectedInPair > 0 {
                                    pill("\(selectedInPair) marked for Trash", color: .red)
                                }
                                if pair.apfsCloneCount > 0 {
                                    pill("\(pair.apfsCloneCount) APFS clone", color: .blue)
                                }
                                if pair.hardLinkCount > 0 {
                                    pill("\(pair.hardLinkCount) hard link", color: .blue)
                                }
                            }
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 2) {
                            if pair.localReclaimableBytes > 0 {
                                Text("Save \(formatBytes(pair.localReclaimableBytes)) local")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.accent)
                            } else if pair.cloudOrNetworkReclaimableBytes > 0 {
                                Text("Save \(formatBytes(pair.cloudOrNetworkReclaimableBytes)) remote")
                                    .font(.system(size: 12, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.orange)
                            } else {
                                Text("0 B local savings")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            if pair.grossReclaimableBytes > pair.localReclaimableBytes && pair.localReclaimableBytes > 0 {
                                Text("Logical \(formatBytes(pair.grossReclaimableBytes))")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if safeSelectableCount > 0 {
                    HStack(spacing: 6) {
                        Button {
                            toggleFolderPairSelection(pair, exclusive: false)
                        } label: {
                            Text(allSelected ? "Unselect (\(safeSelectableCount))" : "Select (\(safeSelectableCount))")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(QuietButtonStyle())
                        .help("Toggle selection of safe redundant local copies in this folder pair")

                        Button {
                            toggleFolderPairSelection(pair, exclusive: true)
                        } label: {
                            Text("Only this")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(QuietButtonStyle())
                        .help("Clear other selections and select only the safe redundant copies in this folder pair")
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if isExpanded {
                Divider().overlay(Palette.line)
                VStack(spacing: 0) {
                    ForEach(pair.items) { item in
                        folderPairItemRow(item, group: groupsByFingerprint[item.groupFingerprint])
                        if item.id != pair.items.last?.id {
                            Divider().overlay(Palette.line).padding(.leading, 44)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 11))
    }

    private func folderPairItemRow(_ item: DuplicateFolderPairItem, group: DuplicateGroup?) -> some View {
        let copy = item.redundantCopy
        let isChecked = group.map { isCopySelected(copy, in: $0) } ?? false
        let canToggle = group.map { canToggleSelection(of: copy, in: $0) } ?? false

        return HStack(spacing: 12) {
            if let group {
                Button {
                    toggleSelection(of: copy, in: group)
                } label: {
                    Image(systemName: checkboxSymbol(isChecked: isChecked, canToggle: canToggle, copy: copy))
                        .font(.system(size: 14))
                        .foregroundStyle(checkboxColor(isChecked: isChecked, canToggle: canToggle, copy: copy))
                        .frame(width: 20)
                }
                .buttonStyle(.plain)
                .disabled(!canToggle)
                .help(checkboxTooltip(isChecked: isChecked, canToggle: canToggle, copy: copy))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if isChecked {
                        pill("Move to Trash", color: .red)
                    } else if copy.isBackup {
                        pill("Backup (protected)", color: .blue)
                    } else if copy.storageRelation == .apfsClone {
                        pill("APFS clone · 0 B", color: .blue)
                    } else if copy.storageRelation == .hardLink {
                        pill("Hard link · 0 B", color: .blue)
                    } else if copy.storageRelation == .cloudPlaceholder {
                        pill("Cloud placeholder", color: .orange)
                    }
                }
                HStack(spacing: 4) {
                    Text("Keep:")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                    Text(abbreviatePath(item.keepCopy.path))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 4) {
                    Text("Extra:")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isChecked ? .red : .orange)
                    Text(abbreviatePath(copy.path))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(isChecked ? .secondary : .primary)
                        .strikethrough(isChecked, color: .red.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

            Text(item.localReclaimableBytes > 0 ? formatBytes(item.localReclaimableBytes) : "0 B local")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(item.localReclaimableBytes > 0 ? Palette.accent : .secondary)

            HStack(spacing: 6) {
                Button {
                    expandedGroups.insert(item.groupFingerprint)
                    searchText = item.displayName
                    viewMode = .files
                } label: {
                    Text("Group")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(QuietButtonStyle())
                .help("Inspect all copies in this duplicate group")

                Button { model.revealPath(copy.path) } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
                .buttonStyle(QuietButtonStyle())
                .help("Reveal redundant copy in Finder")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(isChecked ? Color.red.opacity(0.05) : Color.clear)
    }

    // MARK: - Empty State & Helpers

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Palette.accent)
            Text("Inspect and safely clean duplicate files")
                .font(.system(size: 15, weight: .semibold))
            Text("Scans your catalog for byte-identical copies, groups duplicated folders, respects backup locations, detects APFS clones and hard links, and moves selected redundant copies to macOS Trash with Undo.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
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

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

// MARK: - Move-to-Trash Confirmation Sheet

private struct DuplicateTrashGroupPlan: Identifiable {
    let id: String
    let displayName: String
    let keptCopies: [DuplicateCopy]
    let trashedCopies: [DuplicateCopy]
    let estimatedLocalBytes: Int64
    let removesLastPrimaryLocal: Bool
}

private struct DuplicateTrashConfirmationPlan {
    let groups: [DuplicateTrashGroupPlan]
    let selections: [DuplicateTrashSelection]
    let totalFilesToTrash: Int
    let totalKeptCopies: Int
    let estimatedLocalBytes: Int64
    let hasZeroSavingsCloneOrLink: Bool
    let removesLastPrimaryLocalCount: Int
}

private struct DuplicateTrashConfirmationSheet: View {
    let plan: DuplicateTrashConfirmationPlan
    let isTrashing: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "trash.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Move \(plan.totalFilesToTrash.formatted()) duplicate \(plan.totalFilesToTrash == 1 ? "file" : "files") to Trash?")
                        .font(.system(size: 17, weight: .semibold))
                    Text("Files are moved to macOS Trash (never permanently deleted). Every file is re-verified on disk before trashing, and you can Undo immediately.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 12) {
                statBox(title: "Move to Trash", value: "\(plan.totalFilesToTrash.formatted()) \(plan.totalFilesToTrash == 1 ? "file" : "files")", tint: .red)
                statBox(title: "Local space to reclaim", value: ByteCountFormatter.string(fromByteCount: plan.estimatedLocalBytes, countStyle: .file), tint: Palette.accent)
                statBox(title: "Surviving copies kept", value: "\(plan.totalKeptCopies.formatted()) \(plan.totalKeptCopies == 1 ? "copy" : "copies")", tint: Palette.accent)
            }

            if plan.removesLastPrimaryLocalCount > 0 {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("\(plan.removesLastPrimaryLocalCount.formatted()) \(plan.removesLastPrimaryLocalCount == 1 ? "group removes" : "groups remove") the only primary local copy while a verified backup or secondary copy survives.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if plan.hasZeroSavingsCloneOrLink {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.blue)
                    Text("Some selected items are APFS clones or hard links that share physical disk blocks (0 B local savings; hard links sharing the sole survivor's inode are refused automatically).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Kept vs. Trashed summary (\(plan.groups.count.formatted()) \(plan.groups.count == 1 ? "group" : "groups"))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(plan.groups.prefix(50)) { group in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(group.displayName)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("Reclaim \(ByteCountFormatter.string(fromByteCount: group.estimatedLocalBytes, countStyle: .file))")
                                        .font(.system(size: 11, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.accent)
                                }

                                ForEach(group.keptCopies.prefix(3)) { kept in
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark.shield.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Palette.accent)
                                        Text("Keep:")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(Palette.accent)
                                        Text(abbreviate(kept.path))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                if group.keptCopies.count > 3 {
                                    Text("+ \(group.keptCopies.count - 3) more kept copies")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                        .padding(.leading, 18)
                                }

                                ForEach(group.trashedCopies.prefix(5)) { trashed in
                                    HStack(spacing: 6) {
                                        Image(systemName: "trash")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.red)
                                        Text("Trash:")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(.red)
                                        Text(abbreviate(trashed.path))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                if group.trashedCopies.count > 5 {
                                    Text("+ \(group.trashedCopies.count - 5) more files to Trash")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                        .padding(.leading, 18)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Palette.paper, in: RoundedRectangle(cornerRadius: 8))
                        }

                        if plan.groups.count > 50 {
                            Text("And \((plan.groups.count - 50).formatted()) additional groups…")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(role: .destructive, action: onConfirm) {
                    Label("Move \(plan.totalFilesToTrash.formatted()) \(plan.totalFilesToTrash == 1 ? "File" : "Files") to Trash", systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(plan.totalFilesToTrash == 0 || isTrashing)
            }
        }
        .padding(24)
        .frame(width: 640)
        .background(Palette.canvas)
    }

    private func statBox(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 16, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 9))
    }

    private func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
