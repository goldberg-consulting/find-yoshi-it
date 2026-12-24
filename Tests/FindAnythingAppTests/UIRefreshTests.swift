import AppKit
import SwiftUI
import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class UIRefreshTests: XCTestCase {
    func testSearchHighlightTermsIncludesTwoCharacterTermsAndDeduplicates() {
        let terms = SearchHighlight.terms(from: "AI Q1 Go \"go\" a budget budgeting")
        XCTAssertTrue(terms.contains("AI"))
        XCTAssertTrue(terms.contains("Q1"))
        XCTAssertTrue(terms.contains("Go"))
        XCTAssertFalse(terms.contains("a"))
        XCTAssertEqual(terms.filter { $0.lowercased() == "go" }.count, 1)
        // Longer terms should appear before shorter prefix terms.
        let budgetingIndex = terms.firstIndex(of: "budgeting")
        let budgetIndex = terms.firstIndex(of: "budget")
        XCTAssertNotNil(budgetingIndex)
        XCTAssertNotNil(budgetIndex)
        XCTAssertLessThan(budgetingIndex!, budgetIndex!)
    }

    func testCenteredSnippetCentersAroundLateTwoCharacterMatch() {
        let prefix = String(repeating: "introductory filler text ", count: 16)
        let suffix = String(repeating: " trailing commentary words", count: 16)
        let passage = prefix + "Our Q1 AI roadmap targets Go microservices." + suffix

        let snippet = SearchHighlight.centeredSnippet(passage, query: "Q1 AI", maxLength: 160)
        XCTAssertTrue(snippet.hasPrefix("…"))
        XCTAssertTrue(snippet.hasSuffix("…"))
        XCTAssertTrue(snippet.contains("Q1 AI roadmap"))
        XCTAssertLessThanOrEqual(snippet.count, 170)
    }

    func testHighlightedAttributedStringStylesTwoCharacterMatches() {
        let result = SearchHighlight.highlighted("Notes on AI and Go in Q1", query: "AI Q1", fontSize: 12)
        var highlightedSubstrings: [String] = []
        for run in result.runs {
            if run.foregroundColor != nil {
                highlightedSubstrings.append(String(result[run.range].characters))
            }
        }
        XCTAssertEqual(highlightedSubstrings, ["AI", "Q1"])
    }

    func testQuickSearchLayoutCompactWhenEmptyAndCappedWhenFull() {
        let compact = QuickSearchLayout.targetHeight(
            rows: [],
            expandedGroups: [],
            isEmptyQuery: true,
            folderPath: nil,
            errorMessage: nil,
            searchStatus: nil
        )
        XCTAssertGreaterThanOrEqual(compact, 72)
        XCTAssertLessThanOrEqual(compact, 80)

        let oneDoc = SearchResult(
            fileID: 1,
            sourceID: "s",
            sourceName: "Docs",
            filename: "plan.md",
            path: "/tmp/plan.md",
            fileExtension: "md",
            modifiedAt: Date(),
            passages: [Passage(id: 1, text: "Q1 planning summary", location: "Line 1")]
        )
        let singleRowHeight = QuickSearchLayout.targetHeight(
            rows: [.group(ResultGroup(id: "plan.md", results: [oneDoc]))],
            expandedGroups: [],
            isEmptyQuery: false,
            folderPath: nil,
            errorMessage: nil,
            searchStatus: nil
        )
        XCTAssertGreaterThan(singleRowHeight, compact)
        XCTAssertLessThan(singleRowHeight, QuickSearchLayout.maxHeight)

        let manyRows: [SearchRow] = (1...12).map { index in
            let doc = SearchResult(
                fileID: Int64(index),
                sourceID: "s",
                sourceName: "Docs",
                filename: "file-\(index).pdf",
                path: "/tmp/file-\(index).pdf",
                fileExtension: "pdf",
                modifiedAt: Date(),
                passages: [Passage(id: Int64(index), text: "Matching content \(index)", location: "Page 1")]
            )
            return .group(ResultGroup(id: "file-\(index).pdf", results: [doc]))
        }
        let capped = QuickSearchLayout.targetHeight(
            rows: manyRows,
            expandedGroups: [],
            isEmptyQuery: false,
            folderPath: nil,
            errorMessage: nil,
            searchStatus: nil
        )
        XCTAssertEqual(capped, QuickSearchLayout.maxHeight)
    }

    func testSearchPaneNavigationStepsAcrossAppsAndExpandedGroups() {
        let app = ApplicationRecord(path: "/Applications/Notes.app", name: "Notes")
        let first = SearchResult(fileID: 1, sourceID: "s", sourceName: "Docs", filename: "notes.md", path: "/a/notes.md", fileExtension: "md", modifiedAt: Date())
        let second = SearchResult(fileID: 2, sourceID: "s", sourceName: "Docs", filename: "notes.md", path: "/b/notes.md", fileExtension: "md", modifiedAt: Date())
        let rows: [SearchRow] = [
            .application(app),
            .group(ResultGroup(id: "notes.md", results: [first, second]))
        ]

        let collapsedItems = SearchPaneNavigation.items(rows: rows, expandedGroups: [])
        XCTAssertEqual(collapsedItems.count, 2)

        let firstStep = SearchPaneNavigation.step(offset: 1, in: collapsedItems, selectedFileID: nil, selectedAppPath: nil)
        XCTAssertEqual(firstStep, .application(app))

        let secondStep = SearchPaneNavigation.step(offset: 1, in: collapsedItems, selectedFileID: nil, selectedAppPath: app.path)
        XCTAssertEqual(secondStep, .document(first))

        let expandedItems = SearchPaneNavigation.items(rows: rows, expandedGroups: ["notes.md"])
        XCTAssertEqual(expandedItems.count, 3)

        let thirdStep = SearchPaneNavigation.step(offset: 1, in: expandedItems, selectedFileID: first.id, selectedAppPath: nil)
        XCTAssertEqual(thirdStep, .document(second))

        let backStep = SearchPaneNavigation.step(offset: -1, in: expandedItems, selectedFileID: second.id, selectedAppPath: nil)
        XCTAssertEqual(backStep, .document(first))
    }

    @MainActor
    func testEnterToOpenResolvesDisplayedResultEvenWhileSearching() {
        let model = AppModel()
        let doc = SearchResult(
            fileID: 42,
            sourceID: "s",
            sourceName: "Docs",
            filename: "budget.md",
            path: "/tmp/budget.md",
            fileExtension: "md",
            modifiedAt: Date()
        )
        model.results = [doc]
        model.selectedID = doc.id
        model.isSearching = true

        let target = SearchPaneNavigation.resolveOpenTarget(
            selectedApplicationPath: nil,
            applicationResults: model.applicationResults,
            selectedResult: model.selectedResult
        )
        XCTAssertEqual(target, .document(doc))

        let app = ApplicationRecord(path: "/Applications/Notes.app", name: "Notes")
        model.applicationResults = [app]
        let appTarget = SearchPaneNavigation.resolveOpenTarget(
            selectedApplicationPath: app.path,
            applicationResults: model.applicationResults,
            selectedResult: model.selectedResult
        )
        XCTAssertEqual(appTarget, .application(app))

        model.selectedID = nil
        let emptyTarget = SearchPaneNavigation.resolveOpenTarget(
            selectedApplicationPath: nil,
            applicationResults: model.applicationResults,
            selectedResult: model.selectedResult
        )
        XCTAssertNil(emptyTarget)
    }

    @MainActor
    func testFileIconCacheResolvesOfflineIconsWithoutDiskIOAndCachesOnlineFiles() async {
        _ = NSApplication.shared
        let cache = FileIconCache(countLimit: 32)
        let offlinePDF = cache.cachedIcon(path: "/Volumes/OfflineNAS/report.pdf", isFolder: false, fileExtension: "pdf", isOffline: true)
        XCTAssertNotNil(offlinePDF)

        let offlineFolder = cache.cachedIcon(path: "/Volumes/OfflineNAS/Archive", isFolder: true, fileExtension: "", isOffline: true)
        XCTAssertNotNil(offlineFolder)

        let loaded = await cache.icon(forPath: "/tmp", isFolder: true, fileExtension: "", isOffline: false)
        XCTAssertGreaterThan(loaded.size.width, 0)
        XCTAssertNotNil(cache.cachedIcon(path: "/tmp", isFolder: true, fileExtension: "", isOffline: false))
    }
}
