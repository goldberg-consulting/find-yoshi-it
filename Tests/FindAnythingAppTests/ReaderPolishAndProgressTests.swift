import AppKit
import CoreGraphics
import FindAnythingCore
import PDFKit
import XCTest
@testable import FindAnythingApp

final class ReaderPolishAndProgressTests: XCTestCase {
    // MARK: - CoordinateOpener

    func testCoordinateOpenerBuildsEditorArgumentsForCursorVSCodeAndZed() {
        let path = "/Users/eli/project/Main.swift"
        let coord = FileCoordinate(line: 42)

        let cursorPlan = CoordinateOpener.plan(
            forPath: path,
            fileExtension: "swift",
            coordinate: coord,
            installedEditor: InstalledEditor(editor: .cursor, executablePath: "/usr/local/bin/cursor")
        )
        XCTAssertEqual(cursorPlan, .process(executable: "/usr/local/bin/cursor", arguments: ["-g", "\(path):42"]))

        let vscodePlan = CoordinateOpener.plan(
            forPath: path,
            fileExtension: "swift",
            coordinate: coord,
            installedEditor: InstalledEditor(editor: .vscode, executablePath: "/usr/local/bin/code")
        )
        XCTAssertEqual(vscodePlan, .process(executable: "/usr/local/bin/code", arguments: ["-g", "\(path):42"]))

        let zedPlan = CoordinateOpener.plan(
            forPath: path,
            fileExtension: "swift",
            coordinate: coord,
            installedEditor: InstalledEditor(editor: .zed, executablePath: "/opt/homebrew/bin/zed")
        )
        XCTAssertEqual(zedPlan, .process(executable: "/opt/homebrew/bin/zed", arguments: ["\(path):42"]))
    }

    func testCoordinateOpenerFallsBackToWorkspaceWhenNoEditorOrNonEditorFile() {
        let codePath = "/tmp/script.py"
        let noEditorPlan = CoordinateOpener.plan(
            forPath: codePath,
            fileExtension: "py",
            coordinate: FileCoordinate(line: 10),
            installedEditor: nil
        )
        XCTAssertEqual(noEditorPlan, .workspace(url: URL(fileURLWithPath: codePath)))

        // Binary Office spreadsheets can carry row/line metadata but must not open in a code editor.
        let xlsxPath = "/tmp/budget.xlsx"
        let xlsxPlan = CoordinateOpener.plan(
            forPath: xlsxPath,
            fileExtension: "xlsx",
            coordinate: FileCoordinate(line: 15),
            installedEditor: InstalledEditor(editor: .cursor, executablePath: "/usr/local/bin/cursor")
        )
        XCTAssertEqual(xlsxPlan, .workspace(url: URL(fileURLWithPath: xlsxPath)))

        // Folders always open via workspace.
        let folderPath = "/tmp/notes"
        let folderPlan = CoordinateOpener.plan(
            forPath: folderPath,
            fileExtension: "",
            isFolder: true,
            coordinate: FileCoordinate(line: 1),
            installedEditor: InstalledEditor(editor: .cursor, executablePath: "/usr/local/bin/cursor")
        )
        XCTAssertEqual(folderPlan, .workspace(url: URL(fileURLWithPath: folderPath, isDirectory: true)))

        // Zero or negative line coordinates are ignored.
        XCTAssertTrue(FileCoordinate(page: 0, line: -3).isEmpty)
    }

