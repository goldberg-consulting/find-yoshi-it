import Foundation
import FindAnythingCore

struct DocumentSearchStep {
    let query: String
    let topic: String?
    let passages: [Passage]
    let status: String
}

struct DocumentSearchContext {
    let topic: String?
    let nextTopic: String?
    let needsClarification: Bool

    init(query: String, previousTopic: String?) {
        let lower = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let words = Set(lower.split { !$0.isLetter }.map(String.init))
        let reference = !words.isDisjoint(with: ["there", "them", "it", "those"]) || lower.contains("that company") || lower.contains("that role")
        let question = ["when", "dates", "how", "what", "which", "tell me", "more"].contains { lower.hasPrefix($0) }
        if lower.hasPrefix("what about ") {
            let subject = String(query.dropFirst("what about ".count)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            topic = nil
            nextTopic = subject.isEmpty ? previousTopic : subject
            needsClarification = false
        } else {
            topic = reference || question ? previousTopic : nil
            nextTopic = !reference && !question && query.split(separator: " ").count <= 8 ? query : previousTopic
            needsClarification = reference && previousTopic == nil
        }
    }
}
