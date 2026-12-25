import AppKit
import Combine
import FindAnythingCore

enum QuickSearchCategory: String, CaseIterable {
    case all, applications, documents, other

    var title: String {
        switch self {
        case .all: return "All"
        case .applications: return "Apps"
        case .documents: return "Documents"
        case .other: return "Other files"
        }
    }
    var shortcut: String {
        switch self {
        case .all: return "0"
        case .applications: return "1"
        case .documents: return "2"
        case .other: return "3"
        }
    }
    var fileCategory: FileSearchCategory {
        switch self {
        case .documents: return .documents
        case .other: return .other
        default: return .all
        }
    }
    var includesApplications: Bool { self == .all || self == .applications }
}

enum QuickSearchItem: Identifiable {
    case application(ApplicationRecord)
    case document(SearchResult)

    var id: String {
        switch self {
        case .application(let app): return "application:\(app.id)"
        case .document(let document): return "document:\(document.path)"
        }
    }
}

/// Keeps the launcher's application lookup independent of the document search queue.
@MainActor
final class QuickSearchModel: ObservableObject {
    @Published private(set) var folderPath: String?
    @Published private(set) var query = ""
    @Published private(set) var category: QuickSearchCategory = .all
    @Published private(set) var applications: [ApplicationRecord] = []
    @Published private(set) var documents: [SearchResult] = []
    @Published private(set) var expandedGroups = Set<String>()
    @Published private(set) var selectedID: String?
    @Published private(set) var searchingDocuments = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var searchStatus: String?
    @Published private(set) var launching = false
    @Published private(set) var focusRequest = UUID()

    var dismiss: (() -> Void)?
    var openLibrary: (() -> Void)?

    private let library: AppModel
    typealias Opener = (QuickSearchItem, @escaping (Error?) -> Void) -> Void
    typealias Revealer = (URL) throws -> Void
    typealias QuickLooker = (URL) -> Void
    private let revealer: Revealer
    private let opener: Opener
    private let quickLooker: QuickLooker
    private var applicationTask: Task<Void, Never>?
    private var documentTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var revision = 0
    private var isVisible = false
    private var selectionWasMoved = false

    private var catalogSubscription: AnyCancellable?

    init(library: AppModel, opener: Opener? = nil, revealer: Revealer? = nil, quickLooker: QuickLooker? = nil) {
        self.library = library
        self.opener = opener ?? Self.openSystemItem
        self.revealer = revealer ?? Self.revealSystemURL
        self.quickLooker = quickLooker ?? { url in
            QuickLookController.shared.toggle(url: url, keepKeyWindow: true)
        }
        catalogSubscription = library.$applicationCatalogRevision.dropFirst().sink { [weak self] _ in
            guard let self, self.isVisible, !self.isEmptyQuery else { return }
            self.searchApplications(revision: self.revision)
        }
    }

    var rows: [SearchRow] { SearchRow.ordered(applications, documents, query: query) }

    var items: [QuickSearchItem] {
        rows.flatMap { row -> [QuickSearchItem] in
            switch row {
            case .application(let app): return [.application(app)]
            case .group(let group):
                return (expandedGroups.contains(group.id) ? group.results : [group.first]).map(QuickSearchItem.document)
            }
        }
    }

