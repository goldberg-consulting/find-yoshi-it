import FindAnythingCore
import SwiftUI
import UniformTypeIdentifiers

struct LibrarySidebar: View {
    @EnvironmentObject private var model: AppModel
    @State private var quickSearchHovered = false
    @State private var addSourceHovered = false
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Palette.accent)
                        .frame(width: 34, height: 34)
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Palette.paper)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Trove")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text("Local & NAS Search")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 20)

            VStack(alignment: .leading, spacing: 4) {
                SectionEyebrow(text: "Library")
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)

                Button { model.showQuickSearch?() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 18)
                        Text("Quick Search")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("⌘ Space")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        Color.primary.opacity(quickSearchHovered ? 0.065 : 0),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .onHover { quickSearchHovered = $0 }
                .help(model.shortcutStatus)

                if !model.shortcutAvailable {
                    Button("Set up Command–Space…") { model.showShortcutSettings?() }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                        .padding(.horizontal, 10)
                }

                SidebarNavRow(
                    title: "All files",
                    symbol: "square.stack.3d.up",
                    selected: model.sourceID == nil && !model.showHealth && !model.showDuplicates,
                    count: model.statistics.files
                ) {
                    model.sourceID = nil
                    model.showHealth = false
                    model.showDuplicates = false
                }

                SidebarNavRow(
                    title: "Duplicates",
                    symbol: "doc.on.doc",
                    selected: model.showDuplicates,
                    count: model.duplicateReport?.redundantGroupCount
                ) {
                    model.showHealth = false
                    model.showDuplicates = true
                }

                SidebarNavRow(
                    title: "Source health",
                    symbol: "waveform.path.ecg",
                    selected: model.showHealth
                ) {
                    model.showDuplicates = false
                    model.showHealth = true
                }
            }
            .padding(.horizontal, 8)

            HStack {
                SectionEyebrow(text: "Sources")
                Spacer()
                Button { model.chooseSources() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(
                            Color.primary.opacity(addSourceHovered ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { addSourceHovered = $0 }
                .help("Add a folder, drive, NAS, or shared Mac")
                .accessibilityLabel("Add source")
                .disabled(!model.ready)
            }
            .padding(.horizontal, 18)
            .padding(.top, 22)
            .padding(.bottom, 8)

            ScrollView {
                VStack(spacing: 3) {
                    ForEach(model.sources) { source in
                        SidebarSourceRow(
                            source: source,
                            selected: model.sourceID == source.id && !model.showHealth && !model.showDuplicates,
                            onSelect: {
                                model.sourceID = source.id
                                model.showHealth = false
                                model.showDuplicates = false
                            }
                        )
                        .contextMenu {
                            Button("Reconcile Now") { model.reconcileSource(source.id) }
                            Button("Verify All File Contents") { model.reconcileSource(source.id, verifyAll: true) }
                            Button(source.availability == .paused ? "Resume Indexing" : "Pause Indexing") { model.togglePause(source) }
                            Divider()
                            Button("Source Settings…") { model.settingsSource = source }
                            Button("Remove Source…", role: .destructive) { model.sourceToRemove = source }
                        }
                    }
                    if model.sources.isEmpty {
                        Text("Choose the places you want to search. Your files stay where they are.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                }
                .padding(.horizontal, 8)
            }

            Button { model.chooseSources() } label: {
                Label("Add a source", systemImage: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(QuietButtonStyle())
            .disabled(!model.ready)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().overlay(Palette.line)

            VStack(alignment: .leading, spacing: 6) {
                if let snapshot = model.progressSnapshot {
                    HStack(spacing: 6) {
                        if snapshot.fraction == nil {
                            ProgressView().controlSize(.mini)
                        }
                        Text(snapshot.phase)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let pct = snapshot.percentageText {
                            Text(pct)
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(Palette.accent)
                        }
                        Button { model.stopIndexing() } label: {
                            Image(systemName: "stop.circle")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Stop indexing")
                        .help("Stop indexing. Progress is retained.")
                    }

                    if let fraction = snapshot.fraction {
                        ProgressView(value: fraction, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(Palette.accent)
                            .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        Text(snapshot.countsText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let eta = snapshot.etaText {
                            Text(eta)
                                .foregroundStyle(Palette.accent)
                                .lineLimit(1)
                        }
                    }
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                    if let fileName = snapshot.currentFileName {
                        HStack(spacing: 4) {
                            Image(systemName: "doc")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                            Text(fileName)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .help(snapshot.currentPath)
                    }
                } else {
                    Label("Entirely on your Mac", systemImage: "lock.shield")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Palette.accent)
                    Text("Private by design. Works offline.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .background(VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow))
        .overlay {
            if isDropTargeted && model.ready {
                FolderDropOverlay(compact: true)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard model.ready else { return false }
            FolderDropHandler.extractURLs(from: providers) { urls in
                Task { @MainActor in
                    await model.handleDroppedFolders(urls)
                }
            }
            return true
        }
    }
}

struct FolderDropOverlay: View {
    var compact: Bool = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 8 : 12)
                .fill(Palette.accent.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: compact ? 8 : 12)
                        .strokeBorder(Palette.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                )
            VStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: compact ? 22 : 30, weight: .medium))
                    .foregroundStyle(Palette.accent)
                Text("Drop folders to add")
                    .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
                    .foregroundStyle(Palette.accent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(8)
        .allowsHitTesting(false)
    }
}

private struct SidebarNavRow: View {
    let title: String
    let symbol: String
    let selected: Bool
    var count: Int? = nil
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer()
                if let count {
                    Text(count.formatted())
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .foregroundStyle(selected ? Palette.accent : .primary)
            .background(
                selected
                    ? Palette.accent.opacity(0.14)
                    : (isHovered ? Color.primary.opacity(0.065) : Color.clear),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarSourceRow: View {
    let source: SourceRecord
    let selected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                Image(systemName: source.kind == .network ? "network" : source.kind == .external ? "externaldrive" : "folder")
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(Palette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.name)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor(source.availability))
                            .frame(width: 5, height: 5)
                        Text(source.availability.rawValue.capitalized)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Text(source.fileCount.formatted())
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                selected
                    ? Palette.accent.opacity(0.14)
                    : (isHovered ? Color.primary.opacity(0.065) : Color.clear),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(source.name), \(source.fileCount) files, \(source.availability.rawValue)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

func statusColor(_ availability: SourceAvailability) -> Color {
    switch availability {
    case .online: return Palette.accent
    case .scanning: return .blue
    case .offline, .paused: return .orange
    case .error: return .red
    }
}
