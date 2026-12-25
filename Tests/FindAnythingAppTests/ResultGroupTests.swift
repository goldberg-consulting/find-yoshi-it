import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class ResultGroupTests: XCTestCase {
    private func result(_ id: Int64, _ name: String, _ path: String, nameMatched: Bool = false) -> SearchResult {
        var r = SearchResult(fileID: id, sourceID: "s", sourceName: "Source", filename: name, path: path, fileExtension: (name as NSString).pathExtension, modifiedAt: Date())
        r.nameMatched = nameMatched
        return r
    }

    func testGroupsFullNamesPreservingRankAndDistinctLocations() {
        let values = [result(1, "Report.md", "/a/Report.md"), result(2, "notes.md", "/notes.md"), result(3, "report.md", "/b/report.md"), result(4, "Report.pdf", "/Report.pdf"), result(5, "Report.md", "/a/Report.md")]
        let groups = ResultGroup.make(values)
        XCTAssertEqual(groups.map(\.id), ["report.md", "notes.md", "report.pdf"])
        XCTAssertEqual(groups[0].results.map(\.fileID), [1, 3])
        XCTAssertEqual(ResultGroup.make(Array(values.reversed())).first { $0.id == "report.md" }?.id, groups[0].id)
    }

    @MainActor
    func testQuickSearchExpansionResetsForNewQuery() {
        let model = QuickSearchModel(library: AppModel())
        // Grouping and expansion state share stable filename keys across streamed batches.
        model.toggleGroup("report.md")
        XCTAssertTrue(model.expandedGroups.contains("report.md"))
        model.toggleGroup("report.md")
        XCTAssertFalse(model.expandedGroups.contains("report.md"))
        model.toggleGroup("report.md")
        model.setQuery("new search")
        XCTAssertTrue(model.expandedGroups.isEmpty)
    }

    func testSystemSettingsSurfaceAtTopAheadOfMatchingDocuments() {
        let sound = SystemSettingsCatalog.builtInPanes.first { $0.name == "Sound" }!
        let wifi = SystemSettingsCatalog.builtInPanes.first { $0.name == "Wi-Fi" }!
        let displays = SystemSettingsCatalog.builtInPanes.first { $0.name == "Displays" }!
        let privacy = SystemSettingsCatalog.builtInPanes.first { $0.name == "Privacy & Security" }!

        let soundDocs = [
            result(1, "sound.md", "/docs/sound.md", nameMatched: true),
            result(2, "sound-notes.pdf", "/docs/sound-notes.pdf", nameMatched: true)
        ]
        let soundRows = SearchRow.ordered([sound], soundDocs, query: "sound")
        if case .application(let first) = soundRows.first {
            XCTAssertEqual(first.name, "Sound")
        } else {
            XCTFail("Expected Sound System Settings pane to rank first for 'sound'")
        }

        let wifiDocs = [result(3, "wifi.md", "/docs/wifi.md", nameMatched: true)]
        let wifiRows = SearchRow.ordered([wifi], wifiDocs, query: "wifi")
        if case .application(let first) = wifiRows.first {
            XCTAssertEqual(first.name, "Wi-Fi")
        } else {
            XCTFail("Expected Wi-Fi System Settings pane to rank first for 'wifi'")
        }

        let displayDocs = [result(4, "display-report.md", "/docs/display-report.md", nameMatched: true)]
        let displayRows = SearchRow.ordered([displays], displayDocs, query: "display")
        if case .application(let first) = displayRows.first {
            XCTAssertEqual(first.name, "Displays")
        } else {
            XCTFail("Expected Displays System Settings pane to rank first for 'display'")
        }

        let privacyDocs = [result(5, "privacy-policy.pdf", "/docs/privacy-policy.pdf", nameMatched: true)]
        let privacyRows = SearchRow.ordered([privacy], privacyDocs, query: "privacy")
        if case .application(let first) = privacyRows.first {
            XCTAssertEqual(first.name, "Privacy & Security")
        } else {
            XCTFail("Expected Privacy & Security pane to rank first for 'privacy'")
        }

        // Short 3-char prefixes like "app" should not hijack filename-matched files such as app.py.
        let appearance = SystemSettingsCatalog.builtInPanes.first { $0.name == "Appearance" }!
        let appDocs = [result(6, "app.py", "/repo/app.py", nameMatched: true)]
        let appRows = SearchRow.ordered([appearance], appDocs, query: "app")
        if case .group(let first) = appRows.first {
            XCTAssertEqual(first.first.filename, "app.py")
        } else {
            XCTFail("Expected filename-matched app.py to rank ahead of Appearance for short prefix 'app'")
        }
    }
}
