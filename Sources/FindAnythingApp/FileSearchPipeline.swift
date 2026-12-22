import Foundation
import FindAnythingCore

/// Independent channels publish as they finish; slow content work never holds up names.
@MainActor
struct FileSearchPipeline {
    typealias Lookup = @Sendable (SearchRequest) async throws -> [SearchResult]
    let names: Lookup
    let content: Lookup
    let metadata: Lookup
    var folders: Lookup = { _ in [] }

    private func rank(_ matches: [String: SearchResult], request: SearchRequest) -> [SearchResult] {
        var candidates = matches
        if request.includesFolders {
            let files = matches.values.filter { !$0.isFolder && !SearchPresentation.isDependencyPath($0.path) }
            let parents = Dictionary(grouping: files) { ($0.path as NSString).deletingLastPathComponent }
            for (path, children) in parents where children.count >= 3 && path != request.folderPath && path != "/" {
                guard let first = children.first, matches[path]?.isFolder != false else { continue }
                candidates[path] = .folder(path: path, sourceID: first.sourceID, sourceName: first.sourceName,
                                           availability: first.availability, named: matches[path] != nil, count: children.count)
            }
        }
        return Array(candidates.values.sorted {
            let a = $0.searchTier(request.query), b = $1.searchTier(request.query)
            if a != b { return a < b }
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.path < $1.path
        }.prefix(request.limit))
    }

    func search(_ request: SearchRequest, onUpdate: (([SearchResult]) -> Void)? = nil) async throws -> [SearchResult] {
        return try await withThrowingTaskGroup(of: ([SearchResult], Bool).self) { group in
            if request.mode != .semantic {
                var fast = request
                fast.namesOnly = true
                let fastRequest = fast
                if request.includesFolders {
                    group.addTask { ((try? await folders(request)) ?? [], false) }
                }
                group.addTask { ((try? await names(fastRequest)) ?? [], false) }
                group.addTask { ((try? await metadata(request)) ?? [], false) }
            }
            group.addTask {
                do { return (try await content(request), false) }
                catch SearchInterruption.timedOut { return ([], true) }
            }
            var timedOut = false
            var combined: [String: SearchResult] = [:]
            var ranked: [SearchResult] = []
            for try await (batch, timeout) in group {
                timedOut = timedOut || timeout
                try Task.checkCancellation()
                for item in batch {
                    if let existing = combined[item.path] {
                        var best = existing
                        if item.fileID > 0 && (existing.fileID < 0 || item.passages.count > existing.passages.count) { best = item }
                        best.nameMatched = existing.nameMatched || item.nameMatched
                        best.score = max(existing.score, item.score)
                        combined[item.path] = best
                    } else { combined[item.path] = item }
                }
                ranked = rank(combined, request: request)
                onUpdate?(ranked)
            }
            // Drain independent channels before reporting incomplete content results.
            // Their published results remain useful even when content exceeds its budget.
            if timedOut { throw SearchInterruption.timedOut }
            return ranked
        }
    }
}
