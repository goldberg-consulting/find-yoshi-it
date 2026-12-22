import Foundation
import FindAnythingCore

/// Same complete filename, including extension; grouping does not imply identical contents.
struct ResultGroup: Identifiable {
    let id: String
    var results: [SearchResult]
    var first: SearchResult { results[0] }

    static func make(_ results: [SearchResult]) -> [ResultGroup] {
        var groups: [ResultGroup] = []
        var positions: [String: Int] = [:]
        var paths = Set<String>()
        for result in results where paths.insert(result.path).inserted {
            let key = result.groupKey
            if let position = positions[key] { groups[position].results.append(result) }
            else {
                positions[key] = groups.count
                groups.append(ResultGroup(id: key, results: [result]))
            }
        }
        return groups
    }
}

extension SearchResult {
    var groupKey: String { isFolder ? path : filename.precomposedStringWithCanonicalMapping.lowercased() }
}

/// Both windows and keyboard navigation use the same interleaving.
enum SearchRow: Identifiable {
    case application(ApplicationRecord)
    case group(ResultGroup)

    var id: String {
        switch self {
        case .application(let app): return "app:" + app.path
        case .group(let group): return group.id
        }
    }

    static func ordered(_ applications: [ApplicationRecord], _ results: [SearchResult], query: String) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let explicit = applications.filter {
            $0.name.lowercased() == term || ($0.path as NSString).lastPathComponent.lowercased() == term
        }
        let groups = ResultGroup.make(results)
        let split = groups.firstIndex { $0.first.searchTier(query) >= 5 } ?? groups.endIndex
        var rows = explicit.map(Self.application)
        rows += groups[..<split].map(Self.group)
        rows += applications.filter { !explicit.contains($0) }.map(Self.application)
        rows += groups[split...].map(Self.group)
        return rows
    }
}
