import AppKit
import FindAnythingCore
import SwiftUI

struct QuickSearchView: View {
    @ObservedObject var model: QuickSearchModel
    let registerSearchField: (NSTextField) -> Void

    @State private var libraryButtonHovered = false

    private var isCompact: Bool {
        QuickSearchLayout.isCompact(
            isEmptyQuery: model.isEmptyQuery,
            folderPath: model.folderPath,
            errorMessage: model.errorMessage,
            searchStatus: model.searchStatus
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            if !isCompact {
                categoryBar
                Divider().overlay(Color.primary.opacity(0.08))
                resultArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let status = model.searchStatus {
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 7)
                }
                if let error = model.errorMessage {
                    Text(error)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 7)
                        .accessibilityLabel("Search status: \(error)")
                }
                Divider().overlay(Color.primary.opacity(0.08))
                footerBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: QuickSearchLayout.cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: QuickSearchLayout.cornerRadius)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .tint(Palette.accent)
    }

    private var searchHeader: some View {
        HStack(spacing: 14) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(Palette.accent)
                .accessibilityHidden(true)

            if let path = model.folderPath {
                ScopeChip(
                    title: (path as NSString).lastPathComponent,
                    helpText: "Clear folder filter · " + path,
                    onClear: model.clearScope
                )
                .frame(maxWidth: 170)
            } else if isCompact && model.category != .all {
                ScopeChip(
                    title: model.category.title,
                    symbol: "line.3.horizontal.decrease.circle",
                    helpText: "Show all categories (⌘0)",
                    onClear: { model.setCategory(.all) }
                )
            }

            QuickSearchField(
                text: model.query,
                registerSearchField: registerSearchField,
                changed: model.setQuery,
                move: model.moveSelection,
                submitted: model.openSelection,
                cancelled: { model.dismiss?() }
            )
            .frame(height: 36)

            if model.searchingDocuments {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Searching documents")
            } else if isCompact {
                Button { model.openLibrary?() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "books.vertical")
                            .font(.system(size: 12, weight: .medium))
                        Text("Library")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(libraryButtonHovered ? Palette.accent : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Color.primary.opacity(libraryButtonHovered ? 0.08 : 0.04),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { libraryButtonHovered = $0 }
                .accessibilityHint("Open the full Trove library window")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: isCompact ? QuickSearchLayout.compactHeight : 68)
    }

    private var categoryBar: some View {
        HStack(spacing: 6) {
            ForEach(QuickSearchCategory.allCases, id: \.self) { category in
                QuickSearchCategoryChip(
                    category: category,
                    selected: model.category == category,
                    action: { model.setCategory(category) }
                )
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
        .frame(height: 40)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            Text("↑ ↓ Select").accessibilityLabel("Use up and down arrow keys to select a result")
            Text("↩ Open").accessibilityLabel("Press Return to open the selected result")
            Text("⇧␣ / ⌘Y Preview").accessibilityLabel("Press Shift Space or Command Y to Quick Look the selected file")
            Text("⇥ Folder")
            Text("⌘↩ Reveal")
            Text("esc Close").accessibilityLabel("Press Escape to close search")
            Spacer()
            Button("Open Library") { model.openLibrary?() }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Palette.accent.opacity(libraryButtonHovered ? 0.14 : 0),
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .onHover { libraryButtonHovered = $0 }
                .accessibilityHint("Open the full Trove library window")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .frame(height: 38)
    }

    @ViewBuilder
    private var resultArea: some View {
        if model.items.isEmpty {
            VStack(spacing: 6) {
                Text(
                    model.isEmptyQuery
                        ? "Type to search inside \((model.folderPath as NSString?)?.lastPathComponent ?? "this folder")"
                        : model.searchingDocuments ? "Looking through your library…" : "No matches found"
                )
                .font(.system(size: 14, weight: .medium))
                Text(
                    model.isEmptyQuery
                        ? "Matches filenames first, followed by passages inside documents."
                        : model.searchingDocuments
                            ? "Applications appear as soon as they match."
                            : "Try part of an app or filename, or open Library for broader content search."
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(model.rows) { row in
                            switch row {
                            case .application(let app):
                                QuickSearchResultRow(
                                    item: .application(app),
                                    query: model.query,
                                    selected: QuickSearchItem.application(app).id == model.selectedID,
                                    onOpen: { model.open(.application(app)) },
                                    onReveal: { model.reveal(.application(app)) },
                                    onQuickLook: nil
                                )
                            case .group(let group):
                                groupedRows(group)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .onChange(of: model.selectedID) { _, selection in
                    guard let selection else { return }
                    proxy.scrollTo(selection)
                }
            }
        }
    }

    private func groupedRows(_ group: ResultGroup) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            QuickSearchResultRow(
                item: .document(group.first),
                query: model.query,
                selected: QuickSearchItem.document(group.first).id == model.selectedID,
                onOpen: { model.open(.document(group.first)) },
                onReveal: { model.reveal(.document(group.first)) },
                onQuickLook: group.first.availability == .offline ? nil : { model.quickLook(.document(group.first)) }
            )
            if group.results.count > 1 {
                Button { model.toggleGroup(group.id) } label: {
                    Label(
                        "\(group.results.count) locations / versions",
                        systemImage: model.expandedGroups.contains(group.id) ? "chevron.down" : "chevron.right"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Palette.accent)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .padding(.leading, 52)
                .accessibilityLabel("Toggle \(group.first.filename), \(group.results.count) locations or versions")
                if model.expandedGroups.contains(group.id) {
                    ForEach(Array(group.results.dropFirst()), id: \.path) { document in
                        QuickSearchResultRow(
                            item: .document(document),
                            query: model.query,
                            selected: QuickSearchItem.document(document).id == model.selectedID,
                            onOpen: { model.open(.document(document)) },
                            onReveal: { model.reveal(.document(document)) },
                            onQuickLook: document.availability == .offline ? nil : { model.quickLook(.document(document)) }
                        )
                        .padding(.leading, 14)
                    }
                }
            }
        }
    }
}

private struct QuickSearchCategoryChip: View {
    let category: QuickSearchCategory
    let selected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(category.title)
                    .foregroundStyle(selected ? Palette.accent : .primary)
                Text("⌘" + category.shortcut)
                    .monospacedDigit()
                    .foregroundStyle(selected ? Palette.accent.opacity(0.85) : .secondary)
            }
            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                selected
                    ? Palette.accent.opacity(0.16)
                    : (isHovered ? Color.primary.opacity(0.06) : Color.clear),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(selected ? Palette.accent.opacity(0.32) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(category.title), Command \(category.shortcut)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct QuickSearchResultRow: View {
    let item: QuickSearchItem
    let query: String
    let selected: Bool
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onQuickLook: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                rowIcon
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    switch item {
                    case .application(let app):
                        Text(SearchHighlight.highlighted(app.name, query: query, fontSize: 13.5, highlightBackground: false))
                            .font(.system(size: 13.5, weight: .medium))
                            .lineLimit(1)
                        Text(app.displaySubtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    case .document(let document):
                        HStack(spacing: 7) {
                            Text(SearchHighlight.highlighted(document.filename, query: query, fontSize: 13.5, highlightBackground: false))
                                .font(.system(size: 13.5, weight: .medium))
                                .lineLimit(1)
                            if document.isFolder {
                                Text(document.matchKind)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            if document.availability == .offline {
                                Label("Offline", systemImage: "wifi.slash")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text(document.path)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let passage = document.passages.first, !passage.text.isEmpty {
                            let snippet = SearchHighlight.centeredSnippet(passage.text, query: query, maxLength: 190)
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(passage.location)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Palette.accent)
                                    .lineLimit(1)
                                Text(SearchHighlight.highlighted(snippet, query: query, fontSize: 11.5))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if selected {
                    Image(systemName: "return")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Palette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected
                    ? Palette.accent.opacity(0.15)
                    : (isHovered ? Color.primary.opacity(0.06) : Color.clear),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(selected ? Palette.accent.opacity(0.28) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Open", action: onOpen)
            if let onQuickLook {
                Button("Quick Look", action: onQuickLook)
            }
            Button("Reveal in Finder", action: onReveal)
        }
        .accessibilityAction(named: Text("Reveal in Finder"), onReveal)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Open this result, or use its context menu to reveal it in Finder")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .id(item.id)
    }

    @ViewBuilder
    private var rowIcon: some View {
        switch item {
        case .application(let app):
            LaunchableIconView(application: app, size: 32)
        case .document(let document):
            FileIconView(
                path: document.path,
                isFolder: document.isFolder,
                fileExtension: document.fileExtension,
                isOffline: document.availability == .offline,
                size: 30
            )
        }
    }

    private var accessibilityLabel: String {
        switch item {
        case .application(let app):
            return app.kind == .systemSetting
                ? "\(app.name), System Settings"
                : "\(app.name), application, \(app.path)"
        case .document(let document):
            let passage = document.passages.first
            return "\(document.filename), \(document.sourceName), \(document.availability == .offline ? "offline, " : "")\(passage?.location ?? document.path)"
        }
    }
}

/// Uses the native field editor for text input and intercepts only launcher navigation keys.
private struct QuickSearchField: NSViewRepresentable {
    let text: String
    let registerSearchField: (NSTextField) -> Void
    let changed: (String) -> Void
    let move: (Int) -> Void
    let submitted: () -> Void
    let cancelled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> QuickSearchTextField {
        let field = QuickSearchTextField()
        field.attachedToWindow = registerSearchField
        field.isBordered = false
        field.isEditable = true
        field.isSelectable = true
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22, weight: .regular)
        field.placeholderString = "Search apps and files"
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Search apps and files")
        field.setAccessibilityIdentifier("quick-search-field")
        registerSearchField(field)
        return field
    }

    func updateNSView(_ field: QuickSearchTextField, context: Context) {
        context.coordinator.parent = self
        field.attachedToWindow = registerSearchField
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickSearchField

        init(_ parent: QuickSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.changed(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch NSStringFromSelector(commandSelector) {
            case "moveDown:": parent.move(1)
            case "moveUp:": parent.move(-1)
            case "insertNewline:": parent.submitted()
            case "cancelOperation:": parent.cancelled()
            default: return false
            }
            return true
        }
    }
}

private final class QuickSearchTextField: NSTextField {
    var attachedToWindow: ((NSTextField) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { attachedToWindow?(self) }
    }
}