    var isEmptyQuery: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func beginSession() {
        isVisible = true
        category = .all
        folderPath = nil
        setQuery("")
        focusRequest = UUID()
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.library.applications.refresh()
            guard !Task.isCancelled, self.isVisible, !self.isEmptyQuery else { return }
            self.searchApplications(revision: self.revision)
        }
    }

    func endSession() {
        isVisible = false
        revision += 1
        applicationTask?.cancel()
        documentTask?.cancel()
        refreshTask?.cancel()
    }

    func setCategory(_ value: QuickSearchCategory) {
        guard category != value else { return }
        if value == .applications { folderPath = nil }
        category = value
        setQuery(query)
    }

    func setQuery(_ value: String) {
        revision += 1
        if query != value { expandedGroups = [] }
        query = value
        searchStatus = nil
        errorMessage = nil
        applications = []
        documents = []
        selectedID = nil
        selectionWasMoved = false
        applicationTask?.cancel()
        documentTask?.cancel()
        searchingDocuments = !isEmptyQuery && category != .applications
        guard !isEmptyQuery else { return }
        searchApplications(revision: revision)
        guard category != .applications else { return }
        let requestedCategory = category.fileCategory
        let requestedQuery = query
        let requestedRevision = revision
        documentTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(40)) }
            catch { return }
            guard let self else { return }
            do {
                let results = try await self.library.quickSearchDocuments(requestedQuery, category: requestedCategory, folderPath: self.folderPath, onUpdate: { [weak self] partial in
                    guard let self, !Task.isCancelled, self.isVisible, requestedRevision == self.revision else { return }
                    self.documents = Array(partial.prefix(12))
                    self.restoreSelection()
                })
                guard !Task.isCancelled, self.isVisible, requestedRevision == self.revision else { return }
                self.documents = Array(results.prefix(12))
                self.searchingDocuments = false
                self.restoreSelection()
            } catch {
                guard !Task.isCancelled, self.isVisible, requestedRevision == self.revision else { return }
                self.searchingDocuments = false
                if error is CancellationError { return }
                if error as? SearchInterruption == .timedOut {
                    self.searchStatus = "Content search took too long. Results may be incomplete. Try a more specific name."
                } else { self.errorMessage = "Documents could not be searched. \(error.localizedDescription)" }
            }
        }
    }

    func toggleGroup(_ id: String) {
        if !expandedGroups.insert(id).inserted { expandedGroups.remove(id) }
        restoreSelection()
    }

    func transferToLibrary() {
        library.adoptQuickSearch(query: query, category: category, documents: documents,
                                 applications: applications, selected: items.first { $0.id == selectedID }, folderPath: folderPath)
    }

    func moveSelection(_ offset: Int) {
        let results = items
        guard !results.isEmpty else { return }
        selectionWasMoved = true
        let current = results.firstIndex { $0.id == selectedID } ?? (offset > 0 ? -1 : results.count)
        let next = min(max(current + offset, 0), results.count - 1)
        selectedID = results[next].id
    }

    func scopeSelection() -> Bool {
        guard case .document(let folder) = items.first(where: { $0.id == selectedID }), folder.isFolder else { return false }
        folderPath = folder.path
        setQuery("")
        return true
    }

    func clearScope() {
        folderPath = nil
        setQuery(query)
    }

    var selectedQuickLookURL: URL? {
        guard case .document(let document) = items.first(where: { $0.id == selectedID }),
              document.availability != .offline,
              FileManager.default.fileExists(atPath: document.path) else { return nil }
        return URL(fileURLWithPath: document.path)
    }

    func revealSelection() {
        if let selected = items.first(where: { $0.id == selectedID }) { reveal(selected) }
    }

    func quickLookSelection() {
        guard let selected = items.first(where: { $0.id == selectedID }) ?? items.first else { return }
        quickLook(selected)
    }

    func quickLook(_ item: QuickSearchItem) {
        guard !launching else { return }
        guard case .document(let result) = item else { return }
        errorMessage = nil
        selectedID = item.id
        guard result.availability != .offline else {
            errorMessage = "\(result.sourceName) is offline. Reconnect it to preview the original file."
            return
        }
        let url = URL(fileURLWithPath: result.path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "The item is no longer available. Reconnect its source or refresh the search."
            return
        }
        quickLooker(url)
    }

    func openSelection() {
        guard let item = items.first(where: { $0.id == selectedID }) ?? items.first else { return }
        open(item)
    }

    func open(_ item: QuickSearchItem) {
        guard !launching else { return }
        errorMessage = nil
        selectedID = item.id
        if case .document(let result) = item, result.availability == .offline {
            errorMessage = "\(result.sourceName) is offline. Reconnect it to open the original file."
            return
        }
        launching = true
        let requestedRevision = revision
        let openedQuery = query
        opener(item) { [weak self] error in
            guard let self else { return }
            self.launching = false
            if error == nil {
                let path: String
                switch item {
                case .application(let app): path = app.path
                case .document(let file): path = file.path
                }
                self.library.recordSuccessfulOpen(query: openedQuery, path: path)
            }
            guard self.isVisible, self.revision == requestedRevision else { return }
            if let error { self.errorMessage = "Could not open this item. \(error.localizedDescription)" }
            else { self.dismiss?() }
        }
    }

    func reveal(_ item: QuickSearchItem) {
        guard !launching else { return }
        errorMessage = nil
        selectedID = item.id
        let path: String
        switch item {
        case .application(let app):
            path = app.kind == .systemSetting ? SystemSettingsCatalog.systemSettingsAppPath : app.path
        case .document(let result):
            guard result.availability != .offline else {
                errorMessage = "\(result.sourceName) is offline. Reconnect it to reveal the original file."
                return
            }
            path = result.path
        }
        do {
            try revealer(URL(fileURLWithPath: path))
            dismiss?()
        } catch {
            errorMessage = "Could not reveal this item in Finder. \(error.localizedDescription)"
        }
    }

    private static func revealSystemURL(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                          userInfo: [NSLocalizedDescriptionKey: "The item is no longer available. Reconnect its source or refresh the search."])
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static func openSystemItem(_ item: QuickSearchItem, completion: @escaping (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let handler: @Sendable (NSRunningApplication?, Error?) -> Void = { _, error in
            Task { @MainActor in completion(error) }
        }
        switch item {
        case .application(let app):
            if app.kind == .systemSetting, let url = URL(string: app.path) {
                NSWorkspace.shared.open(url, configuration: configuration, completionHandler: handler)
            } else {
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.path), configuration: configuration, completionHandler: handler)
            }
        case .document(let document):
            let coordinate = FileCoordinate(passage: document.passages.first)
            CoordinateOpener.open(
                path: document.path,
                fileExtension: document.fileExtension,
                isFolder: document.isFolder,
                coordinate: coordinate,
                completion: completion
            )
        }
    }

    func applicationIcon(_ app: ApplicationRecord) -> NSImage? {
        guard app.kind == .application else { return nil }
        return FileIconCache.shared.cachedIcon(path: app.path)
    }

    private func searchApplications(revision requestedRevision: Int) {
        applicationTask?.cancel()
        guard folderPath == nil, category.includesApplications else { return }
        let requestedQuery = query
        applicationTask = Task { [weak self] in
            guard let self else { return }
            let results = await self.library.findApplications(requestedQuery, limit: 6)
            guard !Task.isCancelled, self.isVisible, requestedRevision == self.revision else { return }
            for app in results where app.kind == .application {
                FileIconCache.shared.preload(path: app.path)
            }
            self.applications = results
            if !self.selectionWasMoved { self.selectedID = self.items.first?.id }
            else { self.restoreSelection() }
        }
    }

    private func restoreSelection() {
        if selectionWasMoved, let selectedID, items.contains(where: { $0.id == selectedID }) {
            return
        }
        selectedID = items.first?.id
    }
}
