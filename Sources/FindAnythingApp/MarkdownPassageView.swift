import SwiftUI

enum MarkdownRenderMode: String, Equatable, Sendable {
    case rendered
    case raw
}

struct MarkdownListItem: Equatable, Sendable {
    let text: String
    let indentLevel: Int
    let checkbox: Bool?

    init(text: String, indentLevel: Int = 0, checkbox: Bool? = nil) {
        self.text = text
        self.indentLevel = indentLevel
        self.checkbox = checkbox
    }
}

struct MarkdownOrderedListItem: Equatable, Sendable {
    let number: Int
    let text: String
    let indentLevel: Int

    init(number: Int, text: String, indentLevel: Int = 0) {
        self.number = number
        self.text = text
        self.indentLevel = indentLevel
    }
}

enum MarkdownTableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case codeBlock(language: String?, code: String)
    case unorderedList(items: [MarkdownListItem])
    case orderedList(items: [MarkdownOrderedListItem])
    case blockquote(blocks: [MarkdownBlock])
    case horizontalRule
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
}

enum MarkdownReaderSupport {
    static let supportedExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "mdx"
    ]

    static func isMarkdownExtension(_ fileExtension: String) -> Bool {
        let normalized = fileExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return supportedExtensions.contains(normalized)
    }

    static func isMarkdownFile(fileExtension: String, filename: String? = nil, isFolder: Bool = false) -> Bool {
        guard !isFolder else { return false }
        if isMarkdownExtension(fileExtension) {
            return true
        }
        if let filename, !filename.isEmpty {
            let ext = (filename as NSString).pathExtension
            return isMarkdownExtension(ext)
        }
        return false
    }

    static func parseBlocks(_ markdown: String) -> [MarkdownBlock] {
        MarkdownBlockParser.parse(markdown)
    }

    /// Renders inline Markdown (bold, italic, strikethrough, inline code, links) using Foundation's
    /// Markdown parser, gracefully falling back to plain text on malformed input, then applies
    /// search query-term highlighting onto the resulting runs.
    static func renderedInline(
        _ markdown: String,
        query: String = "",
        fontSize: CGFloat = 12.5,
        baseWeight: Font.Weight = .regular,
        highlightBackground: Bool = true,
        parser: ((String) throws -> AttributedString)? = nil
    ) -> AttributedString {
        guard !markdown.isEmpty else { return AttributedString() }

        let parseInline: (String) throws -> AttributedString = parser ?? { input in
            let options = AttributedString.MarkdownParsingOptions(
                allowsExtendedAttributes: false,
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
            return try AttributedString(markdown: input, options: options)
        }

        var rendered: AttributedString
        do {
            rendered = try parseInline(markdown)
            if rendered.characters.isEmpty && !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rendered = AttributedString(markdown)
            }
        } catch {
            rendered = AttributedString(markdown)
        }

        let initialRuns: [(Range<AttributedString.Index>, InlinePresentationIntent?, URL?)] = rendered.runs.map {
            ($0.range, $0.inlinePresentationIntent, $0.link)
        }
        for (range, intent, link) in initialRuns {
            if let intent, intent.contains(.code) {
                let codeSize = max(11, fontSize - 0.5)
                let weight: Font.Weight = (intent.contains(.stronglyEmphasized) || baseWeight == .bold) ? .bold : baseWeight
                var codeFont = Font.system(size: codeSize, weight: weight, design: .monospaced)
                if intent.contains(.emphasized) {
                    codeFont = codeFont.italic()
                }
                rendered[range].font = codeFont
                rendered[range].backgroundColor = Color.primary.opacity(0.065)
            }
            if link != nil {
                rendered[range].foregroundColor = Palette.accent
                rendered[range].underlineStyle = .single
            }
        }

        return SearchHighlight.applyHighlights(
            to: rendered,
            query: query,
            fontSize: fontSize,
            baseWeight: baseWeight,
            highlightBackground: highlightBackground
        )
    }
}

