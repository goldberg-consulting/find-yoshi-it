import Foundation
import FindAnythingCore

/// macOS name lookup supplements the content index only within explicitly registered local sources.
@MainActor
final class MetadataFileSearch {
    private var query: NSMetadataQuery?
    private var observer: NSObjectProtocol?
    private var timeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<[SearchResult], Never>?
    private var validation: MetadataValidation?
    private var sources: [SourceRecord] = []
    private var request = SearchRequest(query: "")

    static func search(_ request: SearchRequest, sources: [SourceRecord]) async -> [SearchResult] {
        let worker = MetadataFileSearch()
        return await withTaskCancellationHandler(operation: {
            await worker.run(request, sources: sources)
        }, onCancel: {
            Task { @MainActor in worker.cancel() }
        })
    }

    /// Spotlight fallback is only needed for local sources whose initial discovery has not finished yet.
    nonisolated static func eligibleSources(for request: SearchRequest, sources: [SourceRecord]) -> [SourceRecord] {
        guard !request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.mode != .semantic else { return [] }
        return sources.filter {
            $0.kind != .network
                && $0.availability != .offline
                && $0.availability != .paused
                && $0.lastScan == nil
                && (request.sourceID == nil || request.sourceID == $0.id)
        }
    }

    private func run(_ request: SearchRequest, sources: [SourceRecord]) async -> [SearchResult] {
        guard !Task.isCancelled else { return [] }
        self.request = request
        self.sources = Self.eligibleSources(for: request, sources: sources)
        guard !self.sources.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let query = NSMetadataQuery()
            // Virtual scope avoids synchronous realpath/open on FileProvider folders.
            // Results are still restricted to registered sources below.
            query.searchScopes = [NSMetadataQueryLocalComputerScope]
            let words = request.query.split(whereSeparator: \.isWhitespace).prefix(12).map(String.init)
            let predicates = words.map { NSPredicate(format: "%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, $0) }
            query.predicate = predicates.count == 1 ? predicates[0] : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            self.query = query
            observer = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.finish() }
            }
            guard query.start() else { finish(); return }
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                self?.finish()
            }
        }
    }

    private func stopQuery() {
        timeout?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        query?.stop()
        query = nil
    }

    private func cancel() {
        stopQuery()
        continuation?.resume(returning: [])
        continuation = nil
        validation?.resolve([])
        validation = nil
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        query?.disableUpdates()
        var candidates: [(String, String?)] = []
        if let query {
            for index in 0..<min(query.resultCount, 60) {
                guard let item = query.result(at: index) as? NSMetadataItem,
                      let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
                candidates.append((path, item.value(forAttribute: "kMDItemTitle") as? String))
            }
        }
        stopQuery()
        let validation = MetadataValidation(continuation)
        self.validation = validation
        validation.start(candidates, request: request, sources: sources)
    }

    nonisolated static func result(path: String, request: SearchRequest, sources: [SourceRecord], title: String? = nil) -> SearchResult? {
        if let prefix = request.folderPrefix, !path.hasPrefix(prefix) { return nil }
        let url = URL(fileURLWithPath: path)
        guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
              let source = sources.sorted(by: { $0.path.count > $1.path.count }).first(where: { path.hasPrefix($0.path == "/" ? "/" : $0.path + "/") && $0.availability != .offline && $0.availability != .paused && (request.sourceID == nil || request.sourceID == $0.id) }),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .contentModificationDateKey]),
              values.isRegularFile == true || (request.includesFolders && values.isDirectory == true && values.isPackage != true),
              FileManager.default.isReadableFile(atPath: path) else { return nil }
        let ext = url.pathExtension.lowercased()
        let isDocument = SearchPresentation.isDocument(extension: ext)
        if request.category == .documents && !isDocument || request.category == .other && isDocument { return nil }
        if let filter = request.fileExtension, !filter.isEmpty, filter != ext { return nil }
        let modified = values.contentModificationDate ?? .distantPast
        if let after = request.modifiedAfter, modified < after { return nil }
        let relative = String(path.dropFirst(source.path == "/" ? 1 : source.path.count + 1))
        if SearchPresentation.isExcluded(relative, patterns: source.exclusions) { return nil }
        let query = request.query.lowercased()
        let exact = query.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) == url.lastPathComponent.lowercased()
        let tokens = query.split { $0.isWhitespace || $0 == "/" || $0 == "\"" }
        for component in SearchPresentation.dependencyDirectories where relative.lowercased().split(separator: "/").contains(Substring(component)) {
            if !exact && !tokens.contains(Substring(component)) { return nil }
        }
        if ext == "node", !exact && !query.contains(".node") { return nil }
        if relative.split(separator: "/").contains(where: { $0.hasSuffix(".app") || $0.hasSuffix(".framework") }) { return nil }
        var hash: UInt64 = 14695981039346656037
        for byte in path.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        var result = SearchResult(fileID: Int64(bitPattern: hash | (1 << 63)), sourceID: source.id, sourceName: source.name, filename: url.lastPathComponent, path: path, fileExtension: ext, modifiedAt: modified, status: .queued, detail: "Found by macOS; content indexing may still be in progress.", score: 1, matchKind: "Filename match")
        let terms = request.query.split(whereSeparator: \.isWhitespace).map(String.init)
        let filenameMatch = terms.allSatisfy { url.lastPathComponent.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        if values.isDirectory == true {
            guard filenameMatch else { return nil }
            return .folder(path: path, sourceID: source.id, sourceName: source.name, availability: source.availability, named: true)
        }
        let titleMatch = title.map { text in terms.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil } } ?? false
        result.nameMatched = filenameMatch || titleMatch
        result.score = exact ? 2 : filenameMatch ? 0.2 : titleMatch ? 0.15 : 0.02
        result.matchKind = filenameMatch ? "Filename match" : titleMatch ? "Title match" : "Text match"
        return result
    }
}

/// At most two filesystem validations can block; expired queued work is cancelled.
@MainActor
final class MetadataValidation {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        return queue
    }()
    private var continuation: CheckedContinuation<[SearchResult], Never>?
    private var operation: BlockOperation?
    private var timeout: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<[SearchResult], Never>) { self.continuation = continuation }

    func start(_ candidates: [(String, String?)], request: SearchRequest, sources: [SourceRecord],
               validate: @escaping @Sendable (String, SearchRequest, [SourceRecord], String?) -> SearchResult? = { path, request, sources, title in
                   MetadataFileSearch.result(path: path, request: request, sources: sources, title: title)
               }) {
        let operation = BlockOperation()
        self.operation = operation
        operation.addExecutionBlock { [weak operation] in
            var results: [SearchResult] = []
            for (path, title) in candidates {
                guard operation?.isCancelled == false else { break }
                if let result = validate(path, request, sources, title) { results.append(result) }
            }
            let completed = results
            Task { @MainActor in self.resolve(completed) }
        }
        Self.queue.addOperation(operation)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            self?.resolve([])
        }
    }

    func resolve(_ results: [SearchResult]) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        operation?.cancel()
        self.operation = nil
        continuation.resume(returning: results)
    }
}
