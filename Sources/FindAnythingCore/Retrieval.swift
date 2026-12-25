import Foundation
import Darwin

extension SearchEngine {
    private var resultColumns: String {
        "f.*,s.name AS source_name,s.path AS source_path,s.kind AS source_kind,s.availability,s.offline_content"
    }
    private var joins: String { "files f JOIN sources s ON s.id=f.source_id" }

    static let visibleVerificationLimit = 20
    static let maxLiveVerificationChecks = 40

    /// Gate CoreML BGE reranking strictly to semantic-capable modes; keep `.names` and `.exact` fast.
    static func shouldRerank(_ request: SearchRequest, query: String, hasEmbedding: Bool) -> Bool {
        !request.namesOnly
            && (request.mode == .hybrid || request.mode == .semantic)
            && query.split(separator: " ").count >= 2
            && hasEmbedding
    }

    /// Non-blocking FTS5-backed filename/path search using pooled read-only WAL connections.
    /// Runs outside SearchEngine's writer actor and respects Task cancellation + query budget.
    public nonisolated func searchNamesFast(_ request: SearchRequest) -> [SearchResult] {
        guard !Task.isCancelled else { return [] }
        var fastRequest = request
        fastRequest.namesOnly = true
        let limit = max(1, min(100, fastRequest.limit))
        guard let hot = try? hotIndex.searchFiles(fastRequest) else { return [] }
        return verifyFastCandidates(hot.candidates, limit: limit)
    }

    private nonisolated func verifyFastCandidates(_ candidates: [HotCandidate], limit: Int) -> [SearchResult] {
        guard !candidates.isEmpty, limit > 0 else { return [] }
        let visibleCap = min(limit, Self.visibleVerificationLimit)
        var verified: [SearchResult] = []
        verified.reserveCapacity(min(limit, candidates.count))
        var liveChecks = 0

        for candidate in candidates {
            if Task.isCancelled { return [] }
            var result = candidate.result
            if result.availability != .offline && candidate.sourceKind != .network
                && !HotMetadataIndex.isSlowOrRemotePath(result.path)
                && verified.count < visibleCap && liveChecks < Self.maxLiveVerificationChecks {
                if !hotIndex.isPathCachedValid(result.path) {
                    liveChecks += 1
                    let url = URL(fileURLWithPath: result.path)
                    if url.resolvingSymlinksInPath().path != url.standardizedFileURL.path {
                        hotIndex.markFileRevoked(result.fileID)
                        onAccessRevoked?(result.fileID)
                        continue
                    }
                    if access(result.path, R_OK) != 0 {
                        if errno == EACCES || errno == EPERM {
                            hotIndex.markFileRevoked(result.fileID)
                            onAccessRevoked?(result.fileID)
                            continue
                        }
                        result.isStale = true
                        result.availability = .offline
                    } else {
                        hotIndex.recordPathValid(result.path)
                    }
                }
            }
            if result.availability == .offline && !result.offlineContentAllowed {
                if !result.passages.isEmpty && result.matchKind != "Filename match" {
                    continue
                }
                result.passages = []
            }
            verified.append(result)
            if verified.count >= limit { break }
        }
        return verified
    }

    public func search(_ request: SearchRequest) throws -> [SearchResult] {
        try Task.checkCancellation()
        return try database.withQueryBudget(seconds: request.namesOnly ? 2 : 15) { try retrieve(request) }
    }

    private func retrieve(_ request: SearchRequest) throws -> [SearchResult] {
        let query = String(request.query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512))
        let limit = max(1, min(100, request.limit))
        try syncHotIndexIfNeeded()

        if query.isEmpty {
            let hot = try hotIndex.searchFiles(request, using: database)
            return try verifyAndHydrate(hot.candidates, includePreview: !request.namesOnly, limit: limit)
        }