    func testCoordinateOpenerEditorDetectionPriorityAndPATHDiscovery() {
        let detectedVSCode = CoordinateOpener.detectEditor(
            homeDirectory: "/Users/test",
            environmentPATH: "/custom/bin:/usr/bin",
            isExecutable: { $0 == "/custom/bin/code" || $0 == "/usr/local/bin/zed" }
        )
        XCTAssertEqual(detectedVSCode, InstalledEditor(editor: .vscode, executablePath: "/custom/bin/code"))

        let detectedCursor = CoordinateOpener.detectEditor(
            homeDirectory: "/Users/test",
            environmentPATH: nil,
            isExecutable: {
                $0 == "/Applications/Cursor.app/Contents/Resources/app/bin/cursor" ||
                $0 == "/usr/local/bin/code"
            }
        )
        XCTAssertEqual(
            detectedCursor,
            InstalledEditor(editor: .cursor, executablePath: "/Applications/Cursor.app/Contents/Resources/app/bin/cursor")
        )

        let detectedNone = CoordinateOpener.detectEditor(
            homeDirectory: "/Users/test",
            environmentPATH: "/usr/bin",
            isExecutable: { _ in false }
        )
        XCTAssertNil(detectedNone)
    }

    func testCoordinateOpenerPDFPagePlansAndAppleScriptEscaping() {
        let pdfPath = "/Users/eli/Docs/Q1 \"Report\"\\Final.pdf"
        let previewPlan = CoordinateOpener.plan(
            forPath: pdfPath,
            fileExtension: "pdf",
            coordinate: FileCoordinate(page: 7),
            defaultAppBundleID: CoordinateOpener.previewBundleID
        )
        if case .appleScript(let script) = previewPlan {
            XCTAssertTrue(script.contains("tell application \"Preview\""))
            XCTAssertTrue(script.contains("keystroke \"7\""))
            XCTAssertTrue(script.contains("Q1 \\\"Report\\\"\\\\Final.pdf"))
        } else {
            XCTFail("Expected Preview AppleScript launch plan, got \(previewPlan)")
        }

        let skimPlan = CoordinateOpener.plan(
            forPath: "/tmp/paper.pdf",
            fileExtension: "pdf",
            coordinate: FileCoordinate(page: 12),
            defaultAppBundleID: CoordinateOpener.skimBundleID
        )
        if case .appleScript(let script) = skimPlan {
            XCTAssertTrue(script.contains("tell application \"Skim\""))
            XCTAssertTrue(script.contains("page 12"))
        } else {
            XCTFail("Expected Skim AppleScript launch plan, got \(skimPlan)")
        }

        // Unknown third-party PDF viewer falls back cleanly to workspace open.
        let thirdPartyPlan = CoordinateOpener.plan(
            forPath: "/tmp/paper.pdf",
            fileExtension: "pdf",
            coordinate: FileCoordinate(page: 12),
            defaultAppBundleID: "com.adobe.Reader"
        )
        XCTAssertEqual(thirdPartyPlan, .workspace(url: URL(fileURLWithPath: "/tmp/paper.pdf")))

        // PDF without page coordinate falls back to workspace open.
        let noPagePlan = CoordinateOpener.plan(
            forPath: "/tmp/paper.pdf",
            fileExtension: "pdf",
            coordinate: FileCoordinate(page: nil),
            defaultAppBundleID: CoordinateOpener.previewBundleID
        )
        XCTAssertEqual(noPagePlan, .workspace(url: URL(fileURLWithPath: "/tmp/paper.pdf")))
    }

    // MARK: - Indexing Progress & ETA Formatting

