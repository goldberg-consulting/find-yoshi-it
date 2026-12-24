import AppKit
import FindAnythingCore
import SwiftUI

struct SearchPane: View {
    @EnvironmentObject private var model: AppModel
    var searchFocused: FocusState<Bool>.Binding
    @Binding var showInspector: Bool

    @State private var expandedGroups = Set<String>()
    @State private var selectedApplicationPath: String?
    @State private var inspectorToggleHovered = false

    private var orderedRows: [SearchRow] {
        SearchRow.ordered(model.applicationResults, model.results, query: model.query)
    }

    private var hasActiveFilters: Bool {
        model.searchCategory != .all || !model.fileType.isEmpty || model.dateFilter != "any"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            compactHeader
            Divider().overlay(Palette.line)

            if model.sources.isEmpty && model.applicationResults.isEmpty {
                LibraryEmptyState()
            } else {
                HStack(spacing: 8) {
                    Text(model.query.isEmpty ? "RECENTLY INDEXED" : "RESULTS")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(model.results.count.formatted()) files\(model.applicationResults.isEmpty ? "" : " · \(model.applicationResults.count) apps")\(model.results.count == 60 ? " · first 60" : "")")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 8)

                if model.results.isEmpty && model.applicationResults.isEmpty {
                    SearchEmptyState()
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(orderedRows) { row in
                                    switch row {
                                    case .application(let app):
                                        ApplicationResultCard(
                                            application: app,
                                            query: model.query,
                                            selected: selectedApplicationPath == app.path,
                                            onSelect: {
                                                selectedApplicationPath = app.path
                                                model.launchApplication(app)
                                            }
                                        )
                                        .id("app:\(app.path)")
                                    case .group(let group):
                                        ResultGroupCard(
                                            group: group,
                                            expanded: expandedBinding(for: group.id),
                                            selectedApplicationPath: $selectedApplicationPath
                                        )
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 18)
                        }
                        .onChange(of: model.selectedID) { _, _ in
                            if let result = model.selectedResult {
                                selectedApplicationPath = nil
                                proxy.scrollTo("file:\(result.id)", anchor: .center)
                                updateQuickLookIfVisible()
                            }
                        }
                        .onChange(of: selectedApplicationPath) { _, appPath in
                            if let appPath {
                                proxy.scrollTo("app:\(appPath)", anchor: .center)
                            }
                        }
                        .onAppear {
                            if let result = model.selectedResult {
                                proxy.scrollTo("file:\(result.id)", anchor: .top)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.accent)
                Text("\(model.statistics.files.formatted()) files · \(model.statistics.passages.formatted()) passages")
                    .monospacedDigit()
                Spacer()
                Text(model.mode == .names ? "Name-first search" : model.mode == .exact ? "Exact search" : model.statistics.semanticAvailable ? "Local semantic search" : "Lexical search available")
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Palette.paper.opacity(0.6))
            .overlay(alignment: .top) { Divider() }
        }
        .frame(maxHeight: .infinity)
        .background(Palette.canvas)
        .background {
            SearchPaneKeyboardBridge(
                isActive: !model.showHealth,
                isSearchFieldFocused: searchFocused.wrappedValue,
                onMove: moveSelection,
                onOpen: openSelection,
                onQuickLook: toggleQuickLook,
                onBlurSearch: blurSearchField
            )
        }
        .onChange(of: model.query) { _, _ in
            expandedGroups.removeAll()
            selectedApplicationPath = nil
        }
    }

    private var compactHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Palette.accent)

                    if let source = model.scopedSource {
                        ScopeChip(
                            title: source.name,
                            symbol: source.kind == .network ? "network" : source.kind == .external ? "externaldrive" : "folder.fill",
                            helpText: "Clear source filter · \(source.path)",
                            onClear: { model.sourceID = nil }
                        )
                        .frame(maxWidth: 160)
                    }

                    if let path = model.folderPath {
                        ScopeChip(
                            title: (path as NSString).lastPathComponent,
                            helpText: "Clear folder filter · \(path)",
                            onClear: { model.folderPath = nil }
                        )
                        .frame(maxWidth: 160)
                    }

                    TextField("Search apps, folders, and files…", text: $model.query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .focused(searchFocused)
                        .onSubmit { model.scheduleSearch(immediate: true) }
                        .accessibilityLabel("Search your library")

                    if model.isSearching {
                        ProgressView().controlSize(.small)
                    } else if !model.query.isEmpty {
                        Button { model.query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    } else {
                        Text("⌘F")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(Palette.paper, in: RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(searchFocused.wrappedValue ? Palette.accent.opacity(0.7) : Palette.line, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.025), radius: 3, y: 1)

                if let source = model.scopedSource {
                    Menu {
                        Button("Reconcile Now") { model.reconcileSource(source.id) }
                        Button("Verify All File Contents") { model.reconcileSource(source.id, verifyAll: true) }
                        Button("Source Settings…") { model.settingsSource = source }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Source actions")
                }

                if !showInspector {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { showInspector = true }
                    } label: {
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(inspectorToggleHovered ? Palette.accent : .secondary)
                            .frame(width: 28, height: 28)
                            .background(
                                Color.primary.opacity(inspectorToggleHovered ? 0.08 : 0),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .onHover { inspectorToggleHovered = $0 }
                    .help("Show Reader Inspector (⌘⌥I)")
                    .accessibilityLabel("Show reader inspector")
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    modePicker
                    Rectangle()
                        .fill(Palette.line)
                        .frame(width: 1, height: 16)
                    filterChips
                    if hasActiveFilters {
                        Button("Reset") {
                            model.searchCategory = .all
                            model.fileType = ""
                            model.dateFilter = "any"
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Palette.accent)
                        .padding(.horizontal, 6)
                    }
                }
            }

            if let status = model.searchStatus {
                Text(status)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(SearchMode.allCases, id: \.rawValue) { mode in
                ModePillButton(
                    title: mode.rawValue.capitalized,
                    selected: model.mode == mode,
                    identifier: "search-mode-\(mode.rawValue)"
                ) {
                    model.mode = mode
                }
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search mode")
        .help("Names puts filename matches first, followed by matches inside documents. Hybrid, Exact, and Semantic also search contents across the library.")
    }

    private var filterChips: some View {
        HStack(spacing: 6) {
            FilterMenuChip(
                title: categoryTitle(model.searchCategory),
                active: model.searchCategory != .all,
                accessibilityLabel: "Filter by category"
            ) {
                Button("All files") { model.searchCategory = .all }
                Button("Documents") { model.searchCategory = .documents }
                Button("Other files") { model.searchCategory = .other }
            }

            FilterMenuChip(
                title: fileTypeTitle(model.fileType),
                active: !model.fileType.isEmpty,
                accessibilityLabel: "Filter by file type"
            ) {
                Button("All types") { model.fileType = "" }
                Divider()
                Button("Applications") { model.fileType = "app" }
                Button("PDF") { model.fileType = "pdf" }
                Button("Markdown") { model.fileType = "md" }
                Button("Text") { model.fileType = "txt" }
                Button("Word") { model.fileType = "docx" }
                Button("Excel") { model.fileType = "xlsx" }
                Button("PowerPoint") { model.fileType = "pptx" }
                Button("CSV") { model.fileType = "csv" }
                Button("PNG") { model.fileType = "png" }
                Button("JPEG") { model.fileType = "jpg" }
                Button("Swift") { model.fileType = "swift" }
                Button("Python") { model.fileType = "py" }
            }

            FilterMenuChip(
                title: dateTitle(model.dateFilter),
                active: model.dateFilter != "any",
                accessibilityLabel: "Filter by modification date"
            ) {
                Button("Any time") { model.dateFilter = "any" }
                Button("Past week") { model.dateFilter = "week" }
                Button("Past month") { model.dateFilter = "month" }
                Button("Past year") { model.dateFilter = "year" }
            }
        }
    }

    private func expandedBinding(for groupID: String) -> Binding<Bool> {
        Binding(
            get: { expandedGroups.contains(groupID) },
            set: { isExpanded in
                if isExpanded { expandedGroups.insert(groupID) }
                else { expandedGroups.remove(groupID) }
            }
        )
    }

    private func moveSelection(_ offset: Int) {
        let items = SearchPaneNavigation.items(rows: orderedRows, expandedGroups: expandedGroups)
        guard let next = SearchPaneNavigation.step(
            offset: offset,
            in: items,
            selectedFileID: model.selectedID,
            selectedAppPath: selectedApplicationPath
        ) else { return }

        switch next {
        case .application(let app):
            selectedApplicationPath = app.path
        case .document(let result):
            selectedApplicationPath = nil
            model.selectedID = result.id
        }
    }

    private func openSelection() -> Bool {
        guard let target = SearchPaneNavigation.resolveOpenTarget(
            selectedApplicationPath: selectedApplicationPath,
            applicationResults: model.applicationResults,
            selectedResult: model.selectedResult
        ) else { return false }
        switch target {
        case .application(let app):
            model.launchApplication(app)
        case .document(let result):
            model.open(result, passage: model.selectedPassage)
        }
        return true
    }

    private func toggleQuickLook() {
        guard selectedApplicationPath == nil,
              let result = model.selectedResult,
              result.availability != .offline else { return }
        QuickLookController.shared.toggle(url: URL(fileURLWithPath: result.path))
    }

    private func updateQuickLookIfVisible() {
        guard QuickLookController.shared.isVisible else { return }
        if let result = model.selectedResult, result.availability != .offline {
            QuickLookController.shared.update(url: URL(fileURLWithPath: result.path))
        } else {
            QuickLookController.shared.close()
        }
    }

    private func blurSearchField() {
        searchFocused.wrappedValue = false
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    private func categoryTitle(_ category: FileSearchCategory) -> String {
        switch category {
        case .all: return "All files"
        case .documents: return "Documents"
        case .other: return "Other files"
        }
    }

    private func fileTypeTitle(_ type: String) -> String {
        switch type {
        case "": return "All types"
        case "app": return "Apps"
        case "pdf": return "PDF"
        case "md": return "Markdown"
        case "txt": return "Text"
        case "docx": return "Word"
        case "xlsx": return "Excel"
        case "pptx": return "PowerPoint"
        case "csv": return "CSV"
        case "png": return "PNG"
        case "jpg": return "JPEG"
        case "swift": return "Swift"
        case "py": return "Python"
        default: return type.uppercased()
        }
    }

    private func dateTitle(_ date: String) -> String {
        switch date {
        case "week": return "Past week"
        case "month": return "Past month"
        case "year": return "Past year"
        default: return "Any time"
        }
    }
}

private struct ModePillButton: View {
    let title: String
    let selected: Bool
    let identifier: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Palette.accent : (isHovered ? .primary : .secondary))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(
                    selected
                        ? Palette.paper
                        : (isHovered ? Color.primary.opacity(0.05) : Color.clear),
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(title) search")
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct FilterMenuChip<MenuContent: View>: View {
    let title: String
    let active: Bool
    let accessibilityLabel: String
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var isHovered = false

    var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.7)
            }
            .foregroundStyle(active ? Palette.accent : .primary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                active
                    ? Palette.accent.opacity(isHovered ? 0.18 : 0.12)
                    : Color.primary.opacity(isHovered ? 0.08 : 0.045),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(active ? Palette.accent.opacity(0.28) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct ApplicationResultCard: View {
    let application: ApplicationRecord
    let query: String
    let selected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                FileIconView(path: application.path, fileExtension: "app", size: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(SearchHighlight.highlighted(application.name, query: query, fontSize: 13, highlightBackground: false))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(application.path)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Label("Open", systemImage: "arrow.up.right")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.accent)
                    .opacity(selected || isHovered ? 1 : 0.72)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                selected ? Palette.paper : (isHovered ? Palette.paper.opacity(0.85) : Palette.paper.opacity(0.55)),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        selected
                            ? Palette.accent.opacity(0.5)
                            : (isHovered ? Palette.accent.opacity(0.24) : Palette.line.opacity(0.7)),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Open application \(application.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ResultGroupCard: View {
    @EnvironmentObject private var model: AppModel
    let group: ResultGroup
    @Binding var expanded: Bool
    @Binding var selectedApplicationPath: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let representative = group.first
            ResultCard(
                result: representative,
                selected: selectedApplicationPath == nil && representative.id == model.selectedID,
                onSelect: {
                    selectedApplicationPath = nil
                    model.selectedID = representative.id
                }
            )
            .id("file:\(representative.id)")

            if group.results.count > 1 {
                Button {
                    expanded.toggle()
                } label: {
                    Label("\(group.results.count) locations / versions", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 14)
                .accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(group.first.filename), \(group.results.count) locations or versions")

                if expanded {
                    ForEach(group.results.filter { $0.path != representative.path }, id: \.path) { result in
                        ResultCard(
                            result: result,
                            selected: selectedApplicationPath == nil && result.id == model.selectedID,
                            onSelect: {
                                selectedApplicationPath = nil
                                model.selectedID = result.id
                            }
                        )
                        .padding(.leading, 16)
                        .id("file:\(result.id)")
                    }
                }
            }
        }
        .onAppear { revealSelectedVersion() }
        .onChange(of: model.selectedID) { _, _ in revealSelectedVersion() }
    }

    private func revealSelectedVersion() {
        if group.results.dropFirst().contains(where: { $0.id == model.selectedID }) { expanded = true }
    }
}

struct ResultCard: View {
    @EnvironmentObject private var model: AppModel
    let result: SearchResult
    let selected: Bool
    var onSelect: (() -> Void)? = nil

    @State private var isHovered = false

    var body: some View {
        Button {
            if let onSelect { onSelect() }
            else { model.selectedID = result.id }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    FileIconView(
                        path: result.path,
                        isFolder: result.isFolder,
                        fileExtension: result.fileExtension,
                        isOffline: result.availability == .offline,
                        size: 28
                    )
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(SearchHighlight.highlighted(result.filename, query: model.query, fontSize: 13, highlightBackground: false))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(2)
                        Text(result.path)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if selected {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Palette.accent)
                            .padding(.top, 4)
                    }
                }

                if let passage = result.passages.first {
                    let snippet = SearchHighlight.centeredSnippet(passage.text, query: model.query, maxLength: 260)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(SearchHighlight.highlighted(snippet, query: model.query, fontSize: 12))
                            .font(.system(size: 12))
                            .lineSpacing(3.5)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(passage.location)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Palette.accent)
                    }
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Palette.accent.opacity(0.35))
                            .frame(width: 2)
                    }
                }

                HStack(spacing: 6) {
                    if result.availability == .offline {
                        Image(systemName: "wifi.slash")
                            .foregroundStyle(.orange)
                        Text("Offline\(result.indexedAt.map { " · indexed " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")")
                    } else {
                        Text(result.sourceName).lineLimit(1)
                        if !result.isFolder {
                            Text("·")
                            Text(result.modifiedAt.formatted(date: .abbreviated, time: .omitted))
                                .monospacedDigit()
                        }
                    }
                    Spacer(minLength: 4)
                    Text(statusLabel)
                        .lineLimit(1)
                        .foregroundStyle(result.status == .indexed ? Palette.accent : .secondary)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(
                selected
                    ? Palette.paper
                    : (isHovered ? Palette.paper.opacity(0.78) : Palette.paper.opacity(0.45)),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        selected
                            ? Palette.accent.opacity(0.52)
                            : (isHovered ? Palette.accent.opacity(0.24) : Palette.line.opacity(0.7)),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(result.filename), \(result.passages.first?.location ?? statusLabel), \(result.sourceName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("Open Original") { model.open(result, passage: result.id == model.selectedID ? model.selectedPassage : result.passages.first) }.disabled(result.availability == .offline)
            Button("Quick Look") {
                QuickLookController.shared.toggle(url: URL(fileURLWithPath: result.path))
            }
            .disabled(result.availability == .offline)
            Button("Reveal in Finder") { model.reveal(result) }.disabled(result.availability == .offline)
            Divider()
            Button("Copy Path") { model.copy(result.path) }
            if let passage = result.passages.first { Button("Copy Excerpt") { model.copy(passage.text) } }
        }
    }

    private var statusLabel: String {
        guard result.status != .indexed else { return result.matchKind }
        switch result.status {
        case .unsupported: return "Content unsupported"
        case .needsOCR: return "OCR pending"
        case .queued: return "Not yet indexed"
        default: return result.status.rawValue.capitalized
        }
    }
}

struct LibraryEmptyState: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Spacer(minLength: 20)
            ZStack {
                Circle().fill(Palette.accent.opacity(0.08)).frame(width: 72, height: 72)
                Image(systemName: "magnifyingglass").font(.system(size: 30, weight: .light)).foregroundStyle(Palette.accent)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Add a folder or NAS to start searching")
                    .font(.system(size: 20, weight: .semibold))
                Text("Search the words inside your documents, scans, and notes. Start with a folder on your Mac, an external drive, or your NAS.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { model.chooseSources() } label: {
                Label("Add your first source", systemImage: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.ready)

            VStack(alignment: .leading, spacing: 10) {
                capability("doc.text.viewfinder", "Find the exact passage, not just the filename")
                capability("network", "Search local folders and network shares together")
                capability("lock", "Indexing and search stay on your Mac")
            }
            .padding(.top, 4)
            Spacer(minLength: 24)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func capability(_ symbol: String, _ title: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
    }
}

struct SearchEmptyState: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: model.isIndexing ? "tray.and.arrow.down" : "magnifyingglass")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Palette.accent)
            Text(model.isIndexing ? "Indexing your library…" : model.query.isEmpty ? "No files here yet" : "No matching results")
                .font(.system(size: 17, weight: .semibold))
            Text(model.isIndexing ? "Files appear as indexing progresses. You can search while indexing continues." : model.mode == .semantic && !model.statistics.semanticAvailable ? "Semantic matching is unavailable. Try Hybrid or Exact to search indexed words and filenames." : "Try a shorter phrase, a different search mode, or broader filters.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .frame(maxWidth: 330)
            Button("View Source Health") { model.showHealth = true }
                .buttonStyle(QuietButtonStyle())
                .font(.system(size: 12, weight: .medium))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
    }
}
