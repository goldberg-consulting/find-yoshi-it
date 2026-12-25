import Foundation

extension SearchRequest {
    public var folderPrefix: String? { folderPath.map { $0 == "/" ? "/" : $0 + "/" } }
    public var includesFolders: Bool {
        category == .all && (fileExtension ?? "").isEmpty && modifiedAfter == nil &&
        mode != .semantic && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension SearchResult {
    public static func folder(path: String, sourceID: String, sourceName: String, availability: SourceAvailability,
                              named: Bool, count: Int = 0) -> Self {
        var hash: UInt64 = 14695981039346656037
        for byte in path.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        var result = Self(fileID: Int64(bitPattern: hash | (1 << 63)), sourceID: sourceID, sourceName: sourceName,
                          filename: (path as NSString).lastPathComponent, path: path, fileExtension: "",
                          modifiedAt: .distantPast, availability: availability, score: Double(count),
                          matchKind: count > 0 ? "Folder · \(count) matching \(count == 1 ? "file" : "files")" : "Folder")
        result.isFolder = true
        result.nameMatched = named
        return result
    }

    public func searchTier(_ query: String) -> Int {
        let term = query.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        let exact = filename.caseInsensitiveCompare(term) == .orderedSame
        if isFolder {
            if !nameMatched { return 5 }
            if exact { return 0 }
            let normalizedTerm = SearchQueryPlan.normalizedPhrase(term)
            if filename.lowercased().hasPrefix(term.lowercased())
                || (!normalizedTerm.isEmpty && SearchQueryPlan.normalizedPhrase(filename) == normalizedTerm) {
                return 2
            }
            return 4
        }
        let document = SearchPresentation.isDocument(extension: fileExtension)
        if nameMatched { return exact ? 1 : document ? 3 : 4 }
        return document ? 6 : 7
    }
}

extension SearchEngine {
    /// Non-blocking FTS5-backed folder search using pooled read-only WAL connections.
    public nonisolated func searchFoldersFast(_ request: SearchRequest) -> [SearchResult] {
        guard !Task.isCancelled else { return [] }
        return hotIndex.searchFolders(request)
    }

    /// Search directory names via indexed FTS5 folder indexes with query budget enforcement.
    public func searchFolders(_ request: SearchRequest) throws -> [SearchResult] {
        guard request.includesFolders else { return [] }
        try Task.checkCancellation()
        try syncHotIndexIfNeeded()
        return try database.withQueryBudget(seconds: 2) {
            try hotIndex.searchFolders(request, using: database)
        }
    }
}

extension SearchEngine {
    /// Existing libraries need one directory walk before empty folders are searchable.
    public func sourcesMissingFolderIndex() throws -> [String] {
        try database.rows("""
            SELECT id FROM sources s WHERE s.paused=0 AND s.availability='online'
            AND NOT EXISTS (SELECT 1 FROM folders d WHERE d.source_id=s.id AND d.relative_path='')
            """).map { $0.string("id") }
    }
}
