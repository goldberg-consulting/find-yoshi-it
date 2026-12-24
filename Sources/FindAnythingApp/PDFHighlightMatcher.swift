import AppKit
import Foundation
import PDFKit

struct PDFHighlightQuery: Equatable, Sendable {
    let queryTerms: [String]
    let passageAnchors: [String]

    var isEmpty: Bool { queryTerms.isEmpty && passageAnchors.isEmpty }
}

enum PDFHighlightMatcher {
    /// Extracts query terms (longest first, including multi-word query phrase) and
    /// representative passage anchor phrases for highlighting on a PDF page.
    static func extract(query: String, passageText: String?) -> PDFHighlightQuery {
        let trimmedQuery = normalizeWhitespace(query)
        var terms = SearchHighlight.terms(from: trimmedQuery)
        if trimmedQuery.contains(" "), trimmedQuery.count >= 4 {
            if !terms.contains(where: { $0.caseInsensitiveCompare(trimmedQuery) == .orderedSame }) {
                terms.insert(trimmedQuery, at: 0)
            }
        }

        let anchors = extractPassageAnchors(from: passageText, prioritizing: terms)
        return PDFHighlightQuery(queryTerms: terms, passageAnchors: anchors)
    }

    /// Finds case- and diacritic-insensitive ranges in `pageText` matching any needle,
    /// allowing whitespace in needles to span line breaks in PDF page text.
    static func matchRanges(in pageText: String, needles: [String], maxMatches: Int = 64) -> [NSRange] {
        guard !pageText.isEmpty, !needles.isEmpty, maxMatches > 0 else { return [] }

        let nsText = pageText as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var matched: [NSRange] = []

        for needle in needles {
            guard matched.count < maxMatches else { break }
            let normalized = normalizeWhitespace(needle)
            guard normalized.count >= 2 else { continue }

            let foundRanges: [NSRange]
            if normalized.contains(" ") {
                foundRanges = whitespaceFlexibleRanges(of: normalized, in: pageText, fullRange: fullRange, limit: maxMatches - matched.count)
            } else {
                foundRanges = literalRanges(of: normalized, in: nsText, limit: maxMatches - matched.count)
            }

            for range in foundRanges where range.length > 0 {
                if !matched.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                    matched.append(range)
                    if matched.count >= maxMatches { break }
                }
            }
        }

        return matched.sorted { $0.location < $1.location }
    }

    /// Computes native `PDFSelection` highlights strictly scoped to `page`.
    static func selections(
        on page: PDFPage,
        in document: PDFDocument?,
        query: String,
        passageText: String?
    ) -> [PDFSelection] {
        let extracted = extract(query: query, passageText: passageText)
        guard !extracted.isEmpty else { return [] }

        let termColor = NSColor.systemYellow.withAlphaComponent(0.55)
        let passageColor = NSColor.systemYellow.withAlphaComponent(0.28)
        let fallbackPassageColor = NSColor.systemYellow.withAlphaComponent(0.45)

        var termSelections: [PDFSelection] = []
        var anchorSelections: [PDFSelection] = []

        if let pageText = page.string, !pageText.isEmpty {
            let termRanges = matchRanges(in: pageText, needles: extracted.queryTerms, maxMatches: 48)
            for range in termRanges {
                if let selection = page.selection(for: range) {
                    selection.color = termColor
                    termSelections.append(selection)
                }
            }

            let anchorRanges = matchRanges(in: pageText, needles: extracted.passageAnchors, maxMatches: 8)
            let chosenAnchorColor = termSelections.isEmpty ? fallbackPassageColor : passageColor
            for range in anchorRanges {
                if let selection = page.selection(for: range) {
                    selection.color = chosenAnchorColor
                    anchorSelections.append(selection)
                }
            }
        }

        // Fallback to PDFDocument.findString scoped strictly to the active page if page.string matching yielded nothing.
        if termSelections.isEmpty, anchorSelections.isEmpty, let document {
            let fallbackNeedles = extracted.queryTerms.isEmpty ? extracted.passageAnchors : extracted.queryTerms
            let color = extracted.queryTerms.isEmpty ? fallbackPassageColor : termColor
            for needle in fallbackNeedles.prefix(6) {
                let hits = document.findString(needle, withOptions: [.caseInsensitive, .diacriticInsensitive])
                for hit in hits where hit.pages.contains(where: { $0 === page }) {
                    hit.color = color
                    termSelections.append(hit)
                    if termSelections.count >= 48 { break }
                }
                if termSelections.count >= 48 { break }
            }
        }

        return anchorSelections + termSelections
    }

    private static func extractPassageAnchors(from passageText: String?, prioritizing terms: [String]) -> [String] {
        guard let passageText else { return [] }
        let normalized = normalizeWhitespace(passageText)
        guard normalized.count >= 6 else { return [] }

        // Split into sentence-like clauses and trim to concise anchors that survive PDF line breaks.
        let rawSegments = normalized
            .components(separatedBy: CharacterSet(charactersIn: ".!?\n;"))
            .map { normalizeWhitespace($0) }
            .filter { $0.count >= 8 }

        let candidates: [String]
        if rawSegments.isEmpty {
            candidates = [trimmedWordWindow(normalized, maxWords: 8)]
        } else {
            candidates = rawSegments.map { trimmedWordWindow($0, maxWords: 8) }
        }

        var scored: [(text: String, hits: Int, index: Int)] = []
        var seen = Set<String>()
        for (index, segment) in candidates.enumerated() {
            let key = segment.lowercased()
            guard segment.count >= 6, seen.insert(key).inserted else { continue }
            let hits = terms.reduce(0) { count, term in
                segment.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil ? count + 1 : count
            }
            scored.append((segment, hits, index))
        }

        scored.sort {
            if $0.hits != $1.hits { return $0.hits > $1.hits }
            return $0.index < $1.index
        }

        return Array(scored.prefix(4).map(\.text))
    }

    private static func trimmedWordWindow(_ text: String, maxWords: Int) -> String {
        let words = text.split(separator: " ")
        guard words.count > maxWords else { return text }
        return words.prefix(maxWords).joined(separator: " ")
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func literalRanges(of needle: String, in text: NSString, limit: Int) -> [NSRange] {
        var ranges: [NSRange] = []
        var searchLocation = 0
        let totalLength = text.length
        while searchLocation < totalLength, ranges.count < limit {
            let searchRange = NSRange(location: searchLocation, length: totalLength - searchLocation)
            let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            ranges.append(found)
            searchLocation = found.location + found.length
        }
        return ranges
    }

    private static func whitespaceFlexibleRanges(of needle: String, in text: String, fullRange: NSRange, limit: Int) -> [NSRange] {
        let words = needle.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !words.isEmpty else { return [] }
        let pattern = words.joined(separator: "\\s+")
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let matches = regex.matches(in: text, options: [], range: fullRange)
        return Array(matches.prefix(limit).map(\.range))
    }
}
