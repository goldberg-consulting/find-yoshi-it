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

        let storedSimilarities: [Int64: Double]
        if let queryVector {
            storedSimilarities = try database.storedVectorSimilarities(
                passageIDs: passages.map(\.id),
                modelID: encoder.modelID,
                query: queryVector
            )
        } else {
            storedSimilarities = [:]
        }

        var unindexed: [(index: Int, lexical: Double, text: String)] = []
        for index in order {
            try Task.checkCancellation()
            let passage = passages[index]
            let lexical = Double(terms.filter { passage.text.lowercased().contains($0) }.count) * 0.015
            if queryVector != nil {
                if let stored = storedSimilarities[passage.id] {
                    ranked.append((index, lexical + stored))
                } else {
                    unindexed.append((index, lexical, passage.text))
                }
            } else if lexical > 0 {
                ranked.append((index, lexical))
            }
        }

        if let queryVector, let model = retrievalEmbedding, !unindexed.isEmpty {
            let chunkSize = 16
            var offset = 0
            while offset < unindexed.count {
                try Task.checkCancellation()
                if Date() >= deadline {
                    partial = true
                    break
                }
                let end = min(offset + chunkSize, unindexed.count)
                let slice = unindexed[offset..<end]
                offset = end
                let vectors = model.encodeBatch(slice.map(\.text))
                for (entry, vector) in zip(slice, vectors) {
                    var score = entry.lexical
                    if let vector {
                        score += SemanticEncoder.cosine(queryVector, vector)
                    }
                    ranked.append((entry.index, score))
                }
            }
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
        return try rerank(results, queryVector: vector) { texts in
            model.encodeBatch(texts)
        }
    }

    /// Reranks up to 40 verified candidates by reusing stored passage vectors in SQLite first
    /// and batch-encoding only unindexed snippets within the 1-second latency budget.
    func rerank(
        _ results: [SearchResult],
        queryVector: [Float],
        encodeUncachedBatch: ([String]) -> [[Float]?]
    ) throws -> [SearchResult] {
        let deadline = Date().addingTimeInterval(1)
        let topCandidates = Array(results.prefix(40))
        let passageIDs = topCandidates.compactMap { $0.passages.first?.id }
        let storedByPassageID = try database.storedVectorSimilarities(
            passageIDs: passageIDs,
            modelID: encoder.modelID,
            query: queryVector
        )

        var similarities: [Int64: Double] = [:]
        similarities.reserveCapacity(topCandidates.count)
        var uncached: [(fileID: Int64, text: String)] = []

        for item in topCandidates {
            try Task.checkCancellation()
            guard let passage = item.passages.first else { continue }
            if let stored = storedByPassageID[passage.id] {
                similarities[item.fileID] = stored
            } else {
                let text = item.filename + "\n" + passage.location + "\n" + passage.text
                uncached.append((item.fileID, text))
            }
        }

        if !uncached.isEmpty {
            let chunkSize = 16
            var offset = 0
            while offset < uncached.count {
                try Task.checkCancellation()
                guard Date() < deadline else { break }
                let end = min(offset + chunkSize, uncached.count)
                let slice = uncached[offset..<end]
                offset = end
                let embeddings = encodeUncachedBatch(slice.map(\.text))
                for (entry, embedding) in zip(slice, embeddings) {
                    guard let embedding else { continue }
                    similarities[entry.fileID] = SemanticEncoder.cosine(queryVector, embedding)
                }
            }
        }
        return Self.fuseRerankScores(candidates: results, semanticSimilarities: similarities)
    }

    /// Combines BGE semantic similarity with normalized lexical rank via Reciprocal Rank Fusion
    /// so strong lexical matches are preserved rather than overwritten.
    static func fuseRerankScores(
        candidates: [SearchResult],
        semanticSimilarities: [Int64: Double],
        k: Double = 60
    ) -> [SearchResult] {
        guard !semanticSimilarities.isEmpty else { return candidates }
        let semanticOrder = semanticSimilarities
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        let semanticRank = Dictionary(uniqueKeysWithValues: semanticOrder.enumerated().map { ($0.element.key, $0.offset) })
        let maxLexicalScore = candidates.map(\.score).max() ?? 1
        let normalizer = maxLexicalScore > 0 ? maxLexicalScore : 1

        var fused: [(SearchResult, Double, Int)] = []
        fused.reserveCapacity(candidates.count)
        for (lexicalRank, item) in candidates.enumerated() {
            let lexicalRRF = 1.0 / (k + Double(lexicalRank))
            let normalizedLexical = max(0, item.score) / normalizer
            let combined: Double
            if let semRank = semanticRank[item.fileID], let similarity = semanticSimilarities[item.fileID] {
                let semanticRRF = 1.0 / (k + Double(semRank))
                combined = lexicalRRF + semanticRRF + 0.002 * normalizedLexical + 0.002 * max(0, similarity)
            } else {
                combined = lexicalRRF + 0.002 * normalizedLexical
            }
            var updated = item
            updated.score = combined
            fused.append((updated, combined, lexicalRank))
        }
        fused.sort { lhs, rhs in
            if lhs.0.nameMatched != rhs.0.nameMatched { return lhs.0.nameMatched }
            if abs(lhs.1 - rhs.1) > 1e-12 { return lhs.1 > rhs.1 }
            return lhs.2 < rhs.2
        }
        return fused.map(\.0)
    }
}
