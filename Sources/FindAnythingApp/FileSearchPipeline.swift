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
            for (path, children) in parents where path != request.folderPath && path != "/" && !path.isEmpty {
                let existing = matches[path]
                guard let first = children.first, existing?.isFolder != false else { continue }
                let folderName = (path as NSString).lastPathComponent
                let leafMatchesQuery = SearchQueryPlan.folderNameMatchesQuery(folderName, query: request.query)
                let shouldSurface = children.count >= 3 || existing != nil || leafMatchesQuery
                guard shouldSurface else { continue }
                let named = existing?.nameMatched == true
                    || (leafMatchesQuery && SearchQueryPlan.folderAndChildrenCoverQuery(
                        folderName: folderName,
                        childNames: children.map(\.filename),
                        query: request.query
                    ))
                candidates[path] = .folder(
                    path: path,
                    sourceID: first.sourceID,
                    sourceName: first.sourceName,
                    availability: first.availability,
                    named: named,
                    count: children.count
                )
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
        let hasQueryText = !request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return try await withThrowingTaskGroup(of: ([SearchResult], Bool).self) { group in
            let runsNamesChannel = request.mode != .semantic
            if runsNamesChannel {
                var fast = request
                fast.namesOnly = true
                let fastRequest = fast
                if request.includesFolders {
                    group.addTask { ((try? await folders(request)) ?? [], false) }
                }
                group.addTask { ((try? await names(fastRequest)) ?? [], false) }
                group.addTask { ((try? await metadata(request)) ?? [], false) }
            }
            var contentReq = request
            if runsNamesChannel && !request.namesOnly && hasQueryText {
                contentReq.contentOnly = true
            }
            let finalContentRequest = contentReq
            group.addTask {
                do { return (try await content(finalContentRequest), false) }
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
                        if item.fileID > 0 && (existing.fileID < 0 || item.passages.count > existing.passages.count) {
                            best = item
                        }
                        best.nameMatched = existing.nameMatched || item.nameMatched
                        if existing.fileID > 0 && item.fileID > 0 && !existing.isFolder && !item.isFolder && existing.matchKind != item.matchKind {
                            best.score = existing.score + item.score
                            best.matchKind = "Hybrid match"
                        } else {
                            best.score = max(existing.score, item.score)
                        }
                        combined[item.path] = best
                    } else {
                        combined[item.path] = item
                    }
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
