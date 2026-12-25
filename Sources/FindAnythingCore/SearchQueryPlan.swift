import Foundation

/// Small, deterministic query expansion. Exact/quoted searches bypass this plan.
public struct SearchQueryPlan: Sendable {
    public let groups: [[String]]

    public init(_ query: String) {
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

    /// Diacritic-folded, deduplicated groups for matching and FTS query construction.
    public var foldedGroups: [[String]] {
        groups.map { group in
            var seen = Set<String>()
            var result: [String] = []
            result.reserveCapacity(group.count)
            for term in group {
                let folded = Self.fold(term)
                if seen.insert(folded).inserted {
                    result.append(folded)
                }
            }
            return result
        }
    }

    public func expression(allTerms: Bool = false, prefix: Bool = false) -> String {
        foldedGroups.map { group in
            "(" + group.map { Self.ftsTerm($0, prefix: prefix) }.joined(separator: " OR ") + ")"
        }.joined(separator: allTerms ? " AND " : " OR ")
    }

    /// Column-scoped FTS5 query (e.g. `name : ("goldberg"*) AND name : ("cv"* OR "resume"*)`).
    public func columnExpression(_ column: String, allTerms: Bool = false, prefix: Bool = false) -> String {
        foldedGroups.map { group in
            "\(column) : (" + group.map { Self.ftsTerm($0, prefix: prefix) }.joined(separator: " OR ") + ")"
        }.joined(separator: allTerms ? " AND " : " OR ")
    }

    public static func ftsTerm(_ value: String, prefix: Bool = false) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" + (prefix ? "*" : "")
    }

    public static func fold(_ lowered: String) -> String {
        if lowered.utf8.allSatisfy({ $0 < 128 }) { return lowered }
        return lowered.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }

    /// Tokenizes identifiers across punctuation (`-`, `_`, `.`, `/`, spaces) AND camelCase boundaries
    /// (e.g. `"A05_CV_EliGoldberg"` -> `["a05", "cv", "eligoldberg", "eli", "goldberg"]`).
    public static func tokenizeIdentifier(_ rawText: String) -> [String] {
        var tokens: [String] = []
        let segments = rawText.split { !$0.isLetter && !$0.isNumber }
        tokens.reserveCapacity(segments.count * 2)
        for segment in segments {
            let fullFolded = fold(segment.lowercased())
            if !fullFolded.isEmpty {
                tokens.append(fullFolded)
            }
            let subtokens = splitCamelCase(segment)
            if subtokens.count > 1 {
                for part in subtokens {
                    let foldedPart = fold(part.lowercased())
                    if !foldedPart.isEmpty && foldedPart != fullFolded {
                        tokens.append(foldedPart)
                    }
                }
            }
        }
        return tokens
    }

    /// Normalizes separators (`-`, `_`, `.`, `/`, whitespace) to single spaces for separator-agnostic phrase matching.
    public static func normalizedPhrase(_ text: String) -> String {
        let folded = fold(text.lowercased())
        return folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    public static func simpleStem(_ term: String) -> String {
        if term.count > 5 && term.hasSuffix("ing") { return String(term.dropLast(3)) }
        if term.count > 4 && term.hasSuffix("ies") { return String(term.dropLast(3)) + "y" }
        if term.count > 4 && term.hasSuffix("es") { return String(term.dropLast(2)) }
        if term.count > 4 && term.hasSuffix("ed") { return String(term.dropLast(2)) }
        if term.count > 4 && term.hasSuffix("s") { return String(term.dropLast(1)) }
        return term
    }

    public static func tokensMatchGroup(_ tokens: [String], normalizedText: String, group: [String]) -> Bool {
        for term in group {
            if term.contains(" ") {
                if normalizedText.contains(term) { return true }
                continue
            }
            let stem = simpleStem(term)
            for token in tokens {
                if token.hasPrefix(term) { return true }
                if stem.count >= 3 && token.hasPrefix(stem) { return true }
            }
        }
        return false
    }

    public static func countGroupHits(rawText: String, foldedGroups: [[String]]) -> Int {
        guard !foldedGroups.isEmpty else { return 0 }
        let tokens = tokenizeIdentifier(rawText)
        let normalized = normalizedPhrase(rawText)
        var hits = 0
        for group in foldedGroups {
            if tokensMatchGroup(tokens, normalizedText: normalized, group: group) {
                hits += 1
            }
        }
        return hits
    }

    public static func containsOrderedPhrase(_ tokens: [String], phrase: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        if phrase.count == 1 {
            let target = phrase[0]
            return tokens.contains { $0 == target }
        }
        let maxStart = tokens.count - phrase.count
        for start in 0...maxStart {
            var allMatch = true
            for offset in 0..<phrase.count {
                if tokens[start + offset] != phrase[offset] {
                    allMatch = false
                    break
                }
            }
            if allMatch { return true }
        }
        return false
    }

    /// True if a folder's own leaf name matches at least one query group (supporting camelCase & aliases).
    public static func folderNameMatchesQuery(_ folderName: String, query: String) -> Bool {
        let plan = SearchQueryPlan(query)
        let groups = plan.foldedGroups
        guard !groups.isEmpty else { return false }
        return countGroupHits(rawText: folderName, foldedGroups: groups) > 0
    }

    /// True if `folderName` + matched child filenames together cover all query groups.
    public static func folderAndChildrenCoverQuery(folderName: String, childNames: [String], query: String) -> Bool {
        let plan = SearchQueryPlan(query)
        let groups = plan.foldedGroups
        guard !groups.isEmpty else { return false }
        let combined = ([folderName] + childNames).joined(separator: " ")
        return countGroupHits(rawText: combined, foldedGroups: groups) == groups.count
    }

    private static func splitCamelCase(_ segment: Substring) -> [String] {
        let chars = Array(segment)
        guard chars.count >= 2 else { return [String(segment)] }
        var parts: [String] = []
        var start = 0
        for i in 1..<chars.count {
            let prev = chars[i - 1]
            let curr = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            let lowerToUpper = prev.isLowercase && curr.isUppercase
            let acronymToWord = prev.isUppercase && curr.isUppercase && (next?.isLowercase == true)
            let digitBoundary = (prev.isNumber && curr.isLetter) || (prev.isLetter && curr.isNumber)
            if lowerToUpper || acronymToWord || digitBoundary {
                parts.append(String(chars[start..<i]))
                start = i
            }
        }
        parts.append(String(chars[start..<chars.count]))
        return parts
    }
}