        // Fast path: names-only queries run via indexed file_fts / file_name_grams without passage scans.
        if request.namesOnly && request.mode != .semantic {
            let hot = try hotIndex.searchFiles(request, using: database)
            return try verifyAndHydrate(hot.candidates, includePreview: false, limit: limit)
        }

        var matches: [Int64: SearchResult] = [:]
        var sourceKinds: [Int64: SourceKind] = [:]
        var channelScores: [Int64: [String: Double]] = [:]
        var contentMatchedIDs = Set<Int64>()

        func merge(_ value: SearchResult, sourceKind: SourceKind, score: Double, kind: String, promotesName: Bool = false) {
            var value = value
            value.nameMatched = promotesName
            sourceKinds[value.fileID] = sourceKind
            let previousContribution = channelScores[value.fileID]?[kind] ?? 0
            let contribution = max(previousContribution, score)
            channelScores[value.fileID, default: [:]][kind] = contribution
            value.score = contribution
            value.matchKind = kind
            if var old = matches[value.fileID] {
                // Repeated passages in a long file do not drown out a strong match in a short file.
                old.nameMatched = old.nameMatched || promotesName
                old.score += contribution - previousContribution
                let preferMatchedPassage = kind == "Text match" || (kind == "Meaning match" && channelScores[value.fileID]?["Text match"] == nil)
                if preferMatchedPassage && score > previousContribution {
                    old.passages = Array((value.passages + old.passages.filter { oldPassage in !value.passages.contains(where: { $0.id == oldPassage.id }) }).prefix(3))
                } else {
                    for passage in value.passages where !old.passages.contains(where: { $0.id == passage.id }) && old.passages.count < 3 {
                        old.passages.append(passage)
                    }
                }
                if old.matchKind != kind { old.matchKind = "Hybrid match" }
                matches[value.fileID] = old
            } else {
                matches[value.fileID] = value
            }
        }

        let contentRequest = request
        let canExpand = request.mode != .exact && !query.contains("\"") && !query.contains("/") && !query.contains(".")
        let plan = SearchQueryPlan(query)
        let isMultiWord = canExpand && plan.groups.count > 1

