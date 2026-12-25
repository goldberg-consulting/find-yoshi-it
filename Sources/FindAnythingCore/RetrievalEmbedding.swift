import CoreML
import Foundation

/// Native, local BGE inference. Missing assets leave the existing index/search usable.
public final class RetrievalEmbedding {
    public static let embeddingDimension = 384
    public static let preferredBatchSize = 32
    private static let lengthBuckets = [16, 32, 64, 128, 256, 512]

    public var dimension: Int { Self.embeddingDimension }
    public let modelID: String
    public let maxBatchSize: Int
    public private(set) var lastError: String?
    private let model: MLModel
    private let tokenizer: WordPieceTokenizer
    private var cache: [String: [Float]] = [:]

    public static func configuredModelDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        for key in ["TROVE_MODEL_DIR", "FINDYOSHI_MODEL_DIR"] {
            if let value = environment[key], !value.isEmpty {
                return URL(fileURLWithPath: value)
            }
        }
        return nil
    }

    public init?(directory: URL? = nil) {
        let root = directory ?? Self.configuredModelDirectory()
            ?? Bundle.main.resourceURL?.appendingPathComponent("SemanticModel")
        guard let root,
              let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["model"] as? String == "BAAI/bge-small-en-v1.5",
              let revision = manifest["revision"] as? String,
              let vocab = try? String(contentsOf: root.appendingPathComponent("vocab.txt"), encoding: .utf8) else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let loaded = try? MLModel(contentsOf: root.appendingPathComponent("BGE.mlmodelc"), configuration: config) else { return nil }
        self.model = loaded
        self.tokenizer = WordPieceTokenizer(vocabulary: vocab.components(separatedBy: .newlines))
        self.modelID = "bge-small-en-v1.5-\(revision)-coreml-fp16-cls-query-v1"
        self.maxBatchSize = Self.detectMaxBatchSize(for: loaded)
    }

    public func encode(_ text: String, query: Bool = false) -> [Float]? {
        guard !Task.isCancelled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let input = Self.formatInput(text, query: query)
        if let cached = cache[input] { return cached }
        let tokens = tokenizer.encode(input)
        guard let provider = makeSingleFeatureProvider(tokens: tokens) else { return nil }
        let prediction: MLFeatureProvider
        do {
            prediction = try model.prediction(from: provider)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
        guard let vector = extractNormalizedVector(from: prediction, rowIndex: 0) else { return nil }
        storeInCache(input, vector: vector)
        return vector
    }

    /// Encodes multiple texts in batched Core ML calls, using true `[B, L]` tensor batching when
    /// the compiled model supports a flexible batch dimension and `MLArrayBatchProvider` otherwise.
    public func encodeBatch(_ texts: [String], query: Bool = false) -> [[Float]?] {
        guard !texts.isEmpty else { return [] }
        if texts.count == 1 {
            return [encode(texts[0], query: query)]
        }

        var results = [[Float]?](repeating: nil, count: texts.count)
        var pendingByInput: [String: [Int]] = [:]
        var uniqueInputs: [String] = []
        uniqueInputs.reserveCapacity(texts.count)

        for (index, text) in texts.enumerated() {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let input = Self.formatInput(text, query: query)
            if let cached = cache[input] {
                results[index] = cached
                continue
            }
            if pendingByInput[input] == nil {
                uniqueInputs.append(input)
                pendingByInput[input] = [index]
            } else {
                pendingByInput[input]?.append(index)
            }
        }

        guard !uniqueInputs.isEmpty else { return results }

        let tokenized: [(input: String, tokens: [Int], bucketLength: Int)] = uniqueInputs.map { input in
            let tokens = tokenizer.encode(input)
            let bucket = Self.bucketLength(for: tokens.count)
            return (input, tokens, bucket)
        }

        if maxBatchSize > 1 {
            encodeTensorBatches(tokenized, pendingByInput: pendingByInput, into: &results)
        } else {
            encodeProviderBatches(tokenized, pendingByInput: pendingByInput, into: &results)
        }
        return results
    }

    // MARK: - Batched Inference Helpers

    private func encodeTensorBatches(
        _ items: [(input: String, tokens: [Int], bucketLength: Int)],
        pendingByInput: [String: [Int]],
        into results: inout [[Float]?]
    ) {
        let grouped = Dictionary(grouping: items, by: \.bucketLength)
        let chunkLimit = max(1, min(maxBatchSize, Self.preferredBatchSize))

        for length in Self.lengthBuckets {
            guard let group = grouped[length], !group.isEmpty else { continue }
            var offset = 0
            while offset < group.count {
                if Task.isCancelled { return }
                let end = min(offset + chunkLimit, group.count)
                let slice = Array(group[offset..<end])
                offset = end

                if slice.count == 1 {
                    if let vector = predictSingle(tokens: slice[0].tokens) {
                        recordVector(vector, for: slice[0].input, pendingByInput: pendingByInput, into: &results)
                    }
                    continue
                }

                if let vectors = predictTensorBatch(slice: slice, length: length) {
                    for (idx, item) in slice.enumerated() {
                        if let vector = vectors[idx] {
                            recordVector(vector, for: item.input, pendingByInput: pendingByInput, into: &results)
                        }
                    }
                } else {
                    // Graceful fallback to individual predictions if a runtime shape mismatch occurs.
                    for item in slice {
                        if Task.isCancelled { return }
                        if let vector = predictSingle(tokens: item.tokens) {
                            recordVector(vector, for: item.input, pendingByInput: pendingByInput, into: &results)
                        }
                    }
                }
            }
        }
    }

    private func encodeProviderBatches(
        _ items: [(input: String, tokens: [Int], bucketLength: Int)],
        pendingByInput: [String: [Int]],
        into results: inout [[Float]?]
    ) {
        let chunkLimit = Self.preferredBatchSize
        var offset = 0
        while offset < items.count {
            if Task.isCancelled { return }
            let end = min(offset + chunkLimit, items.count)
            let slice = Array(items[offset..<end])
            offset = end

            if slice.count == 1 {
                if let vector = predictSingle(tokens: slice[0].tokens) {
                    recordVector(vector, for: slice[0].input, pendingByInput: pendingByInput, into: &results)
                }
                continue
            }

            var providers: [MLFeatureProvider] = []
            var validItems: [(input: String, tokens: [Int], bucketLength: Int)] = []
            providers.reserveCapacity(slice.count)
            validItems.reserveCapacity(slice.count)

            for item in slice {
                if let provider = makeSingleFeatureProvider(tokens: item.tokens, bucketLength: item.bucketLength) {
                    providers.append(provider)
                    validItems.append(item)
                }
            }
            guard !providers.isEmpty else { continue }

            do {
                let batch = MLArrayBatchProvider(array: providers)
                let outputs = try model.predictions(fromBatch: batch)
                let count = min(outputs.count, validItems.count)
                for i in 0..<count {
                    let featureProvider = outputs.features(at: i)
                    if let vector = extractNormalizedVector(from: featureProvider, rowIndex: 0) {
                        recordVector(vector, for: validItems[i].input, pendingByInput: pendingByInput, into: &results)
                    }
                }
            } catch {
                lastError = error.localizedDescription
                for item in validItems {
                    if Task.isCancelled { return }
                    if let vector = predictSingle(tokens: item.tokens) {
                        recordVector(vector, for: item.input, pendingByInput: pendingByInput, into: &results)
                    }
                }
            }
        }
    }

    private func predictSingle(tokens: [Int]) -> [Float]? {
        guard let provider = makeSingleFeatureProvider(tokens: tokens) else { return nil }
        do {
            let prediction = try model.prediction(from: provider)
            return extractNormalizedVector(from: prediction, rowIndex: 0)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    private func predictTensorBatch(
        slice: [(input: String, tokens: [Int], bucketLength: Int)],
        length: Int
    ) -> [[Float]?]? {
        let batchSize = slice.count
        guard let ids = try? MLMultiArray(shape: [NSNumber(value: batchSize), NSNumber(value: length)], dataType: .int32),
              let mask = try? MLMultiArray(shape: [NSNumber(value: batchSize), NSNumber(value: length)], dataType: .int32) else {
            return nil
        }

        let idRowStride = ids.strides.count >= 2 ? ids.strides[0].intValue : length
        let idColStride = ids.strides.last?.intValue ?? 1
        let maskRowStride = mask.strides.count >= 2 ? mask.strides[0].intValue : length
        let maskColStride = mask.strides.last?.intValue ?? 1

        if idColStride == 1 && maskColStride == 1 {
            let idsPtr = ids.dataPointer.assumingMemoryBound(to: Int32.self)
            let maskPtr = mask.dataPointer.assumingMemoryBound(to: Int32.self)
            for (row, item) in slice.enumerated() {
                let idsRow = idsPtr.advanced(by: row * idRowStride)
                let maskRow = maskPtr.advanced(by: row * maskRowStride)
                let activeCount = min(item.tokens.count, length)
                for col in 0..<activeCount {
                    idsRow[col] = Int32(item.tokens[col])
                    maskRow[col] = 1
                }
                if activeCount < length {
                    let padBytes = (length - activeCount) * MemoryLayout<Int32>.stride
                    memset(idsRow.advanced(by: activeCount), 0, padBytes)
                    memset(maskRow.advanced(by: activeCount), 0, padBytes)
                }
            }
        } else {
            for (row, item) in slice.enumerated() {
                let activeCount = min(item.tokens.count, length)
                for col in 0..<length {
                    let idx: [NSNumber] = [NSNumber(value: row), NSNumber(value: col)]
                    ids[idx] = NSNumber(value: col < activeCount ? item.tokens[col] : 0)
                    mask[idx] = NSNumber(value: col < activeCount ? 1 : 0)
                }
            }
        }

        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
            let prediction = try model.prediction(from: provider)
            return (0..<batchSize).map { row in
                extractNormalizedVector(from: prediction, rowIndex: row)
            }
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    private func makeSingleFeatureProvider(tokens: [Int], bucketLength: Int? = nil) -> MLFeatureProvider? {
        let length = bucketLength ?? Self.bucketLength(for: tokens.count)
        guard let ids = try? MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32),
              let mask = try? MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32) else { return nil }
        let activeCount = min(tokens.count, length)
        if ids.strides.last?.intValue == 1 && mask.strides.last?.intValue == 1 {
            let idsPtr = ids.dataPointer.assumingMemoryBound(to: Int32.self)
            let maskPtr = mask.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<activeCount {
                idsPtr[i] = Int32(tokens[i])
                maskPtr[i] = 1
            }
            if activeCount < length {
                let padBytes = (length - activeCount) * MemoryLayout<Int32>.stride
                memset(idsPtr.advanced(by: activeCount), 0, padBytes)
                memset(maskPtr.advanced(by: activeCount), 0, padBytes)
            }
        } else {
            for i in 0..<length {
                ids[i] = NSNumber(value: i < activeCount ? tokens[i] : 0)
                mask[i] = NSNumber(value: i < activeCount ? 1 : 0)
            }
        }
        return try? MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
    }

    private func extractNormalizedVector(from prediction: MLFeatureProvider, rowIndex: Int) -> [Float]? {
        guard let output = prediction.featureValue(for: "embedding")?.multiArrayValue else {
            lastError = "Missing \(Self.embeddingDimension)-dimensional output: " + prediction.featureNames.sorted().joined(separator: ",")
            return nil
        }
        let dim = Self.embeddingDimension
        let shape = output.shape.map(\.intValue)
        let rowStride: Int
        let colStride: Int
        if shape.count >= 2 {
            guard shape[0] > rowIndex, shape[shape.count - 1] == dim else {
                lastError = "Unexpected embedding output shape: \(shape)"
                return nil
            }
            rowStride = output.strides[0].intValue
            colStride = output.strides.last?.intValue ?? 1
        } else {
            guard rowIndex == 0, output.count == dim else {
                lastError = "Missing \(dim)-dimensional output: " + prediction.featureNames.sorted().joined(separator: ",")
                return nil
            }
            rowStride = dim
            colStride = output.strides.last?.intValue ?? 1
        }

        let baseOffset = rowIndex * rowStride
        var sumSq: Float = 0
        var allFinite = true

        let raw = [Float](unsafeUninitializedCapacity: dim) { buffer, initializedCount in
            if colStride == 1 {
                switch output.dataType {
                case .float32:
                    let ptr = output.dataPointer.assumingMemoryBound(to: Float.self).advanced(by: baseOffset)
                    for i in 0..<dim {
                        let v = ptr[i]
                        if !v.isFinite { allFinite = false }
                        sumSq += v * v
                        buffer[i] = v
                    }
                #if arch(arm64)
                case .float16:
                    let ptr = output.dataPointer.assumingMemoryBound(to: Float16.self).advanced(by: baseOffset)
                    for i in 0..<dim {
                        let v = Float(ptr[i])
                        if !v.isFinite { allFinite = false }
                        sumSq += v * v
                        buffer[i] = v
                    }
                #endif
                case .double:
                    let ptr = output.dataPointer.assumingMemoryBound(to: Double.self).advanced(by: baseOffset)
                    for i in 0..<dim {
                        let v = Float(ptr[i])
                        if !v.isFinite { allFinite = false }
                        sumSq += v * v
                        buffer[i] = v
                    }
                default:
                    for i in 0..<dim {
                        let v = output[baseOffset + i].floatValue
                        if !v.isFinite { allFinite = false }
                        sumSq += v * v
                        buffer[i] = v
                    }
                }
            } else {
                for i in 0..<dim {
                    let v = output[baseOffset + i * colStride].floatValue
                    if !v.isFinite { allFinite = false }
                    sumSq += v * v
                    buffer[i] = v
                }
            }
            initializedCount = dim
        }

        let norm = sqrt(sumSq)
        guard allFinite, norm.isFinite, norm > 0 else {
            lastError = "Nonfinite or zero embedding"
            return nil
        }
        let invNorm = 1 / norm
        return [Float](unsafeUninitializedCapacity: dim) { buffer, initializedCount in
            for i in 0..<dim {
                buffer[i] = raw[i] * invNorm
            }
            initializedCount = dim
        }
    }

    private func recordVector(
        _ vector: [Float],
        for input: String,
        pendingByInput: [String: [Int]],
        into results: inout [[Float]?]
    ) {
        storeInCache(input, vector: vector)
        if let indices = pendingByInput[input] {
            for idx in indices {
                results[idx] = vector
            }
        }
    }

    private func storeInCache(_ input: String, vector: [Float]) {
        if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
        cache[input] = vector
    }

    private static func formatInput(_ text: String, query: Bool) -> String {
        (query ? "Represent this sentence for searching relevant passages: " : "") + String(text.prefix(8192))
    }

    private static func bucketLength(for tokenCount: Int) -> Int {
        lengthBuckets.first { $0 >= tokenCount } ?? 512
    }

    private static func detectMaxBatchSize(for model: MLModel) -> Int {
        guard let constraint = model.modelDescription.inputDescriptionsByName["input_ids"]?.multiArrayConstraint else {
            return 1
        }
        switch constraint.shapeConstraint.type {
        case .range:
            guard let batchRange = constraint.shapeConstraint.sizeRangeForDimension.first?.rangeValue else { return 1 }
            let upper: Int
            if batchRange.length <= 0 {
                upper = batchRange.location
            } else if batchRange.length == Int.max || batchRange.location > Int.max - batchRange.length {
                upper = preferredBatchSize
            } else {
                upper = batchRange.location + batchRange.length - 1
            }
            if upper <= 1 { return 1 }
            return min(preferredBatchSize, upper)
        case .enumerated:
            let maxB = constraint.shapeConstraint.enumeratedShapes.compactMap { $0.first?.intValue }.max() ?? 1
            return max(1, min(preferredBatchSize, maxB))
        default:
            return 1
        }
    }
}

struct WordPieceTokenizer {
    private static let specials: [String: Int] = [
        "[CLS]": 101, "[SEP]": 102, "[PAD]": 0, "[UNK]": 100, "[MASK]": 103
    ]
    private static let specialExpression = try! NSRegularExpression(pattern: "\\[(?:CLS|SEP|PAD|UNK|MASK)\\]")

    let vocabulary: [String: Int]
    init(vocabulary: [String]) {
        self.vocabulary = Dictionary(vocabulary.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    func encode(_ text: String) -> [Int] {
        if text.utf8.contains(UInt8(ascii: "[")) {
            let ns = text as NSString
            let matches = Self.specialExpression.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var pieces: [Int] = [], offset = 0
                for match in matches {
                    let before = ns.substring(with: NSRange(location: offset, length: match.range.location - offset))
                    pieces += encode(before).dropFirst().dropLast()
                    pieces.append(Self.specials[ns.substring(with: match.range)]!)
                    offset = NSMaxRange(match.range)
                }
                pieces += encode(ns.substring(from: offset)).dropFirst().dropLast()
                return [101] + pieces.prefix(510) + [102]
            }
        }

        let words = splitWords(text)
        var ids: [Int] = []
        ids.reserveCapacity(min(words.count + 2, 512))
        ids.append(101)

        for word in words {
            if word.count <= 100, let wholeID = vocabulary[word] {
                ids.append(wholeID)
                if ids.count >= 511 { break }
                continue
            }
            let chars = Array(word)
            var start = 0
            var pieces: [Int] = []
            if chars.count > 100 {
                pieces = [100]
            } else {
                while start < chars.count {
                    var end = chars.count
                    var found: Int?
                    while end > start {
                        let piece = (start > 0 ? "##" : "") + String(chars[start..<end])
                        if let id = vocabulary[piece] { found = id; break }
                        end -= 1
                    }
                    guard let found else { pieces = [100]; break }
                    pieces.append(found)
                    start = end
                }
            }
            ids += pieces.prefix(max(0, 511 - ids.count))
            if ids.count >= 511 { break }
        }
        ids.append(102)
        return ids
    }

    private func splitWords(_ text: String) -> [String] {
        // Fast ASCII path avoids Unicode canonical decomposition and NSCharacterSet bridging
        // for the vast majority of English passages while producing identical token boundaries.
        let utf8 = text.utf8
        var isASCII = true
        for byte in utf8 where byte >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            var words: [String] = []
            words.reserveCapacity(utf8.count / 5 + 1)
            var current: [UInt8] = []
            current.reserveCapacity(24)
            func flush() {
                if !current.isEmpty {
                    words.append(String(decoding: current, as: UTF8.self))
                    current.removeAll(keepingCapacity: true)
                }
            }
            for raw in utf8 {
                let b = (raw >= 65 && raw <= 90) ? (raw + 32) : raw
                if b == 32 || (b >= 9 && b <= 13) {
                    flush()
                    continue
                }
                if b < 32 || b == 127 {
                    continue
                }
                if (b >= 33 && b <= 47) || (b >= 58 && b <= 64) || (b >= 91 && b <= 96) || (b >= 123 && b <= 126) {
                    flush()
                    words.append(String(UnicodeScalar(b)))
                } else {
                    current.append(b)
                }
            }
            flush()
            return words
        }

        var words: [String] = []
        var current = ""
        func flush() { if !current.isEmpty { words.append(current); current = "" } }
        for scalar in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            if CharacterSet.nonBaseCharacters.contains(scalar) { continue }
            let code = scalar.value
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { flush(); continue }
            if CharacterSet.controlCharacters.contains(scalar) || code == 0xFFFD { continue }
            let chinese = (0x4E00...0x9FFF).contains(code) || (0x3400...0x4DBF).contains(code) || (0x20000...0x2FA1F).contains(code) || (0xF900...0xFAFF).contains(code)
            let punctuation = CharacterSet.punctuationCharacters.contains(scalar) || (33...47).contains(code) || (58...64).contains(code) || (91...96).contains(code) || (123...126).contains(code)
            if chinese || punctuation { flush(); words.append(String(scalar)) }
            else { current.unicodeScalars.append(scalar) }
        }
        flush()
        return words
    }
}
