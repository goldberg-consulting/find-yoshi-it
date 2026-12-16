import Foundation

/// Small, deterministic query expansion. Exact/quoted searches bypass this plan.
struct SearchQueryPlan {
    let groups: [[String]]
    init(_ query: String) {
        let stopWords: Set<String> = ["a", "an", "the", "my", "me", "i", "find", "look", "search", "for", "show", "please", "where", "is", "are", "was", "were", "what", "which", "when", "did", "do", "does", "can", "you", "of", "in", "on", "at", "to", "and", "with", "it", "that", "this"]
        let aliases: [String: [String]] = [
            "cv": ["cv", "resume", "résumé", "curriculum vitae"],
            "resume": ["resume", "résumé", "cv", "curriculum vitae"],
            "résumé": ["résumé", "resume", "cv", "curriculum vitae"],
            "employment": ["employment", "experience", "career"],
            "employed": ["employed", "employment", "experience"],
            "presentation": ["presentation", "slides", "deck"],
            "spreadsheet": ["spreadsheet", "workbook"]
        ]
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let useful = words.filter { !stopWords.contains($0) }
        var seen = Set<String>()
        groups = (useful.isEmpty ? words : useful).filter { seen.insert($0).inserted }.prefix(12).map { aliases[$0] ?? [$0] }
    }
    func expression(allTerms: Bool = false, prefix: Bool = false) -> String {
        groups.map { group in
            "(" + group.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" + (prefix ? "*" : "") }.joined(separator: " OR ") + ")"
        }.joined(separator: allTerms ? " AND " : " OR ")
    }
}
