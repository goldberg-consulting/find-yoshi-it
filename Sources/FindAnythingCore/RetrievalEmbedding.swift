import CoreML
import Foundation

/// Native, local BGE inference. Missing assets leave the existing index/search usable.
public final class RetrievalEmbedding {
    public static let embeddingDimension = 384
    public var dimension: Int { Self.embeddingDimension }
    public let modelID: String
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
    }

    public func encode(_ text: String, query: Bool = false) -> [Float]? {
        guard !Task.isCancelled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let input = (query ? "Represent this sentence for searching relevant passages: " : "") + String(text.prefix(8192))
        if let cached = cache[input] { return cached }
        let tokens = tokenizer.encode(input)
        let length = [16, 32, 64, 128, 256, 512].first { $0 >= tokens.count } ?? 512
        guard let ids = try? MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32),
              let mask = try? MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32) else { return nil }
        for i in 0..<length {
            ids[i] = NSNumber(value: i < tokens.count ? tokens[i] : 0)
            mask[i] = NSNumber(value: i < tokens.count ? 1 : 0)
        }
        let prediction: MLFeatureProvider
        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
            prediction = try model.prediction(from: provider)
        } catch { lastError = error.localizedDescription; return nil }
        guard let output = prediction.featureValue(for: "embedding")?.multiArrayValue, output.count == Self.embeddingDimension else {
            lastError = "Missing \(Self.embeddingDimension)-dimensional output: " + prediction.featureNames.sorted().joined(separator: ",")
            return nil
        }
        let raw = (0..<output.count).map { output[$0].floatValue }
        let norm = sqrt(raw.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0, raw.allSatisfy(\.isFinite) else { lastError = "Nonfinite or zero embedding"; return nil }
        let vector = raw.map { $0 / norm }
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[input] = vector
        return vector
    }
}

struct WordPieceTokenizer {
    let vocabulary: [String: Int]
    init(vocabulary: [String]) {
        self.vocabulary = Dictionary(vocabulary.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    func encode(_ text: String) -> [Int] {
        let specials = ["[CLS]": 101, "[SEP]": 102, "[PAD]": 0, "[UNK]": 100, "[MASK]": 103]
        let expression = try! NSRegularExpression(pattern: "\\[(?:CLS|SEP|PAD|UNK|MASK)\\]")
        let ns = text as NSString
        let matches = expression.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if !matches.isEmpty {
            var pieces: [Int] = [], offset = 0
            for match in matches {
                let before = ns.substring(with: NSRange(location: offset, length: match.range.location - offset))
                pieces += encode(before).dropFirst().dropLast()
                pieces.append(specials[ns.substring(with: match.range)]!)
                offset = NSMaxRange(match.range)
            }
            pieces += encode(ns.substring(from: offset)).dropFirst().dropLast()
            return [101] + pieces.prefix(510) + [102]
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
        var ids = [101]
        for word in words {
            let chars = Array(word)
            var start = 0, pieces: [Int] = []
            if chars.count > 100 { pieces = [100] }
            else {
                while start < chars.count {
                    var end = chars.count
                    var found: Int?
                    while end > start {
                        let piece = (start > 0 ? "##" : "") + String(chars[start..<end])
                        if let id = vocabulary[piece] { found = id; break }
                        end -= 1
                    }
                    guard let found else { pieces = [100]; break }
                    pieces.append(found); start = end
                }
            }
            ids += pieces.prefix(max(0, 511 - ids.count))
            if ids.count >= 511 { break }
        }
        return ids + [102]
    }
}
