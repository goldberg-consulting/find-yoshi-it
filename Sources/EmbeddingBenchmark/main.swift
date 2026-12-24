import Foundation
import FindAnythingCore

@main struct EmbeddingBenchmark {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            print("Usage: TroveEmbeddingBenchmark fixture.json output.json (TROVE_MODEL_DIR or FINDYOSHI_MODEL_DIR selects local model assets)")
            return
        }
        let input = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [String: Any]
        let cases = input["cases"] as! [[String: String]]
        let documents = cases.map { $0["text"]! } + (input["distractors"] as! [String])
        guard let bge = RetrievalEmbedding() else { throw NSError(domain: "Local model assets unavailable", code: 1) }
        let apple = SemanticEncoder(preferCoreML: false)
        var report: [String: Any] = [:]
        for native in [false, true] {
            let start = Date()
            let docs = documents.map { native ? bge.encode($0) ?? [] : apple.encode($0) ?? [] }
            let queries = cases.map { native ? bge.encode($0["query"]!, query: true) ?? [] : apple.encode($0["query"]!) ?? [] }
            guard docs.allSatisfy({ !$0.isEmpty }), queries.allSatisfy({ !$0.isEmpty }) else { throw NSError(domain: "Encoding failed error=\(bge.lastError ?? "unknown"), native=\(native), documents=\(docs.enumerated().filter { $0.element.isEmpty }.map(\.offset)), queries=\(queries.enumerated().filter { $0.element.isEmpty }.map(\.offset))", code: 2) }
            let ranks = queries.enumerated().map { index, query in
                docs.indices.sorted { SemanticEncoder.cosine(query, docs[$0]) > SemanticEncoder.cosine(query, docs[$1]) }.firstIndex(of: index)! + 1
            }
            report[native ? "bge" : "apple"] = ["model": native ? bge.modelID : apple.modelID, "ranks": ranks,
                "top1": Double(ranks.filter { $0 == 1 }.count) / Double(ranks.count),
                "top5": Double(ranks.filter { $0 <= 5 }.count) / Double(ranks.count),
                "mrr": ranks.reduce(0.0) { $0 + 1 / Double($1) } / Double(ranks.count),
                "seconds": Date().timeIntervalSince(start), "documents": docs, "queries": queries]
        }
        try JSONSerialization.data(withJSONObject: report).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        print("Wrote local evaluation; no document text was uploaded.")
    }
}