    func testIndexingProgressFractionAndPercentageFormatting() {
        let preparing = IndexProgress(sourceID: "s1", phase: "Preparing", discovered: 10, processed: 5)
        XCTAssertNil(IndexingProgressFormatting.fraction(for: preparing))

        let discovering = IndexProgress(sourceID: "s1", phase: "Discovering files", discovered: 120, processed: 0, currentPath: "docs/a.pdf")
        XCTAssertNil(IndexingProgressFormatting.fraction(for: discovering))

        let embedding = IndexProgress(sourceID: "s1", phase: "Indexing meaning · 50 passages", discovered: 100, processed: 100)
        XCTAssertNil(IndexingProgressFormatting.fraction(for: embedding))

        let indexing = IndexProgress(sourceID: "s1", phase: "Indexing documents", discovered: 200, processed: 50, currentPath: "reports/q1-forecast.pdf")
        let fraction = IndexingProgressFormatting.fraction(for: indexing)
        XCTAssertEqual(fraction ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(IndexingProgressFormatting.percentageText(for: fraction!), "25%")

        // Over-100% processed clamps cleanly to 1.0 / 100%.
        let clamped = IndexProgress(sourceID: "s1", phase: "Recognizing scanned text", discovered: 10, processed: 14)
        XCTAssertEqual(IndexingProgressFormatting.fraction(for: clamped), 1.0)
        XCTAssertEqual(IndexingProgressFormatting.percentageText(for: 1.4), "100%")
    }

    func testIndexingProgressCurrentFileNameAndETAFormatting() {
        XCTAssertEqual(IndexingProgressFormatting.currentFileName(from: "Projects/2026/Budget Summary.xlsx"), "Budget Summary.xlsx")
        XCTAssertEqual(IndexingProgressFormatting.currentFileName(from: "/tmp/single.md"), "single.md")
        XCTAssertNil(IndexingProgressFormatting.currentFileName(from: "   "))
        XCTAssertNil(IndexingProgressFormatting.currentFileName(from: "/"))

        XCTAssertNil(IndexingProgressFormatting.formatETA(0))
        XCTAssertNil(IndexingProgressFormatting.formatETA(-5))
        XCTAssertNil(IndexingProgressFormatting.formatETA(.nan))
        XCTAssertNil(IndexingProgressFormatting.formatETA(.infinity))
        XCTAssertEqual(IndexingProgressFormatting.formatETA(4.2), "< 10s left")
        XCTAssertEqual(IndexingProgressFormatting.formatETA(34.6), "~35s left")
        XCTAssertEqual(IndexingProgressFormatting.formatETA(125), "~2m left")
        XCTAssertEqual(IndexingProgressFormatting.formatETA(3600), "~1h left")
        XCTAssertEqual(IndexingProgressFormatting.formatETA(4500), "~1h 15m left")
    }

    func testIndexingProgressTrackerComputesETAAndResetsOnPhaseChange() {
        var tracker = IndexingProgressTracker()
        let t0 = Date(timeIntervalSince1970: 1_000)

        let first = tracker.update(
            with: IndexProgress(sourceID: "s1", phase: "Indexing documents", discovered: 100, processed: 10, currentPath: "a/file1.pdf"),
            now: t0
        )
        XCTAssertEqual(first.percentageText, "10%")
        XCTAssertEqual(first.currentFileName, "file1.pdf")
        XCTAssertEqual(first.countsText, "10 / 100 files")
        XCTAssertNil(first.etaText, "Initial sample should not display an ETA yet")

        // 10 seconds later, 20 more files processed (rate = 2 files/sec, 70 remaining -> 35s left).
        let second = tracker.update(
            with: IndexProgress(sourceID: "s1", phase: "Indexing documents", discovered: 100, processed: 30, currentPath: "a/file2.pdf"),
            now: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(second.percentageText, "30%")
        XCTAssertEqual(second.currentFileName, "file2.pdf")
        XCTAssertEqual(second.etaText, "~35s left")

        // Switching to OCR phase resets the phase timer so ETA does not inherit the text phase rate.
        let ocrStart = tracker.update(
            with: IndexProgress(sourceID: "s1", phase: "Recognizing scanned text", discovered: 100, processed: 35, currentPath: "scans/p1.png"),
            now: t0.addingTimeInterval(12)
        )
        XCTAssertNil(ocrStart.etaText)
        XCTAssertEqual(ocrStart.currentFileName, "p1.png")
    }

    // MARK: - PDF Highlight Matching

    func testPDFHighlightQueryExtractionAndPassageAnchorPrioritization() {
        let passage = "Introduction to quarterly financials. Our Q1 revenue forecast exceeded expectations by 18 percent. Appendices follow on page 4."
        let extracted = PDFHighlightMatcher.extract(query: "revenue forecast", passageText: passage)

        XCTAssertEqual(extracted.queryTerms.first, "revenue forecast")
        XCTAssertTrue(extracted.queryTerms.contains("forecast"))
        XCTAssertTrue(extracted.queryTerms.contains("revenue"))
        XCTAssertFalse(extracted.passageAnchors.isEmpty)
        XCTAssertTrue(extracted.passageAnchors.first?.localizedCaseInsensitiveContains("revenue forecast") == true)

        // Empty query still extracts passage anchors so semantic/browsed passages highlight.
        let passageOnly = PDFHighlightMatcher.extract(query: "   ", passageText: passage)
        XCTAssertTrue(passageOnly.queryTerms.isEmpty)
        XCTAssertFalse(passageOnly.passageAnchors.isEmpty)
    }

    func testPDFHighlightMatchRangesHandlesLineBreaksCaseAndDiacritics() {
        let pageText = "Summary of Café\nrevenue\nforecast metrics for Q1 and REVENUE targets."
        let ranges = PDFHighlightMatcher.matchRanges(
            in: pageText,
            needles: ["revenue forecast", "cafe", "revenue"]
        )
        let nsText = pageText as NSString
        let substrings = ranges.map { nsText.substring(with: $0) }

        XCTAssertTrue(substrings.contains("Café"))
        XCTAssertTrue(substrings.contains("revenue\nforecast"))
        XCTAssertTrue(substrings.contains("REVENUE"))
        // Ranges must be sorted and non-overlapping.
        for index in 1..<ranges.count {
            XCTAssertGreaterThanOrEqual(ranges[index].location, ranges[index - 1].location + ranges[index - 1].length)
        }
    }

    func testPDFHighlightSelectionsAreScopedStrictlyToActivePage() throws {
        let pdfData = try makeTwoPagePDF(
            pageOneText: "Quarterly budget target for Neptune project.",
            pageTwoText: "Neptune deployment notes on the second page."
        )
        let document = try XCTUnwrap(PDFDocument(data: pdfData))
        let pageOne = try XCTUnwrap(document.page(at: 0))
        let pageTwo = try XCTUnwrap(document.page(at: 1))

        let selections = PDFHighlightMatcher.selections(
            on: pageOne,
            in: document,
            query: "Neptune",
            passageText: "Quarterly budget target for Neptune project."
        )
        XCTAssertFalse(selections.isEmpty, "Expected highlight selections on page 1")
        for selection in selections {
            XCTAssertTrue(selection.pages.contains(where: { $0 === pageOne }))
            XCTAssertFalse(selection.pages.contains(where: { $0 === pageTwo }))
        }
    }

    // MARK: - Image Preview Support

    func testImagePreviewSupportExtensionsAndMetadataLoading() throws {
        for ext in ["png", "jpg", "jpeg", "webp", "heic", "gif", "tiff", "tif", "bmp", "PNG", "HEIC"] {
            XCTAssertTrue(ImagePreviewSupport.isImageExtension(ext), "Expected \(ext) to be previewable")
        }
        for ext in ["pdf", "md", "swift", "docx", ""] {
            XCTAssertFalse(ImagePreviewSupport.isImageExtension(ext))
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trove-img-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: tempURL)

        let loaded = try XCTUnwrap(ImagePreviewSupport.loadThumbnailAndMetadata(atPath: tempURL.path))
        XCTAssertEqual(loaded.1.pixelWidth, 64)
        XCTAssertEqual(loaded.1.pixelHeight, 32)
        XCTAssertEqual(loaded.1.formatLabel, "PNG")
        XCTAssertTrue(loaded.1.summaryText.contains("64 × 32 px"))
        XCTAssertTrue(loaded.1.summaryText.contains("PNG"))
    }

    // MARK: - Quick Search Quick Look Shortcuts

    @MainActor
    func testQuickSearchWindowQuickLookKeyHandling() throws {
        _ = NSApplication.shared
        let panel = QuickSearchWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        var toggles = 0
        var closes = 0
        var quickLookOpen = false
        panel.toggleQuickLook = { toggles += 1 }
        panel.closeQuickLook = { closes += 1 }
        panel.isQuickLookVisible = { quickLookOpen }

        func keyEvent(keyCode: UInt16, characters: String, flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: isRepeat,
                keyCode: keyCode
            ))
        }

        // ⌘Y always toggles Quick Look.
        XCTAssertTrue(panel.handleQuickLookKey(try keyEvent(keyCode: 16, characters: "y", flags: .command)))
        XCTAssertEqual(toggles, 1)

        // Shift+Space always toggles Quick Look.
        XCTAssertTrue(panel.handleQuickLookKey(try keyEvent(keyCode: 49, characters: " ", flags: .shift)))
        XCTAssertEqual(toggles, 2)

        // Bare Space triggers when not editing text (firstResponder is not NSTextView).
        XCTAssertTrue(panel.handleQuickLookKey(try keyEvent(keyCode: 49, characters: " ", flags: [])))
        XCTAssertEqual(toggles, 3)

        // Repeat events are swallowed without re-toggling.
        XCTAssertTrue(panel.handleQuickLookKey(try keyEvent(keyCode: 49, characters: " ", flags: .shift, isRepeat: true)))
        XCTAssertEqual(toggles, 3)

        // Escape does not intercept when Quick Look is closed, but closes Quick Look first when visible.
        XCTAssertFalse(panel.handleQuickLookKey(try keyEvent(keyCode: 53, characters: "\u{1b}", flags: [])))
        XCTAssertEqual(closes, 0)

        quickLookOpen = true
        XCTAssertTrue(panel.handleQuickLookKey(try keyEvent(keyCode: 53, characters: "\u{1b}", flags: [])))
        XCTAssertEqual(closes, 1)
    }

