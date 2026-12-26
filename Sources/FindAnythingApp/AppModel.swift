import AppKit
import Combine
import FindAnythingCore
import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published var sources: [SourceRecord] = []
    @Published var statistics = IndexStatistics()
    @Published var query = ""
    @Published var folderPath: String?
    @Published var mode: SearchMode = .names
    @Published var sourceID: String?
    @Published var fileType = ""
    @Published var dateFilter = "any"
    @Published var results: [SearchResult] = []
    @Published var selectedID: Int64?
    @Published var passages: [Passage] = []
    @Published var documentQuery = ""
    @Published var documentMatches: [Passage]?
    @Published var documentSearchStatus: String?
    @Published var documentTopic: String?
    @Published var documentSearchHistory: [DocumentSearchStep] = []
    private var documentSearchTask: Task<Void, Never>?
    @Published var relatedResults: [SearchResult] = []
    @Published var selectedPassageID: Int64?
    @Published var showHealth = false
    @Published var showDuplicates = false
    @Published var duplicateReport: DuplicateReport?
    @Published var duplicateProgress: DuplicateScanProgress?
    @Published var isScanningDuplicates = false
    @Published var isTrashingDuplicates = false
    @Published var duplicateOptions = DuplicateScanOptions()
    @Published var duplicateError: String?
    @Published var lastTrashResult: DuplicateTrashResult?
    @Published var lastTrashBatch: DuplicateTrashBatch?
    @Published var lastUndoResult: DuplicateUndoResult?
    private var duplicateScanTask: Task<Void, Never>?
    @Published var isSearching = false
    @Published var searchStatus: String?
    @Published var progress: IndexProgress?
    @Published var progressSnapshot: IndexingProgressSnapshot?
    private var progressTracker = IndexingProgressTracker()
    @Published var queuedSources: [String] = []
    @Published var errorMessage: String?
    @Published var settingsSource: SourceRecord?
    @Published var sourceToRemove: SourceRecord?
    @Published var showAddSource = false
    @Published var ready = false
    @Published var applicationResults: [ApplicationRecord] = []
    @Published var shortcutAvailable = false
    @Published var shortcutStatus = "Starting Quick Search…"

    let applications: ApplicationCatalog
    private var searchHistory: SearchHistory?

    @Published private(set) var homeNetworkName = NetworkSettings().homeNetworkName

    init(applications: ApplicationCatalog = ApplicationCatalog(),
         previewLoader: ((SearchResult) async throws -> [Passage])? = nil) {
        self.applications = applications
        self.previewLoader = previewLoader
    }

    func saveHomeNetworkName(_ name: String) {
        var settings = NetworkSettings()
        guard settings.saveHomeNetworkName(name) else { return }
        homeNetworkName = settings.homeNetworkName
        networkRecovery?.updateHomeSSID(homeNetworkName)
    }
    @Published private(set) var applicationCatalogRevision = 0
    private var changeJournal: ChangeJournal?
    private var fullScanSources = Set<String>()
    private var volumeNotifications: AnyCancellable?
    private var networkRecovery: NetworkShareRecovery?
    var showQuickSearch: (() -> Void)?
    var showShortcutSettings: (() -> Void)?

    private var engine: SearchEngine?
    private var nameReader: SearchEngine?
    private var contentReader: SearchEngine?
    private var previewReader: SearchEngine?
    private let previewLoader: ((SearchResult) async throws -> [Passage])?
    private var readerFileID: Int64?
    private var searchTask: Task<Void, Never>?
    private var applicationSearchTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var enrichmentTask: Task<Void, Never>?
    private var changeScanTask: Task<Void, Never>?
    private var pendingChanges: [String] = []
    private var enrichmentQueue: [String] = []
    private var pendingJournalAcks: [String: ChangeJournal.Batch] = [:]
    private var activeDiscoverySourceIDs = Set<String>()
    private var activeEnrichSourceID: String?
    private var activeChangeSourceID: String?
    private var discoveredSourceIDs = Set<String>()
    private var reconciliationTask: Task<Void, Never>?
    private var searchRevision = 0
    private var searchContext: [String]?
    private var handoffPath: String?
    @Published var searchCategory: FileSearchCategory = .all
    private var didStart = false
    private var verificationSources = Set<String>()
    private var lastProgressRefresh = Date.distantPast
    private var lastStatisticsRefresh = Date.distantPast
    private var lastProgressSearch = Date.distantPast
    private var dataDirectory: URL?
    private var watcher: SourceWatcher?
    private var folderPanel: NSOpenPanel?
    private var pendingFolderPicker = false
    private var pendingFolderURL: URL?

    var selectedResult: SearchResult? { results.first { $0.id == selectedID } }
    var scopedSource: SourceRecord? { sources.first { $0.id == sourceID } }
    var isIndexing: Bool { discoveryTask != nil || enrichmentTask != nil || changeScanTask != nil }
    var selectedPassage: Passage? {
        documentMatches?.first { $0.id == selectedPassageID } ?? passages.first { $0.id == selectedPassageID } ?? selectedResult?.passages.first ?? passages.first
    }

    func start() async {
        guard !didStart else { return }
        didStart = true
        Task { [weak self] in
            guard let self else { return }
            await self.applications.refresh()
            self.scheduleApplicationSearch()
        }
        do {
            let arguments = ProcessInfo.processInfo.arguments
            let directory: URL
            if let position = arguments.firstIndex(of: "--data-dir"), arguments.indices.contains(position + 1) {
                directory = URL(fileURLWithPath: arguments[position + 1], isDirectory: true)
            } else {
                directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("FindAnything", isDirectory: true)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            dataDirectory = directory
            searchHistory = try SearchHistory(url: directory.appendingPathComponent("SearchHistory.sqlite"))
            let journal = try ChangeJournal(url: directory.appendingPathComponent("Changes.sqlite"))
            changeJournal = journal
            watcher = SourceWatcher(journal: journal, onChange: { [weak self] key in
                self?.processChanges(key)
            }, onError: { [weak self] error in self?.errorMessage = error })
            let databaseURL = directory.appendingPathComponent("Library.sqlite")
            let writer = try await Task.detached(priority: .utility) { try SearchEngine(databaseURL: databaseURL) }.value
            engine = writer
            let revoke: @Sendable (Int64) -> Void = { fileID in
                Task { try? await writer.invalidateAccess(fileID: fileID) }
            }
            let sharedHotIndex = writer.hotIndex
            nameReader = try SearchEngine(databaseURL: databaseURL, readOnly: true, hotIndex: sharedHotIndex, onAccessRevoked: revoke)
            contentReader = try SearchEngine(databaseURL: databaseURL, readOnly: true, hotIndex: sharedHotIndex, onAccessRevoked: revoke)
            previewReader = try SearchEngine(databaseURL: databaseURL, readOnly: true, hotIndex: sharedHotIndex, onAccessRevoked: revoke)
            if let position = arguments.firstIndex(of: "--search"), arguments.indices.contains(position + 1) {
                query = arguments[position + 1]
            }
            let prioritized = try await engine?.prioritizePersonalSources() ?? []
            await refresh(checkAvailability: true)
            ready = true
            for id in prioritized { enqueueScan(id) }
            for id in try await writer.sourcesMissingFolderIndex() { enqueueScan(id) }
            networkRecovery = NetworkShareRecovery(homeSSID: homeNetworkName, targets: { [weak self] in
                guard let engine = self?.engine else { return [] }
                return (try? await engine.networkReconnectURLs()) ?? []
            }, refresh: { [weak self] in
                guard let self else { return }
                let offline = Set(self.sources.filter { $0.availability == .offline || $0.availability == .error }.map(\.id))
                await self.refresh(checkAvailability: true)
                for source in self.sources where source.kind == .network && source.availability == .online && offline.contains(source.id) {
                    self.enqueueScan(source.id)
                }
            })
            let center = NSWorkspace.shared.notificationCenter
            volumeNotifications = center.publisher(for: NSWorkspace.didMountNotification)
                .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification), center.publisher(for: NSWorkspace.didWakeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.networkRecovery?.check() }
            if arguments.contains("--smoke-test") {
                let report: [String: Any] = [
                    "app": "Trove", "ready": true, "sourceCount": sources.count,
                    "semanticAvailable": statistics.semanticAvailable, "modelDescription": statistics.modelDescription,
                    "files": statistics.files, "passages": statistics.passages
                ]
                let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: directory.appendingPathComponent("smoke-test.json"), options: .atomic)
            }
            for position in arguments.indices where arguments[position] == "--index-folder" && arguments.indices.contains(position + 1) {
                await add(url: URL(fileURLWithPath: arguments[position + 1], isDirectory: true))
            }
            // Network volumes have no reliable local replay log; reconcile immediately on reconnect/startup.
            for source in sources where source.kind == .network && source.availability != .paused && source.availability != .offline {
                enqueueScan(source.id)
            }
            scheduleSearch(immediate: true)
            reconciliationTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
                    guard let self else { return }
                    await self.refresh(checkAvailability: true)
                    await self.applications.refresh(force: true)
                    self.applicationCatalogRevision += 1
                    self.scheduleApplicationSearch()
                    for source in self.sources where source.availability != .paused && source.availability != .offline {
                        if source.kind == .network || self.watcher?.isTracking(source.id) != true || (source.lastScan.map({ Date().timeIntervalSince($0) >= 24 * 60 * 60 }) ?? true) {
                            self.enqueueScan(source.id)
                        }
                    }
                }
            }
        } catch { errorMessage = "The local library could not be opened. \(error.localizedDescription)" }
    }

    func refresh(checkAvailability: Bool = false) async {
        guard let engine else { return }
        do {
            if checkAvailability { try await engine.refreshAvailability() }
            let recount = !ready || checkAvailability || Date().timeIntervalSince(lastStatisticsRefresh) >= 30
            var updated = try await engine.sources(includeCounts: recount)
            if !recount {
                let previous = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
                for index in updated.indices {
                    guard let old = previous[updated[index].id] else { continue }
                    updated[index].fileCount = old.fileCount
                    updated[index].indexedCount = old.indexedCount
                    updated[index].pendingCount = old.pendingCount
                    updated[index].failedCount = old.failedCount
                    updated[index].unsupportedCount = old.unsupportedCount
                }
            }
            let evidenceChanged = sources.map { "\($0.id)|\($0.availability)|\($0.allowsOfflineContent)|\($0.name)" } != updated.map { "\($0.id)|\($0.availability)|\($0.allowsOfflineContent)|\($0.name)" }
            sources = updated
            for source in updated where source.lastScan != nil {
                discoveredSourceIDs.insert(source.id)
            }
            if recount {
                statistics = try await engine.statistics()
                lastStatisticsRefresh = Date()
            }
            watcher?.configure(sources: updated, indexDirectory: dataDirectory)
            if evidenceChanged && ready { scheduleSearch(immediate: true) }
        } catch { errorMessage = error.localizedDescription }
    }

    func chooseSources() {
        guard ready, folderPanel == nil, settingsSource == nil, !pendingFolderPicker else { return }
        showAddSource = true
    }

    func chooseFolders(at directory: URL? = nil) {
        guard ready, folderPanel == nil, settingsSource == nil, !pendingFolderPicker else { return }
        if showAddSource {
            pendingFolderPicker = true
            pendingFolderURL = directory
            showAddSource = false
            return
        }
        presentFolderPicker(at: directory)
    }

    func sourceChooserDismissed() {
        guard pendingFolderPicker else { return }
        let directory = pendingFolderURL
        pendingFolderPicker = false
        pendingFolderURL = nil
        // Present only after the SwiftUI sheet has finished dismissing.
        Task { @MainActor in
            await Task.yield()
            presentFolderPicker(at: directory)
        }
    }

    private func presentFolderPicker(at directory: URL?) {
        guard folderPanel == nil, !showAddSource, settingsSource == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose folders to search"
        panel.message = "Only selected folders are indexed. To connect a NAS first, use Add a source → Connect."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add to Library"
        panel.directoryURL = directory
        folderPanel = panel
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            let urls = response == .OK ? panel?.urls ?? [] : []
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.folderPanel = nil
                if let error = await self.addSources(urls) { self.errorMessage = error }
            }
        }
        if let window = NSApp.mainWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func add(url: URL) async {
        if let error = await addSources([url]) { errorMessage = error }
    }

    func addSources(_ urls: [URL]) async -> String? {
        guard !urls.isEmpty else { return nil }
        guard let engine else { return "The library is still opening. Please try again in a moment." }
        var failures: [String] = []
        var added: [SourceRecord] = []
        for url in urls {
            do {
                try Task.checkCancellation()
                let source = try await engine.addSource(url: url)
                added.append(source)
            } catch is CancellationError {
                break
            } catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
        }
        await finishAdding(added)
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    func addNetworkSources(_ shares: [MountedNetworkShare]) async -> String? {
        guard let engine else { return "The library is still opening. Please try again in a moment." }
        var failures: [String] = []
        var added: [SourceRecord] = []
        for share in shares {
            do {
                try Task.checkCancellation()
                let source = try await engine.addSource(url: URL(fileURLWithPath: share.path, isDirectory: true), expectedNetworkShare: share)
                added.append(source)
            } catch is CancellationError {
                break
            } catch { failures.append("\(share.name): \(error.localizedDescription)") }
        }
        await finishAdding(added)
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    func handleDroppedFolders(_ urls: [URL]) async {
        guard ready, !urls.isEmpty else { return }
        let folders = FolderDropHandler.filterFolderURLs(urls)
        guard !folders.isEmpty else {
            errorMessage = "Drop one or more folders to add them as indexed sources."
            return
        }
        if let error = await addSources(folders) {
            errorMessage = error
        }
    }

    private func setProgress(_ update: IndexProgress?) {
        progress = update
        if let update {
            progressSnapshot = progressTracker.update(with: update)
        } else {
            progressTracker.reset()
            progressSnapshot = nil
        }
    }

    private func finishAdding(_ added: [SourceRecord]) async {
        guard let last = added.last else { return }
        await refresh()
        sourceID = last.id
        showHealth = false
        for source in added { enqueueScan(source.id) }
    }

    private func processChanges(_ key: String) {
        if key.hasPrefix(SourceWatcher.applicationPrefix) {
            Task { [weak self] in
                guard let self, let journal = self.changeJournal else { return }
                do {
                    guard let batch = try journal.pending(key: key) else { return }
                    await self.applications.refresh(force: true)
                    try journal.acknowledge(key: key, through: batch.through)
                    self.applicationCatalogRevision += 1
                    self.scheduleApplicationSearch()
                    if try journal.pending(key: key) != nil { self.processChanges(key) }
                } catch { self.errorMessage = error.localizedDescription }
            }
        } else {
            enqueueChangedSource(key)
        }
    }

    /// Reserve a second lane for filesystem changes. A bulk scan may continue
    /// awaiting disk/OCR while a different source publishes its recent edits.
    private func enqueueChangedSource(_ id: String) {
        if !pendingChanges.contains(id) { pendingChanges.append(id) }
        guard changeScanTask == nil else { return }
        changeScanTask = Task(priority: .utility) { [weak self] in
            guard let self, let engine = self.engine, let journal = self.changeJournal else { return }
            defer {
                self.activeChangeSourceID = nil
                self.changeScanTask = nil
                if self.discoveryTask == nil && self.enrichmentTask == nil { self.setProgress(nil) }
                if let next = self.pendingChanges.first { self.enqueueChangedSource(next) }
            }
            while !self.pendingChanges.isEmpty && !Task.isCancelled {
                let id = self.pendingChanges.removeFirst()
                do {
                    guard let batch = try journal.pending(key: id) else { continue }
                    try await engine.prioritizeScanScopes(sourceID: id, scopes: batch.scopes)
                    self.activeChangeSourceID = id
                    let performed = try await engine.scan(sourceID: id, scopes: batch.scopes) { [weak self] update in
                        await self?.receive(update)
                    }
                    if performed, try await engine.sourceIsOnline(id) {
                        try journal.acknowledge(key: id, through: batch.through)
                    } else if !performed {
                        // Never run overlapping generations for the same source.
                        self.enqueueScan(id, changesOnly: true)
                    }
                } catch is CancellationError { break }
                catch { if !Task.isCancelled { self.errorMessage = error.localizedDescription } }
                self.activeChangeSourceID = nil
                await self.refresh()
                self.scheduleSearch(immediate: true)
            }
        }
    }

    func enqueueScan(_ id: String, verifyAll: Bool = false, changesOnly: Bool = false) {
        if !changesOnly { fullScanSources.insert(id) }
        if verifyAll { verificationSources.insert(id) }
        if queuedSources.contains(id) {
            if changesOnly {
                queuedSources.removeAll { $0 == id }
                queuedSources.insert(id, at: 0)
            }
            return
        }
        if changesOnly { queuedSources.insert(id, at: 0) }
        else { queuedSources.append(id) }
        guard discoveryTask == nil else { return }
        discoveryTask = Task(priority: .utility) { [weak self] in
            guard let self, let engine = self.engine else { return }
            let maxConcurrentDiscoveries = 4
            while !self.queuedSources.isEmpty && !Task.isCancelled {
                // Fan out Phase 1 discovery across up to 4 idle sources concurrently so all added
                // folders become searchable before Phase 2/3 extraction & embeddings run.
                var batchIDs: [String] = []
                var remaining: [String] = []
                for candidate in self.queuedSources {
                    if batchIDs.count < maxConcurrentDiscoveries
                        && self.activeChangeSourceID != candidate
                        && self.activeEnrichSourceID != candidate
                        && !self.activeDiscoverySourceIDs.contains(candidate) {
                        batchIDs.append(candidate)
                    } else {
                        remaining.append(candidate)
                    }
                }
                self.queuedSources = remaining
                if batchIDs.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
                    continue
                }
                struct DiscoverySpec: Sendable {
                    let id: String
                    let verify: Bool
                    let full: Bool
                    let batch: ChangeJournal.Batch?
                }

                var specs: [DiscoverySpec] = []
                for id in batchIDs {
                    self.activeDiscoverySourceIDs.insert(id)
                    let verify = self.verificationSources.remove(id) != nil
                    let full = self.fullScanSources.remove(id) != nil
                    let journalBatch = try? self.changeJournal?.pending(key: id)
                    specs.append(DiscoverySpec(id: id, verify: verify, full: full, batch: journalBatch))
                }
                if self.activeChangeSourceID == nil, let first = batchIDs.first {
                    self.setProgress(IndexProgress(sourceID: first, phase: "Discovering files"))
                }

                await withTaskGroup(of: (DiscoverySpec, Result<Bool, Error>).self) { group in
                    for spec in specs {
                        group.addTask { [weak self] in
                            do {
                                let performed = try await engine.discover(
                                    sourceID: spec.id,
                                    verifyAll: spec.verify,
                                    scopes: spec.full ? (spec.batch == nil ? nil : [""]) : spec.batch?.scopes
                                ) { update in
                                    await self?.receive(update)
                                }
                                return (spec, .success(performed))
                            } catch {
                                return (spec, .failure(error))
                            }
                        }
                    }

                    for await (spec, outcome) in group {
                        self.activeDiscoverySourceIDs.remove(spec.id)
                        switch outcome {
                        case .success(let performed):
                            if performed {
                                self.discoveredSourceIDs.insert(spec.id)
                                if let journalBatch = spec.batch {
                                    self.pendingJournalAcks[spec.id] = journalBatch
                                }
                                if !self.enrichmentQueue.contains(spec.id) {
                                    self.enrichmentQueue.append(spec.id)
                                }
                            } else if (try? await !engine.sourceIsPaused(spec.id)) == true {
                                // The change lane may have acquired this source between our queue check and the actor call.
                                self.enqueueScan(spec.id, verifyAll: spec.verify, changesOnly: !spec.full)
                            }
                        case .failure(let error):
                            if !(error is CancellationError) && !Task.isCancelled {
                                self.errorMessage = error.localizedDescription
                            }
                        }
                    }
                }

                await self.refresh()
                self.scheduleSearch(immediate: true)
            }

            self.activeDiscoverySourceIDs.removeAll()
            self.discoveryTask = nil
            if !self.queuedSources.isEmpty && !Task.isCancelled {
                let pending = self.queuedSources
                self.queuedSources.removeAll()
                for id in pending { self.enqueueScan(id, verifyAll: self.verificationSources.contains(id)) }
            }
            self.startEnrichmentIfNeeded()
            if self.discoveryTask == nil && self.enrichmentTask == nil && self.activeChangeSourceID == nil {
                self.setProgress(nil)
            }
        }
    }

    private func startEnrichmentIfNeeded() {
        guard enrichmentTask == nil, !enrichmentQueue.isEmpty else { return }
        enrichmentTask = Task(priority: .utility) { [weak self] in
            guard let self, let engine = self.engine else { return }
            while !self.enrichmentQueue.isEmpty && !Task.isCancelled {
                // Prioritize any newly added sources' Phase 1 discovery before heavy extraction/OCR.
                if self.discoveryTask != nil {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                    continue
                }
                let next = self.enrichmentQueue.removeFirst()
                if self.activeChangeSourceID == next || self.activeDiscoverySourceIDs.contains(next) {
                    self.enrichmentQueue.append(next)
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
                    continue
                }
                self.activeEnrichSourceID = next
                if self.activeChangeSourceID == nil { self.setProgress(IndexProgress(sourceID: next, phase: "Preparing")) }
                do {
                    let performed = try await engine.enrich(sourceID: next) { [weak self] update in
                        await self?.receive(update)
                    }
                    if performed, let batch = self.pendingJournalAcks.removeValue(forKey: next), try await engine.sourceIsOnline(next) {
                        try self.changeJournal?.acknowledge(key: next, through: batch.through)
                    } else if !performed, try await !engine.sourceIsPaused(next) {
                        if !self.enrichmentQueue.contains(next) { self.enrichmentQueue.append(next) }
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if !Task.isCancelled { self.errorMessage = error.localizedDescription }
                }
                self.activeEnrichSourceID = nil
                await self.refresh()
                self.scheduleSearch(immediate: true)
            }
            self.activeEnrichSourceID = nil
            self.enrichmentTask = nil
            if self.discoveryTask == nil && self.activeChangeSourceID == nil {
                self.setProgress(nil)
            }
            await self.refresh()
            self.scheduleSearch(immediate: true)
            if !self.enrichmentQueue.isEmpty && !Task.isCancelled {
                self.startEnrichmentIfNeeded()
            }
        }
    }

    private func receive(_ update: IndexProgress) async {
        if let activeChangeSourceID, activeChangeSourceID != update.sourceID { return }
        setProgress(update)
        if Date().timeIntervalSince(lastProgressRefresh) >= 30 {
            lastProgressRefresh = Date()
            await refresh()
        }
        if Date().timeIntervalSince(lastProgressSearch) >= 3 {
            lastProgressSearch = Date()
            scheduleSearch(immediate: true, background: true)
        }
    }

    func stopIndexing() {
        queuedSources.removeAll()
        enrichmentQueue.removeAll()
        pendingJournalAcks.removeAll()
        verificationSources.removeAll()
        pendingChanges.removeAll()
        discoveryTask?.cancel()
        enrichmentTask?.cancel()
        changeScanTask?.cancel()
    }

    func scanAll() {
        for source in sources where source.availability != .paused { enqueueScan(source.id) }
    }

    func reconcileSource(_ id: String, verifyAll: Bool = false) {
        Task {
            guard let engine else { return }
            do {
                try await engine.setSourcePaused(id: id, paused: false)
                await refresh()
                enqueueScan(id, verifyAll: verifyAll)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func togglePause(_ source: SourceRecord) {
        Task {
            guard let engine else { return }
            do {
                let paused = source.availability != .paused
                try await engine.setSourcePaused(id: source.id, paused: paused)
                if paused {
                    queuedSources.removeAll { $0 == source.id }
                    enrichmentQueue.removeAll { $0 == source.id }
                    pendingChanges.removeAll { $0 == source.id }
                    if activeDiscoverySourceIDs.contains(source.id) { discoveryTask?.cancel() }
                    if activeEnrichSourceID == source.id { enrichmentTask?.cancel() }
                    if activeChangeSourceID == source.id { changeScanTask?.cancel() }
                }
                await refresh()
                if !paused { enqueueScan(source.id) }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func save(_ source: SourceRecord) async {
        guard let engine else { return }
        do {
            if !source.allowsOfflineContent || source.exclusions != sources.first(where: { $0.id == source.id })?.exclusions {
                readerTask?.cancel()
                results.removeAll { $0.sourceID == source.id }
                passages = []
                relatedResults = []
                selectedPassageID = nil
            }
            try await engine.updateSource(source)
            await refresh()
            scheduleSearch(immediate: true)
            enqueueScan(source.id)
        } catch { errorMessage = error.localizedDescription }
    }

    func toggleBackupRole(_ source: SourceRecord) {
        var updated = source
        updated.role = source.role == .backup ? .primary : .backup
        Task {
            guard let engine else { return }
            do {
                try await engine.updateSource(updated)
                await refresh()
                if duplicateReport != nil {
                    scanDuplicates()
                }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func scanDuplicates() {
        duplicateScanTask?.cancel()
        guard let engine else { return }
        let options = duplicateOptions
        isScanningDuplicates = true
        duplicateError = nil
        duplicateProgress = DuplicateScanProgress(phase: "Starting duplicate scan", completed: 0, total: 1)
        duplicateScanTask = Task { [weak self] in
            guard let model = self else { return }
            do {
                let report = try await engine.inspectDuplicates(options: options) { [weak model] progress in
                    await MainActor.run {
                        model?.duplicateProgress = progress
                    }
                }
                guard !Task.isCancelled else { return }
                model.duplicateReport = report
                model.isScanningDuplicates = false
                model.duplicateProgress = nil
            } catch is CancellationError {
                model.isScanningDuplicates = false
                model.duplicateProgress = nil
            } catch {
                model.isScanningDuplicates = false
                model.duplicateProgress = nil
                model.duplicateError = error.localizedDescription
            }
        }
    }

    func stopDuplicateScan() {
        duplicateScanTask?.cancel()
        duplicateScanTask = nil
        isScanningDuplicates = false
        duplicateProgress = nil
    }

    func trashSelectedDuplicates(_ selections: [DuplicateTrashSelection]) async -> DuplicateTrashResult? {
        guard let engine, let report = duplicateReport, !isTrashingDuplicates, !selections.isEmpty else { return nil }
        isTrashingDuplicates = true
        duplicateError = nil
        lastUndoResult = nil
        defer { isTrashingDuplicates = false }

        do {
            let (result, updatedReport) = try await engine.trashDuplicates(selections: selections, in: report)
            duplicateReport = updatedReport
            lastTrashResult = result
            if let batch = result.batch, !batch.items.isEmpty {
                lastTrashBatch = batch
            }
            if result.trashedCount > 0 {
                await refresh()
                scheduleSearch(immediate: true)
            }
            return result
        } catch is CancellationError {
            return nil
        } catch {
            duplicateError = error.localizedDescription
            return nil
        }
    }

    func undoLastDuplicateTrash() async {
        guard let engine, let batch = lastTrashBatch, !isTrashingDuplicates else { return }
        isTrashingDuplicates = true
        duplicateError = nil
        defer { isTrashingDuplicates = false }

        do {
            let undoResult = try await engine.undoDuplicateTrash(batch)
            lastUndoResult = undoResult
            lastTrashResult = nil
            if undoResult.failed.isEmpty {
                lastTrashBatch = nil
            } else {
                let remaining = batch.items.filter { item in
                    undoResult.failed.contains(where: { $0.originalURL == item.originalURL })
                }
                lastTrashBatch = remaining.isEmpty
                    ? nil
                    : DuplicateTrashBatch(
                        id: batch.id,
                        createdAt: batch.createdAt,
                        items: remaining,
                        reclaimedLocalBytes: remaining.reduce(Int64(0)) { $0 + $1.allocatedLocalBytes }
                    )
            }
            if !undoResult.restored.isEmpty {
                var refreshOptions = duplicateReport?.options ?? duplicateOptions
                refreshOptions.includeUnfingerprintedFiles = false
                if let refreshed = try? await engine.inspectDuplicates(options: refreshOptions) {
                    duplicateReport = refreshed
                }
                await refresh()
                scheduleSearch(immediate: true)
            }
        } catch is CancellationError {
            return
        } catch {
            duplicateError = error.localizedDescription
        }
    }

    func dismissDuplicateActionBanner() {
        lastTrashResult = nil
        lastUndoResult = nil
    }

    func revealPath(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            }
        }
    }

    func openPath(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(url)
        }
    }

    func remove(_ source: SourceRecord) {
        let activeDiscovery = activeDiscoverySourceIDs.contains(source.id) ? discoveryTask : nil
        let activeEnrich = activeEnrichSourceID == source.id ? enrichmentTask : nil
        let activeChange = activeChangeSourceID == source.id ? changeScanTask : nil
        activeDiscovery?.cancel()
        activeEnrich?.cancel()
        activeChange?.cancel()
        pendingChanges.removeAll { $0 == source.id }
        queuedSources.removeAll { $0 == source.id }
        enrichmentQueue.removeAll { $0 == source.id }
        pendingJournalAcks.removeValue(forKey: source.id)
        discoveredSourceIDs.remove(source.id)
        Task {
            guard let engine else { return }
            do {
                await activeDiscovery?.value
                await activeEnrich?.value
                await activeChange?.value
                try await watcher?.forget(source.id)
                try await engine.removeSource(id: source.id)
                if sourceID == source.id { sourceID = nil }
                await refresh()
                scheduleSearch(immediate: true)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func adoptQuickSearch(query: String, category: QuickSearchCategory, documents: [SearchResult], applications: [ApplicationRecord], selected: QuickSearchItem?, folderPath: String? = nil) {
        self.folderPath = folderPath
        self.query = query
        mode = .names
        sourceID = nil
        fileType = category == .applications ? "app" : ""
        dateFilter = "any"
        searchCategory = category.fileCategory
        showHealth = false
        showDuplicates = false
        results = documents
        applicationResults = applications
        if case .document(let document) = selected {
            selectedID = document.id
            handoffPath = document.path
        } else {
            selectedID = documents.first?.id
            handoffPath = documents.first?.path
        }
        searchContext = [query, mode.rawValue, sourceID ?? "", fileType, dateFilter, String(describing: searchCategory), folderPath ?? ""]
        loadReader()
        scheduleSearch(immediate: true)
    }

    private func retainHandoffSelection(in values: [SearchResult]) {
        if let handoffPath, let match = values.first(where: { $0.path == handoffPath }) {
            if let selectedResult, selectedResult.path != handoffPath {
                self.handoffPath = nil
                return
            }
            selectedID = match.id
        }
    }

    func scheduleSearch(immediate: Bool = false, background: Bool = false) {
        if background && isSearching { return }
        let context = [query, mode.rawValue, sourceID ?? "", fileType, dateFilter, String(describing: searchCategory), folderPath ?? ""]
        if searchContext != nil, searchContext?.first != query { handoffPath = nil }
        let keepCurrentCards = searchContext == context && !results.isEmpty
        searchContext = context
        searchStatus = nil
        scheduleApplicationSearch()
        searchTask?.cancel()
        searchRevision += 1
        let revision = searchRevision
        searchTask = Task { [weak self] in
            guard let self, self.engine != nil else { return }
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self.isSearching = true
            let after: Date?
            switch self.dateFilter {
            case "week": after = Calendar.current.date(byAdding: .day, value: -7, to: Date())
            case "month": after = Calendar.current.date(byAdding: .month, value: -1, to: Date())
            case "year": after = Calendar.current.date(byAdding: .year, value: -1, to: Date())
            default: after = nil
            }
            do {
                var request = SearchRequest(query: self.query, mode: self.mode, sourceID: self.sourceID, fileExtension: self.fileType.isEmpty ? nil : self.fileType, modifiedAfter: after, category: self.searchCategory)
                request.folderPath = self.folderPath
                let found = self.fileType == "app" ? [] : try await self.searchFiles(request, onUpdate: { [weak self] partial in
                    guard let self, !Task.isCancelled, revision == self.searchRevision else { return }
                    // A refresh must not replace hydrated cards with filename-only batches.
                    guard !keepCurrentCards else { return }
                    self.results = partial
                    self.retainHandoffSelection(in: partial)
                    if !partial.contains(where: { $0.id == self.selectedID }) { self.selectedID = partial.first?.id }
                })
                guard !Task.isCancelled, revision == self.searchRevision else { return }
                let previousSelection = self.selectedID
                let ranked = (try? await self.searchHistory?.rank(found, query: request.query)) ?? found
                guard !Task.isCancelled, revision == self.searchRevision else { return }
                self.results = ranked
                self.retainHandoffSelection(in: ranked)
                self.handoffPath = nil
                if !found.contains(where: { $0.id == self.selectedID }) { self.selectedID = found.first?.id }
                if self.selectedID == previousSelection { self.loadReader() }
                self.isSearching = false
            } catch {
                guard !Task.isCancelled, revision == self.searchRevision else { return }
                self.isSearching = false
                if error is CancellationError { return }
                if error as? SearchInterruption == .timedOut {
                    self.searchStatus = "Content search took too long. Results may be incomplete. Narrow your search or press Return to retry."
                } else { self.errorMessage = error.localizedDescription }
            }
        }
    }

    private func scheduleApplicationSearch() {
        applicationSearchTask?.cancel()
        let query = query
        let scope = scopedSource?.path
        let includeApps = folderPath == nil && (fileType.isEmpty || fileType == "app") && dateFilter == "any" && searchCategory == .all
        applicationSearchTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            if !includeApps || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.applicationResults = []
                return
            }
            let found = await self.findApplications(query, limit: scope == nil ? 8 : 50)
            guard !Task.isCancelled else { return }
            self.applicationResults = Array(found.filter { application in
                guard let scope else { return true }
                return application.path == scope || application.path.hasPrefix(scope == "/" ? "/" : scope + "/")
            }.prefix(8))
        }
    }

    func quickSearchDocuments(_ query: String, category: FileSearchCategory = .all, folderPath: String? = nil, onUpdate: (([SearchResult]) -> Void)? = nil) async throws -> [SearchResult] {
        guard engine != nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        try Task.checkCancellation()
        var request = SearchRequest(query: query, mode: .names, limit: 60, category: category)
        request.folderPath = folderPath
        let found = try await searchFiles(request, onUpdate: onUpdate)
        let ranked = (try? await searchHistory?.rank(found, query: query)) ?? found
        try Task.checkCancellation()
        return Array(ranked.prefix(12))
    }

    private func searchFiles(_ request: SearchRequest, onUpdate: (([SearchResult]) -> Void)? = nil) async throws -> [SearchResult] {
        guard let nameReader, let contentReader else { return [] }
        let uncoveredSources = sources.filter { $0.lastScan == nil && !discoveredSourceIDs.contains($0.id) }
        let pipeline = FileSearchPipeline(
            names: { nameReader.searchNamesFast($0) },
            content: { try await contentReader.search($0) },
            metadata: {
                guard !uncoveredSources.isEmpty else { return [] }
                return await MetadataFileSearch.search($0, sources: uncoveredSources)
            },
            folders: { nameReader.searchFoldersFast($0) }
        )
        return try await pipeline.search(request, onUpdate: onUpdate)
    }

    func findApplications(_ query: String, limit: Int = 6) async -> [ApplicationRecord] {
        let found = await applications.search(query, limit: 50)
        let ranked = (try? await searchHistory?.rank(found, query: query)) ?? found
        return Array(ranked.prefix(limit))
    }

    func recordSuccessfulOpen(query: String, path: String) {
        Task { try? await searchHistory?.record(query: query, path: path) }
    }

    func launchApplication(_ application: ApplicationRecord) {
        let openedQuery = query
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let handler: @Sendable (NSRunningApplication?, Error?) -> Void = { [weak self] _, error in
            Task { @MainActor [weak self] in
                if let error { self?.errorMessage = "Could not open \(application.name). \(error.localizedDescription)" }
                else { self?.recordSuccessfulOpen(query: openedQuery, path: application.path) }
            }
        }
        if application.kind == .systemSetting, let url = URL(string: application.path) {
            NSWorkspace.shared.open(url, configuration: configuration, completionHandler: handler)
        } else {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: application.path, isDirectory: true), configuration: configuration, completionHandler: handler)
        }
    }

    func searchInsideDocument() {
        documentSearchTask?.cancel()
        let query = documentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selected = selectedResult, !query.isEmpty else {
            documentMatches = nil
            documentSearchStatus = nil
            return
        }
        let context = DocumentSearchContext(query: query, previousTopic: documentTopic)
        guard !context.needsClarification else {
            documentSearchStatus = "Which company or topic do you mean? Search its name first, then ask your follow-up."
            return
        }
        documentSearchStatus = "Searching this document…"
        documentSearchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, let reader = self.previewReader else { return }
            do {
                let found = try await reader.searchDocument(fileID: selected.fileID, query: query, topic: context.topic)
                guard !Task.isCancelled, self.selectedResult?.path == selected.path,
                      self.documentQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                self.documentTopic = context.nextTopic
                self.documentMatches = found.passages
                self.selectedPassageID = found.passages.first?.id
                self.documentSearchStatus = found.passages.isEmpty ? "No matching passages found." :
                    (found.partial ? "Partial results; showing source passages and nearby context." :
                        (found.usedRetrievalModel ? "Source passages and nearby context." : "Word matches and nearby context; semantic model unavailable."))
                let step = DocumentSearchStep(query: query, topic: self.documentTopic, passages: found.passages, status: self.documentSearchStatus ?? "")
                if self.documentSearchHistory.last?.query == query { self.documentSearchHistory.removeLast() }
                self.documentSearchHistory.append(step)
                if self.documentSearchHistory.count > 12 { self.documentSearchHistory.removeFirst() }

            } catch {
                guard !Task.isCancelled else { return }
                self.documentSearchStatus = "This document could not be searched. Try again."
            }
        }
    }

    func goBackInDocumentSearch() {
        documentSearchTask?.cancel()
        guard documentSearchHistory.count > 1 else { clearDocumentSearch(); return }
        documentSearchHistory.removeLast()
        guard let previous = documentSearchHistory.last else { return }
        documentQuery = previous.query
        documentTopic = previous.topic
        documentMatches = previous.passages
        documentSearchStatus = previous.status
        selectedPassageID = previous.passages.first?.id
    }

    func clearDocumentSearch() {
        documentSearchTask?.cancel()
        documentQuery = ""
        documentTopic = nil
        documentMatches = nil
        documentSearchStatus = nil
        documentSearchHistory = []
    }

    @discardableResult
    func loadReader() -> Task<Void, Never> {
        readerTask?.cancel()
        let result = selectedResult
        readerTask = Task { [weak self] in
            // Selection observers can run during SwiftUI's view update. Publish reader state
            // after that transaction, and only if this selection is still current.
            await Task.yield()
            guard !Task.isCancelled, let self, self.selectedResult == result else { return }
            let canShowContent = result.map {
                !$0.isFolder && $0.status != .denied && ($0.availability != .offline || $0.offlineContentAllowed)
            } ?? false
            // Search refreshes carry only matching snippets. Keep the full preview and
            // reader position until its replacement arrives for the same document.
            if self.readerFileID != result?.fileID || !canShowContent {
                self.documentSearchTask?.cancel()
                self.documentQuery = ""
                self.documentMatches = nil
                self.documentTopic = nil
                self.documentSearchHistory = []
                self.documentSearchStatus = nil
                self.passages = canShowContent ? (result?.passages ?? []) : []
                self.relatedResults = []
                self.selectedPassageID = self.passages.first?.id
            }
            self.readerFileID = result?.fileID
            guard let result, canShowContent else { return }
            do {
                let loaded: [Passage]
                if let loader = self.previewLoader {
                    loaded = try await loader(result)
                } else if let engine = self.previewReader {
                    loaded = try await engine.preview(fileID: result.fileID, matchingPassageID: result.passages.first?.id)
                } else { return }
                guard !Task.isCancelled, self.selectedResult == result else { return }
                self.passages = loaded
                if !loaded.contains(where: { $0.id == self.selectedPassageID }) {
                    let match = result.passages.first?.id
                    self.selectedPassageID = loaded.first(where: { $0.id == match })?.id ?? loaded.first?.id
                }
                guard let engine = self.previewReader else { return }
                let related: [SearchResult]
                do { related = try await engine.related(fileID: result.fileID) }
                catch SearchInterruption.timedOut { return } // Optional suggestions must not block the preview.
                guard !Task.isCancelled, self.selectedResult == result else { return }
                self.relatedResults = related
            } catch {
                guard !Task.isCancelled, self.selectedResult == result else { return }
                self.errorMessage = error.localizedDescription
            }
        }
        return readerTask!
    }

    func open(_ result: SearchResult, passage: Passage? = nil) {
        guard result.availability != .offline, FileManager.default.fileExists(atPath: result.path) else { return }
        let openedQuery = query
        let effectivePassage = passage ?? (result.id == selectedID ? selectedPassage : nil) ?? result.passages.first
        let coordinate = FileCoordinate(passage: effectivePassage)
        CoordinateOpener.open(
            path: result.path,
            fileExtension: result.fileExtension,
            isFolder: result.isFolder,
            coordinate: coordinate
        ) { [weak self] error in
            if let error { self?.errorMessage = error.localizedDescription }
            else { self?.recordSuccessfulOpen(query: openedQuery, path: result.path) }
        }
    }

    func reveal(_ result: SearchResult) {
        guard result.availability != .offline, FileManager.default.fileExists(atPath: result.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.path)])
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func showRelated(_ result: SearchResult) {
        if !results.contains(where: { $0.id == result.id }) { results.append(result) }
        selectedID = result.id
    }
}
