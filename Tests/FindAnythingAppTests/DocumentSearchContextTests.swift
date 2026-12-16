import XCTest
import FindAnythingCore
@testable import FindAnythingApp

final class DocumentSearchContextTests: XCTestCase {
    func testFollowUpsRetainTopicAndExplicitSubjectsReplaceIt() {
        XCTAssertEqual(DocumentSearchContext(query: "Acme Care", previousTopic: nil).nextTopic, "Acme Care")
        let followUp = DocumentSearchContext(query: "When did I work there?", previousTopic: "Acme Care")
        XCTAssertEqual(followUp.topic, "Acme Care")
        XCTAssertFalse(followUp.needsClarification)
        XCTAssertEqual(DocumentSearchContext(query: "What were my responsibilities?", previousTopic: "Acme Care").topic, "Acme Care")
        XCTAssertEqual(DocumentSearchContext(query: "What about Contoso?", previousTopic: "Acme Care").nextTopic, "Contoso")
        XCTAssertNil(DocumentSearchContext(query: "Contoso", previousTopic: "Acme Care").topic)
        XCTAssertTrue(DocumentSearchContext(query: "When did I work there?", previousTopic: nil).needsClarification)
        XCTAssertFalse(DocumentSearchContext(query: "Theremin", previousTopic: nil).needsClarification)
    }

    @MainActor func testBackRestoresEvidenceAndScopeThenBroadensToWholeDocument() {
        let model = AppModel()
        let evidence = [Passage(id: 12, text: "Acme | 2019–2022", location: "Paragraph 4")]
        model.documentSearchHistory = [
            DocumentSearchStep(query: "Acme", topic: "Acme", passages: evidence, status: "Source passages"),
            DocumentSearchStep(query: "When did I work there?", topic: "Acme", passages: [], status: "Source passages")
        ]
        model.goBackInDocumentSearch()
        XCTAssertEqual(model.documentQuery, "Acme")
        XCTAssertEqual(model.documentTopic, "Acme")
        XCTAssertEqual(model.documentMatches, evidence)
        XCTAssertEqual(model.selectedPassageID, 12)
        model.goBackInDocumentSearch()
        XCTAssertTrue(model.documentQuery.isEmpty)
        XCTAssertNil(model.documentMatches)
        XCTAssertNil(model.documentTopic)
        XCTAssertTrue(model.documentSearchHistory.isEmpty)
    }
}
