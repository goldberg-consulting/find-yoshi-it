import SwiftUI
import XCTest
@testable import FindAnythingApp

final class MarkdownReaderTests: XCTestCase {
    // MARK: - Markdown File Detection

    func testMarkdownExtensionAndFileDetection() {
        for ext in ["md", "markdown", "mdown", "mkd", "mdx", "MD", "Markdown", "MDX", ".md", " .mdx "] {
            XCTAssertTrue(
                MarkdownReaderSupport.isMarkdownExtension(ext),
                "Expected '\(ext)' to be detected as Markdown"
            )
        }

        for ext in ["txt", "pdf", "swift", "html", "rtf", "csv", "json", "docx", ""] {
            XCTAssertFalse(
                MarkdownReaderSupport.isMarkdownExtension(ext),
                "Did not expect '\(ext)' to be detected as Markdown"
            )
        }

        // Filename fallback works when fileExtension is empty.
        XCTAssertTrue(MarkdownReaderSupport.isMarkdownFile(fileExtension: "", filename: "README.md"))
        XCTAssertTrue(MarkdownReaderSupport.isMarkdownFile(fileExtension: "", filename: "guide.MDX"))
        XCTAssertFalse(MarkdownReaderSupport.isMarkdownFile(fileExtension: "", filename: "notes.txt"))

        // Folders are never treated as Markdown files even if their name ends in .md.
        XCTAssertFalse(MarkdownReaderSupport.isMarkdownFile(fileExtension: "md", filename: "notes.md", isFolder: true))
    }

    // MARK: - Block Parsing