    @MainActor
    func testQuickSearchModelQuickLookGuardsOfflineAndMissingFiles() throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("ql-test-\(UUID().uuidString).txt")
        try "hello".write(to: tempFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        var previewed: [URL] = []
        let model = QuickSearchModel(library: AppModel(), quickLooker: { previewed.append($0) })

        let onlineDoc = SearchResult(
            fileID: 1, sourceID: "s", sourceName: "Local",
            filename: tempFile.lastPathComponent, path: tempFile.path,
            fileExtension: "txt", modifiedAt: Date()
        )
        model.quickLook(.document(onlineDoc))
        XCTAssertEqual(previewed, [tempFile])
        XCTAssertNil(model.errorMessage)

        let offlineDoc = SearchResult(
            fileID: 2, sourceID: "nas", sourceName: "NAS",
            filename: "report.pdf", path: "/Volumes/NAS/report.pdf",
            fileExtension: "pdf", modifiedAt: Date(), availability: .offline
        )
        model.quickLook(.document(offlineDoc))
        XCTAssertEqual(previewed.count, 1)
        XCTAssertTrue(model.errorMessage?.contains("offline") == true)
    }

    // MARK: - Folder Drag-and-Drop Filtering

    func testFolderDropHandlerAcceptsFoldersAndRejectsFilesAndAppPackages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drop-test-\(UUID().uuidString)")
        let folderA = root.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = root.appendingPathComponent("FolderB", isDirectory: true)
        let file = root.appendingPathComponent("notes.txt")
        let appBundle = root.appendingPathComponent("Demo.app", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }

        let filtered = FolderDropHandler.filterFolderURLs([folderA, file, appBundle, folderA, folderB])
        XCTAssertEqual(filtered.map(\.standardizedFileURL.path), [folderA.standardizedFileURL.path, folderB.standardizedFileURL.path])
    }

    // MARK: - Helpers

    private func makeTwoPagePDF(pageOneText: String, pageTwoText: String) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else {
            throw NSError(domain: "PDFTest", code: 1)
        }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw NSError(domain: "PDFTest", code: 2)
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.black
        ]

        for text in [pageOneText, pageTwoText] {
            context.beginPDFPage(nil)
            let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphicsContext
            NSAttributedString(string: text, attributes: attributes).draw(at: NSPoint(x: 72, y: 700))
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }

        context.closePDF()
        return data as Data
    }
}
