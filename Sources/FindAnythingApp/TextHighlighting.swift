import SwiftUI

enum SearchHighlight {
    /// Extracts unique query terms of at least 2 characters (e.g. "AI", "Q1", "Go"), longest first.
    static func terms(from query: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'(),;:[]{}"))
        var seen = Set<String>()
        var extracted: [String] = []
        for raw in query.components(separatedBy: separators) {
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                extracted.append(trimmed)
            }
        }
        extracted.sort { $0.count > $1.count }
        return Array(extracted.prefix(12))
    }

    /// Collapses excessive whitespace and centers a snippet around the first query term match.
    static func centeredSnippet(_ text: String, query: String, maxLength: Int = 260) -> String {
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard normalized.count > maxLength else { return normalized }

        let queryTerms = terms(from: query)
        var earliestMatch: Range<String.Index>?
        for term in queryTerms {
            if let range = normalized.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                if earliestMatch == nil || range.lowerBound < earliestMatch!.lowerBound {
                    earliestMatch = range
                }
            }
        }

        guard let match = earliestMatch else {
            return truncateAtWordBoundary(normalized, maxLength: maxLength)
        }

        let leadingContext = min(75, maxLength / 3)
        let matchOffset = normalized.distance(from: normalized.startIndex, to: match.lowerBound)
        let startOffset = max(0, matchOffset - leadingContext)
        var startIndex = normalized.index(normalized.startIndex, offsetBy: startOffset)

        if startOffset > 0 {
            if let space = normalized[startIndex...].firstIndex(of: " "),
               normalized.distance(from: startIndex, to: space) <= 20,
               space < match.lowerBound {
                startIndex = normalized.index(after: space)
            }
        }

        let remaining = normalized.distance(from: startIndex, to: normalized.endIndex)
        let endOffset = min(remaining, maxLength)
        var endIndex = normalized.index(startIndex, offsetBy: endOffset)

        if endIndex < normalized.endIndex {
            if let space = normalized[startIndex..<endIndex].lastIndex(of: " "),
               space > match.upperBound {
                endIndex = space
            }
        }

        let prefix = startIndex > normalized.startIndex ? "…" : ""
        let suffix = endIndex < normalized.endIndex ? "…" : ""
        return prefix + String(normalized[startIndex..<endIndex]).trimmingCharacters(in: .whitespaces) + suffix
    }

    /// Highlights matched query terms (>= 2 characters) inside text.
    static func highlighted(
        _ text: String,
        query: String,
        fontSize: CGFloat = 12,
        highlightBackground: Bool = true
    ) -> AttributedString {
        var value = AttributedString(text)
        let queryTerms = terms(from: query)
        guard !queryTerms.isEmpty else { return value }

        for term in queryTerms {
            var cursor = value.startIndex
            while cursor < value.endIndex,
                  let range = value[cursor...].range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                value[range].foregroundColor = Palette.accent
                value[range].font = .system(size: fontSize, weight: .semibold)
                if highlightBackground {
                    value[range].backgroundColor = Palette.accent.opacity(0.14)
                }
                cursor = range.upperBound
            }
        }
        return value
    }

    private static func truncateAtWordBoundary(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        var endIndex = text.index(text.startIndex, offsetBy: maxLength)
        if let space = text[..<endIndex].lastIndex(of: " "),
           text.distance(from: text.startIndex, to: space) > maxLength / 2 {
            endIndex = space
        }
        return String(text[..<endIndex]).trimmingCharacters(in: .whitespaces) + "…"
    }
}

func highlighted(_ text: String, query: String) -> AttributedString {
    SearchHighlight.highlighted(
        SearchHighlight.centeredSnippet(text, query: query, maxLength: 280),
        query: query,
        fontSize: 12
    )
}