        if request.mode != .semantic {
            // Skip duplicate filename FTS pass when FileSearchPipeline already runs the dedicated names channel.
            if !request.contentOnly {
                let hot = try hotIndex.searchFiles(request, using: database)
                for item in hot.candidates {
                    merge(
                        item.result,
                        sourceKind: item.sourceKind,
                        score: item.result.score,
                        kind: item.result.matchKind,
                        promotesName: item.result.nameMatched
                    )
                }
            }

            let expression = canExpand ? plan.expression() : lexicalExpression(query, phrase: request.mode == .exact)
            if !expression.isEmpty && !request.namesOnly {
                let (contentFilters, contentArgs) = filter(contentRequest)
                // Cover all meaningful concepts first, then add a broader partial-match pool only if needed.
                let expressions = isMultiWord ? [plan.expression(allTerms: true), expression] : [expression]
                let perCategoryLimit = Int64(max(limit * 3, 180))
                let sufficientAllTermHits = max(limit, 40)
                for (channel, candidateExpression) in expressions.enumerated() {
                    if channel > 0 && contentMatchedIDs.count >= sufficientAllTermHits {
                        break
                    }
                    try Task.checkCancellation()
                    let passages: [SQLRow]
                    if request.category == .all {
                        // Single-pass query partitioned by is_document so neither documents nor other files can starve each other.
                        passages = try database.rows("""
                            WITH matched AS MATERIALIZED (
                                SELECT p.id,p.content_id,bm25(passage_fts) AS relevance
                                FROM passage_fts JOIN passages p ON p.id=passage_fts.rowid
                                WHERE passage_fts MATCH ? AND EXISTS(SELECT 1 FROM \(joins) WHERE f.content_id=p.content_id AND \(contentFilters) AND (s.availability<>'offline' OR s.offline_content=1))
                            ), representatives AS (
                                SELECT *,ROW_NUMBER() OVER(PARTITION BY content_id ORDER BY relevance,id) AS passage_rank FROM matched
                            ), joined AS (
                                SELECT \(resultColumns),p.id AS p_id,p.text AS p_text,p.location AS p_location,p.page AS p_page,p.line AS p_line,p.sheet AS p_sheet,p.cell AS p_cell,
                                       ranked.relevance AS relevance,
                                       ROW_NUMBER() OVER(PARTITION BY f.is_document ORDER BY ranked.relevance,f.id) AS category_rank
                                FROM representatives ranked JOIN passages p ON p.id=ranked.id JOIN files f ON f.content_id=p.content_id JOIN sources s ON s.id=f.source_id
                                WHERE ranked.passage_rank=1 AND \(contentFilters) AND (s.availability<>'offline' OR s.offline_content=1)
                            )
                            SELECT * FROM joined WHERE category_rank<=? ORDER BY relevance,id
                            """, [.text(candidateExpression)] + contentArgs + contentArgs + [.integer(perCategoryLimit)])
                    } else {
                        passages = try database.rows("""
                            WITH matched AS MATERIALIZED (
                                SELECT p.id,p.content_id,bm25(passage_fts) AS relevance
                                FROM passage_fts JOIN passages p ON p.id=passage_fts.rowid
                                WHERE passage_fts MATCH ? AND EXISTS(SELECT 1 FROM \(joins) WHERE f.content_id=p.content_id AND \(contentFilters) AND (s.availability<>'offline' OR s.offline_content=1))
                            ), representatives AS (
                                SELECT *,ROW_NUMBER() OVER(PARTITION BY content_id ORDER BY relevance,id) AS passage_rank FROM matched
                            )
                            SELECT \(resultColumns),p.id AS p_id,p.text AS p_text,p.location AS p_location,p.page AS p_page,p.line AS p_line,p.sheet AS p_sheet,p.cell AS p_cell
                            FROM representatives ranked JOIN passages p ON p.id=ranked.id JOIN files f ON f.content_id=p.content_id JOIN sources s ON s.id=f.source_id
                            WHERE ranked.passage_rank=1 AND \(contentFilters) AND (s.availability<>'offline' OR s.offline_content=1)
                            ORDER BY ranked.relevance,f.id LIMIT 360
                            """, [.text(candidateExpression)] + contentArgs + contentArgs)
                    }
                    for (rank, row) in passages.enumerated() {
                        if let candidate = buildCandidate(row) {
                            contentMatchedIDs.insert(candidate.result.fileID)
                            // Widen AND vs OR gap so all-term matches clearly beat single-term partial matches.
                            let score = channel == 0
                                ? 0.06 + 3.0 / Double(60 + rank)
                                : 1.5 / Double(60 + rank)
                            merge(candidate.result, sourceKind: candidate.sourceKind, score: score, kind: "Text match", promotesName: false)
                        }
                    }
                }
            }
        }

        // Promote multi-word candidates whose filename + matched passage together cover all query concepts.
        if isMultiWord {
            let foldedGroups = plan.foldedGroups
            for fileID in contentMatchedIDs {
                if var item = matches[fileID], !item.nameMatched,
                   SearchQueryPlan.countGroupHits(rawText: item.filename, foldedGroups: foldedGroups) > 0 {
                    let combinedText = item.filename + " " + item.passages.map(\.text).joined(separator: " ")
                    if coversAllTermGroups(combinedText, groups: foldedGroups) {
                        item.nameMatched = true
                        item.score += 0.08
                        matches[fileID] = item
                    }
                }
            }
        }
        if !request.namesOnly && (request.mode == .hybrid || request.mode == .semantic), let vector = encoder.encodeQuery(query) {
            for (rank, entry) in try semanticCandidates(vector, request: contentRequest).enumerated() {
                var value = entry.0.result
                value.score = entry.1
                merge(value, sourceKind: entry.0.sourceKind, score: 1.3 / Double(60 + rank), kind: "Meaning match", promotesName: false)
            }
        }

