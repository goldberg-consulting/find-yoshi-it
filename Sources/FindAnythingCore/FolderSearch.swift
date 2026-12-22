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
                          matchKind: count > 0 ? "Folder · \(count) matching files" : "Folder")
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
            return filename.lowercased().hasPrefix(term.lowercased()) ? 2 : 4
        }
        let document = SearchPresentation.isDocument(extension: fileExtension)
        if nameMatched { return exact ? 1 : document ? 3 : 4 }
        return document ? 6 : 7
    }
}

extension SearchEngine {
    /// Search directory names independently so document candidate limits never hide a folder.
    public func searchFolders(_ request: SearchRequest) throws -> [SearchResult] {
        guard request.includesFolders else { return [] }
        let term = String(request.query.prefix(512)).trimmingCharacters(in: CharacterSet(charactersIn: " \"")).lowercased()
        guard !term.isEmpty else { return [] }
        var filters = ["s.paused=0", "instr(lower(d.name),?)>0"]
        var args: [SQLValue] = [.text(term)]
        let path = "CASE WHEN d.relative_path='' THEN s.path ELSE rtrim(s.path,'/') || '/' || d.relative_path END"
        if let id = request.sourceID { filters.append("d.source_id=?"); args.append(.text(id)) }
        if let prefix = request.folderPrefix {
            filters.append("substr(\(path),1,length(?))=?")
            args += [.text(prefix), .text(prefix)]
        }
        for component in SearchPresentation.dependencyDirectories where !SearchPresentation.explicitlyRequests(component, query: term) {
            filters.append("instr(lower(\(path)) || '/',?)=0")
            args.append(.text("/" + component + "/"))
        }
        return try database.withQueryBudget(seconds: 2) {
            try database.rows("""
                SELECT d.source_id,s.name,s.availability,\(path) AS full_path FROM folders d
                JOIN sources s ON d.source_id=s.id WHERE \(filters.joined(separator:" AND "))
                ORDER BY lower(d.name)=? DESC,instr(lower(d.name),?),length(d.name),full_path LIMIT 100
                """, args + [.text(term), .text(term)]).compactMap {
                    let fullPath = $0.string("full_path")
                    if $0.string("availability") != "offline" {
                        let url = URL(fileURLWithPath: fullPath, isDirectory: true)
                        guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
                              FileManager.default.isReadableFile(atPath: fullPath),
                              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                              values.isDirectory == true, values.isPackage != true else { return nil }
                    }
                    return .folder(path: fullPath, sourceID: $0.string("source_id"), sourceName: $0.string("name"),
                            availability: SourceAvailability(rawValue: $0.string("availability")) ?? .offline, named: true)
                }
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
