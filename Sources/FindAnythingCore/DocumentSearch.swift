import Foundation

public struct DocumentSearchResults: Sendable {
    public let passages: [Passage]
    public let usedRetrievalModel: Bool
    public let partial: Bool
}

extension SearchEngine {
    /// Search a fixed document, returning verbatim passages and neighboring context.
    public func searchDocument(fileID: Int64, query: String, topic: String? = nil) throws -> DocumentSearchResults {
        try Task.checkCancellation()
        let passages = try preview(fileID: fileID)
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DocumentSearchResults(passages: passages, usedRetrievalModel: false, partial: passages.count == 300)
        }
        let resolved = topic.map { $0 + ". " + query } ?? query
        let queryVector = retrievalEmbedding?.encode(resolved, query: true)
        let terms = resolved.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 2 }
        let deadline = Date().addingTimeInterval(3)
        var ranked: [(Int, Double)] = []
        var partial = passages.count == 300
        // Lexical candidates get encoded first so a bounded run still sees explicit names.
        let order = passages.indices.sorted { a, b in
            let left = terms.filter { passages[a].text.lowercased().contains($0) }.count
            let right = terms.filter { passages[b].text.lowercased().contains($0) }.count
            return left == right ? a < b : left > right
        }
        for index in order {
            try Task.checkCancellation()
            let passage = passages[index]
            let lexical = Double(terms.filter { passage.text.lowercased().contains($0) }.count) * 0.015
            var score = lexical
            if let queryVector {
                if Date() >= deadline { partial = true; break }
                if let vector = retrievalEmbedding?.encode(passage.text) { score += SemanticEncoder.cosine(queryVector, vector) }
            }
            if queryVector != nil || lexical > 0 { ranked.append((index, score)) }
        }
        ranked.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
        var seen = Set<Int>()
        var result: [Passage] = []
        for (index, _) in ranked.prefix(5) {
            for neighbor in [index, index - 1, index + 1] where passages.indices.contains(neighbor) && seen.insert(neighbor).inserted {
                result.append(passages[neighbor])
            }
        }
        return DocumentSearchResults(passages: result, usedRetrievalModel: queryVector != nil, partial: partial)
    }

    func rerank(_ results: [SearchResult], query: String) throws -> [SearchResult] {
        guard let model = retrievalEmbedding, let vector = model.encode(query, query: true) else { return results }
        let deadline = Date().addingTimeInterval(1)
        var reranked: [(SearchResult, Double)] = []
        for item in results.prefix(40) {
            try Task.checkCancellation()
            guard Date() < deadline else { break }
            guard let passage = item.passages.first else { continue }
            let text = item.filename + "\n" + passage.location + "\n" + passage.text
            guard let embedding = model.encode(text) else { continue }
            let similarity = SemanticEncoder.cosine(vector, embedding)
            var scored = item
            scored.score = 1 + similarity
            reranked.append((scored, similarity))
        }
        let rankedIDs = Set(reranked.map { $0.0.id })
        reranked.sort {
            if $0.0.nameMatched != $1.0.nameMatched { return $0.0.nameMatched }
            return $0.1 == $1.1 ? $0.0.score > $1.0.score : $0.1 > $1.1
        }
        // Preserve filename-first ordering even when only part of the set was reranked.
        let ordered = reranked.map(\.0) + results.filter { !rankedIDs.contains($0.id) }
        return ordered.filter(\.nameMatched) + ordered.filter { !$0.nameMatched }
    }
}
