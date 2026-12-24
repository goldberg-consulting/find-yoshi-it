import AppKit
import CoreText
import ImageIO
import PDFKit
import XCTest
import zlib
@testable import FindAnythingCore

final class ExtractionTests: XCTestCase {
    private var temporaryDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("extraction-tests-\(UUID().uuidString)", isDirectory: true) }

    func test_markdown_when_headingsChange_expects_originalLineCoordinates() throws {
        try withDirectory { directory in
            let url = try write("# Decisions\nWe rejected the old database.\n\n## Replacement\nUse SQLite for the catalog.\n", name: "decision.md", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.count, 2)
            XCTAssertEqual(result.passages[0].line, 1)
            XCTAssertTrue(result.passages[0].location.contains("Decisions"))
            XCTAssertEqual(result.passages[1].line, 4)
            XCTAssertTrue(result.passages[1].location.contains("lines 4-5"))
            XCTAssertTrue(result.passages[1].text.contains("SQLite"))
        }
    }

    func test_longLine_when_chunked_expects_boundedPassagesOnSameSourceLine() throws {
        try withDirectory { directory in
            let url = try write(String(repeating: "x", count: 2_500), name: "long.txt", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.passages.map(\.text.count), [900, 900, 900])
            XCTAssertEqual(result.passages.map(\.line), [1, 1, 1])
            XCTAssertEqual(result.status, .indexed)
        }
    }

    func test_csv_when_quotedFieldsSpanLines_expects_cellsAndPhysicalLines() throws {
        try withDirectory { directory in
            let csv = "name,notes\r\nAlpha,\"first line\r\nsecond, \"\"quoted\"\" line\"\r\nBeta,done\r\n"
            let url = try write(csv, name: "items.csv", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.count, 1)
            let block = try XCTUnwrap(result.passages.first)
            XCTAssertEqual(block.sheet, "CSV")
            XCTAssertEqual(block.line, 2)
            XCTAssertEqual(block.cell, "A2:B3")
            XCTAssertTrue(block.text.contains("name | notes"))
            XCTAssertTrue(block.text.contains("second, \"quoted\" line"))
            XCTAssertTrue(block.text.contains("Beta"))
            let duplicate = try write(csv, name: "other-name.csv", in: directory)
            let duplicateResult = try DocumentExtractor().extract(url: duplicate, performOCR: false)
            XCTAssertEqual(duplicateResult.passages, result.passages, "Content-deduplicated coordinates must not retain another file's name.")
        }
    }

    func test_csv_when_quoteIsUnterminated_expects_partialCoverage() throws {
        try withDirectory { directory in
            let url = try write("name,notes\nAlpha,\"unterminated", name: "broken.csv", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .partial)
            XCTAssertEqual(result.passages.count, 1)
            XCTAssertTrue(result.passages[0].text.contains("name | notes"))
            XCTAssertTrue(result.detail?.contains("not terminated") == true)
        }
    }

    func test_docx_when_runsAndParagraphsExist_expects_orderedParagraphs() throws {
        try withDirectory { directory in
            let xml = """
            <w:document xmlns:w="urn:word"><w:body>
            <w:p><w:r><w:t>Database </w:t></w:r><w:r><w:t>decision</w:t></w:r></w:p>
            <w:p/>
            <w:p><w:r><w:t>Use SQLite</w:t><w:tab/><w:t>for metadata.</w:t></w:r></w:p>
            </w:body></w:document>
            """
            let url = try archive([("word/document.xml", xml)], name: "decision.docx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.text), ["Database decision", "Use SQLite\tfor metadata."])
            XCTAssertEqual(result.passages.map(\.location), ["Paragraph 1", "Paragraph 3"])
        }
    }

    func test_docx_when_textBoxNestsParagraphs_expects_outerTextAndDocumentOrderPreserved() throws {
        try withDirectory { directory in
            let xml = "<document><p><r><t>Outer before </t><drawing><txbxContent><p><r><t>Inner text</t></r></p></txbxContent></drawing><t>outer after</t></r></p></document>"
            let url = try archive([("word/document.xml", xml), ("word/header1.xml", "<header><p><t>Decision header</t></p></header>")], name: "nested.docx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.text), ["Outer before outer after", "Inner text", "Decision header"])
            XCTAssertEqual(result.passages.map(\.location), ["Paragraph 1", "Paragraph 2", "header1 · paragraph 1"])
        }
    }

    func test_office_when_embeddedObjectExists_expects_explicitPartialCoverage() throws {
        try withDirectory { directory in
            let url = try archive([("word/document.xml", "<document><p><t>Readable body</t></p></document>"), ("word/embeddings/object.bin", "embedded object")], name: "object.docx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .partial)
            XCTAssertTrue(result.passages.first?.text.contains("Readable body") == true)
            XCTAssertTrue(result.detail?.contains("Embedded images and objects") == true)
        }
    }

    func test_xlsx_when_sharedStringsAndFormulasExist_expects_sheetCellCoordinates() throws {
        try withDirectory { directory in
            let url = try archive([
                ("xl/workbook.xml", "<workbook xmlns:r=\"urn:rels\"><sheets><sheet name=\"Budget &amp; Plan\" r:id=\"r1\"/></sheets></workbook>"),
                ("xl/_rels/workbook.xml.rels", "<Relationships><Relationship Id=\"r1\" Target=\"worksheets/sheet1.xml\"/></Relationships>"),
                ("xl/sharedStrings.xml", "<sst><si><r><t>Database</t></r><r><t> migration</t></r></si></sst>"),
                ("xl/worksheets/sheet1.xml", "<worksheet><sheetData><row r=\"2\"><c r=\"A2\" t=\"s\"><v>0</v></c><c r=\"B2\" t=\"inlineStr\"><is><t>Approved</t></is></c><c r=\"C2\"><f>SUM(D2:E2)</f><v>1200</v></c></row></sheetData></worksheet>")
            ], name: "budget.xlsx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.cell), ["A2:C2"])
            XCTAssertTrue(result.passages.allSatisfy { $0.sheet == "Budget & Plan" })
            XCTAssertTrue(result.passages[0].text.contains("Database migration"))
            XCTAssertTrue(result.passages[0].text.contains("Approved"))
            XCTAssertTrue(result.passages[0].text.contains("SUM(D2:E2)"))
            XCTAssertTrue(result.passages[0].text.contains("1200"))
        }
    }

    func test_pptx_when_relationshipOrderDiffersFromFilenames_expects_correctSlideNumbers() throws {
        try withDirectory { directory in
            let url = try archive([
                ("ppt/presentation.xml", "<p:presentation xmlns:p=\"urn:ppt\" xmlns:r=\"urn:rels\"><p:sldIdLst><p:sldId r:id=\"r2\"/><p:sldId r:id=\"r1\"/></p:sldIdLst></p:presentation>"),
                ("ppt/_rels/presentation.xml.rels", "<Relationships><Relationship Id=\"r1\" Target=\"slides/slide1.xml\"/><Relationship Id=\"r2\" Target=\"slides/slide2.xml\"/></Relationships>"),
                ("ppt/slides/slide1.xml", "<slide xmlns:a=\"urn:drawing\"><a:p><a:r><a:t>Second in presentation</a:t></a:r></a:p></slide>"),
                ("ppt/slides/slide2.xml", "<slide xmlns:a=\"urn:drawing\"><a:p><a:r><a:t>First in presentation</a:t></a:r></a:p></slide>")
            ], name: "slides.pptx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.text), ["First in presentation", "Second in presentation"])
            XCTAssertEqual(result.passages.map(\.page), [1, 2])
            XCTAssertEqual(result.passages.map(\.location), ["Slide 1", "Slide 2"])
        }
    }

    func test_html_when_remoteResourcesAndScriptsExist_expects_localReadableTextOnly() throws {
        try withDirectory { directory in
            let url = try write("<html><head><title>Hidden title</title><style>secret css</style></head><body><h1>Decision &amp; outcome</h1><script>secret code</script><img src='https://example.invalid/tracker'><p>Use &#83;QLite.</p></body></html>", name: "page.html", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            let text = result.passages.map(\.text).joined()
            XCTAssertEqual(result.status, .indexed)
            XCTAssertTrue(text.contains("Decision & outcome"))
            XCTAssertTrue(text.contains("SQLite"))
            XCTAssertFalse(text.contains("secret"))
            XCTAssertFalse(text.contains("tracker"))
            XCTAssertFalse(text.contains("Hidden title"))
            XCTAssertNil(result.passages.first?.line)
        }
    }

    func test_html_when_scriptContainsLessThan_expects_followingVisibleTextPreserved() throws {
        try withDirectory { directory in
            let url = try write("<script>if (a < b) foo();</script><!-- hidden > text --><p>Visible decision</p>", name: "script.html", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.text).joined(), "Visible decision")
        }
    }

    func test_rtf_when_formattedTextExists_expects_plainContent() throws {
        try withDirectory { directory in
            let url = try write("{\\rtf1\\ansi Database \\b decision\\b0 .}", name: "note.rtf", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertTrue(result.passages.first?.text.contains("Database decision") == true)
        }
    }

    func test_pdf_when_textPagesExist_expects_oneBasedPageLocations() throws {
        try withDirectory { directory in
            let url = try pdf(pages: ["First database decision", "Second SQLite rationale"], in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.page), [1, 2])
            XCTAssertTrue(result.passages[1].text.contains("SQLite rationale"))
            XCTAssertEqual(result.passages[1].location, "Page 2")
        }
    }

    func test_pdf_when_pageHasNoTextAndOCRDisabled_expects_needsOCR() throws {
        try withDirectory { directory in
            let url = try pdf(pages: [""], in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .needsOCR)
            XCTAssertTrue(result.passages.isEmpty)
        }
    }

    func test_image_when_OCREnabled_expects_locallyRecognizedText() throws {
        try withDirectory { directory in
            let image = try recognitionImage()
            let url = directory.appendingPathComponent("scan.png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            XCTAssertEqual(try DocumentExtractor().extract(url: url, performOCR: false).status, .needsOCR)
            let result = try DocumentExtractor().extract(url: url, performOCR: true)
            XCTAssertEqual(result.status, .indexed, result.detail ?? "")
            XCTAssertTrue(result.passages.map(\.text).joined().contains("DATABASE DECISION"))
            XCTAssertEqual(result.passages.first?.location, "Image · OCR")
        }
    }

    func test_pdf_when_imageBodyHasEmbeddedHeader_expects_OCRFindsBodyAndKeepsPage() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("mixed.pdf")
            let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 50, y: 740)
            let header = NSAttributedString(string: "Embedded header", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 16, nil)
            ])
            CTLineDraw(CTLineCreateWithAttributedString(header), context)
            context.draw(try recognitionImage(), in: CGRect(x: 50, y: 300, width: 512, height: 128))
            context.endPDFPage()
            context.closePDF()
            let firstPass = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(firstPass.status, .needsOCR)
            XCTAssertTrue(firstPass.passages.first?.text.contains("Embedded header") == true)
            let result = try DocumentExtractor().extract(url: url, performOCR: true)
            XCTAssertEqual(result.status, .indexed, result.detail ?? "")
            XCTAssertTrue(result.passages.map(\.text).joined().contains("DATABASE DECISION"))
            XCTAssertTrue(result.passages.allSatisfy { $0.page == 1 })
        }
    }

    func test_pptx_when_slideRelationshipIsMissing_expects_laterSlideCoordinatesStayCorrect() throws {
        try withDirectory { directory in
            let url = try archive([
                ("ppt/presentation.xml", "<presentation xmlns:r=\"urn:rels\"><sldIdLst><sldId r:id=\"missing\"/><sldId r:id=\"r2\"/></sldIdLst></presentation>"),
                ("ppt/_rels/presentation.xml.rels", "<Relationships><Relationship Id=\"r2\" Target=\"slides/slide2.xml\"/></Relationships>"),
                ("ppt/slides/slide2.xml", "<slide><p><t>Still slide two</t></p></slide>")
            ], name: "partial.pptx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .partial)
            XCTAssertEqual(result.passages.first?.page, 2)
            XCTAssertEqual(result.passages.first?.location, "Slide 2")
        }
    }

    func test_pdf_when_passwordProtected_expects_locked() throws {
        try withDirectory { directory in
            let original = try pdf(pages: ["Private content"], in: directory)
            let document = try XCTUnwrap(PDFDocument(url: original))
            let locked = directory.appendingPathComponent("locked.pdf")
            XCTAssertTrue(document.write(to: locked, withOptions: [.ownerPasswordOption: "owner-secret", .userPasswordOption: "user-secret"]))
            let result = try DocumentExtractor().extract(url: locked, performOCR: false)
            XCTAssertEqual(result.status, .locked)
            XCTAssertTrue(result.passages.isEmpty)
        }
    }

    func test_oversizedFile_when_sparseTextExceedsLimit_expects_failedWithReason() throws {
        try withDirectory { directory in
            let url = try write("", name: "large.txt", in: directory)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 65 * 1_024 * 1_024)
            try handle.close()
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .failed)
            XCTAssertTrue(result.detail?.contains("64 MiB") == true)
        }
    }

    func test_officeXML_when_externalEntityDeclared_expects_failedWithoutExpansion() throws {
        try withDirectory { directory in
            let xml = "<!DOCTYPE doc [<!ENTITY file SYSTEM 'file:///etc/passwd'>]><doc><p><t>&file;</t></p></doc>"
            let url = try archive([("word/document.xml", xml)], name: "entity.docx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .failed)
            XCTAssertTrue(result.passages.isEmpty)
            XCTAssertTrue(result.detail?.contains("entities") == true)
        }
    }

    func test_officeArchive_when_corrupt_expects_failedCoverage() throws {
        try withDirectory { directory in
            let url = try write("This is not a ZIP file", name: "broken.docx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .failed)
            XCTAssertFalse(result.detail?.isEmpty ?? true)
        }
    }

    func test_extraction_when_taskAlreadyCancelled_expects_cancellationPropagates() async throws {
        let directory = temporaryDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try write("Database decision", name: "note.txt", in: directory)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try DocumentExtractor().extract(url: url, performOCR: false)
        }
        do { _ = try await task.value; XCTFail("Expected CancellationError") }
        catch is CancellationError {}
    }

    func test_passageBuilder_splitsOnBoundariesWithOverlapWithoutCuttingWords() {
        let paragraphs = (0..<8).map { idx in
            "Paragraph \(idx) discusses reliable distributed storage, query planning, and incremental indexing across local disks. " +
            "Each sentence preserves complete terminology like architecture\(idx) and verification\(idx) for accurate search retrieval."
        }.joined(separator: "\n\n")
        var builder = PassageBuilder()
        builder.append(paragraphs, location: "Page 1", page: 1)
        XCTAssertGreaterThanOrEqual(builder.passages.count, 3)
        for passage in builder.passages {
            XCTAssertLessThanOrEqual(passage.text.count, 900)
        }
        // Verify consecutive passages share overlapping whole words and never chop a word mid-token.
        let sourceWords = Set(paragraphs.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        for (idx, passage) in builder.passages.enumerated() {
            let tokens = passage.text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            if let first = tokens.first { XCTAssertTrue(sourceWords.contains(first), "Unexpected partial leading word '\(first)' in chunk \(idx)") }
            if let last = tokens.last { XCTAssertTrue(sourceWords.contains(last), "Unexpected partial trailing word '\(last)' in chunk \(idx)") }
            if idx + 1 < builder.passages.count {
                let nextText = builder.passages[idx + 1].text
                let tailSuffix = String(passage.text.suffix(60))
                let tailTokens = tailSuffix.split(separator: " ").map(String.init).filter { $0.count >= 4 }
                XCTAssertTrue(tailTokens.contains { nextText.contains($0) }, "Expected ~100-char overlap between chunks \(idx) and \(idx + 1)")
            }
        }
    }

    func test_rowChunkedCSV_repeatsColumnHeadersAcrossBlocks() throws {
        try withDirectory { directory in
            var lines = ["Department,Owner,Notes"]
            for row in 1...60 {
                lines.append("Dept\(row),Owner\(row),Quarterly budget review item number \(row) with unique marker csvrow\(row)token")
            }
            let url = try write(lines.joined(separator: "\n"), name: "ledger.csv", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertGreaterThan(result.passages.count, 2)
            XCTAssertLessThan(result.passages.count, 25, "Rows should be grouped into blocks instead of 1 passage per cell")
            XCTAssertTrue(result.passages.allSatisfy { $0.text.contains("Department | Owner | Notes") })
            let combined = result.passages.map(\.text).joined(separator: "\n")
            XCTAssertTrue(combined.contains("csvrow1token"))
            XCTAssertTrue(combined.contains("csvrow60token"))
        }
    }

    func test_rowChunkedXLSX_repeatsColumnHeadersAcrossBlocks() throws {
        try withDirectory { directory in
            var rowsXML = "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>Account</t></is></c><c r=\"B1\" t=\"inlineStr\"><is><t>Category</t></is></c><c r=\"C1\" t=\"inlineStr\"><is><t>Description</t></is></c></row>"
            for r in 2...50 {
                rowsXML += "<row r=\"\(r)\"><c r=\"A\(r)\" t=\"inlineStr\"><is><t>ACCT-\(r)</t></is></c><c r=\"B\(r)\" t=\"inlineStr\"><is><t>Operations</t></is></c><c r=\"C\(r)\" t=\"inlineStr\"><is><t>Monthly expense detail for item xlsxrow\(r)marker</t></is></c></row>"
            }
            let url = try archive([
                ("xl/workbook.xml", "<workbook xmlns:r=\"urn:rels\"><sheets><sheet name=\"Expenses\" r:id=\"r1\"/></sheets></workbook>"),
                ("xl/_rels/workbook.xml.rels", "<Relationships><Relationship Id=\"r1\" Target=\"worksheets/sheet1.xml\"/></Relationships>"),
                ("xl/worksheets/sheet1.xml", "<worksheet><sheetData>\(rowsXML)</sheetData></worksheet>")
            ], name: "expenses.xlsx", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertGreaterThan(result.passages.count, 2)
            XCTAssertLessThan(result.passages.count, 25)
            XCTAssertTrue(result.passages.allSatisfy { $0.text.contains("Account | Category | Description") })
            let combined = result.passages.map(\.text).joined(separator: "\n")
            XCTAssertTrue(combined.contains("xlsxrow2marker"))
            XCTAssertTrue(combined.contains("xlsxrow50marker"))
        }
    }

    func test_inProcessZIP_extractsDeflatedArchiveAndRejectsBadChecksum() throws {
        try withDirectory { directory in
            let entries = [
                ("word/document.xml", "<w:document xmlns:w=\"urn:word\"><w:body><w:p><w:r><w:t>Deflated in-process decompression verified cleanly.</w:t></w:r></w:p></w:body></w:document>"),
                ("word/header1.xml", "<header><p><t>Header text from deflated entry</t></p></header>")
            ]
            let url = try deflatedArchive(entries, name: "deflated.docx", in: directory)
            let fileResult = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(fileResult.status, .indexed)
            XCTAssertEqual(fileResult.passages.map(\.text), [
                "Deflated in-process decompression verified cleanly.",
                "Header text from deflated entry"
            ])
            // Also verify direct in-memory extraction path produces identical passages.
            let raw = try Data(contentsOf: url)
            let memoryResult = try DocumentExtractor().extract(data: raw, fileName: "deflated.docx", performOCR: false)
            XCTAssertEqual(memoryResult.passages, fileResult.passages)

            // Corrupt a byte inside the compressed payload so CRC32 check fails.
            var corrupted = raw
            let corruptIndex = min(corrupted.count - 1, 30 + "word/document.xml".utf8.count + 2)
            corrupted[corruptIndex] ^= 0xFF
            let corruptURL = directory.appendingPathComponent("corrupt-crc.docx")
            try corrupted.write(to: corruptURL)
            let corruptResult = try DocumentExtractor().extract(url: corruptURL, performOCR: false)
            XCTAssertEqual(corruptResult.status, .failed)
        }
    }

    func test_pdf_textRichPageWithEmbeddedImage_skipsOCR() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("text-with-logo.pdf")
            let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 50, y: 740)
            let body = NSAttributedString(
                string: "This PDF page has plenty of selectable body text exceeding forty characters so OCR is unnecessary.",
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 12, nil)]
            )
            CTLineDraw(CTLineCreateWithAttributedString(body), context)
            context.draw(try recognitionImage(), in: CGRect(x: 50, y: 300, width: 200, height: 50))
            context.endPDFPage()
            context.closePDF()

            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed, "Text-rich PDF pages with embedded logos/charts should not trigger OCR")
            XCTAssertTrue(result.passages.first?.text.contains("plenty of selectable body text") == true)
        }
    }

    func test_newFormats_areRegisteredInSupportedAndDocumentExtensions() {
        for ext in ["epub", "odt", "ods", "odp", "eml", "mbox"] {
            XCTAssertTrue(DocumentExtractor.supportedExtensions.contains(ext), "Missing \(ext) in DocumentExtractor.supportedExtensions")
            XCTAssertTrue(SearchPresentation.isDocument(extension: ext), "Missing \(ext) in SearchPresentation.documentExtensions")
        }
    }

    func test_epub_when_validSpineExists_expects_orderedChaptersWithTitlesAndCoordinates() throws {
        try withDirectory { directory in
            let container = """
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
            let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
              <manifest>
                <item id="ch2" href="text/Chapter%202.xhtml" media-type="application/xhtml+xml"/>
                <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="css" href="styles/book.css" media-type="text/css"/>
              </manifest>
              <spine>
                <itemref idref="ch1"/>
                <itemref idref="ch2"/>
              </spine>
            </package>
            """
            let ch1 = """
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml">
              <head><title>Book Title</title><style>.hidden { display:none; }</style></head>
              <body>
                <h1>Origins &amp; Architecture</h1>
                <script>ignoredScript()</script>
                <p>First chapter explains local search engines.</p>
              </body>
            </html>
            """
            let ch2 = """
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml">
              <head><title>Deployment Notes</title></head>
              <body>
                <p>Second chapter covers resilient offline catalogs.</p>
              </body>
            </html>
            """
            let url = try deflatedArchive([
                ("mimetype", "application/epub+zip"),
                ("META-INF/container.xml", container),
                ("OEBPS/content.opf", opf),
                ("OEBPS/text/Chapter 2.xhtml", ch2),
                ("OEBPS/text/ch1.xhtml", ch1),
                ("OEBPS/styles/book.css", "body { color: black; }")
            ], name: "handbook.epub", in: directory)

            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.count, 2)
            XCTAssertEqual(result.passages[0].page, 1)
            XCTAssertEqual(result.passages[0].location, "Chapter 1 · Origins & Architecture")
            XCTAssertTrue(result.passages[0].text.contains("First chapter explains local search engines."))
            XCTAssertFalse(result.passages[0].text.contains("ignoredScript"))
            XCTAssertEqual(result.passages[1].page, 2)
            XCTAssertEqual(result.passages[1].location, "Chapter 2 · Deployment Notes")
            XCTAssertTrue(result.passages[1].text.contains("resilient offline catalogs"))

            // Verify in-memory extraction path produces identical results.
            let memoryResult = try DocumentExtractor().extract(data: try Data(contentsOf: url), fileName: "handbook.epub", performOCR: false)
            XCTAssertEqual(memoryResult.passages, result.passages)
        }
    }

    func test_epub_when_spineChapterMissing_expects_partialWithPreservedChapterNumbers() throws {
        try withDirectory { directory in
            let container = "<container><rootfiles><rootfile full-path=\"content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
            let opf = """
            <package>
              <manifest>
                <item id="c1" href="missing.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="c1"/><itemref idref="c2"/></spine>
            </package>
            """
            let url = try archive([
                ("META-INF/container.xml", container),
                ("content.opf", opf),
                ("ch2.xhtml", "<html><body><h1>Second Chapter</h1><p>Readable text.</p></body></html>")
            ], name: "partial.epub", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .partial)
            XCTAssertEqual(result.passages.first?.page, 2)
            XCTAssertEqual(result.passages.first?.location, "Chapter 2 · Second Chapter")
        }
    }

    func test_odt_extractsParagraphsHeadingsWhitespaceAndDetectsEncryption() throws {
        try withDirectory { directory in
            let contentXML = """
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
              <office:automatic-styles><style:style xmlns:style="urn:style"/></office:automatic-styles>
              <office:body>
                <office:text>
                  <text:h text:outline-level="1">Architecture Decision</text:h>
                  <text:p>Use<text:s text:c="2"/>SQLite<text:tab/>with<text:line-break/>WAL mode.</text:p>
                </office:text>
              </office:body>
            </office:document-content>
            """
            let url = try archive([("content.xml", contentXML)], name: "decision.odt", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.text), ["Architecture Decision", "Use  SQLite\twith\nWAL mode."])
            XCTAssertEqual(result.passages.map(\.location), ["Paragraph 1", "Paragraph 2"])

            let lockedURL = try archive([
                ("META-INF/manifest.xml", "<manifest><file-entry full-path=\"content.xml\"><encryption-data/></file-entry></manifest>"),
                ("content.xml", "encrypted")
            ], name: "locked.odt", in: directory)
            let lockedResult = try DocumentExtractor().extract(url: lockedURL, performOCR: false)
            XCTAssertEqual(lockedResult.status, .locked)
        }
    }

    func test_ods_extractsSheetsHeadersFormulasAndSkipsRepeatedEmptyCells() throws {
        try withDirectory { directory in
            let contentXML = """
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
              <office:body>
                <office:spreadsheet>
                  <table:table table:name="Q4 Budget">
                    <table:table-row>
                      <table:table-cell><text:p>Category</text:p></table:table-cell>
                      <table:table-cell><text:p>Amount</text:p></table:table-cell>
                      <table:table-cell table:number-columns-repeated="1024"/>
                    </table:table-row>
                    <table:table-row>
                      <table:table-cell><text:p>Infrastructure</text:p></table:table-cell>
                      <table:table-cell table:formula="of:=SUM([.C2:.D2])" office:value="4500"><text:p>4500</text:p></table:table-cell>
                    </table:table-row>
                    <table:table-row table:number-rows-repeated="1048570">
                      <table:table-cell table:number-columns-repeated="1024"/>
                    </table:table-row>
                  </table:table>
                  <table:table table:name="Summary">
                    <table:table-row>
                      <table:table-cell><text:p>Approved by Finance</text:p></table:table-cell>
                    </table:table-row>
                  </table:table>
                </office:spreadsheet>
              </office:body>
            </office:document-content>
            """
            let url = try archive([("content.xml", contentXML)], name: "budget.ods", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.count, 2)
            XCTAssertEqual(result.passages[0].sheet, "Q4 Budget")
            XCTAssertEqual(result.passages[0].cell, "A2:B2")
            XCTAssertTrue(result.passages[0].text.contains("Category | Amount"))
            XCTAssertTrue(result.passages[0].text.contains("Infrastructure"))
            XCTAssertTrue(result.passages[0].text.contains("=SUM([.C2:.D2])"))
            XCTAssertTrue(result.passages[0].text.contains("4500"))
            XCTAssertEqual(result.passages[1].sheet, "Summary")
            XCTAssertTrue(result.passages[1].text.contains("Approved by Finance"))
        }
    }

    func test_odp_extractsSlidesAndSpeakerNotesWithCoordinates() throws {
        try withDirectory { directory in
            let contentXML = """
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0" xmlns:presentation="urn:oasis:names:tc:opendocument:xmlns:presentation:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
              <office:body>
                <office:presentation>
                  <draw:page draw:name="page1">
                    <draw:frame><draw:text-box><text:p>Quarterly Review</text:p><text:p>Indexing latency dropped 60%.</text:p></draw:text-box></draw:frame>
                    <presentation:notes><draw:frame><draw:text-box><text:p>Mention SIMD cosine benchmark.</text:p></draw:text-box></draw:frame></presentation:notes>
                  </draw:page>
                  <draw:page draw:name="page2">
                    <draw:frame><draw:text-box><text:p>Next Steps</text:p></draw:text-box></draw:frame>
                  </draw:page>
                </office:presentation>
              </office:body>
            </office:document-content>
            """
            let url = try archive([("content.xml", contentXML)], name: "review.odp", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.map(\.location), ["Slide 1", "Slide 1 · speaker notes", "Slide 2"])
            XCTAssertEqual(result.passages.map(\.page), [1, 1, 2])
            XCTAssertTrue(result.passages[0].text.contains("Indexing latency dropped 60%"))
            XCTAssertEqual(result.passages[1].text, "Mention SIMD cosine benchmark.")
            XCTAssertEqual(result.passages[2].text, "Next Steps")
        }
    }

    func test_eml_decodesHeadersMultipartQuotedPrintableBase64AndSkipsAttachments() throws {
        try withDirectory { directory in
            let boundary = "BOUNDARY_12345"
            let base64Body = Data("Base64 addendum: disaster recovery plan approved.".utf8).base64EncodedString()
            let eml = """
            From: =?UTF-8?Q?Ren=C3=A9_Martin?= <rene@example.com>\r
            To: team@example.com\r
            Date: Thu, 24 Dec 2026 09:15:00 -0500\r
            Subject: =?UTF-8?B?UmVsZWFzZSBTY2hlZHVsZSDigJQgUTM=?=\r
            MIME-Version: 1.0\r
            Content-Type: multipart/mixed; boundary="\(boundary)"\r
            \r
            --\(boundary)\r
            Content-Type: multipart/alternative; boundary="ALT_99"\r
            \r
            --ALT_99\r
            Content-Type: text/plain; charset="utf-8"\r
            Content-Transfer-Encoding: quoted-printable\r
            \r
            Caf=C3=A9 meeting notes: we finalized the migra=\r
            tion checklist.\r
            --ALT_99\r
            Content-Type: text/html; charset="utf-8"\r
            \r
            <html><body><p>HTML duplicate that should not duplicate plain text.</p></body></html>\r
            --ALT_99--\r
            --\(boundary)\r
            Content-Type: text/plain; charset="utf-8"\r
            Content-Transfer-Encoding: base64\r
            \r
            \(base64Body)\r
            --\(boundary)\r
            Content-Type: text/plain; name="ignored.txt"\r
            Content-Disposition: attachment; filename="ignored.txt"\r
            \r
            AttachmentBodyShouldBeSkipped\r
            --\(boundary)--\r
            """
            let url = try write(eml, name: "schedule.eml", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            let combined = result.passages.map(\.text).joined(separator: "\n")
            XCTAssertEqual(result.passages.first?.location, "Email · Release Schedule — Q3")
            XCTAssertTrue(combined.contains("Subject: Release Schedule — Q3"))
            XCTAssertTrue(combined.contains("From: René Martin <rene@example.com>"))
            XCTAssertTrue(combined.contains("To: team@example.com"))
            XCTAssertTrue(combined.contains("Date: Thu, 24 Dec 2026 09:15:00 -0500"))
            XCTAssertTrue(combined.contains("Café meeting notes: we finalized the migration checklist."))
            XCTAssertTrue(combined.contains("Base64 addendum: disaster recovery plan approved."))
            XCTAssertFalse(combined.contains("HTML duplicate"))
            XCTAssertFalse(combined.contains("AttachmentBodyShouldBeSkipped"))

            // Also verify HTML-only email falls back to htmlText decoding.
            let htmlOnly = """
            From: alerts@example.com
            Subject: HTML Alert
            Content-Type: text/html; charset="utf-8"

            <html><head><style>.x{color:red;}</style></head><body><h1>System Status</h1><p>All &amp; every node healthy.</p></body></html>
            """
            let htmlURL = try write(htmlOnly, name: "alert.eml", in: directory)
            let htmlResult = try DocumentExtractor().extract(url: htmlURL, performOCR: false)
            XCTAssertEqual(htmlResult.status, .indexed)
            let htmlCombined = htmlResult.passages.map(\.text).joined(separator: "\n")
            XCTAssertTrue(htmlCombined.contains("System Status"))
            XCTAssertTrue(htmlCombined.contains("All & every node healthy."))
            XCTAssertFalse(htmlCombined.contains("color:red"))
        }
    }

    func test_mbox_extractsMultipleMessagesWithCoordinatesAndUnescapesFrom() throws {
        try withDirectory { directory in
            let mbox = """
            From alice@example.com Mon Dec 21 08:00:00 2026
            From: Alice <alice@example.com>
            To: Bob <bob@example.com>
            Date: Mon, 21 Dec 2026 08:00:00 -0500
            Subject: Storage Proposal

            First message body.
            >From the architecture review, we picked SQLite WAL.

            From bob@example.com Tue Dec 22 10:30:00 2026
            From: Bob <bob@example.com>
            To: Alice <alice@example.com>
            Date: Tue, 22 Dec 2026 10:30:00 -0500
            Subject: Re: Storage Proposal
            Content-Transfer-Encoding: quoted-printable

            Second message confirms 100=25 agreement.
            """
            let url = try write(mbox, name: "archive.mbox", in: directory)
            let result = try DocumentExtractor().extract(url: url, performOCR: false)
            XCTAssertEqual(result.status, .indexed)
            XCTAssertEqual(result.passages.count, 2)
            XCTAssertEqual(result.passages[0].page, 1)
            XCTAssertEqual(result.passages[0].line, 1)
            XCTAssertEqual(result.passages[0].location, "Message 1 · Storage Proposal")
            XCTAssertTrue(result.passages[0].text.contains("From the architecture review, we picked SQLite WAL."))
            XCTAssertEqual(result.passages[1].page, 2)
            XCTAssertEqual(result.passages[1].line, 10)
            XCTAssertEqual(result.passages[1].location, "Message 2 · Re: Storage Proposal")
            XCTAssertTrue(result.passages[1].text.contains("Second message confirms 100% agreement."))
        }
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = temporaryDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func write(_ text: String, name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func pdf(pages: [String], in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("document.pdf")
        let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in pages {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 50, y: 700)
            let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
            let attributed = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    private func recognitionImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1_600, height: 400, bitsPerComponent: 8, bytesPerRow: 6_400,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1_600, height: 400))
        context.textPosition = CGPoint(x: 70, y: 180)
        let text = NSAttributedString(string: "LOCAL DATABASE DECISION", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 70, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return try XCTUnwrap(context.makeImage())
    }

    /// Builds ZIP_STORED fixtures directly so tests need no Python or external ZIP writer.
    private func archive(_ files: [(String, String)], name: String, in directory: URL) throws -> URL {
        var bytes = Data()
        var central = Data()
        for (path, content) in files {
            let pathData = Data(path.utf8)
            let payload = Data(content.utf8)
            let checksum = crc32(payload)
            let offset = bytes.count
            bytes.le32(0x04034B50); bytes.le16(20); bytes.le16(0); bytes.le16(0); bytes.le16(0); bytes.le16(0)
            bytes.le32(checksum); bytes.le32(UInt32(payload.count)); bytes.le32(UInt32(payload.count))
            bytes.le16(UInt16(pathData.count)); bytes.le16(0); bytes.append(pathData); bytes.append(payload)
            central.le32(0x02014B50); central.le16(20); central.le16(20); central.le16(0); central.le16(0); central.le16(0); central.le16(0)
            central.le32(checksum); central.le32(UInt32(payload.count)); central.le32(UInt32(payload.count))
            central.le16(UInt16(pathData.count)); central.le16(0); central.le16(0); central.le16(0); central.le16(0)
            central.le32(0); central.le32(UInt32(offset)); central.append(pathData)
        }
        let centralOffset = bytes.count
        bytes.append(central)
        bytes.le32(0x06054B50); bytes.le16(0); bytes.le16(0); bytes.le16(UInt16(files.count)); bytes.le16(UInt16(files.count))
        bytes.le32(UInt32(central.count)); bytes.le32(UInt32(centralOffset)); bytes.le16(0)
        let url = directory.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    private func deflatedArchive(_ files: [(String, String)], name: String, in directory: URL) throws -> URL {
        var bytes = Data()
        var central = Data()
        for (path, content) in files {
            let pathData = Data(path.utf8)
            let payload = Data(content.utf8)
            let checksum = crc32(payload)
            let compressed = try deflateRaw(payload)
            let offset = bytes.count
            bytes.le32(0x04034B50); bytes.le16(20); bytes.le16(0); bytes.le16(8); bytes.le16(0); bytes.le16(0)
            bytes.le32(checksum); bytes.le32(UInt32(compressed.count)); bytes.le32(UInt32(payload.count))
            bytes.le16(UInt16(pathData.count)); bytes.le16(0); bytes.append(pathData); bytes.append(compressed)
            central.le32(0x02014B50); central.le16(20); central.le16(20); central.le16(0); central.le16(8); central.le16(0); central.le16(0)
            central.le32(checksum); central.le32(UInt32(compressed.count)); central.le32(UInt32(payload.count))
            central.le16(UInt16(pathData.count)); central.le16(0); central.le16(0); central.le16(0); central.le16(0)
            central.le32(0); central.le32(UInt32(offset)); central.append(pathData)
        }
        let centralOffset = bytes.count
        bytes.append(central)
        bytes.le32(0x06054B50); bytes.le16(0); bytes.le16(0); bytes.le16(UInt16(files.count)); bytes.le16(UInt16(files.count))
        bytes.le32(UInt32(central.count)); bytes.le32(UInt32(centralOffset)); bytes.le16(0)
        let url = directory.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    private func deflateRaw(_ input: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        XCTAssertEqual(status, Z_OK)
        defer { deflateEnd(&stream) }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        input.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var result: Int32 = Z_OK
            while result != Z_STREAM_END {
                result = chunk.withUnsafeMutableBytes { out in
                    stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(out.count)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                if produced > 0 { output.append(contentsOf: chunk.prefix(produced)) }
                if result != Z_OK && result != Z_STREAM_END { break }
            }
        }
        return output
    }

    private func crc32(_ data: Data) -> UInt32 {
        var value: UInt32 = 0xFFFFFFFF
        for byte in data {
            value ^= UInt32(byte)
            for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB88320 : 0) }
        }
        return value ^ 0xFFFFFFFF
    }
}

private extension Data {
    mutating func le16(_ value: UInt16) { append(UInt8(truncatingIfNeeded: value)); append(UInt8(truncatingIfNeeded: value >> 8)) }
    mutating func le32(_ value: UInt32) { le16(UInt16(truncatingIfNeeded: value)); le16(UInt16(truncatingIfNeeded: value >> 16)) }
}
