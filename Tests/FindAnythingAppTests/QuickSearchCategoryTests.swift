import AppKit
import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class QuickSearchCategoryTests: XCTestCase {
    @MainActor
    func testCategorySwitchKeepsQueryAndAppsDoNotSearchDocuments() {
        let model = QuickSearchModel(library: AppModel())
        model.beginSession()
        model.setQuery("meeting")
        model.setCategory(.applications)
        XCTAssertEqual(model.query, "meeting")
        XCTAssertEqual(model.category, .applications)
        XCTAssertFalse(model.searchingDocuments)
        XCTAssertTrue(model.documents.isEmpty)
        model.setCategory(.documents)
        XCTAssertEqual(model.query, "meeting")
        XCTAssertTrue(model.applications.isEmpty)
        model.endSession()
        model.beginSession()
        XCTAssertEqual(model.category, .all)
        XCTAssertEqual(model.query, "")
        model.endSession()
    }

    @MainActor
    func testWindowHandlesCommandNumberShortcuts() throws {
        _ = NSApplication.shared
        let window = QuickSearchWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        var selected: QuickSearchCategory?
        window.selectCategory = { selected = $0 }
        for category in QuickSearchCategory.allCases {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: category.shortcut, charactersIgnoringModifiers: category.shortcut, isARepeat: false, keyCode: 0))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertEqual(selected, category)
        }
        selected = nil
        let modified = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))
        _ = window.performKeyEquivalent(with: modified)
        XCTAssertNil(selected)
    }

    @MainActor
    func testRestoreSelectionPreservesMovedSelectionAndDefaultsToFirstWhenUnmoved() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SelectionTest-" + UUID().uuidString)
        for name in ["AlphaOne", "AlphaTwo", "AlphaThree"] {
            let contents = root.appendingPathComponent("\(name).app/Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": name, "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            try info.write(to: contents.appendingPathComponent("Info.plist"))
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = ApplicationCatalog(roots: [root])
        await catalog.refresh()
        let model = QuickSearchModel(library: AppModel(applications: catalog))
        model.beginSession()
        model.setCategory(.applications)
        model.setQuery("Alpha")
        for _ in 0..<100 where model.items.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.items.count, 3)
        XCTAssertEqual(model.selectedID, model.items[0].id)

        // Moving selection down to the second item must stay on the second item when toggleGroup invokes restoreSelection().
        model.moveSelection(1)
        let chosenID = model.items[1].id
        XCTAssertEqual(model.selectedID, chosenID)
        model.toggleGroup("nonexistent")
        XCTAssertEqual(model.selectedID, chosenID)
        model.endSession()
    }
}
