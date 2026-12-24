import Foundation

struct EmbeddingInput: Sendable {
    let id: Int64
    let text: String
}

struct EncodedPassage: Sendable {
    let id: Int64
    let modelID: String
    let data: Data
}

/// Serial workers own independent NaturalLanguage models. The database actor
/// stays available while they encode, and the pool size scales with CPU cores.
struct EmbeddingWorkers: Sendable {
    static let shared = EmbeddingWorkers()
    private let workers: [EmbeddingWorker]

    init(workerCount: Int = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)) {
        self.workers = (0..<max(1, workerCount)).map { _ in EmbeddingWorker() }
    }

    func encode(_ inputs: [EmbeddingInput]) async throws -> [EncodedPassage] {
        guard !inputs.isEmpty else { return [] }
        try Task.checkCancellation()
        let count = min(workers.count, inputs.count)
        let chunkSize = (inputs.count + count - 1) / count
        return try await withThrowingTaskGroup(of: (Int, [EncodedPassage]).self) { group in
            for index in 0..<count {
                let start = index * chunkSize
                let end = min(start + chunkSize, inputs.count)
                guard start < end else { continue }
                let slice = Array(inputs[start..<end])
                let worker = workers[index]
                group.addTask {
                    (index, try await worker.encode(slice))
                }
            }
            var chunks: [(Int, [EncodedPassage])] = []
            chunks.reserveCapacity(count)
            for try await chunk in group {
                chunks.append(chunk)
            }
            return chunks.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }
}

private actor EmbeddingWorker {
    private var encoder: SemanticEncoder?

    func encode(_ inputs: [EmbeddingInput]) throws -> [EncodedPassage] {
        guard !inputs.isEmpty else { return [] }
        try Task.checkCancellation()
        if encoder == nil { encoder = SemanticEncoder() }
        guard let encoder else { return [] }
        return try inputs.compactMap { input in
            try Task.checkCancellation()
            guard let vector = encoder.encode(input.text) else { return nil }
            return EncodedPassage(id: input.id, modelID: encoder.modelID, data: SemanticEncoder.pack(vector))
        }
    }
}
