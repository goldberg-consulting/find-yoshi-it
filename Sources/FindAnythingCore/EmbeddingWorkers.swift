import Foundation

struct EmbeddingInput: Sendable {
    let id: Int64
    let text: String
    let title: String?

    init(id: Int64, text: String, title: String? = nil) {
        self.id = id
        self.text = text
        self.title = title
    }
}

struct EncodedPassage: Sendable {
    let id: Int64
    let modelID: String
    let data: Data
    let vector: [Float]
}

/// Serial workers own independent embedding models (Core ML BGE or NaturalLanguage).
/// The database actor stays available while they encode.
struct EmbeddingWorkers: Sendable {
    static let shared = EmbeddingWorkers()
    private static let coreMLWorkerLimit = 2
    private let workers: [EmbeddingWorker]

    init(
        workerCount: Int = max(2, ProcessInfo.processInfo.activeProcessorCount / 2),
        encoderFactory: @escaping @Sendable () -> SemanticEncoder = { SemanticEncoder() }
    ) {
        self.workers = (0..<max(1, workerCount)).map { _ in EmbeddingWorker(encoderFactory: encoderFactory) }
    }

    func encode(_ inputs: [EmbeddingInput], preferBoundedCoreMLConcurrency: Bool = false) async throws -> [EncodedPassage] {
        guard !inputs.isEmpty else { return [] }
        try Task.checkCancellation()
        let poolLimit = preferBoundedCoreMLConcurrency ? min(Self.coreMLWorkerLimit, workers.count) : workers.count
        let count = min(poolLimit, inputs.count)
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
    private let encoderFactory: @Sendable () -> SemanticEncoder
    private var encoder: SemanticEncoder?

    init(encoderFactory: @escaping @Sendable () -> SemanticEncoder) {
        self.encoderFactory = encoderFactory
    }

    func encode(_ inputs: [EmbeddingInput]) throws -> [EncodedPassage] {
        guard !inputs.isEmpty else { return [] }
        try Task.checkCancellation()
        if encoder == nil { encoder = encoderFactory() }
        guard let encoder, encoder.isAvailable else { return [] }
        var output: [EncodedPassage] = []
        output.reserveCapacity(inputs.count)
        let batchSize = RetrievalEmbedding.preferredBatchSize
        var offset = 0
        while offset < inputs.count {
            try Task.checkCancellation()
            let end = min(offset + batchSize, inputs.count)
            let slice = inputs[offset..<end]
            offset = end
            let vectors = encoder.encodePassagesBatch(slice.map { ($0.text, $0.title) })
            for (input, vector) in zip(slice, vectors) {
                guard let vector else { continue }
                let packed = SemanticEncoder.pack(vector)
                guard !packed.isEmpty else { continue }
                output.append(EncodedPassage(id: input.id, modelID: encoder.modelID, data: packed, vector: vector))
            }
        }
        return output
    }
}