    func testParsesHeadingsLevelsOneThroughSixAndIgnoresNonHeadings() {
        let input = """
        # Title One
        ## Section Two ##
        ### Level Three
        #### Level Four
        ##### Level Five
        ###### Level Six
        #hashtag is a paragraph
        ####### seven hashes is a paragraph
        """

        let blocks = MarkdownReaderSupport.parseBlocks(input)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Title One"),
            .heading(level: 2, text: "Section Two"),
            .heading(level: 3, text: "Level Three"),
            .heading(level: 4, text: "Level Four"),
            .heading(level: 5, text: "Level Five"),
            .heading(level: 6, text: "Level Six"),
            .paragraph(text: "#hashtag is a paragraph\n####### seven hashes is a paragraph")
        ])
    }

    func testParsesFencedCodeBlocksWithLanguageIndentationAndUnclosedChunk() {
        let input = """
        Intro line:
        ```swift
        func greet(_ name: String) -> String {
            return "Hello, \\(name)"
        }
        ```

        ~~~json
        {"ok": true}
        ~~~

        ```python
        def truncated_passage():
            return 42
        """

        let blocks = MarkdownReaderSupport.parseBlocks(input)
        XCTAssertEqual(blocks, [
            .paragraph(text: "Intro line:"),
            .codeBlock(
                language: "swift",
                code: "func greet(_ name: String) -> String {\n    return \"Hello, \\(name)\"\n}"
            ),
            .codeBlock(language: "json", code: "{\"ok\": true}"),
            .codeBlock(language: "python", code: "def truncated_passage():\n    return 42")
        ])
    }

    func testParsesUnorderedAndOrderedListsWithTasksIndentationAndContinuations() {
        let input = """
        - First item
          continued on next line
          - Nested bullet
        * [ ] Pending task
        + [x] Completed task

        1. Step one
           extra detail
        2) Step two
        """

        let blocks = MarkdownReaderSupport.parseBlocks(input)
        XCTAssertEqual(blocks, [
            .unorderedList(items: [
                MarkdownListItem(text: "First item\ncontinued on next line", indentLevel: 0, checkbox: nil),
                MarkdownListItem(text: "Nested bullet", indentLevel: 1, checkbox: nil),
                MarkdownListItem(text: "Pending task", indentLevel: 0, checkbox: false),
                MarkdownListItem(text: "Completed task", indentLevel: 0, checkbox: true)
            ]),
            .orderedList(items: [
                MarkdownOrderedListItem(number: 1, text: "Step one\nextra detail", indentLevel: 0),
                MarkdownOrderedListItem(number: 2, text: "Step two", indentLevel: 0)
            ])
        ])
    }

    func testParsesBlockquotesNestedBlocksAndHorizontalRules() {
        let input = """
        > ### Quoted heading
        > First quote line
        > > Nested quote
        ---
        * * *
        ___
        """

        let blocks = MarkdownReaderSupport.parseBlocks(input)
        XCTAssertEqual(blocks, [
            .blockquote(blocks: [
                .heading(level: 3, text: "Quoted heading"),
                .paragraph(text: "First quote line"),
                .blockquote(blocks: [
                    .paragraph(text: "Nested quote")
                ])
            ]),
            .horizontalRule,
            .horizontalRule,
            .horizontalRule
        ])
    }

    func testParsesPipeTablesWithAlignmentsEscapedPipesAndNormalizedRows() {
        let input = """
        | Metric | Q1 | Notes |
        | :--- | ---: | :---: |
        | Revenue | $12M | Strong \\| steady |
        | Margin | 42% |
        """

        let blocks = MarkdownReaderSupport.parseBlocks(input)
        XCTAssertEqual(blocks, [
            .table(
                headers: ["Metric", "Q1", "Notes"],
                alignments: [.leading, .trailing, .center],
                rows: [
                    ["Revenue", "$12M", "Strong | steady"],
                    ["Margin", "42%", ""]
                ]
            )
        ])
    }

    func testPreservesParagraphNewlinesAndNormalizesCRLF() {
        let input = "Line one\r\nLine two\r\n\r\nSecond paragraph"
        let blocks = MarkdownReaderSupport.parseBlocks(input)
        XCTAssertEqual(blocks, [
            .paragraph(text: "Line one\nLine two"),
            .paragraph(text: "Second paragraph")
        ])
    }

    // MARK: - Inline Markdown Rendering & Query Highlighting

    func testRendersInlineMarkdownFormattingAndLinks() {
        let rendered = MarkdownReaderSupport.renderedInline(
            "Use **bold**, *italic*, ~~old~~, `inlineCode`, and [Trove Docs](https://example.com/docs).\nNext line.",
            query: "",
            fontSize: 12.5
        )

        let plain = String(rendered.characters)
        XCTAssertEqual(plain, "Use bold, italic, old, inlineCode, and Trove Docs.\nNext line.")

        var sawBold = false
        var sawItalic = false
        var sawStrikethrough = false
        var sawCode = false
        var linkURL: URL?

        for run in rendered.runs {
            let text = String(rendered[run.range].characters)
            if text == "bold", run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                sawBold = true
            }
            if text == "italic", run.inlinePresentationIntent?.contains(.emphasized) == true {
                sawItalic = true
            }
            if text == "old", run.inlinePresentationIntent?.contains(.strikethrough) == true {
                sawStrikethrough = true
            }
            if text == "inlineCode", run.inlinePresentationIntent?.contains(.code) == true {
                sawCode = true
                XCTAssertNotNil(run.backgroundColor, "Inline code should have tinted pill background")
            }
            if text == "Trove Docs", let url = run.link {
                linkURL = url
            }
        }

        XCTAssertTrue(sawBold)
        XCTAssertTrue(sawItalic)
        XCTAssertTrue(sawStrikethrough)
        XCTAssertTrue(sawCode)
        XCTAssertEqual(linkURL, URL(string: "https://example.com/docs"))
    }

    func testInlineMarkdownPreservesQueryHighlightingIncludingTwoCharTermsAndFormatting() {
        let rendered = MarkdownReaderSupport.renderedInline(
            "Our **Q1** *AI* roadmap uses `Go` for Café [Trove](https://example.com) and **hel**lo.",
            query: "AI Q1 Go a cafe Trove hello",
            fontSize: 12.5
        )

        var highlightedChunks: [String] = []
        var highlightedBold = false
        var highlightedItalic = false
        var highlightedCode = false
        var highlightedLink: URL?

        for run in rendered.runs {
            let text = String(rendered[run.range].characters)
            let isHighlighted = run.backgroundColor == Palette.accent.opacity(0.14) && run.foregroundColor == Palette.accent
            if isHighlighted {
                highlightedChunks.append(text)
                if text == "Q1", run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                    highlightedBold = true
                }
                if text == "AI", run.inlinePresentationIntent?.contains(.emphasized) == true {
                    highlightedItalic = true
                }
                if text == "Go", run.inlinePresentationIntent?.contains(.code) == true {
                    highlightedCode = true
                }
                if text == "Trove", let link = run.link {
                    highlightedLink = link
                }
            }
        }

        // 1-character term "a" is skipped; >= 2-char terms and cross-run "hello" are highlighted.
        XCTAssertTrue(highlightedChunks.contains("Q1"))
        XCTAssertTrue(highlightedChunks.contains("AI"))
        XCTAssertTrue(highlightedChunks.contains("Go"))
        XCTAssertTrue(highlightedChunks.contains("Café"))
        XCTAssertTrue(highlightedChunks.contains("Trove"))
        // "hello" spans a bold/normal run boundary -> highlighted as "hel" + "lo".
        XCTAssertTrue(highlightedChunks.contains("hel"))
        XCTAssertTrue(highlightedChunks.contains("lo"))
        XCTAssertFalse(highlightedChunks.contains("a"))

        XCTAssertTrue(highlightedBold, "Bold intent should be preserved on highlighted bold text")
        XCTAssertTrue(highlightedItalic, "Italic intent should be preserved on highlighted italic text")
        XCTAssertTrue(highlightedCode, "Inline code intent should be preserved on highlighted inline code")
        XCTAssertEqual(highlightedLink, URL(string: "https://example.com"), "Link URL should remain clickable when highlighted")
    }

    func testCodeBlockHighlightingHighlightsMatchedTerms() {
        let code = "let target = \"Q1 AI launch\"\nprint(target)"
        let highlighted = SearchHighlight.highlightedCode(code, query: "AI Q1 target", fontSize: 11.5)

        var matched: [String] = []
        for run in highlighted.runs where run.foregroundColor == Palette.accent {
            matched.append(String(highlighted[run.range].characters))
            XCTAssertNotNil(run.backgroundColor)
        }
        XCTAssertEqual(matched, ["target", "Q1", "AI", "target"])
    }

    func testMalformedInlineMarkdownFallsBackGracefullyAndKeepsHighlights() {
        let malformed = "Unclosed **bold and `code and [broken link(https://example.com for Q1 AI"
        let rendered = MarkdownReaderSupport.renderedInline(malformed, query: "Q1 AI broken", fontSize: 12.5)

        let plain = String(rendered.characters)
        XCTAssertTrue(plain.contains("Unclosed"))
        XCTAssertTrue(plain.contains("broken link"))
        XCTAssertTrue(plain.contains("Q1"))
        XCTAssertTrue(plain.contains("AI"))

        let highlightedTerms = rendered.runs
            .filter { $0.foregroundColor == Palette.accent && $0.backgroundColor == Palette.accent.opacity(0.14) }
            .map { String(rendered[$0.range].characters) }
        XCTAssertEqual(highlightedTerms, ["broken", "Q1", "AI"])

        // Verify explicit parser-throw fallback path returns plain text with highlights intact.
        enum MockParseError: Error { case invalid }
        let fallback = MarkdownReaderSupport.renderedInline(
            "Fallback **text** for Q1",
            query: "Q1",
            fontSize: 12.5,
            parser: { _ in throw MockParseError.invalid }
        )
        XCTAssertEqual(String(fallback.characters), "Fallback **text** for Q1")
        let fallbackHighlighted = fallback.runs
            .filter { $0.foregroundColor == Palette.accent }
            .map { String(fallback[$0.range].characters) }
        XCTAssertEqual(fallbackHighlighted, ["Q1"])
    }
}