        let rankedCandidates: [HotCandidate] = matches.values.sorted { lhs, rhs in
            let lt = lhs.searchTier(query)
            let rt = rhs.searchTier(query)
            if lt != rt { return lt < rt }
            if abs(lhs.score - rhs.score) > 0.0000001 { return lhs.score > rhs.score }
            return lhs.fileID < rhs.fileID
        }.map { result in
            HotCandidate(result: result, sourceKind: sourceKinds[result.fileID] ?? hotIndex.sourceKind(for: result.sourceID) ?? .local)
        }

        let shouldRerank = Self.shouldRerank(request, query: query, hasEmbedding: retrievalEmbedding != nil)
        let targetCount = shouldRerank ? max(limit * 2, 40) : limit
        let verified = try verifyAndHydrate(rankedCandidates, includePreview: !request.namesOnly, limit: targetCount)
        if shouldRerank {
            return Array(try rerank(verified, query: query).prefix(limit))
        }
        return Array(verified.prefix(limit))
    }

    public func preview(fileID: Int64, matchingPassageID: Int64? = nil) throws -> [Passage] {
        guard let row = try database.rows("SELECT \(resultColumns) FROM \(joins) WHERE f.id=? AND f.status<>'denied'", [.integer(fileID)]).first,
              let candidate = buildCandidate(row),
              let result = try verifyCandidate(candidate.result, sourceKind: candidate.sourceKind, bypassCache: true),
              result.availability != .offline || result.offlineContentAllowed else { return [] }
        var firstOrdinal: Int64 = 0
        if let matchingPassageID, let match = try database.rows("SELECT p.ordinal FROM passages p JOIN files f ON f.content_id=p.content_id WHERE f.id=? AND p.id=?", [.integer(fileID), .integer(matchingPassageID)]).first {
            firstOrdinal = max(0, match.int("ordinal") - 30)
        }
        return try database.rows("SELECT p.* FROM passages p JOIN files f ON f.content_id=p.content_id WHERE f.id=? AND p.ordinal>=? ORDER BY p.ordinal LIMIT 300", [.integer(fileID), .integer(firstOrdinal)]).map(passage)
    }

    public func related(fileID: Int64) throws -> [SearchResult] {
        try database.withQueryBudget(seconds: 5) { try retrieveRelated(fileID: fileID) }
    }

    private func hasVectorsForCurrentModel() throws -> Bool {
        guard database.hasStatsCounters else { return true }
        let count = try database.rows("SELECT count FROM vector_model_stats WHERE model=?", [.text(encoder.modelID)]).first?.int("count") ?? 0
        return count > 0
    }

    private func retrieveRelated(fileID: Int64) throws -> [SearchResult] {
        guard encoder.isAvailable,
              try hasVectorsForCurrentModel(),
              let row = try database.rows("SELECT \(resultColumns) FROM \(joins) WHERE f.id=? AND f.status<>'denied'", [.integer(fileID)]).first,
              let candidate = buildCandidate(row),
              let value = try verifyCandidate(candidate.result, sourceKind: candidate.sourceKind, bypassCache: true),
              value.availability != .offline || value.offlineContentAllowed,
              let vectorRow = try database.rows("SELECT v.vector FROM vectors v JOIN passages p ON p.id=v.passage_id JOIN files f ON f.content_id=p.content_id WHERE f.id=? AND v.model=? ORDER BY p.ordinal LIMIT 1", [.integer(fileID), .text(encoder.modelID)]).first,
              let blob = vectorRow.data("vector") else { return [] }
        var seen = Set<Int64>()
        let candidates = try semanticCandidates(SemanticEncoder.unpack(blob), request: SearchRequest(query: "", limit: 6)).compactMap { entry -> HotCandidate? in
            guard entry.0.result.fileID != fileID, seen.insert(entry.0.result.fileID).inserted else { return nil }
            var result = entry.0.result
            result.matchKind = "Related by meaning"
            result.score = entry.1
            return HotCandidate(result: result, sourceKind: entry.0.sourceKind)
        }
        return try verifyAndHydrate(candidates, includePreview: false, limit: 6)
    }

    private func semanticCandidates(_ vector: [Float], request: SearchRequest) throws -> [(HotCandidate, Double)] {
        guard try hasVectorsForCurrentModel() else { return [] }
        let (filters, args) = filter(request)
        let targetLimit = 180
        let hasRestrictiveFilter = request.sourceID != nil || request.category != .all || request.modifiedAfter != nil

        let ranked: [(Int64, Double)]
        let initialOverfetch = max(targetLimit * 4, 512)
        let desiredMinimum = min(max(request.limit, 1), targetLimit)
        if let annIDs = try vectorIndex.search(query: vector, count: initialOverfetch, database: database) {
            if annIDs.isEmpty {
                ranked = []
            } else {
                var rescored = try database.rescoreVectorCandidates(
                    passageIDs: annIDs,
                    modelID: encoder.modelID,
                    filterSQL: filters,
                    filterArgs: args,
                    query: vector,
                    limit: targetLimit
                )
                let crowdedByRepeatedPassages = rescored.count < desiredMinimum && rescored.count < annIDs.count
                if (hasRestrictiveFilter || crowdedByRepeatedPassages),
                   rescored.count < min(targetLimit, 24),
                   vectorIndex.currentCount > initialOverfetch {
                    let expandedLimit = min(vectorIndex.currentCount, 4_096)
                    if let expandedIDs = try vectorIndex.search(query: vector, count: expandedLimit, database: database),
                       !expandedIDs.isEmpty {
                        rescored = try database.rescoreVectorCandidates(
                            passageIDs: expandedIDs,
                            modelID: encoder.modelID,
                            filterSQL: filters,
                            filterArgs: args,
                            query: vector,
                            limit: targetLimit
                        )
                    }
                }
                if rescored.count < desiredMinimum && (crowdedByRepeatedPassages || (hasRestrictiveFilter && rescored.isEmpty)) {
                    if vectorIndex.currentCount <= 8_192 || (hasRestrictiveFilter && rescored.isEmpty) {
                        rescored = try exactSemanticCandidates(vector, filters: filters, args: args, limit: targetLimit)
                    } else if crowdedByRepeatedPassages,
                              let extraIDs = try vectorIndex.filteredSearch(
                                  query: vector,
                                  count: initialOverfetch,
                                  excluding: Set(annIDs),
                                  database: database
                              ), !extraIDs.isEmpty {
                        let extra = try database.rescoreVectorCandidates(
                            passageIDs: extraIDs,
                            modelID: encoder.modelID,
                            filterSQL: filters,
                            filterArgs: args,
                            query: vector,
                            limit: targetLimit
                        )
                        var merged: [Int64: Double] = Dictionary(uniqueKeysWithValues: rescored)
                        for (pid, sc) in extra where sc > (merged[pid] ?? -1) {
                            merged[pid] = sc
                        }
                        rescored = Array(merged.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(targetLimit))
                    }
                }
                ranked = rescored
            }
        } else {
            ranked = try exactSemanticCandidates(vector, filters: filters, args: args, limit: targetLimit)
        }
        guard !ranked.isEmpty else { return [] }
        // Batch hydrate all matched passage candidates in a single SQL query.
        let scoreByPassageID = Dictionary(uniqueKeysWithValues: ranked)
        let placeholders = ranked.map { _ in "?" }.joined(separator: ",")
        let idArgs = ranked.map { SQLValue.integer($0.0) }
        let rows = try database.rows("""
            SELECT \(resultColumns),p.id AS p_id,p.text AS p_text,p.location AS p_location,p.page AS p_page,p.line AS p_line,p.sheet AS p_sheet,p.cell AS p_cell
            FROM passages p JOIN files f ON f.content_id=p.content_id JOIN sources s ON s.id=f.source_id
            WHERE p.id IN (\(placeholders)) AND \(filters) AND (s.availability<>'offline' OR s.offline_content=1)
            """, idArgs + args)
        var output: [(HotCandidate, Double)] = []
        output.reserveCapacity(rows.count)
        for row in rows {
            if let candidate = buildCandidate(row), let cosine = scoreByPassageID[row.int("p_id")] {
                output.append((candidate, cosine))
            }
        }
        return output.sorted { $0.1 == $1.1 ? $0.0.result.fileID < $1.0.result.fileID : $0.1 > $1.1 }
    }

    private func exactSemanticCandidates(_ vector: [Float], filters: String, args: [SQLValue], limit: Int) throws -> [(Int64, Double)] {
        try database.exactVectorCandidates("""
            SELECT v.passage_id,p.content_id,v.vector
            FROM (SELECT DISTINCT f.content_id FROM \(joins) WHERE f.content_id IS NOT NULL AND \(filters) AND (s.availability<>'offline' OR s.offline_content=1)) eligible
            JOIN passages p ON p.content_id=eligible.content_id
            JOIN vectors v ON v.passage_id=p.id WHERE v.model=?
            """, args + [.text(encoder.modelID)], query: vector, limit: limit)
    }

    private func filter(_ request: SearchRequest) -> (String, [SQLValue]) {
        var clauses = ["f.status<>'denied'"]
        var arguments: [SQLValue] = []
        switch request.category {
        case .all: break
        case .documents: clauses.append("f.is_document=1")
        case .other: clauses.append("f.is_document=0")
        }
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exactFilename = unquoted(query)
        for component in SearchPresentation.dependencyDirectories where !SearchPresentation.explicitlyRequests(component, query: query) {
            clauses.append("(instr('/' || lower(f.relative_path) || '/', ?)=0 OR lower(f.name)=?)")
            arguments += [.text("/" + component + "/"), .text(exactFilename)]
        }
        if !SearchPresentation.explicitlyRequests(".node", query: query) {
            clauses.append("(f.ext<>'node' OR lower(f.name)=?)")
            arguments.append(.text(exactFilename))
        }
        for prefix in ["/.nofollow/", "/.resolve/", "/System/", "/Library/", "/Applications/"] where !query.contains(prefix.lowercased()) {
            clauses.append("(substr(replace(s.path || '/' || f.relative_path,'//','/'),1,length(?))<>? OR lower(f.name)=?)")
            arguments += [.text(prefix), .text(prefix), .text(exactFilename)]
        }
        if let prefix = request.folderPrefix {
            clauses.append("substr(rtrim(s.path,'/') || '/' || f.relative_path,1,length(?))=?")
            arguments += [.text(prefix), .text(prefix)]
        }
        if let ids = request.candidateFileIDs {
            clauses.append(ids.isEmpty ? "0" : "f.id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")")
            arguments += ids.map(SQLValue.integer)
        }
        if let id = request.sourceID { clauses.append("f.source_id=?"); arguments.append(.text(id)) }
        if let ext = request.fileExtension, !ext.isEmpty { clauses.append("f.ext=?"); arguments.append(.text(ext.lowercased())) }
        if let after = request.modifiedAfter { clauses.append("f.mtime>=?"); arguments.append(.real(after.timeIntervalSince1970)) }
        return (clauses.joined(separator: " AND "), arguments)
    }

    func lexicalExpression(_ value: String, phrase: Bool, prefix: Bool = false) -> String {
        let phrase = phrase || (value.count >= 2 && value.first == "\"" && value.last == "\"")
        let value = unquoted(value)
        guard value.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        if phrase { return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        // Quoted phrases stay together; user input is data, never executable FTS syntax.
        let regex = try! NSRegularExpression(pattern: "\"([^\"]+)\"|([^\\s]+)")
        let ns = value as NSString
        return regex.matches(in: value, range: NSRange(location: 0, length: ns.length)).prefix(24).compactMap { match -> String? in
            let token = ns.substring(with: match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1))
            guard token.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return "\"" + token.replacingOccurrences(of: "\"", with: "\"\"") + "\"" + (prefix ? "*" : "")
        }.joined(separator: " OR ")
    }

    private func unquoted(_ value: String) -> String {
        if value.count >= 2, value.first == "\"", value.last == "\"" { return String(value.dropFirst().dropLast()) }
        return value
    }

    private func coversAllTermGroups(_ text: String, groups: [[String]]) -> Bool {
        let lowered = text.lowercased()
        let tokens = lowered.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return groups.allSatisfy { group in
            group.contains { term in
                if term.contains(" ") { return lowered.contains(term) }
                let stem = term.count > 4 ? String(term.prefix(term.count - 1)) : term
                return tokens.contains { $0.hasPrefix(term) || (stem.count >= 3 && $0.hasPrefix(stem)) }
            }
        }
    }

    private func buildCandidate(_ row: SQLRow) -> HotCandidate? {
        let fileID = row.int("id")
        let indexedAt = row.date("indexed_at")
        if let revokedAt = revokedFiles[fileID] {
            guard let indexedAt, indexedAt > revokedAt else { return nil }
            revokedFiles.removeValue(forKey: fileID)
        }
        if hotIndex.isFileRevoked(fileID, indexedAt: indexedAt) { return nil }
        let path = URL(fileURLWithPath: row.string("source_path"), isDirectory: true).appendingPathComponent(row.string("relative_path")).path
        let availability = SourceAvailability(rawValue: row.string("availability")) ?? .offline
        let sourceKind = SourceKind(rawValue: row.string("source_kind")) ?? .local
        let stale = row.date("indexed_mtime").map { abs($0.timeIntervalSince1970 - row.double("mtime")) > 0.000001 } ?? false
        let offlineAllowed = row.int("offline_content") != 0
        if availability == .offline && !offlineAllowed && row.optionalInt("p_id") != nil { return nil }
        var passages: [Passage] = []
        if (availability != .offline || offlineAllowed), row.optionalInt("p_id") != nil {
            passages = [Passage(id: row.int("p_id"), text: row.string("p_text"), location: row.string("p_location"), page: row.optionalInt("p_page"), line: row.optionalInt("p_line"), sheet: row.optionalString("p_sheet"), cell: row.optionalString("p_cell"))]
        }
        let result = SearchResult(
            fileID: fileID,
            sourceID: row.string("source_id"),
            sourceName: row.string("source_name"),
            filename: row.string("name"),
            path: path,
            fileExtension: row.string("ext"),
            modifiedAt: Date(timeIntervalSince1970: row.double("mtime")),
            indexedAt: indexedAt,
            availability: availability,
            status: ContentStatus(rawValue: row.string("status")) ?? .failed,
            detail: row.optionalString("detail"),
            passages: passages,
            offlineContentAllowed: offlineAllowed
        ).withStale(stale)
        return HotCandidate(result: result, sourceKind: sourceKind)
    }

    private func verifyCandidate(
        _ candidate: SearchResult,
        sourceKind: SourceKind,
        bypassCache: Bool = false
    ) throws -> SearchResult? {
        var result = candidate
        // Skip synchronous realpath/access syscalls on NAS mounts and remote/FileProvider paths during search;
        // preview/open still verify directly when bypassCache is true.
        let shouldCheckFS = result.availability != .offline
            && (bypassCache || (sourceKind != .network && !HotMetadataIndex.isSlowOrRemotePath(result.path)))
        if shouldCheckFS {
            let cachedOK = !bypassCache && hotIndex.isPathCachedValid(result.path)
            if !cachedOK {
                let url = URL(fileURLWithPath: result.path)
                if url.resolvingSymlinksInPath().path != url.standardizedFileURL.path {
                    if !database.readOnly {
                        try revokeFile(result.fileID)
                    } else {
                        revokedFiles[result.fileID] = Date()
                        hotIndex.markFileRevoked(result.fileID)
                        onAccessRevoked?(result.fileID)
                    }
                    return nil
                }
                if access(result.path, R_OK) != 0 {
                    if errno == EACCES || errno == EPERM {
                        if !database.readOnly {
                            try revokeFile(result.fileID)
                        } else {
                            revokedFiles[result.fileID] = Date()
                            hotIndex.markFileRevoked(result.fileID)
                            onAccessRevoked?(result.fileID)
                        }
                        return nil
                    }
                    result.isStale = true
                    result.availability = .offline
                } else {
                    hotIndex.recordPathValid(result.path)
                }
            }
        }
        return applyOfflinePolicy(result)
    }

    private func applyOfflinePolicy(_ candidate: SearchResult) -> SearchResult? {
        var result = candidate
        if result.availability == .offline && !result.offlineContentAllowed {
            if !result.passages.isEmpty && result.matchKind != "Filename match" {
                return nil
            }
            result.passages = []
        }
        return result
    }

    private func verifyAndHydrate(_ candidates: [HotCandidate], includePreview: Bool, limit: Int) throws -> [SearchResult] {
        guard !candidates.isEmpty, limit > 0 else { return [] }
        let visibleCap = min(limit, Self.visibleVerificationLimit)
        var verified: [SearchResult] = []
        verified.reserveCapacity(min(limit, candidates.count))
        var liveChecks = 0

        for candidate in candidates {
            let shouldVerifyLive = candidate.result.availability != .offline
                && candidate.sourceKind != .network
                && !HotMetadataIndex.isSlowOrRemotePath(candidate.result.path)
                && verified.count < visibleCap
                && liveChecks < Self.maxLiveVerificationChecks
            if shouldVerifyLive {
                let wasCached = hotIndex.isPathCachedValid(candidate.result.path)
                if !wasCached { liveChecks += 1 }
                if let valid = try verifyCandidate(candidate.result, sourceKind: candidate.sourceKind, bypassCache: false) {
                    verified.append(valid)
                }
            } else if let valid = applyOfflinePolicy(candidate.result) {
                verified.append(valid)
            }
            if verified.count >= limit { break }
        }

        if includePreview {
            let needingPreview = verified.indices.filter {
                verified[$0].passages.isEmpty && (verified[$0].availability != .offline || verified[$0].offlineContentAllowed)
            }
            if !needingPreview.isEmpty {
                let ids = needingPreview.map { verified[$0].fileID }
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                let previewRows = try database.rows("""
                    SELECT f.id AS file_id, p.* FROM files f
                    JOIN passages p ON p.content_id = f.content_id
                    WHERE f.id IN (\(placeholders))
                    AND p.ordinal = (SELECT MIN(p2.ordinal) FROM passages p2 WHERE p2.content_id = f.content_id)
                    """, ids.map(SQLValue.integer))
                var previewByFile: [Int64: Passage] = [:]
                for row in previewRows {
                    let fid = row.int("file_id")
                    if previewByFile[fid] == nil {
                        previewByFile[fid] = passage(row)
                    }
                }
                for index in needingPreview {
                    if let first = previewByFile[verified[index].fileID] {
                        verified[index].passages = [first]
                    }
                }
            }
        }
        return verified
    }

    private func passage(_ row: SQLRow) -> Passage {
        Passage(id: row.int("id"), text: row.string("text"), location: row.string("location"), page: row.optionalInt("page"), line: row.optionalInt("line"), sheet: row.optionalString("sheet"), cell: row.optionalString("cell"))
    }
}

private extension SearchResult {
    func withStale(_ stale: Bool) -> SearchResult { var value = self; value.isStale = stale; return value }
}