enum MarkdownBlockParser {
    private static let maxBlockquoteDepth = 8

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        return parse(lines: lines, depth: 0)
    }

    private static func parse(lines: [String], depth: Int) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var index = 0
        let count = lines.count

        while index < count {
            let line = lines[index]

            if isBlank(line) {
                index += 1
                continue
            }

            if let fence = parseFenceOpen(line) {
                index += 1
                var codeLines: [String] = []
                while index < count {
                    if isFenceClose(lines[index], character: fence.character, minLength: fence.length) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            if let heading = parseHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            if isHorizontalRule(line) {
                blocks.append(.horizontalRule)
                index += 1
                continue
            }

            if index + 1 < count, let tableStart = parseTableHeaderAndSeparator(headerLine: line, separatorLine: lines[index + 1]) {
                index += 2
                var rows: [[String]] = []
                let columnCount = tableStart.headers.count
                while index < count {
                    let rowLine = lines[index]
                    if isBlank(rowLine) || !rowLine.contains("|") || startsNonTableBlock(rowLine) {
                        break
                    }
                    let cells = normalizeTableCells(splitTableRow(rowLine), columnCount: columnCount)
                    rows.append(cells)
                    index += 1
                }
                blocks.append(.table(headers: tableStart.headers, alignments: tableStart.alignments, rows: rows))
                continue
            }

            if isBlockquoteLine(line) {
                var quoteLines: [String] = []
                while index < count, isBlockquoteLine(lines[index]) {
                    quoteLines.append(stripBlockquotePrefix(lines[index]))
                    index += 1
                }
                let innerBlocks: [MarkdownBlock]
                if depth < maxBlockquoteDepth {
                    innerBlocks = parse(lines: quoteLines, depth: depth + 1)
                } else {
                    let fallback = quoteLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    innerBlocks = fallback.isEmpty ? [] : [.paragraph(text: fallback)]
                }
                if !innerBlocks.isEmpty {
                    blocks.append(.blockquote(blocks: innerBlocks))
                }
                continue
            }

            if let firstItem = parseUnorderedListItem(line) {
                var items: [MarkdownListItem] = [firstItem]
                index += 1
                while index < count {
                    let candidate = lines[index]
                    if isBlank(candidate) { break }
                    if isHorizontalRule(candidate) { break }
                    if let nextItem = parseUnorderedListItem(candidate) {
                        items.append(nextItem)
                        index += 1
                    } else if isListContinuationLine(candidate) {
                        let last = items.removeLast()
                        let appended = candidate.trimmingCharacters(in: .whitespaces)
                        items.append(MarkdownListItem(
                            text: last.text + "\n" + appended,
                            indentLevel: last.indentLevel,
                            checkbox: last.checkbox
                        ))
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.unorderedList(items: items))
                continue
            }

            if let firstItem = parseOrderedListItem(line) {
                var items: [MarkdownOrderedListItem] = [firstItem]
                index += 1
                while index < count {
                    let candidate = lines[index]
                    if isBlank(candidate) { break }
                    if isHorizontalRule(candidate) { break }
                    if let nextItem = parseOrderedListItem(candidate) {
                        items.append(nextItem)
                        index += 1
                    } else if isListContinuationLine(candidate) {
                        let last = items.removeLast()
                        let appended = candidate.trimmingCharacters(in: .whitespaces)
                        items.append(MarkdownOrderedListItem(
                            number: last.number,
                            text: last.text + "\n" + appended,
                            indentLevel: last.indentLevel
                        ))
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.orderedList(items: items))
                continue
            }

            var paragraphLines: [String] = [line]
            index += 1
            while index < count {
                let next = lines[index]
                if isBlank(next) || startsBlock(at: index, in: lines) {
                    break
                }
                paragraphLines.append(next)
                index += 1
            }
            let paragraphText = paragraphLines.joined(separator: "\n")
            if !paragraphText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(.paragraph(text: paragraphText))
            }
        }

        return blocks
    }

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func leadingIndentWidth(_ line: String) -> (spaces: Int, rest: Substring) {
        var spaces = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " {
                spaces += 1
            } else if ch == "\t" {
                spaces += 4
            } else {
                break
            }
            idx = line.index(after: idx)
        }
        return (spaces, line[idx...])
    }

    private static func startsBlock(at index: Int, in lines: [String]) -> Bool {
        let line = lines[index]
        if parseFenceOpen(line) != nil
            || parseHeading(line) != nil
            || isHorizontalRule(line)
            || isBlockquoteLine(line)
            || parseUnorderedListItem(line) != nil
            || parseOrderedListItem(line) != nil {
            return true
        }
        if index + 1 < lines.count,
           parseTableHeaderAndSeparator(headerLine: line, separatorLine: lines[index + 1]) != nil {
            return true
        }
        return false
    }

    private static func startsNonTableBlock(_ line: String) -> Bool {
        parseFenceOpen(line) != nil
            || parseHeading(line) != nil
            || isHorizontalRule(line)
            || isBlockquoteLine(line)
    }

    // MARK: - Fenced Code Blocks

    private struct FenceOpening {
        let character: Character
        let length: Int
        let language: String?
    }

    private static func parseFenceOpen(_ line: String) -> FenceOpening? {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces <= 3, let first = rest.first, (first == "`" || first == "~") else { return nil }
        let fenceChars = rest.prefix(while: { $0 == first })
        guard fenceChars.count >= 3 else { return nil }
        let info = rest.dropFirst(fenceChars.count).trimmingCharacters(in: .whitespaces)
        // Backtick info strings cannot contain backticks per CommonMark (avoids mistaking inline ```code``` for a fence).
        if first == "`" && info.contains("`") { return nil }
        let language = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return FenceOpening(character: first, length: fenceChars.count, language: language)
    }

    private static func isFenceClose(_ line: String, character: Character, minLength: Int) -> Bool {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces <= 3 else { return false }
        let fenceChars = rest.prefix(while: { $0 == character })
        guard fenceChars.count >= minLength else { return false }
        return rest.dropFirst(fenceChars.count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: - Headings

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces <= 3, rest.first == "#" else { return nil }
        let hashes = rest.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let afterHashes = rest.dropFirst(hashes.count)
        guard afterHashes.isEmpty || afterHashes.first == " " || afterHashes.first == "\t" else {
            return nil
        }
        var content = afterHashes.trimmingCharacters(in: .whitespaces)
        // Strip optional closing ATX hashes preceded by whitespace.
        while content.hasSuffix("#") {
            let withoutTrailingHashes = content.dropLast(content.reversed().prefix(while: { $0 == "#" }).count)
            if withoutTrailingHashes.isEmpty {
                content = ""
                break
            } else if withoutTrailingHashes.last == " " || withoutTrailingHashes.last == "\t" {
                content = withoutTrailingHashes.trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        return (hashes.count, content)
    }

    // MARK: - Horizontal Rules

    private static func isHorizontalRule(_ line: String) -> Bool {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces <= 3 else { return false }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard let marker = trimmed.first, marker == "-" || marker == "*" || marker == "_" else {
            return false
        }
        var markerCount = 0
        for ch in trimmed {
            if ch == marker {
                markerCount += 1
            } else if ch != " " && ch != "\t" {
                return false
            }
        }
        return markerCount >= 3
    }

    // MARK: - Blockquotes

    private static func isBlockquoteLine(_ line: String) -> Bool {
        let (spaces, rest) = leadingIndentWidth(line)
        return spaces <= 3 && rest.first == ">"
    }

    private static func stripBlockquotePrefix(_ line: String) -> String {
        let (_, rest) = leadingIndentWidth(line)
        guard rest.first == ">" else { return line }
        let after = rest.dropFirst()
        if after.first == " " {
            return String(after.dropFirst())
        }
        return String(after)
    }

    // MARK: - Lists

    private static func parseUnorderedListItem(_ line: String) -> MarkdownListItem? {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces <= 8, let first = rest.first, first == "-" || first == "*" || first == "+" else {
            return nil
        }
        let afterMarker = rest.dropFirst()
        guard let sep = afterMarker.first, sep == " " || sep == "\t" else { return nil }
        var body = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        var checkbox: Bool?
        if body.hasPrefix("[ ] ") {
            checkbox = false
            body = String(body.dropFirst(4))
        } else if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
            checkbox = true
            body = String(body.dropFirst(4))
        }
        let indentLevel = min(3, spaces / 2)
        return MarkdownListItem(text: body, indentLevel: indentLevel, checkbox: checkbox)
    }

    private static func parseOrderedListItem(_ line: String) -> MarkdownOrderedListItem? {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces <= 8 else { return nil }
        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 9, let number = Int(digits) else { return nil }
        let afterDigits = rest.dropFirst(digits.count)
        guard let delimiter = afterDigits.first, delimiter == "." || delimiter == ")" else { return nil }
        let afterDelimiter = afterDigits.dropFirst()
        guard let sep = afterDelimiter.first, sep == " " || sep == "\t" else { return nil }
        let body = String(afterDelimiter.dropFirst()).trimmingCharacters(in: .whitespaces)
        let indentLevel = min(3, spaces / 2)
        return MarkdownOrderedListItem(number: number, text: body, indentLevel: indentLevel)
    }

    private static func isListContinuationLine(_ line: String) -> Bool {
        let (spaces, rest) = leadingIndentWidth(line)
        guard spaces >= 2, !rest.isEmpty else { return false }
        return parseFenceOpen(line) == nil
            && parseHeading(line) == nil
            && !isBlockquoteLine(line)
            && !isHorizontalRule(line)
            && parseUnorderedListItem(line) == nil
            && parseOrderedListItem(line) == nil
    }

    // MARK: - Pipe Tables

    private static func parseTableHeaderAndSeparator(
        headerLine: String,
        separatorLine: String
    ) -> (headers: [String], alignments: [MarkdownTableAlignment])? {
        guard headerLine.contains("|"), separatorLine.contains("|") else { return nil }
        let headers = splitTableRow(headerLine)
        let separatorCells = splitTableRow(separatorLine)
        guard !headers.isEmpty, !separatorCells.isEmpty else { return nil }
        if headers.count == 1 && !(headerLine.trimmingCharacters(in: .whitespaces).hasPrefix("|") && headerLine.trimmingCharacters(in: .whitespaces).hasSuffix("|")) {
            return nil
        }

        var alignments: [MarkdownTableAlignment] = []
        for rawCell in separatorCells {
            let cell = rawCell.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            let startsColon = cell.hasPrefix(":")
            let endsColon = cell.hasSuffix(":")
            let inner = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !inner.isEmpty, inner.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }

        guard alignments.count == headers.count else { return nil }
        return (headers, alignments)
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func normalizeTableCells(_ cells: [String], columnCount: Int) -> [String] {
        if cells.count == columnCount { return cells }
        if cells.count > columnCount { return Array(cells.prefix(columnCount)) }
        return cells + Array(repeating: "", count: columnCount - cells.count)
    }
}

// MARK: - SwiftUI Views

struct MarkdownPassageView: View {
    let text: String
    let highlightQuery: String

    private var blocks: [MarkdownBlock] {
        MarkdownReaderSupport.parseBlocks(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, highlightQuery: highlightQuery, isFirst: index == 0)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let highlightQuery: String
    let isFirst: Bool

    var body: some View {
        switch block {
        case .heading(let level, let text):
            headingView(level: level, text: text)

        case .paragraph(let text):
            Text(MarkdownReaderSupport.renderedInline(text, query: highlightQuery, fontSize: 12.5))
                .font(.system(size: 12.5))
                .lineSpacing(4.5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .codeBlock(let language, let code):
            codeBlockView(language: language, code: code)

        case .unorderedList(let items):
            unorderedListView(items: items)

        case .orderedList(let items):
            orderedListView(items: items)

        case .blockquote(let innerBlocks):
            blockquoteView(blocks: innerBlocks)

        case .horizontalRule:
            Divider()
                .padding(.vertical, 4)

        case .table(let headers, let alignments, let rows):
            tableView(headers: headers, alignments: alignments, rows: rows)
        }
    }

    private func headingView(level: Int, text: String) -> some View {
        let style = headingStyle(for: level)
        return Text(MarkdownReaderSupport.renderedInline(
            text,
            query: highlightQuery,
            fontSize: style.size,
            baseWeight: style.weight
        ))
        .font(.system(size: style.size, weight: style.weight))
        .foregroundStyle(style.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, isFirst ? 0 : style.topPadding)
    }

    private func headingStyle(for level: Int) -> (size: CGFloat, weight: Font.Weight, muted: Bool, topPadding: CGFloat) {
        switch level {
        case 1: return (16.5, .bold, false, 4)
        case 2: return (15, .semibold, false, 4)
        case 3: return (13.5, .semibold, false, 3)
        case 4: return (13, .semibold, false, 2)
        case 5: return (12.5, .semibold, true, 2)
        default: return (12, .semibold, true, 2)
        }
    }

    private func codeBlockView(language: String?, code: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, !language.isEmpty {
                HStack {
                    Text(language)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.035))

                Divider()
                    .opacity(0.6)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                Text(SearchHighlight.highlightedCode(code, query: highlightQuery, fontSize: 11.5))
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Palette.line, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func unorderedListView(items: [MarkdownListItem]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if let checked = item.checkbox {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 11.5))
                            .foregroundStyle(checked ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
                    } else {
                        Text(item.indentLevel > 0 ? "◦" : "•")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }

                    Text(MarkdownReaderSupport.renderedInline(item.text, query: highlightQuery, fontSize: 12.5))
                        .font(.system(size: 12.5))
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.indentLevel) * 14)
            }
        }
    }

    private func orderedListView(items: [MarkdownOrderedListItem]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(item.number).")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 18, alignment: .trailing)

                    Text(MarkdownReaderSupport.renderedInline(item.text, query: highlightQuery, fontSize: 12.5))
                        .font(.system(size: 12.5))
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.indentLevel) * 14)
            }
        }
    }

    private func blockquoteView(blocks: [MarkdownBlock]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, innerBlock in
                MarkdownBlockView(block: innerBlock, highlightQuery: highlightQuery, isFirst: index == 0)
            }
        }
        .foregroundStyle(Color.primary.opacity(0.82))
        .padding(.vertical, 6)
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Palette.accent.opacity(0.45))
                .frame(width: 3)
        }
    }

    private func tableView(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]]
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIndex, header in
                        let align = colIndex < alignments.count ? alignments[colIndex] : .leading
                        Text(MarkdownReaderSupport.renderedInline(
                            header,
                            query: highlightQuery,
                            fontSize: 11.5,
                            baseWeight: .semibold
                        ))
                        .font(.system(size: 11.5, weight: .semibold))
                        .multilineTextAlignment(align.textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: align.frameAlignment)
                    }
                }
                .background(Color.primary.opacity(0.05))

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    Divider()
                        .gridCellUnsizedAxes(.horizontal)

                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIndex, cell in
                            let align = colIndex < alignments.count ? alignments[colIndex] : .leading
                            Text(MarkdownReaderSupport.renderedInline(
                                cell,
                                query: highlightQuery,
                                fontSize: 11.5
                            ))
                            .font(.system(size: 11.5))
                            .multilineTextAlignment(align.textAlignment)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: align.frameAlignment)
                        }
                    }
                    .background(rowIndex % 2 == 1 ? Color.primary.opacity(0.02) : .clear)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Palette.line, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }
}

struct MarkdownModeToggle: View {
    @Binding var mode: MarkdownRenderMode

    var body: some View {
        HStack(spacing: 2) {
            toggleButton(title: "Rendered", target: .rendered)
            toggleButton(title: "Raw", target: .raw)
        }
        .padding(2)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Palette.line, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Markdown display mode")
    }

    private func toggleButton(title: String, target: MarkdownRenderMode) -> some View {
        let isSelected = mode == target
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                mode = target
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    isSelected ? Palette.paper : .clear,
                    in: RoundedRectangle(cornerRadius: 4.5)
                )
                .shadow(color: isSelected ? .black.opacity(0.08) : .clear, radius: 1, y: 0.5)
        }
        .buttonStyle(.plain)
        .help(target == .rendered ? "Show rendered Markdown" : "Show raw Markdown source")
    }
}
