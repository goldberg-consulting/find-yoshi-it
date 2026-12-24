import FindAnythingCore
import PDFKit
import SwiftUI

struct ReaderView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var showInspector: Bool
    @State private var previewMode = "passages"
    @State private var markdownRenderMode: MarkdownRenderMode = .rendered
    @FocusState private var documentSearchFocused: Bool
    @State private var inspectorButtonHovered = false

    private var activeHighlightQuery: String {
        let trimmed = model.documentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? model.query : trimmed
    }

    private var isSelectedResultMarkdown: Bool {
        guard let result = model.selectedResult else { return false }
        return MarkdownReaderSupport.isMarkdownFile(
            fileExtension: result.fileExtension,
            filename: result.filename,
            isFolder: result.isFolder
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                SectionEyebrow(text: "Evidence & context")
                Spacer()
                if isSelectedResultMarkdown {
                    MarkdownModeToggle(mode: $markdownRenderMode)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { showInspector = false }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(inspectorButtonHovered ? Palette.accent : .secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            Color.primary.opacity(inspectorButtonHovered ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { inspectorButtonHovered = $0 }
                .help("Hide Reader Inspector (⌘⌥I)")
                .accessibilityLabel("Hide reader inspector")
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 12)

            if let result = model.selectedResult, result.isFolder {
                documentHeader(result)
                Button("Search inside folder") {
                    model.folderPath = result.path
                    model.query = ""
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(20)
            } else if let result = model.selectedResult {
                documentHeader(result)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("Search this document, then press Return…", text: $model.documentQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .focused($documentSearchFocused)
                            .onSubmit { model.searchInsideDocument() }
                            .onChange(of: model.documentQuery) { _, value in
                                if value.isEmpty { model.searchInsideDocument() }
                                else { previewMode = "passages" }
                            }
                            .accessibilityLabel("Search within selected document")

                        if !model.documentQuery.isEmpty {
                            Button { model.clearDocumentSearch() } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear document search")
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(documentSearchFocused ? Palette.accent.opacity(0.65) : Palette.line, lineWidth: 1)
                    )

                    if !model.documentSearchHistory.isEmpty {
                        HStack(spacing: 6) {
                            Button { model.goBackInDocumentSearch() } label: {
                                Label("Back", systemImage: "chevron.left")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Palette.accent)
                            Text(model.documentSearchHistory.map(\.query).joined(separator: " → "))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .help(model.documentSearchHistory.map(\.query).joined(separator: " → "))
                        }
                        .font(.system(size: 11))
                    }
                    if let topic = model.documentTopic, !model.documentQuery.isEmpty {
                        Text("Topic: " + topic)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let status = model.documentSearchStatus {
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if !model.documentQuery.isEmpty {
                        Button("Show entire document") { model.clearDocumentSearch() }
                            .font(.system(size: 11, weight: .medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(Palette.accent)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Divider().padding(.top, 14)

                if result.availability == .offline {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "wifi.slash")
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Offline · cached evidence").fontWeight(.medium)
                            if let indexedAt = result.indexedAt {
                                Text("Indexed \(indexedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .monospacedDigit()
                            }
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.08))
                }
                if result.isStale {
                    Label("This file changed since its last successful extraction.", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                }

                if result.fileExtension == "pdf", result.availability != .offline {
                    Picker("Preview", selection: $previewMode) {
                        Text("Passages").tag("passages")
                        Text("PDF page").tag("original")
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }

                if previewMode == "original", result.fileExtension == "pdf", result.availability != .offline {
                    PDFPagePreview(
                        path: result.path,
                        page: model.selectedPassage?.page,
                        highlightQuery: activeHighlightQuery,
                        passageText: model.selectedPassage?.text
                    )
                    .padding(.top, 12)
                } else {
                    passageReader(result)
                }
            } else {
                readerEmptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.paper)
        .onChange(of: model.selectedID) { _, _ in
            previewMode = "passages"
            markdownRenderMode = .rendered
        }
    }

    private func documentHeader(_ result: SearchResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                FileIconView(
                    path: result.path,
                    isFolder: result.isFolder,
                    fileExtension: result.fileExtension,
                    isOffline: result.availability == .offline,
                    size: 28
                )
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(result.filename)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text(result.isFolder ? "Folder" : (result.fileExtension.isEmpty ? "File" : result.fileExtension.uppercased()))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Menu {
                    Button("Copy Full Path") { model.copy(result.path) }
                    if let passage = model.selectedPassage {
                        Button("Copy Passage with Citation") {
                            model.copy("\(passage.text)\n\n\(result.filename), \(passage.location)\n\(result.path)")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Evidence actions")
            }

            Text(result.path)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                Button { model.open(result, passage: model.selectedPassage) } label: {
                    Label(openButtonTitle(for: result), systemImage: "arrow.up.right.square")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .help(openButtonHelp(for: result))

                if !result.isFolder {
                    Button {
                        QuickLookController.shared.toggle(url: URL(fileURLWithPath: result.path))
                    } label: {
                        Image(systemName: "eye")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .help("Quick Look (Space)")
                    .accessibilityLabel("Quick Look")
                }

                Button { model.reveal(result) } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal in Finder")

                Spacer()
            }
            .controlSize(.small)
            .disabled(result.availability == .offline)
        }
        .padding(.horizontal, 20)
    }

    private func openButtonTitle(for result: SearchResult) -> String {
        if result.isFolder { return "Open in Finder" }
        if let line = model.selectedPassage?.line,
           CoordinateOpener.isLineJumpable(fileExtension: result.fileExtension, isFolder: false) {
            return "Open at line \(line)"
        }
        if result.fileExtension.lowercased() == "pdf", let page = model.selectedPassage?.page, page > 0 {
            return "Open at page \(page)"
        }
        return "Open original"
    }

    private func openButtonHelp(for result: SearchResult) -> String {
        if result.isFolder { return "Open folder in Finder" }
        if let line = model.selectedPassage?.line,
           CoordinateOpener.isLineJumpable(fileExtension: result.fileExtension, isFolder: false) {
            return "Open original at line \(line)"
        }
        if result.fileExtension.lowercased() == "pdf", let page = model.selectedPassage?.page, page > 0 {
            return "Open original PDF at page \(page)"
        }
        return "Open original file"
    }

    private func passageReader(_ result: SearchResult) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if ImagePreviewSupport.isImageExtension(result.fileExtension),
                       result.availability != .offline {
                        InlineImagePreview(path: result.path) {
                            QuickLookController.shared.toggle(url: URL(fileURLWithPath: result.path))
                        }
                    }

                    if let detail = result.detail {
                        Label(detail, systemImage: "info.circle")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                    }

                    let displayedPassages = model.documentMatches ?? model.passages
                    let isImage = ImagePreviewSupport.isImageExtension(result.fileExtension)
                    if displayedPassages.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Source details")
                                .font(.system(size: 15, weight: .semibold))
                            Text(emptyPassageMessage(result))
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .lineSpacing(4)
                            metadataRow("Content status", result.status.rawValue.capitalized)
                            metadataRow("Modified", result.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                            if let indexed = result.indexedAt {
                                metadataRow("Indexed", indexed.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                    } else {
                        HStack {
                            SectionEyebrow(text: isImage ? "Extracted text (OCR)" : "Source passages")
                            Spacer()
                            Text(displayedPassages.count.formatted())
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if displayedPassages.count == 300 {
                            Text("Preview shows up to 300 passages around the match.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        let renderMarkdown = MarkdownReaderSupport.isMarkdownFile(
                            fileExtension: result.fileExtension,
                            filename: result.filename,
                            isFolder: result.isFolder
                        ) && markdownRenderMode == .rendered
                        ForEach(displayedPassages) { passage in
                            PassageCard(
                                passage: passage,
                                highlightQuery: activeHighlightQuery,
                                selected: model.selectedPassageID == passage.id,
                                canJumpToPage: passage.page != nil && result.fileExtension == "pdf" && result.availability != .offline,
                                renderMarkdown: renderMarkdown,
                                onSelectLocation: {
                                    model.selectedPassageID = passage.id
                                    if result.fileExtension == "pdf", result.availability != .offline {
                                        previewMode = "original"
                                    }
                                },
                                onCopy: {
                                    model.copy("\(passage.text)\n\n\(result.filename), \(passage.location)\n\(result.path)")
                                }
                            )
                            .id(passage.id)
                        }
                    }

                    if model.documentQuery.isEmpty, !model.relatedResults.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Divider()
                            SectionEyebrow(text: "Related documents")
                            Text("Suggestions based on similar indexed content.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            ForEach(model.relatedResults.prefix(5)) { related in
                                RelatedDocumentRow(related: related) {
                                    model.showRelated(related)
                                }
                            }
                        }
                    }

                    Label("Evidence comes directly from your indexed files.", systemImage: "checkmark.seal")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(20)
            }
            .onChange(of: model.selectedPassageID) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .top) } }
            }
        }
    }

    private var readerEmptyState: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Palette.accent.opacity(0.75))
            Text("Select a result")
                .font(.system(size: 18, weight: .semibold))
            Text("Choose a file from the results list to read matching passages, inspect source coordinates, or preview PDF pages.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineSpacing(4)
            Divider().padding(.vertical, 4)
            VStack(alignment: .leading, spacing: 10) {
                readerBenefit("text.quote", "Highlighted passages with full context")
                readerBenefit("mappin.and.ellipse", "Exact pages, headings, sheets, and cells")
                readerBenefit("keyboard", "↑ ↓ to navigate · Return to open · Space for Quick Look")
            }
            Spacer()
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func readerBenefit(_ symbol: String, _ label: String) -> some View {
        Label(label, systemImage: symbol)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11.5))
    }

    private func emptyPassageMessage(_ result: SearchResult) -> String {
        if result.availability == .offline && !result.offlineContentAllowed { return "This source is offline. Its settings allow matching file metadata only. Reconnect the source to read its content." }
        switch result.status {
        case .unsupported: return "This file is cataloged by name and path. Content extraction is not supported for this format yet."
        case .locked: return "This document is locked. Unlock the original and reconcile its source to index the content."
        case .denied: return "Access to this document was denied. Cached content is unavailable."
        case .failed: return "Content could not be extracted. The filename and source path remain available."
        case .needsOCR: return "This file needs optical character recognition. Enable OCR in its source settings and reconcile the source."
        case .queued: return "This file has been discovered. Its content is waiting to be indexed."
        default: return "No readable passages were found in this file. You can still open the original when its source is online."
        }
    }
}

private struct PassageCard: View {
    let passage: Passage
    let highlightQuery: String
    let selected: Bool
    let canJumpToPage: Bool
    var renderMarkdown: Bool = false
    let onSelectLocation: () -> Void
    let onCopy: () -> Void

    @State private var copyHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Button(action: onSelectLocation) {
                    HStack(spacing: 5) {
                        Image(systemName: "text.quote")
                        Text(passage.location)
                        if canJumpToPage {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
                .help("Show this source location")

                Spacer(minLength: 4)

                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5))
                        .foregroundStyle(copyHovered ? Palette.accent : .secondary)
                        .padding(4)
                        .background(
                            Color.primary.opacity(copyHovered ? 0.07 : 0),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                }
                .buttonStyle(.plain)
                .onHover { copyHovered = $0 }
                .accessibilityLabel("Copy passage with source citation")
                .help("Copy passage with citation")
            }

            if renderMarkdown {
                MarkdownPassageView(
                    text: passage.text,
                    highlightQuery: highlightQuery
                )
            } else {
                Text(SearchHighlight.highlighted(passage.text, query: highlightQuery, fontSize: 12.5))
                    .font(.system(size: 12.5))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(
            selected ? Palette.accent.opacity(0.055) : Palette.canvas.opacity(0.85),
            in: RoundedRectangle(cornerRadius: 9)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? Palette.accent.opacity(0.28) : Palette.line.opacity(0.6), lineWidth: 1)
        )
    }
}

private struct RelatedDocumentRow: View {
    let related: SearchResult
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                FileIconView(
                    path: related.path,
                    isFolder: related.isFolder,
                    fileExtension: related.fileExtension,
                    isOffline: related.availability == .offline,
                    size: 22
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(related.filename)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                    Text(related.sourceName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Color.primary.opacity(isHovered ? 0.055 : 0),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct PDFPagePreview: NSViewRepresentable {
    let path: String
    let page: Int?
    var highlightQuery: String = ""
    var passageText: String? = nil

    final class Coordinator {
        var path: String?
        var page: Int?
        var highlightQuery: String?
        var passageText: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .windowBackgroundColor
        view.setAccessibilityLabel("Original PDF document preview")
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        var needsNavigation = false
        var needsHighlightUpdate = false

        if context.coordinator.path != path {
            view.document = PDFDocument(url: URL(fileURLWithPath: path))
            context.coordinator.path = path
            context.coordinator.page = nil
            needsNavigation = true
            needsHighlightUpdate = true
        }

        if context.coordinator.page != page {
            context.coordinator.page = page
            needsNavigation = true
            needsHighlightUpdate = true
        }

        if context.coordinator.highlightQuery != highlightQuery || context.coordinator.passageText != passageText {
            context.coordinator.highlightQuery = highlightQuery
            context.coordinator.passageText = passageText
            needsHighlightUpdate = true
        }

        guard let document = view.document else {
            view.highlightedSelections = nil
            return
        }

        let targetIndex = max(0, (page ?? 1) - 1)
        let targetPage = document.page(at: targetIndex) ?? document.page(at: 0)

        if needsNavigation, let targetPage {
            view.go(to: targetPage)
        }

        if needsHighlightUpdate {
            if let targetPage {
                let highlights = PDFHighlightMatcher.selections(
                    on: targetPage,
                    in: document,
                    query: highlightQuery,
                    passageText: passageText
                )
                view.highlightedSelections = highlights.isEmpty ? nil : highlights
                if needsNavigation, let firstHighlight = highlights.first {
                    view.go(to: firstHighlight)
                }
            } else {
                view.highlightedSelections = nil
            }
        }
    }
}
