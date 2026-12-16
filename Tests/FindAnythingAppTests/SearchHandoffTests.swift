import AppKit
import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class SearchHandoffTests: XCTestCase {
    @MainActor
    func testDetailHandoffKeepsQueryCategoryResultsAndSelectedLocation() {
        let library = AppModel()
        library.sourceID = "old-source"
        library.fileType = "pdf"
        library.showHealth = true
        let first = SearchResult(fileID: 1, sourceID: "s", sourceName: "Docs", filename: "report.md", path: "/a/report.md", fileExtension: "md", modifiedAt: Date())
        var second = first; second.fileID = 2; second.path = "/b/report.md"
        library.adoptQuickSearch(query: "report", category: .documents, documents: [first, second], applications: [], selected: .document(second))
        XCTAssertEqual(library.query, "report")
        XCTAssertEqual(library.searchCategory, .documents)
        XCTAssertNil(library.sourceID)
        XCTAssertEqual(library.fileType, "")
        XCTAssertEqual(library.selectedResult?.path, second.path)
        XCTAssertEqual(library.results.count, 2)
        XCTAssertFalse(library.showHealth)
    }

    @MainActor
    func testQuickPanelRemainsActivationTargetWithoutActivatingOnShow() {
        _ = NSApplication.shared
        let window = QuickSearchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertTrue(window.canBecomeMain)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
    }
}
