import AppKit
import Darwin
import Foundation
import ImageIO
import PDFKit
import Vision
import zlib

/// Reads supported documents locally, returning bounded passages with source coordinates.
/// Originals are never modified. Cancellation propagates; coverage failures become explicit results.
public struct DocumentExtractor: Sendable {
    /// Changes whenever extraction or passage coordinates require a fresh index.
    public static let version = "1.0"

    /// Extensions whose content can be read by the built-in local extractors.
    public static let supportedExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "mdown", "csv", "tsv", "html", "htm", "rtf",
        "pdf", "docx", "xlsx", "pptx", "epub", "odt", "ods", "odp", "eml", "mbox",
        "png", "jpg", "jpeg", "tiff", "tif", "heic", "webp", "bmp",
        "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "py", "js", "jsx", "ts", "tsx",
        "json", "jsonl", "yaml", "yml", "xml", "toml", "ini", "cfg", "conf", "sh", "zsh", "bash",
        "rs", "go", "java", "kt", "rb", "php", "sql", "css", "scss", "log", "tex", "rst"
    ]

    /// Creates an extractor with conservative per-document resource limits.
    public init() {}

    /// Extracts content and precise locations, optionally recognizing scanned pages and images.
    /// Files exceeding resource limits are reported as failed or partial, never as fully indexed.
    public func extract(url: URL, performOCR: Bool) throws -> ExtractionResult {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) || Self.extensionlessNames.contains(url.lastPathComponent.lowercased()) else {
            return ExtractionResult(passages: [], status: .unsupported, detail: "Content extraction is not available for this format.")
        }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw ReadFailure.invalid("The source is not a regular file.") }
            guard let size = values.fileSize, size <= Limits.fileBytes else {
                throw ReadFailure.limit("File exceeds the 64 MiB extraction limit.")
            }
            switch ext {
            case "pdf": return try extractPDF(document: PDFDocument(url: url), performOCR: performOCR)
            case "png", "jpg", "jpeg", "tiff", "tif", "heic", "webp", "bmp":
                return try extractImage(source: CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary), performOCR: performOCR)
            case "docx", "xlsx", "pptx":
                var archive = try OfficeArchive(url: url, size: size)
                return try extractOffice(archive: &archive, kind: ext)
            case "epub":
                var archive = try OfficeArchive(url: url, size: size)
                return try extractEPUB(archive: &archive)
            case "odt", "ods", "odp":
                var archive = try OfficeArchive(url: url, size: size)
                return try extractOpenDocument(archive: &archive, kind: ext)
            case "eml", "mbox":
                let data = try boundedRead(url, limit: Limits.textBytes)
                return try extractEmail(data: data, kind: ext)
            default:
                let data = try boundedRead(url, limit: Limits.textBytes)
                return try extractTextData(data, ext: ext)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch ReadFailure.locked(let message) {
            return ExtractionResult(passages: [], status: .locked, detail: message)
        } catch {
            let nsError = error as NSError
            let denied = nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadNoPermission.rawValue
            return ExtractionResult(passages: [], status: denied ? .denied : .failed, detail: error.localizedDescription)
        }
    }

    /// Extracts content directly from in-memory bytes (avoiding temporary copies for ordinary files).
    func extract(data: Data, fileName: String, performOCR: Bool) throws -> ExtractionResult {
        try Task.checkCancellation()
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) || Self.extensionlessNames.contains(fileName.lowercased()) else {
            return ExtractionResult(passages: [], status: .unsupported, detail: "Content extraction is not available for this format.")
        }
        do {
            guard data.count <= Limits.fileBytes else {
                throw ReadFailure.limit("File exceeds the 64 MiB extraction limit.")
            }
            switch ext {
            case "pdf": return try extractPDF(document: PDFDocument(data: data), performOCR: performOCR)
            case "png", "jpg", "jpeg", "tiff", "tif", "heic", "webp", "bmp":
                return try extractImage(source: CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), performOCR: performOCR)
            case "docx", "xlsx", "pptx":
                var archive = try OfficeArchive(data: data)
                return try extractOffice(archive: &archive, kind: ext)
            case "epub":
                var archive = try OfficeArchive(data: data)
                return try extractEPUB(archive: &archive)
            case "odt", "ods", "odp":
                var archive = try OfficeArchive(data: data)
                return try extractOpenDocument(archive: &archive, kind: ext)
            case "eml", "mbox":
                guard data.count <= Limits.textBytes else {
                    throw ReadFailure.limit("Email exceeds the 8 MiB extraction limit.")
                }
                return try extractEmail(data: data, kind: ext)
            default:
                guard data.count <= Limits.textBytes else {
                    throw ReadFailure.limit("Text or XML exceeds the 8 MiB extraction limit.")
                }
                return try extractTextData(data, ext: ext)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch ReadFailure.locked(let message) {
            return ExtractionResult(passages: [], status: .locked, detail: message)
        } catch {
            let nsError = error as NSError
            let denied = nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadNoPermission.rawValue
            return ExtractionResult(passages: [], status: denied ? .denied : .failed, detail: error.localizedDescription)
        }
    }

    private func extractTextData(_ data: Data, ext: String) throws -> ExtractionResult {
        let text: String
        if ext == "rtf" {
            // RTF import is local. HTML deliberately uses our own reader to avoid remote resources.
            text = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string
        } else {
            text = try decodeText(data)
        }
        try Task.checkCancellation()
        if ext == "csv" || ext == "tsv" {
            return try extractDelimited(text, delimiter: ext == "tsv" ? "\t" : ",", name: ext.uppercased())
        }
        let isHTML = ext == "html" || ext == "htm"
        let readable = isHTML ? try htmlText(text) : text
        var builder = PassageBuilder()
        try builder.appendLines(readable, markdown: ["md", "markdown", "mdown"].contains(ext), sourceLines: !isHTML && ext != "rtf")
        return builder.result()
    }

    private static let extensionlessNames: Set<String> = ["readme", "license", "makefile", "dockerfile", "gemfile", ".gitignore"]
}

private enum Limits {
    static let fileBytes = 64 * 1_024 * 1_024
    static let textBytes = 8 * 1_024 * 1_024
    static let xmlTotalBytes = 32 * 1_024 * 1_024
    static let textCharacters = 4_000_000
    static let passages = 4_096
    static let passageMin = 600
    static let passageTarget = 800
    static let passageCharacters = 900
    static let passageOverlap = 100
    static let rowBlockCharacters = 800
    static let sparsePDFTextCharacters = 40
    static let ocrConcurrency = 3
    static let pages = 1_000
    static let ocrPages = 100
    static let imageDimension = 2_400
    static let archiveEntries = 20_000
    static let cells = 100_000
}

private enum ReadFailure: LocalizedError {
    case invalid(String), limit(String), locked(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let message), .limit(let message), .locked(let message): return message
        }
    }
}

private func boundedRead(_ url: URL, limit: Int) throws -> Data {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var result = Data()
    while true {
        try Task.checkCancellation()
        guard let chunk = try handle.read(upToCount: min(65_536, limit - result.count + 1)), !chunk.isEmpty else { return result }
        result.append(chunk)
        guard result.count <= limit else { throw ReadFailure.limit("Text or XML exceeds the 8 MiB extraction limit.") }
    }
}

private func decodeText(_ data: Data) throws -> String {
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
    if let text = String(data: data, encoding: .utf8), !text.contains("\0") { return text }
    // A narrow fallback preserves ordinary legacy text without silently indexing binary files.
    guard !data.contains(0), let text = String(data: data, encoding: .windowsCP1252) else {
        throw ReadFailure.invalid("The document is not readable UTF-8, UTF-16, or Windows text.")
    }
    return text
}

struct PassageBuilder {
    var passages: [Passage] = []
    var limited = false
    private var characters = 0
    var full: Bool { passages.count >= Limits.passages || characters >= Limits.textCharacters }

    mutating func append(_ text: String, location: String, page: Int? = nil, line: Int? = nil, sheet: String? = nil, cell: String? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var start = clean.startIndex
        while start < clean.endIndex {
            guard !full else { limited = true; return }
            let remainingBudget = Limits.textCharacters - characters
            guard remainingBudget > 0 else { limited = true; return }
            let maxLength = min(Limits.passageCharacters, remainingBudget)
            let hardEnd = clean.index(start, offsetBy: maxLength, limitedBy: clean.endIndex) ?? clean.endIndex
            let end = hardEnd == clean.endIndex ? hardEnd : splitBoundary(in: clean, start: start, hardEnd: hardEnd)
            let part = String(clean[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty {
                passages.append(Passage(text: part, location: location, page: page, line: line, sheet: sheet, cell: cell))
                characters += part.count
            }
            if end >= clean.endIndex { break }
            start = nextStartWithOverlap(in: clean, previousStart: start, end: end)
        }
    }

    private func splitBoundary(in text: String, start: String.Index, hardEnd: String.Index) -> String.Index {
        let distance = text.distance(from: start, to: hardEnd)
        let preferredMinOffset = min(Limits.passageMin, max(1, distance / 2))
        let minIndex = text.index(start, offsetBy: preferredMinOffset, limitedBy: hardEnd) ?? start
        let preferredWindow = minIndex..<hardEnd

        if let range = text.range(of: "\n\n", options: .backwards, range: preferredWindow) {
            return range.lowerBound
        }
        if let range = text.range(of: "\n", options: .backwards, range: preferredWindow) {
            return range.lowerBound
        }
        if let sentenceEnd = lastSentenceBoundary(in: text, range: preferredWindow) {
            return sentenceEnd
        }
        // Search for any word boundary (whitespace) from hardEnd back to start+1 so we never split mid-word when whitespace exists.
        var cursor = hardEnd
        while cursor > start {
            cursor = text.index(before: cursor)
            if text[cursor].isWhitespace {
                return cursor > start ? cursor : hardEnd
            }
        }
        return hardEnd
    }

    private func lastSentenceBoundary(in text: String, range: Range<String.Index>) -> String.Index? {
        var cursor = range.upperBound
        while cursor > range.lowerBound {
            cursor = text.index(before: cursor)
            let char = text[cursor]
            if char == "." || char == "!" || char == "?" {
                let after = text.index(after: cursor)
                if after < text.endIndex && text[after].isWhitespace {
                    return after
                }
            }
        }
        return nil
    }

    private func nextStartWithOverlap(in text: String, previousStart: String.Index, end: String.Index) -> String.Index {
        let chunkLength = text.distance(from: previousStart, to: end)
        guard chunkLength > Limits.passageOverlap else {
            var next = end
            while next < text.endIndex && text[next].isWhitespace { next = text.index(after: next) }
            return next > previousStart ? next : end
        }
        let overlapStart = text.index(end, offsetBy: -Limits.passageOverlap, limitedBy: previousStart) ?? previousStart
        // Snap overlap start forward to a clean word boundary if whitespace exists before `end`.
        var snapped = overlapStart
        var sawWhitespace = overlapStart > previousStart && text[text.index(before: overlapStart)].isWhitespace
        if !sawWhitespace {
            while snapped < end && !text[snapped].isWhitespace {
                snapped = text.index(after: snapped)
            }
            if snapped < end {
                sawWhitespace = true
            }
        }
        if sawWhitespace {
            while snapped < end && text[snapped].isWhitespace {
                snapped = text.index(after: snapped)
            }
            if snapped < end && snapped > previousStart {
                return snapped
            }
        }
        return overlapStart > previousStart ? overlapStart : end
    }

    mutating func appendLines(_ text: String, markdown: Bool, sourceLines: Bool) throws {
        var updated = self
        var lineNumber = 0
        var firstLine = 1
        var buffer = ""
        var heading: String?
        var stoppedForCancellation = false
        func location(_ endLine: Int) -> String {
            let range = firstLine == endLine ? "Line \(firstLine)" : "Lines \(firstLine)-\(endLine)"
            let label = sourceLines ? range : "Extracted text · \(range.lowercased())"
            return heading.map { "\($0) · \(label.lowercased())" } ?? label
        }
        text.enumerateLines { lineText, stop in
            if Task.isCancelled { stoppedForCancellation = true; stop = true; return }
            lineNumber += 1
            let isHeading = markdown && lineText.hasPrefix("#")
            if !buffer.isEmpty && (buffer.count + lineText.count + 1 > Limits.passageTarget || isHeading) {
                updated.append(buffer, location: location(lineNumber - 1), line: sourceLines ? firstLine : nil)
                buffer = ""
            }
            if isHeading { heading = String(lineText.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces) }
            if buffer.isEmpty { firstLine = lineNumber }
            if lineText.count > Limits.passageCharacters {
                updated.append(lineText, location: location(lineNumber), line: sourceLines ? lineNumber : nil)
            } else {
                if !buffer.isEmpty { buffer += "\n" }
                buffer += lineText
            }
            if updated.full { updated.limited = true; stop = true }
        }
        if stoppedForCancellation { throw CancellationError() }
        if !buffer.isEmpty { updated.append(buffer, location: location(lineNumber), line: sourceLines ? firstLine : nil) }
        self = updated
    }

    func result(detail: String? = nil) -> ExtractionResult {
        ExtractionResult(passages: passages, status: limited ? .partial : .indexed,
                         detail: limited ? "Extraction reached its per-document limit; some content is not indexed." : detail)
    }
}

private extension DocumentExtractor {
    func extractPDF(document: PDFDocument?, performOCR: Bool) throws -> ExtractionResult {
        guard let document else { throw ReadFailure.invalid("The PDF could not be read.") }
        guard !document.isLocked else { throw ReadFailure.locked("This PDF requires a password.") }
        guard document.pageCount > 0 else { throw ReadFailure.invalid("The PDF contains no readable pages.") }
        var builder = PassageBuilder()
        var missingPages = 0
        var ocrCount = 0
        var unreadablePages = 0
        let totalPages = min(document.pageCount, Limits.pages)

        struct PageItem {
            let pageNumber: Int
            let text: String
            let imageForOCR: CGImage?
        }

        var pageItems: [PageItem] = []
        pageItems.reserveCapacity(totalPages)
        for index in 0..<totalPages {
            try Task.checkCancellation()
            autoreleasepool {
                guard let page = document.page(at: index) else { unreadablePages += 1; return }
                let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let needsRecognition = text.isEmpty || (text.count < Limits.sparsePDFTextCharacters && PDFImageDetector().containsImages(page))
                if needsRecognition {
                    if performOCR && ocrCount < Limits.ocrPages {
                        ocrCount += 1
                        if let image = renderPDFPage(page) {
                            pageItems.append(PageItem(pageNumber: index + 1, text: text, imageForOCR: image))
                        } else {
                            unreadablePages += 1
                            if !text.isEmpty {
                                pageItems.append(PageItem(pageNumber: index + 1, text: text, imageForOCR: nil))
                            }
                        }
                    } else {
                        missingPages += 1
                        if !text.isEmpty {
                            pageItems.append(PageItem(pageNumber: index + 1, text: text, imageForOCR: nil))
                        }
                    }
                } else if !text.isEmpty {
                    pageItems.append(PageItem(pageNumber: index + 1, text: text, imageForOCR: nil))
                }
            }
        }

        // Run Vision OCR concurrently across up to 3 workers when multiple pages need OCR.
        let ocrIndices = pageItems.indices.filter { pageItems[$0].imageForOCR != nil }
        var ocrResults = [Int: Result<String, Error>]()
        if ocrIndices.count == 1, let idx = ocrIndices.first, let image = pageItems[idx].imageForOCR {
            do { ocrResults[idx] = .success(try recognize(image)) }
            catch is CancellationError { throw CancellationError() }
            catch { ocrResults[idx] = .failure(error) }
        } else if ocrIndices.count > 1 {
            let semaphore = DispatchSemaphore(value: Limits.ocrConcurrency)
            let group = DispatchGroup()
            let lock = NSLock()
            let queue = DispatchQueue.global(qos: .utility)
            for idx in ocrIndices {
                try Task.checkCancellation()
                guard let image = pageItems[idx].imageForOCR else { continue }
                semaphore.wait()
                group.enter()
                queue.async {
                    defer {
                        semaphore.signal()
                        group.leave()
                    }
                    let outcome: Result<String, Error>
                    do {
                        outcome = .success(try self.recognize(image))
                    } catch {
                        outcome = .failure(error)
                    }
                    lock.lock()
                    ocrResults[idx] = outcome
                    lock.unlock()
                }
            }
            group.wait()
            try Task.checkCancellation()
        }

        for (idx, item) in pageItems.enumerated() {
            try Task.checkCancellation()
            guard !builder.full else { builder.limited = true; break }
            if !item.text.isEmpty {
                builder.append(item.text, location: "Page \(item.pageNumber)", page: item.pageNumber)
            }
            if let outcome = ocrResults[idx] {
                switch outcome {
                case .success(let recognized):
                    // Keep embedded text authoritative and append newly recognized image text.
                    let additional = recognized.split(separator: "\n").filter { !item.text.contains($0) }.joined(separator: "\n")
                    builder.append(additional, location: "Page \(item.pageNumber) · OCR", page: item.pageNumber)
                case .failure(let error):
                    if error is CancellationError { throw CancellationError() }
                    unreadablePages += 1
                }
            }
        }

        builder.limited = builder.limited || document.pageCount > Limits.pages || unreadablePages > 0 || (performOCR && missingPages > 0)
        if missingPages > 0 && !performOCR && !builder.limited {
            return ExtractionResult(passages: builder.passages, status: .needsOCR, detail: "\(missingPages) page(s) contain images or have no embedded text. Enable OCR to recognize scanned content.")
        }
        if unreadablePages > 0 {
            return ExtractionResult(passages: builder.passages, status: builder.passages.isEmpty ? .failed : .partial,
                                    detail: "\(unreadablePages) PDF page(s) could not be extracted or recognized.")
        }
        return builder.result(detail: builder.passages.isEmpty ? "No readable text was found in the PDF." : nil)
    }

    func extractImage(source: CGImageSource?, performOCR: Bool) throws -> ExtractionResult {
        guard performOCR else { return ExtractionResult(passages: [], status: .needsOCR, detail: "Enable OCR to recognize text in this image.") }
        guard let source else {
            throw ReadFailure.invalid("The image could not be decoded.")
        }
        var builder = PassageBuilder()
        let frameCount = CGImageSourceGetCount(source)
        for index in 0..<min(frameCount, Limits.ocrPages) {
            try Task.checkCancellation()
            guard !builder.full else { builder.limited = true; break }
            try autoreleasepool {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
                let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
                guard width > 0, height > 0, width * height <= 100_000_000 else {
                    throw ReadFailure.limit("Image dimensions exceed the 100 megapixel OCR limit.")
                }
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                              kCGImageSourceCreateThumbnailWithTransform: true,
                                              kCGImageSourceThumbnailMaxPixelSize: Limits.imageDimension,
                                              kCGImageSourceShouldCacheImmediately: true]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
                    throw ReadFailure.invalid("The image preview could not be decoded.")
                }
                builder.append(try recognize(image), location: frameCount > 1 ? "Image \(index + 1) · OCR" : "Image · OCR", page: frameCount > 1 ? index + 1 : nil)
            }
        }
        builder.limited = builder.limited || frameCount > Limits.ocrPages
        return builder.result(detail: builder.passages.isEmpty ? "OCR found no readable text." : nil)
    }

    func recognize(_ image: CGImage) throws -> String {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.preferBackgroundProcessing = true
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            try Task.checkCancellation()
            // On hosts without Vision acceleration, keep recognition local and off disk.
            if let text = try fallbackOCR(image) { return text }
            throw error
        }
        try Task.checkCancellation()
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func fallbackOCR(_ image: CGImage) throws -> String? {
        guard let binary = ["/opt/homebrew/bin/tesseract", "/usr/local/bin/tesseract"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: binary)
        task.arguments = ["stdin", "stdout"]
        let input = Pipe(), output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timeout)
        defer { timeout.cancel() }
        try input.fileHandleForWriting.write(contentsOf: png as Data)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        try Task.checkCancellation()
        guard task.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func renderPDFPage(_ page: PDFPage) -> CGImage? {
        guard let reference = page.pageRef else { return nil }
        let bounds = reference.getBoxRect(.cropBox)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(CGFloat(Limits.imageDimension) / max(bounds.width, bounds.height), 3)
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.concatenate(reference.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(reference)
        return context.makeImage()
    }
}

// Images can coexist with embedded headers or page numbers. Inspecting bounded PDF
// resources avoids treating those pages as fully searchable before their OCR pass.
private final class PDFImageDetector {
    private var foundImage = false
    private var visited = 0
    private var depth = 0
    private var uncertain = false

    func containsImages(_ page: PDFPage) -> Bool {
        guard let reference = page.pageRef else { return false }
        var dictionary: CGPDFDictionaryRef? = reference.dictionary
        for _ in 0..<8 {
            guard let current = dictionary else { break }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources {
                inspectResources(resources)
                return foundImage || uncertain
            }
            var parent: CGPDFDictionaryRef?
            _ = CGPDFDictionaryGetDictionary(current, "Parent", &parent)
            dictionary = parent
        }
        return false
    }

    private func inspectResources(_ resources: CGPDFDictionaryRef) {
        guard !foundImage else { return }
        guard depth < 8, visited < 10_000 else { uncertain = true; return }
        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return }
        depth += 1
        defer { depth -= 1 }
        CGPDFDictionaryApplyFunction(objects, { _, object, context in
            guard let context else { return }
            Unmanaged<PDFImageDetector>.fromOpaque(context).takeUnretainedValue().inspectObject(object)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func inspectObject(_ object: CGPDFObjectRef) {
        guard !foundImage else { return }
        guard visited < 10_000 else { uncertain = true; return }
        visited += 1
        var stream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(object, .stream, &stream), let stream else { return }
        guard let dictionary = CGPDFStreamGetDictionary(stream) else { return }
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype else { return }
        if strcmp(subtype, "Image") == 0 { foundImage = true }
        else if strcmp(subtype, "Form") == 0 {
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources { inspectResources(resources) }
        }
    }
}

// Central-directory entries with conservative sizes are decompressed in-process via zlib.
struct OfficeArchive {
    struct Entry {
        let name: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private final class Source {
        let size: Int
        private let data: Data?
        private let handle: FileHandle?

        init(data: Data) {
            self.size = data.count
            self.data = data
            self.handle = nil
        }

        init(url: URL, size: Int) throws {
            self.size = size
            self.data = nil
            self.handle = try FileHandle(forReadingFrom: url)
        }

        deinit {
            try? handle?.close()
        }

        func read(offset: Int, length: Int) throws -> Data {
            guard offset >= 0, length >= 0, offset <= size, length <= size - offset else {
                throw ReadFailure.invalid("The Office archive offsets are out of bounds.")
            }
            if length == 0 { return Data() }
            if let data {
                return data.subdata(in: offset..<(offset + length))
            }
            guard let handle else { throw ReadFailure.invalid("The Office archive source is unavailable.") }
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.read(upToCount: length) ?? Data()
            guard chunk.count == length else {
                throw ReadFailure.invalid("The Office archive is truncated.")
            }
            return chunk
        }
    }

    private let source: Source
    let entries: [String: Entry]
    private var expandedBytes = 0

    init(url: URL, size: Int) throws {
        try self.init(source: try Source(url: url, size: size))
    }

    init(data: Data) throws {
        try self.init(source: Source(data: data))
    }

    private init(source: Source) throws {
        self.source = source
        let size = source.size
        let prefix = try source.read(offset: 0, length: min(8, size))
        if prefix.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) { throw ReadFailure.locked("This Office document is encrypted or uses a legacy container.") }
        guard size >= 22 else { throw ReadFailure.invalid("The Office archive is incomplete.") }
        let tailSize = min(size, 65_557)
        let tail = try source.read(offset: size - tailSize, length: tailSize)
        guard tail.count >= 22 else { throw ReadFailure.invalid("The Office archive is incomplete.") }
        let end = stride(from: tail.count - 22, through: 0, by: -1).first {
            tail.u32($0) == 0x06054B50 && $0 + 22 + Int(tail.u16($0 + 20)) == tail.count
        }
        guard let end, tail.u16(end + 4) == 0, tail.u16(end + 6) == 0,
              tail.u16(end + 8) == tail.u16(end + 10) else { throw ReadFailure.invalid("The Office ZIP directory is invalid or spans multiple disks.") }
        let rawEntryCount = tail.u16(end + 10)
        let rawDirectorySize = tail.u32(end + 12)
        let rawDirectoryOffset = tail.u32(end + 16)
        guard rawEntryCount != 0xFFFF, rawDirectorySize != 0xFFFFFFFF, rawDirectoryOffset != 0xFFFFFFFF else {
            throw ReadFailure.limit("The Office archive directory exceeds extraction limits or uses ZIP64.")
        }
        let entryCount = Int(rawEntryCount)
        let directorySize = Int(rawDirectorySize)
        let directoryOffset = Int(rawDirectoryOffset)
        guard entryCount <= Limits.archiveEntries, directorySize <= Limits.textBytes,
              directoryOffset + directorySize <= size - tailSize + end else {
            throw ReadFailure.limit("The Office archive directory exceeds extraction limits or uses ZIP64.")
        }
        let directory = try source.read(offset: directoryOffset, length: directorySize)
        var found: [String: Entry] = [:]
        var offset = 0
        for _ in 0..<entryCount {
            try Task.checkCancellation()
            guard offset + 46 <= directory.count, directory.u32(offset) == 0x02014B50 else {
                throw ReadFailure.invalid("The Office ZIP directory is corrupt.")
            }
            let flags = directory.u16(offset + 8)
            let method = directory.u16(offset + 10)
            let crc = directory.u32(offset + 16)
            let rawCompressed = directory.u32(offset + 20)
            let rawUncompressed = directory.u32(offset + 24)
            let nameLength = Int(directory.u16(offset + 28))
            let extraLength = Int(directory.u16(offset + 30))
            let commentLength = Int(directory.u16(offset + 32))
            let rawLocalOffset = directory.u32(offset + 42)
            let next = offset + 46 + nameLength + extraLength + commentLength
            guard next <= directory.count,
                  let name = String(data: directory.subdata(in: offset + 46..<offset + 46 + nameLength), encoding: .utf8),
                  !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0"), !name.split(separator: "/").contains(".."),
                  found[name] == nil else { throw ReadFailure.invalid("The Office archive contains invalid or duplicate entry names.") }
            guard flags & 1 == 0 else { throw ReadFailure.locked("This Office archive requires a password.") }
            guard rawCompressed != 0xFFFFFFFF, rawUncompressed != 0xFFFFFFFF, rawLocalOffset != 0xFFFFFFFF else {
                throw ReadFailure.limit("The Office archive uses unsupported ZIP64 entry headers.")
            }
            found[name] = Entry(
                name: name,
                compressionMethod: method,
                crc32: crc,
                compressedSize: Int(rawCompressed),
                uncompressedSize: Int(rawUncompressed),
                localHeaderOffset: Int(rawLocalOffset)
            )
            offset = next
        }
        self.entries = found
    }

    mutating func read(_ name: String) throws -> Data {
        try Task.checkCancellation()
        guard let entry = entries[name] else { throw ReadFailure.invalid("The Office archive is missing \(name).") }
        guard entry.uncompressedSize <= Limits.textBytes, expandedBytes + entry.uncompressedSize <= Limits.xmlTotalBytes else {
            throw ReadFailure.limit("Office XML exceeds the 8 MiB per-part or 32 MiB per-document limit.")
        }
        guard entry.localHeaderOffset + 30 <= source.size else {
            throw ReadFailure.invalid("The Office archive local header is truncated.")
        }
        let localHeader = try source.read(offset: entry.localHeaderOffset, length: 30)
        guard localHeader.u32(0) == 0x04034B50 else {
            throw ReadFailure.invalid("The Office archive local header signature is invalid.")
        }
        let localNameLength = Int(localHeader.u16(26))
        let localExtraLength = Int(localHeader.u16(28))
        let dataOffset = entry.localHeaderOffset + 30 + localNameLength + localExtraLength
        guard dataOffset + entry.compressedSize <= source.size else {
            throw ReadFailure.invalid("The Office archive entry payload is truncated.")
        }
        let compressed = try source.read(offset: dataOffset, length: entry.compressedSize)
        expandedBytes += entry.uncompressedSize

        let output: Data
        switch entry.compressionMethod {
        case 0:
            guard compressed.count == entry.uncompressedSize else {
                throw ReadFailure.invalid("The Office archive stored entry size is invalid.")
            }
            output = compressed
        case 8:
            output = try inflateRawDeflate(compressed, expectedSize: entry.uncompressedSize)
        default:
            throw ReadFailure.invalid("The Office archive uses an unsupported compression method (\(entry.compressionMethod)).")
        }

        guard output.count == entry.uncompressedSize else {
            throw ReadFailure.invalid("The Office archive output size did not match its header.")
        }
        let computedCRC = output.withUnsafeBytes { rawBuffer -> UInt32 in
            guard let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, base, uInt(output.count)))
        }
        guard computedCRC == entry.crc32 else {
            throw ReadFailure.invalid("The Office archive is corrupt or failed its checksum.")
        }
        return output
    }

    private func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 && compressed.isEmpty { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw ReadFailure.invalid("Could not initialize ZIP decompression.")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(expectedSize, Limits.textBytes))
        var chunk = [UInt8](repeating: 0, count: 65_536)

        return try compressed.withUnsafeBytes { inputBuffer -> Data in
            guard let inputBase = inputBuffer.bindMemory(to: Bytef.self).baseAddress else {
                if expectedSize == 0 { return Data() }
                throw ReadFailure.invalid("Empty compressed stream for non-empty ZIP entry.")
            }
            stream.next_in = UnsafeMutablePointer(mutating: inputBase)
            stream.avail_in = uInt(compressed.count)

            while true {
                try Task.checkCancellation()
                let status: Int32 = chunk.withUnsafeMutableBytes { outBuffer in
                    stream.next_out = outBuffer.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(outBuffer.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                if produced > 0 {
                    guard output.count + produced <= expectedSize, output.count + produced <= Limits.textBytes else {
                        throw ReadFailure.limit("Office archive output exceeded its declared size.")
                    }
                    output.append(contentsOf: chunk.prefix(produced))
                }
                if status == Z_STREAM_END {
                    return output
                }
                if status != Z_OK {
                    throw ReadFailure.invalid("Office decompression failed (zlib status \(status)).")
                }
                if stream.avail_in == 0 && produced == 0 {
                    throw ReadFailure.invalid("Office compressed stream ended unexpectedly.")
                }
            }
        }
    }
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 { UInt16(self[offset]) | UInt16(self[offset + 1]) << 8 }
    func u32(_ offset: Int) -> UInt32 { UInt32(u16(offset)) | UInt32(u16(offset + 2)) << 16 }
}

/// A bounded streaming XML reader. DTDs and external entities are never accepted.
private final class XMLWalker: NSObject, XMLParserDelegate {
    var start: ((XMLWalker, String, [String: String]) -> Void)?
    var text: ((XMLWalker, String) -> Void)?
    var end: ((XMLWalker, String) -> Void)?
    var stopped = false
    private var cancelled = false
    private var characters = 0
    private var events = 0

    func parse(_ data: Data) throws {
        let safetyText = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\0", with: "")
        guard !safetyText.contains("<!DOCTYPE"), !safetyText.contains("<!ENTITY") else {
            throw ReadFailure.invalid("Office XML with document types or entities is not supported.")
        }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        let success = parser.parse()
        if cancelled { throw CancellationError() }
        guard success || stopped else { throw ReadFailure.invalid("Office XML is malformed: \(parser.parserError?.localizedDescription ?? "unknown parse error")") }
    }

    private func proceed(_ parser: XMLParser) -> Bool {
        events += 1
        if Task.isCancelled { cancelled = true; parser.abortParsing(); return false }
        if stopped || events > 1_000_000 || characters > Limits.textCharacters {
            stopped = true; parser.abortParsing(); return false
        }
        return true
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        guard proceed(parser) else { return }
        start?(self, elementName.split(separator: ":").last.map(String.init) ?? elementName, attributeDict)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        characters += string.count
        guard proceed(parser) else { return }
        text?(self, string)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard proceed(parser) else { return }
        end?(self, elementName.split(separator: ":").last.map(String.init) ?? elementName)
    }
    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? { nil }
}

private extension DocumentExtractor {
    func extractOffice(archive: inout OfficeArchive, kind: String) throws -> ExtractionResult {
        var builder = PassageBuilder()
        do {
            switch kind {
            case "docx":
                let data = try archive.read("word/document.xml")
                let blocks = try officeParagraphs(data)
                for (index, block) in blocks.values.enumerated() {
                    try Task.checkCancellation()
                    builder.append(block, location: "Paragraph \(index + 1)")
                    if builder.full { builder.limited = true; break }
                }
                builder.limited = builder.limited || blocks.limited
                let extraParts = archive.entries.keys.filter { path in
                    guard path.hasPrefix("word/"), path.hasSuffix(".xml"), path.split(separator: "/").count == 2 else { return false }
                    let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    return ["footnotes", "endnotes", "comments"].contains(name) || name.hasPrefix("header") || name.hasPrefix("footer")
                }.sorted()
                for path in extraParts.prefix(Limits.pages) {
                    try Task.checkCancellation()
                    guard !builder.full else { builder.limited = true; break }
                    let label = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    let extra = try officeParagraphs(archive.read(path))
                    for (index, block) in extra.values.enumerated() {
                        builder.append(block, location: "\(label) · paragraph \(index + 1)")
                        if builder.full { builder.limited = true; break }
                    }
                    builder.limited = builder.limited || extra.limited
                }
                builder.limited = builder.limited || extraParts.count > Limits.pages
            case "pptx":
                // Slide numbers come from the presentation relationship order, not ZIP entry order.
                let rels = try relationships(archive.read("ppt/_rels/presentation.xml.rels"), base: "ppt")
                let walker = XMLWalker()
                var slidePaths: [String?] = []
                var missingSlides = false
                walker.start = { _, name, attributes in
                    guard name == "sldId" else { return }
                    let path = attributes["r:id"].flatMap { rels[$0] }
                    slidePaths.append(path)
                    if path == nil { missingSlides = true }
                }
                try walker.parse(archive.read("ppt/presentation.xml"))
                guard slidePaths.contains(where: { $0 != nil }) else { throw ReadFailure.invalid("The presentation contains no readable slides.") }
                for (index, path) in slidePaths.prefix(Limits.pages).enumerated() {
                    try Task.checkCancellation()
                    guard let path else { continue }
                    let blocks = try officeParagraphs(archive.read(path))
                    builder.append(blocks.values.joined(separator: "\n"), location: "Slide \(index + 1)", page: index + 1)
                    builder.limited = builder.limited || blocks.limited
                    if builder.full { builder.limited = true; break }
                    let slideURL = URL(fileURLWithPath: "/" + path)
                    let parent = String(slideURL.deletingLastPathComponent().path.dropFirst())
                    let relationshipsPath = parent + "/_rels/" + slideURL.lastPathComponent + ".rels"
                    if archive.entries[relationshipsPath] != nil {
                        let links = try relationships(archive.read(relationshipsPath), base: parent)
                        for notePath in Set(links.values.filter { $0.hasPrefix("ppt/notesSlides/") && $0.hasSuffix(".xml") }).sorted() {
                            let notes = try officeParagraphs(archive.read(notePath))
                            builder.append(notes.values.joined(separator: "\n"), location: "Slide \(index + 1) · speaker notes", page: index + 1)
                            builder.limited = builder.limited || notes.limited
                        }
                    }
                }
                builder.limited = builder.limited || walker.stopped || missingSlides || slidePaths.count > Limits.pages
            case "xlsx":
                try extractWorkbook(archive: &archive, builder: &builder)
            default: break
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            if builder.passages.isEmpty { throw error }
            return ExtractionResult(passages: builder.passages, status: .partial, detail: "Some Office content could not be extracted: \(error.localizedDescription)")
        }
        if archive.entries.keys.contains(where: { $0.contains("/media/") || $0.contains("/embeddings/") }) {
            return ExtractionResult(passages: builder.passages, status: .partial,
                                    detail: "Office text was extracted. Embedded images and objects are not extracted or OCR'd." + (builder.limited ? " A document extraction limit was also reached." : ""))
        }
        return builder.result(detail: kind == "xlsx" ? "Spreadsheet formulas use saved values; formulas are not recalculated." : nil)
    }

    func officeParagraphs(_ data: Data) throws -> (values: [String], limited: Bool) {
        let walker = XMLWalker()
        var values: [String] = []
        var paragraphStack: [Int] = []
        var inText = false
        walker.start = { walker, name, _ in
            if name == "p" {
                guard values.count < 100_000 else { walker.stopped = true; return }
                paragraphStack.append(values.count)
                values.append("")
            }
            if name == "t" { inText = true }
            if let index = paragraphStack.last {
                if name == "tab" { values[index] += "\t" }
                if name == "br" { values[index] += "\n" }
            }
        }
        walker.text = { _, text in if inText, let index = paragraphStack.last { values[index] += text } }
        walker.end = { _, name in
            if name == "t" { inText = false }
            if name == "p" { _ = paragraphStack.popLast() }
        }
        try walker.parse(data)
        return (values, walker.stopped)
    }

    func relationships(_ data: Data, base: String) throws -> [String: String] {
        let walker = XMLWalker()
        var paths: [String: String] = [:]
        walker.start = { _, name, attributes in
            guard name == "Relationship", attributes["TargetMode"] != "External",
                  let id = attributes["Id"], let target = attributes["Target"], !target.contains(":") else { return }
            let candidate = target.hasPrefix("/") ? String(target.dropFirst()) : base + "/" + target
            var parts: [String] = []
            for component in candidate.split(separator: "/") {
                if component == ".." { if !parts.isEmpty { parts.removeLast() } }
                else if component != "." { parts.append(String(component)) }
            }
            paths[id] = parts.joined(separator: "/")
        }
        try walker.parse(data)
        guard !walker.stopped else { throw ReadFailure.limit("Office relationships exceed the XML parsing limit.") }
        return paths
    }

    func extractWorkbook(archive: inout OfficeArchive, builder: inout PassageBuilder) throws {
        let rels = try relationships(archive.read("xl/_rels/workbook.xml.rels"), base: "xl")
        let workbook = XMLWalker()
        var sheets: [(name: String, path: String)] = []
        var missingSheets = false
        workbook.start = { _, element, attributes in
            guard element == "sheet" else { return }
            if let name = attributes["name"], let id = attributes["r:id"], let path = rels[id] { sheets.append((name, path)) }
            else { missingSheets = true }
        }
        try workbook.parse(archive.read("xl/workbook.xml"))
        guard !sheets.isEmpty else { throw ReadFailure.invalid("The workbook contains no readable sheets.") }
        var shared: [String] = []
        if archive.entries["xl/sharedStrings.xml"] != nil {
            let strings = XMLWalker()
            var value = ""
            var inText = false
            strings.start = { _, name, _ in
                if name == "si" { value = "" }
                if name == "t" { inText = true }
            }
            strings.text = { _, text in if inText { value += text } }
            strings.end = { walker, name in
                if name == "t" { inText = false }
                if name == "si" {
                    shared.append(value)
                    if shared.count >= Limits.cells { walker.stopped = true }
                }
            }
            try strings.parse(archive.read("xl/sharedStrings.xml"))
            // Partial string tables cannot safely resolve subsequent cell references.
            guard !strings.stopped else { throw ReadFailure.limit("The workbook shared-string table exceeds extraction limits.") }
        }
        for sheet in sheets.prefix(Limits.pages) {
            try Task.checkCancellation()
            let parsed = try sheetCells(archive.read(sheet.path), shared: shared)
            appendSpreadsheetRows(parsed.values, sheetName: sheet.name, builder: &builder)
            builder.limited = builder.limited || parsed.limited
            if builder.full { break }
        }
        builder.limited = builder.limited || workbook.stopped || missingSheets || sheets.count > Limits.pages
    }

    func appendSpreadsheetRows(_ cells: [(reference: String, text: String)], sheetName: String, builder: inout PassageBuilder) {
        guard !cells.isEmpty else { return }
        struct SheetRow {
            let rowNumber: Int
            var cells: [(column: String, reference: String, text: String)]
        }
        var grouped: [SheetRow] = []
        var rowIndexByNumber: [Int: Int] = [:]
        for cell in cells {
            let col = String(cell.reference.prefix(while: { $0.isASCII && $0 >= "A" && $0 <= "Z" }))
            let rowNum = Int(cell.reference.dropFirst(col.count)) ?? 0
            if let existing = rowIndexByNumber[rowNum] {
                grouped[existing].cells.append((col, cell.reference, cell.text))
            } else {
                rowIndexByNumber[rowNum] = grouped.count
                grouped.append(SheetRow(rowNumber: rowNum, cells: [(col, cell.reference, cell.text)]))
            }
        }
        guard !grouped.isEmpty else { return }
        let hasMultipleRows = grouped.count > 1
        var columnHeaders: [String: String] = [:]
        var headerLine: String?
        let dataRows: ArraySlice<SheetRow>
        if hasMultipleRows {
            let headerRow = grouped[0]
            var labels: [String] = []
            for cell in headerRow.cells {
                let clean = cell.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    columnHeaders[cell.column] = clean
                    labels.append(clean)
                }
            }
            if !labels.isEmpty {
                headerLine = String(labels.joined(separator: " | ").prefix(240))
            }
            dataRows = grouped.dropFirst()
        } else {
            dataRows = grouped[...]
        }

        var blockLines: [String] = []
        var blockLength = 0
        var firstRowNumber = 0
        var lastRowNumber = 0
        var firstCell = ""
        var lastCell = ""

        func flushBlock() {
            guard !blockLines.isEmpty else { return }
            let prefix = headerLine.map { $0 + "\n" } ?? ""
            let content = prefix + blockLines.joined(separator: "\n")
            let cellRange = firstCell == lastCell ? firstCell : "\(firstCell):\(lastCell)"
            let rowLabel = firstRowNumber == lastRowNumber ? "Row \(firstRowNumber)" : "Rows \(firstRowNumber)-\(lastRowNumber)"
            builder.append(content, location: "\(sheetName) · \(rowLabel)", sheet: sheetName, cell: cellRange)
            blockLines.removeAll(keepingCapacity: true)
            blockLength = 0
        }

        for row in dataRows {
            guard !builder.full else { builder.limited = true; break }
            let formattedCells = row.cells.map { cell -> String in
                if let header = columnHeaders[cell.column] {
                    return "\(header): \(cell.text)"
                }
                return "\(cell.reference): \(cell.text)"
            }.joined(separator: " | ")
            let rowLine = "Row \(row.rowNumber): \(formattedCells)"
            let headerOverhead = headerLine.map { $0.count + 1 } ?? 0
            if !blockLines.isEmpty && headerOverhead + blockLength + rowLine.count + 1 > Limits.rowBlockCharacters {
                flushBlock()
                if builder.full { builder.limited = true; break }
            }
            if blockLines.isEmpty {
                firstRowNumber = row.rowNumber
                firstCell = row.cells.first?.reference ?? ""
            }
            lastRowNumber = row.rowNumber
            lastCell = row.cells.last?.reference ?? lastCell
            blockLines.append(rowLine)
            blockLength += rowLine.count + 1
        }
        if !builder.full { flushBlock() }
    }

    func sheetCells(_ data: Data, shared: [String]) throws -> (values: [(reference: String, text: String)], limited: Bool) {
        let walker = XMLWalker()
        var cells: [(reference: String, text: String)] = []
        var reference = ""
        var type = ""
        var value = ""
        var formula = ""
        var current = ""
        var invalidReference = false
        walker.start = { _, name, attributes in
            if name == "c" { reference = attributes["r"] ?? ""; type = attributes["t"] ?? ""; value = ""; formula = "" }
            if ["v", "t", "f"].contains(name) { current = name }
        }
        walker.text = { _, text in
            if current == "f" { formula += text }
            else if current == "v" || current == "t" { value += text }
        }
        walker.end = { walker, name in
            if name == current { current = "" }
            guard name == "c" else { return }
            var resolved = value
            if type == "s" {
                if let index = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), shared.indices.contains(index) { resolved = shared[index] }
                else { invalidReference = true; return }
            } else if type == "b" { resolved = value == "1" ? "TRUE" : "FALSE" }
            if !formula.isEmpty { resolved = "=\(formula)" + (resolved.isEmpty ? "" : " [saved value: \(resolved)]") }
            guard !resolved.isEmpty else { return }
            guard validCellReference(reference) else { invalidReference = true; return }
            cells.append((reference, resolved))
            if cells.count >= Limits.cells { walker.stopped = true }
        }
        try walker.parse(data)
        return (cells, walker.stopped || invalidReference)
    }

    func validCellReference(_ value: String) -> Bool {
        let letters = value.prefix(while: { $0.isASCII && $0 >= "A" && $0 <= "Z" })
        let digits = value.dropFirst(letters.count)
        guard (1...3).contains(letters.count), !digits.isEmpty, digits.count <= 7,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }), let row = Int(digits), (1...1_048_576).contains(row) else { return false }
        let column = letters.utf8.reduce(0) { $0 * 26 + Int($1) - 64 }
        return column <= 16_384
    }
}

private extension DocumentExtractor {
    func extractDelimited(_ text: String, delimiter: Character, name: String) throws -> ExtractionResult {
        var builder = PassageBuilder()
        var field = ""
        var fieldCharacters = 0
        var row: [String] = []
        var quoted = false
        var closedQuote = false
        var index = text.startIndex
        var rowNumber = 1
        var physicalLine = 1
        var rowStartLine = 1
        var visited = 0

        var columnHeaders: [Int: String] = [:]
        var headerLine: String?
        var pendingHeaderRow: (line: Int, text: String, cellRange: String)?
        var hasDataRows = false

        var blockLines: [String] = []
        var blockLength = 0
        var blockFirstRow = 0
        var blockLastRow = 0
        var blockFirstLine = 0
        var blockFirstCell = ""
        var blockLastCell = ""

        func flushBlock() {
            guard !blockLines.isEmpty else { return }
            let prefix = headerLine.map { $0 + "\n" } ?? ""
            let content = prefix + blockLines.joined(separator: "\n")
            let cellRange = blockFirstCell == blockLastCell ? blockFirstCell : "\(blockFirstCell):\(blockLastCell)"
            let rowLabel = blockFirstRow == blockLastRow ? "Row \(blockFirstRow)" : "Rows \(blockFirstRow)-\(blockLastRow)"
            builder.append(content, location: "\(name) · \(rowLabel) · line \(blockFirstLine)", line: blockFirstLine, sheet: name, cell: cellRange)
            blockLines.removeAll(keepingCapacity: true)
            blockLength = 0
        }

        func flushAll() {
            flushBlock()
            if !hasDataRows, let pending = pendingHeaderRow, !builder.full {
                builder.append(pending.text, location: "\(name) · Row 1 · line \(pending.line)", line: pending.line, sheet: name, cell: pending.cellRange)
                pendingHeaderRow = nil
            }
        }

        func finishRow() {
            row.append(field)
            let nonEmpty: [(column: Int, value: String, cell: String)] = row.enumerated().compactMap { column, value in
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return (column, value, spreadsheetColumn(column + 1) + String(rowNumber))
            }
            if !nonEmpty.isEmpty {
                if rowNumber == 1 {
                    var labels: [String] = []
                    for item in nonEmpty {
                        let clean = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                        columnHeaders[item.column] = clean
                        labels.append(clean)
                    }
                    let joined = String(labels.joined(separator: " | ").prefix(240))
                    headerLine = joined
                    let firstCell = nonEmpty.first!.cell
                    let lastCell = nonEmpty.last!.cell
                    let cellRange = firstCell == lastCell ? firstCell : "\(firstCell):\(lastCell)"
                    pendingHeaderRow = (line: rowStartLine, text: joined, cellRange: cellRange)
                } else {
                    hasDataRows = true
                    pendingHeaderRow = nil
                    let formattedCells = nonEmpty.map { item -> String in
                        if let header = columnHeaders[item.column] {
                            return "\(header): \(item.value)"
                        }
                        return "\(item.cell): \(item.value)"
                    }.joined(separator: " | ")
                    let rowLine = "Row \(rowNumber): \(formattedCells)"
                    let headerOverhead = headerLine.map { $0.count + 1 } ?? 0
                    if !blockLines.isEmpty && headerOverhead + blockLength + rowLine.count + 1 > Limits.rowBlockCharacters {
                        flushBlock()
                    }
                    if !builder.full {
                        if blockLines.isEmpty {
                            blockFirstRow = rowNumber
                            blockFirstLine = rowStartLine
                            blockFirstCell = nonEmpty.first!.cell
                        }
                        blockLastRow = rowNumber
                        blockLastCell = nonEmpty.last!.cell
                        blockLines.append(rowLine)
                        blockLength += rowLine.count + 1
                    }
                }
            }
            row.removeAll(keepingCapacity: true); field = ""; fieldCharacters = 0; closedQuote = false; rowNumber += 1
        }
        while index < text.endIndex {
            visited += 1
            if visited % 4_096 == 0 { try Task.checkCancellation() }
            let character = text[index]
            let next = text.index(after: index)
            if quoted {
                if character == "\"" {
                    if next < text.endIndex && text[next] == "\"" { field.append("\""); fieldCharacters += 1; index = text.index(after: next); continue }
                    quoted = false; closedQuote = true
                } else { field.append(character); fieldCharacters += 1 }
            } else if character == "\"" && field.isEmpty && !closedQuote {
                quoted = true
            } else if character == delimiter {
                row.append(field); field = ""; fieldCharacters = 0; closedQuote = false
                if row.count > 16_384 { throw ReadFailure.limit("The delimited document exceeds 16,384 columns.") }
            } else if character == "\n" || character == "\r\n" || character == "\r" {
                finishRow()
                if builder.full { builder.limited = true; break }
            } else if closedQuote && !character.isWhitespace {
                throw ReadFailure.invalid("The delimited document contains characters after a closing quote.")
            } else if !closedQuote { field.append(character); fieldCharacters += 1 }
            if character == "\n" || character == "\r\n" || character == "\r" {
                physicalLine += 1
                if !quoted { rowStartLine = physicalLine }
            }
            if fieldCharacters > Limits.textCharacters { throw ReadFailure.limit("A delimited field exceeds the extraction character limit.") }
            index = next
        }
        guard !quoted else {
            flushAll()
            if !builder.passages.isEmpty { return ExtractionResult(passages: builder.passages, status: .partial, detail: "A quoted field was not terminated; later rows were not indexed.") }
            throw ReadFailure.invalid("The delimited document has an unterminated quoted field.")
        }
        if !builder.full && (!field.isEmpty || !row.isEmpty || closedQuote) { finishRow() }
        flushAll()
        return builder.result()
    }

    func spreadsheetColumn(_ number: Int) -> String {
        var number = number
        var result = ""
        while number > 0 {
            let remainder = (number - 1) % 26
            if let scalar = UnicodeScalar(65 + remainder) { result = String(Character(scalar)) + result }
            number = (number - 1) / 26
        }
        return result
    }

    func htmlText(_ html: String) throws -> String {
        var result = ""
        var index = html.startIndex
        var hiddenTag: String?
        var visited = 0
        let blocks: Set<String> = ["p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "section", "article", "header", "footer"]
        let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "\u{2013}", "mdash": "\u{2014}", "copy": "©"]
        while index < html.endIndex {
            visited += 1
            if visited % 4_096 == 0 { try Task.checkCancellation() }
            if html[index] == "<" {
                if html[index...].hasPrefix("<!--") {
                    guard let end = html.range(of: "-->", range: html.index(index, offsetBy: 4)..<html.endIndex) else { break }
                    index = end.upperBound
                    continue
                }
                let after = html.index(after: index)
                var end = after
                var quote: Character?
                while end < html.endIndex {
                    let character = html[end]
                    if let active = quote { if character == active { quote = nil } }
                    else if character == "\"" || character == "'" { quote = character }
                    else if character == ">" { break }
                    end = html.index(after: end)
                    visited += 1
                    if visited % 4_096 == 0 { try Task.checkCancellation() }
                }
                guard end < html.endIndex else { break }
                let tag = html[after..<end].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let closing = tag.hasPrefix("/")
                let name = String(tag.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter || $0.isNumber }))
                if ["script", "style", "noscript", "template", "head"].contains(name) {
                    if !closing && ["script", "style"].contains(name) {
                        let bodyStart = html.index(after: end)
                        guard let closingTag = html.range(of: "</" + name, options: .caseInsensitive, range: bodyStart..<html.endIndex),
                              let closingEnd = html[closingTag.upperBound...].firstIndex(of: ">") else { break }
                        index = html.index(after: closingEnd)
                        continue
                    }
                    if closing && hiddenTag == name { hiddenTag = nil }
                    else if !closing && hiddenTag == nil { hiddenTag = name }
                }
                if hiddenTag == nil && blocks.contains(name) { result += "\n" }
                index = html.index(after: end)
                continue
            }
            if hiddenTag == nil {
                if html[index] == "&" {
                    let after = html.index(after: index)
                    let limit = html.index(after, offsetBy: 12, limitedBy: html.endIndex) ?? html.endIndex
                    if let end = html[after..<limit].firstIndex(of: ";") {
                        let token = String(html[after..<end])
                        var decoded = entities[token]
                        if token.hasPrefix("#") {
                            let hexadecimal = token.lowercased().hasPrefix("#x")
                            let digits = token.dropFirst(hexadecimal ? 2 : 1)
                            if let number = UInt32(digits, radix: hexadecimal ? 16 : 10), let scalar = UnicodeScalar(number) { decoded = String(scalar) }
                        }
                        if let decoded { result += decoded; index = html.index(after: end); continue }
                    }
                }
                result.append(html[index])
            }
            index = html.index(after: index)
        }
        return result
    }

    func collapseBlankLines(_ text: String) -> String {
        var lines: [String] = []
        var previousBlank = true
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !previousBlank {
                    lines.append("")
                    previousBlank = true
                }
            } else {
                lines.append(trimmed)
                previousBlank = false
            }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}

// MARK: - EPUB Extraction

private extension DocumentExtractor {
    func extractEPUB(archive: inout OfficeArchive) throws -> ExtractionResult {
        let containerData = try archive.read("META-INF/container.xml")
        let containerWalker = XMLWalker()
        var preferredOPF: String?
        var fallbackOPF: String?
        containerWalker.start = { _, name, attributes in
            guard name == "rootfile", let fullPath = attributes["full-path"], !fullPath.isEmpty else { return }
            if attributes["media-type"] == "application/oebps-package+xml" {
                if preferredOPF == nil { preferredOPF = fullPath }
            } else if fallbackOPF == nil {
                fallbackOPF = fullPath
            }
        }
        try containerWalker.parse(containerData)
        guard let rawOPFPath = preferredOPF ?? fallbackOPF,
              let opfPath = lookupArchiveEntry(resolveArchivePath(rawOPFPath, base: ""), in: archive) else {
            throw ReadFailure.invalid("The EPUB container does not reference a readable OPF package.")
        }

        let opfBase: String
        if let slash = opfPath.lastIndex(of: "/") {
            opfBase = String(opfPath[..<slash])
        } else {
            opfBase = ""
        }

        struct ManifestItem {
            let href: String
            let mediaType: String
        }
        var manifest: [String: ManifestItem] = [:]
        var spineIDs: [String] = []
        let opfWalker = XMLWalker()
        opfWalker.start = { _, name, attributes in
            if name == "item", let id = attributes["id"], let href = attributes["href"] {
                manifest[id] = ManifestItem(href: href, mediaType: (attributes["media-type"] ?? "").lowercased())
            } else if name == "itemref", let idref = attributes["idref"] {
                spineIDs.append(idref)
            }
        }
        try opfWalker.parse(archive.read(opfPath))
        guard !spineIDs.isEmpty else {
            throw ReadFailure.invalid("The EPUB contains no readable chapters.")
        }

        var builder = PassageBuilder()
        var missingChapters = false
        var chapterNumber = 0
        for idref in spineIDs.prefix(Limits.pages) {
            try Task.checkCancellation()
            guard !builder.full else { builder.limited = true; break }
            guard let item = manifest[idref] else {
                missingChapters = true
                chapterNumber += 1
                continue
            }
            let ext = (item.href as NSString).pathExtension.lowercased()
            let isTextChapter = item.mediaType.isEmpty
                || item.mediaType.contains("html")
                || item.mediaType.contains("xml")
                || ["xhtml", "html", "htm"].contains(ext)
            guard isTextChapter else { continue }
            chapterNumber += 1
            let resolved = resolveArchivePath(item.href, base: opfBase)
            guard let entryPath = lookupArchiveEntry(resolved, in: archive) else {
                missingChapters = true
                continue
            }
            do {
                let raw = try decodeText(archive.read(entryPath))
                let chapterTitle = try extractHTMLChapterTitle(raw)
                let body = collapseBlankLines(try htmlText(raw))
                guard !body.isEmpty else { continue }
                let location = chapterTitle.map { "Chapter \(chapterNumber) · \($0)" } ?? "Chapter \(chapterNumber)"
                builder.append(body, location: location, page: chapterNumber)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                missingChapters = true
            }
        }

        if builder.passages.isEmpty && archive.entries["META-INF/encryption.xml"] != nil {
            throw ReadFailure.locked("This EPUB is encrypted or DRM-protected.")
        }
        guard !builder.passages.isEmpty || !missingChapters else {
            throw ReadFailure.invalid("The EPUB contains no readable chapters.")
        }
        builder.limited = builder.limited || opfWalker.stopped || missingChapters || spineIDs.count > Limits.pages
        return builder.result(detail: missingChapters ? "Some EPUB chapters could not be extracted." : nil)
    }

    func resolveArchivePath(_ href: String, base: String) -> String {
        let withoutFragment = href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? href
        let cleanHref = withoutFragment.split(separator: "?", maxSplits: 1).first.map(String.init) ?? withoutFragment
        let combined: String
        if cleanHref.hasPrefix("/") {
            combined = String(cleanHref.dropFirst())
        } else if base.isEmpty {
            combined = cleanHref
        } else {
            combined = base + "/" + cleanHref
        }
        var parts: [String] = []
        for component in combined.split(separator: "/") {
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else if component != "." {
                parts.append(String(component))
            }
        }
        return parts.joined(separator: "/")
    }

    func lookupArchiveEntry(_ path: String, in archive: OfficeArchive) -> String? {
        if archive.entries[path] != nil { return path }
        if let decoded = path.removingPercentEncoding, decoded != path, archive.entries[decoded] != nil {
            return decoded
        }
        return nil
    }

    func extractHTMLChapterTitle(_ html: String) throws -> String? {
        for tag in ["h1", "h2", "title"] {
            let openPattern = "<\(tag)(?:\\s[^>]*)?>([\\s\\S]*?)</\(tag)>"
            guard let regex = try? NSRegularExpression(pattern: openPattern, options: [.caseInsensitive]) else { continue }
            let ns = html as NSString
            let searchRange = NSRange(location: 0, length: min(ns.length, 32_768))
            if let match = regex.firstMatch(in: html, range: searchRange), match.numberOfRanges > 1 {
                let inner = ns.substring(with: match.range(at: 1))
                let plain = try htmlText(inner)
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !plain.isEmpty {
                    return String(plain.prefix(80))
                }
            }
        }
        return nil
    }
}

// MARK: - OpenDocument Extraction (.odt, .ods, .odp)

private extension DocumentExtractor {
    func extractOpenDocument(archive: inout OfficeArchive, kind: String) throws -> ExtractionResult {
        if archive.entries["META-INF/manifest.xml"] != nil {
            let manifestData = try archive.read("META-INF/manifest.xml")
            let manifestText = String(decoding: manifestData, as: UTF8.self)
            if manifestText.contains("encryption-data") {
                throw ReadFailure.locked("This OpenDocument file requires a password.")
            }
        }
        let contentData = try archive.read("content.xml")
        var builder = PassageBuilder()
        switch kind {
        case "odt":
            try extractODT(contentData, builder: &builder)
        case "odp":
            try extractODP(contentData, builder: &builder)
        case "ods":
            try extractODS(contentData, builder: &builder)
        default:
            break
        }
        return builder.result()
    }

    func extractODT(_ data: Data, builder: inout PassageBuilder) throws {
        let walker = XMLWalker()
        var inBody = false
        var paragraphs: [String] = []
        var stack: [Int] = []
        walker.start = { walker, name, attributes in
            if name == "body" { inBody = true; return }
            guard inBody else { return }
            if name == "p" || name == "h" {
                guard paragraphs.count < 100_000 else { walker.stopped = true; return }
                stack.append(paragraphs.count)
                paragraphs.append("")
            } else if let idx = stack.last {
                if name == "s" {
                    let count = min(64, max(1, Int(attributes["text:c"] ?? attributes["c"] ?? "1") ?? 1))
                    paragraphs[idx] += String(repeating: " ", count: count)
                } else if name == "tab" {
                    paragraphs[idx] += "\t"
                } else if name == "line-break" {
                    paragraphs[idx] += "\n"
                }
            }
        }
        walker.text = { _, text in
            guard inBody, let idx = stack.last else { return }
            paragraphs[idx] += text
        }
        walker.end = { _, name in
            if name == "body" { inBody = false; return }
            if (name == "p" || name == "h") && !stack.isEmpty {
                _ = stack.popLast()
            }
        }
        try walker.parse(data)
        for (index, paragraph) in paragraphs.enumerated() {
            try Task.checkCancellation()
            builder.append(paragraph, location: "Paragraph \(index + 1)")
            if builder.full { builder.limited = true; break }
        }
        builder.limited = builder.limited || walker.stopped
    }

    func extractODP(_ data: Data, builder: inout PassageBuilder) throws {
        struct SlideContent {
            let number: Int
            let body: [String]
            let notes: [String]
        }
        let walker = XMLWalker()
        var inBody = false
        var inPage = false
        var inNotes = false
        var slideCount = 0
        var slides: [SlideContent] = []
        var currentBody: [String] = []
        var currentNotes: [String] = []
        var paragraphStack: [(isNote: Bool, index: Int)] = []

        walker.start = { walker, name, attributes in
            if name == "body" { inBody = true; return }
            guard inBody else { return }
            if name == "page" {
                slideCount += 1
                if slideCount > Limits.pages { walker.stopped = true; return }
                inPage = true
                inNotes = false
                currentBody = []
                currentNotes = []
                paragraphStack = []
                return
            }
            guard inPage else { return }
            if name == "notes" { inNotes = true; return }
            if name == "p" || name == "h" {
                if inNotes {
                    paragraphStack.append((true, currentNotes.count))
                    currentNotes.append("")
                } else {
                    paragraphStack.append((false, currentBody.count))
                    currentBody.append("")
                }
            } else if let top = paragraphStack.last {
                let extra: String?
                if name == "s" {
                    let count = min(64, max(1, Int(attributes["text:c"] ?? attributes["c"] ?? "1") ?? 1))
                    extra = String(repeating: " ", count: count)
                } else if name == "tab" {
                    extra = "\t"
                } else if name == "line-break" {
                    extra = "\n"
                } else {
                    extra = nil
                }
                if let extra {
                    if top.isNote { currentNotes[top.index] += extra }
                    else { currentBody[top.index] += extra }
                }
            }
        }
        walker.text = { _, text in
            guard inPage, let top = paragraphStack.last else { return }
            if top.isNote { currentNotes[top.index] += text }
            else { currentBody[top.index] += text }
        }
        walker.end = { _, name in
            if name == "body" { inBody = false; return }
            if name == "notes" { inNotes = false; return }
            if (name == "p" || name == "h") && !paragraphStack.isEmpty {
                _ = paragraphStack.popLast()
                return
            }
            if name == "page" && inPage {
                slides.append(SlideContent(number: slideCount, body: currentBody, notes: currentNotes))
                inPage = false
                inNotes = false
                paragraphStack = []
            }
        }
        try walker.parse(data)
        guard !slides.isEmpty else {
            throw ReadFailure.invalid("The presentation contains no readable slides.")
        }
        for slide in slides {
            try Task.checkCancellation()
            let bodyText = slide.body
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !bodyText.isEmpty {
                builder.append(bodyText, location: "Slide \(slide.number)", page: slide.number)
            }
            let notesText = slide.notes
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !notesText.isEmpty && !builder.full {
                builder.append(notesText, location: "Slide \(slide.number) · speaker notes", page: slide.number)
            }
            if builder.full { builder.limited = true; break }
        }
        builder.limited = builder.limited || walker.stopped || slideCount > Limits.pages
    }

    func extractODS(_ data: Data, builder: inout PassageBuilder) throws {
        struct SheetData {
            let name: String
            let cells: [(reference: String, text: String)]
        }
        let walker = XMLWalker()
        var inBody = false
        var sheets: [SheetData] = []
        var totalCells = 0
        var inTable = false
        var currentSheetName = ""
        var currentCells: [(reference: String, text: String)] = []
        var rowNumber = 1
        var rowRepeat = 1
        var rowCells: [(column: Int, text: String)] = []
        var colNumber = 1
        var inCell = false
        var colRepeat = 1
        var cellFallbackValue = ""
        var cellFormula = ""
        var cellParagraphs: [String] = []
        var inCellParagraph = false

        walker.start = { walker, name, attributes in
            if name == "body" { inBody = true; return }
            guard inBody else { return }
            if name == "table" {
                guard sheets.count < Limits.pages else { walker.stopped = true; return }
                inTable = true
                currentSheetName = attributes["table:name"] ?? attributes["name"] ?? "Sheet \(sheets.count + 1)"
                currentCells = []
                rowNumber = 1
                return
            }
            guard inTable else { return }
            if name == "table-row" {
                rowRepeat = max(1, Int(attributes["table:number-rows-repeated"] ?? attributes["number-rows-repeated"] ?? "1") ?? 1)
                rowCells = []
                colNumber = 1
            } else if name == "table-cell" || name == "covered-table-cell" {
                inCell = true
                colRepeat = max(1, Int(attributes["table:number-columns-repeated"] ?? attributes["number-columns-repeated"] ?? "1") ?? 1)
                cellFallbackValue = attributes["office:string-value"]
                    ?? attributes["office:value"]
                    ?? attributes["office:date-value"]
                    ?? attributes["office:time-value"]
                    ?? ""
                cellFormula = attributes["table:formula"] ?? ""
                cellParagraphs = []
                inCellParagraph = false
            } else if inCell {
                if name == "p" || name == "h" {
                    inCellParagraph = true
                    cellParagraphs.append("")
                } else if inCellParagraph, !cellParagraphs.isEmpty {
                    let last = cellParagraphs.count - 1
                    if name == "s" {
                        let count = min(64, max(1, Int(attributes["text:c"] ?? attributes["c"] ?? "1") ?? 1))
                        cellParagraphs[last] += String(repeating: " ", count: count)
                    } else if name == "tab" {
                        cellParagraphs[last] += "\t"
                    } else if name == "line-break" {
                        cellParagraphs[last] += "\n"
                    }
                }
            }
        }
        walker.text = { _, text in
            guard inCell, inCellParagraph, !cellParagraphs.isEmpty else { return }
            cellParagraphs[cellParagraphs.count - 1] += text
        }
        walker.end = { walker, name in
            if name == "body" { inBody = false; return }
            guard inTable else { return }
            if inCell && (name == "p" || name == "h") {
                inCellParagraph = false
            } else if name == "table-cell" || name == "covered-table-cell" {
                inCell = false
                inCellParagraph = false
                let joined = cellParagraphs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                var resolved = joined.isEmpty ? cellFallbackValue.trimmingCharacters(in: .whitespacesAndNewlines) : joined
                if !cellFormula.isEmpty {
                    let cleanedFormula = cellFormula.hasPrefix("of:") ? String(cellFormula.dropFirst(3)) : cellFormula
                    if cleanedFormula.hasPrefix("=") {
                        resolved = cleanedFormula + (resolved.isEmpty ? "" : " [saved value: \(resolved)]")
                    }
                }
                if !resolved.isEmpty {
                    let cappedRepeat = min(colRepeat, 256)
                    for offset in 0..<cappedRepeat {
                        let targetColumn = colNumber + offset
                        guard targetColumn <= 16_384, totalCells < Limits.cells else {
                            walker.stopped = true
                            break
                        }
                        rowCells.append((targetColumn, resolved))
                    }
                }
                colNumber = min(16_385, colNumber + colRepeat)
            } else if name == "table-row" {
                if !rowCells.isEmpty {
                    let cappedRows = min(rowRepeat, 256)
                    for r in 0..<cappedRows {
                        let targetRow = rowNumber + r
                        guard targetRow <= 1_048_576 else { break }
                        for cell in rowCells {
                            guard totalCells < Limits.cells else {
                                walker.stopped = true
                                break
                            }
                            let reference = spreadsheetColumn(cell.column) + String(targetRow)
                            currentCells.append((reference, cell.text))
                            totalCells += 1
                        }
                        if walker.stopped { break }
                    }
                }
                rowNumber = min(1_048_577, rowNumber + rowRepeat)
            } else if name == "table" {
                sheets.append(SheetData(name: currentSheetName, cells: currentCells))
                inTable = false
            }
        }
        try walker.parse(data)
        guard !sheets.isEmpty else {
            throw ReadFailure.invalid("The spreadsheet contains no readable sheets.")
        }
        for sheet in sheets {
            try Task.checkCancellation()
            appendSpreadsheetRows(sheet.cells, sheetName: sheet.name, builder: &builder)
            if builder.full { builder.limited = true; break }
        }
        builder.limited = builder.limited || walker.stopped
    }
}

// MARK: - Email Extraction (.eml, .mbox)

private extension DocumentExtractor {
    struct ParsedEmail {
        let subject: String
        let from: String
        let to: String
        let date: String
        let body: String

        var formattedText: String {
            var lines: [String] = []
            if !subject.isEmpty { lines.append("Subject: \(subject)") }
            if !from.isEmpty { lines.append("From: \(from)") }
            if !to.isEmpty { lines.append("To: \(to)") }
            if !date.isEmpty { lines.append("Date: \(date)") }
            let headerBlock = lines.joined(separator: "\n")
            if headerBlock.isEmpty { return body }
            if body.isEmpty { return headerBlock }
            return headerBlock + "\n\n" + body
        }
    }

    func extractEmail(data: Data, kind: String) throws -> ExtractionResult {
        guard !data.contains(0) else {
            throw ReadFailure.invalid("The email file contains binary null bytes and is not readable RFC 5322 text.")
        }
        let raw: String
        if let utf8 = String(data: data, encoding: .utf8) {
            raw = utf8
        } else if let latin1 = String(data: data, encoding: .isoLatin1) {
            raw = latin1
        } else {
            throw ReadFailure.invalid("The email file could not be decoded as text.")
        }

        var builder = PassageBuilder()
        if kind == "eml" {
            let parsed = try parseEmailMessage(raw)
            let label = parsed.subject.isEmpty ? "Email" : "Email · \(String(parsed.subject.prefix(80)))"
            builder.append(parsed.formattedText, location: label)
            return builder.result()
        }

        // .mbox archive
        let messages = try splitMboxMessages(raw)
        guard !messages.isEmpty else {
            throw ReadFailure.invalid("The mailbox contains no readable messages.")
        }
        for (index, item) in messages.prefix(Limits.pages).enumerated() {
            try Task.checkCancellation()
            guard !builder.full else { builder.limited = true; break }
            let parsed = try parseEmailMessage(item.raw)
            let text = parsed.formattedText
            guard !text.isEmpty else { continue }
            let number = index + 1
            let label = parsed.subject.isEmpty
                ? "Message \(number)"
                : "Message \(number) · \(String(parsed.subject.prefix(80)))"
            builder.append(text, location: label, page: number, line: item.startLine)
        }
        builder.limited = builder.limited || messages.count > Limits.pages
        return builder.result()
    }

    func splitMboxMessages(_ raw: String) throws -> [(startLine: Int, raw: String)] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var messages: [(startLine: Int, raw: String)] = []
        var currentLines: [String] = []
        var currentStartLine = 1
        var sawEnvelope = false

        func flushCurrent() {
            guard !currentLines.isEmpty else { return }
            let body = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                messages.append((currentStartLine, body))
            }
            currentLines.removeAll(keepingCapacity: true)
        }

        for (index, line) in lines.enumerated() {
            if index % 4_096 == 0 { try Task.checkCancellation() }
            if line.hasPrefix("From ") && line.dropFirst(5).contains(where: { !$0.isWhitespace }) {
                if sawEnvelope {
                    flushCurrent()
                    if messages.count > Limits.pages { break }
                }
                sawEnvelope = true
                currentStartLine = index + 1
                continue
            }
            if sawEnvelope {
                // Unescape mboxo/mboxrd ">From " lines inside message bodies.
                if line.hasPrefix(">"), let rest = unescapeMboxFromLine(line) {
                    currentLines.append(rest)
                } else {
                    currentLines.append(line)
                }
            }
        }
        if sawEnvelope && messages.count <= Limits.pages {
            flushCurrent()
        } else if !sawEnvelope {
            let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                messages.append((1, trimmed))
            }
        }
        return messages
    }

    func unescapeMboxFromLine(_ line: String) -> String? {
        var cursor = line.startIndex
        while cursor < line.endIndex && line[cursor] == ">" {
            cursor = line.index(after: cursor)
        }
        guard cursor > line.startIndex, line[cursor...].hasPrefix("From ") else { return nil }
        return String(line.dropFirst())
    }

    func parseEmailMessage(_ raw: String) throws -> ParsedEmail {
        let (headers, body) = splitEmailHeadersAndBody(raw)
        let subject = decodeRFC2047(headers["subject"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let from = decodeRFC2047(headers["from"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let to = decodeRFC2047(headers["to"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let date = (headers["date"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedBody = try extractEmailBody(headers: headers, body: body, depth: 0)
        return ParsedEmail(subject: subject, from: from, to: to, date: date, body: decodedBody)
    }

    func splitEmailHeadersAndBody(_ raw: String) -> (headers: [String: String], body: String) {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let headerSection: String
        let bodySection: String
        if let separator = normalized.range(of: "\n\n") {
            headerSection = String(normalized[..<separator.lowerBound])
            bodySection = String(normalized[separator.upperBound...])
        } else {
            headerSection = normalized
            bodySection = ""
        }

        var ordered: [(key: String, value: String)] = []
        for line in headerSection.split(separator: "\n", omittingEmptySubsequences: false) {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !ordered.isEmpty {
                let continuation = line.trimmingCharacters(in: .whitespaces)
                if !continuation.isEmpty {
                    ordered[ordered.count - 1].value += " " + continuation
                }
            } else if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    ordered.append((key, value))
                }
            }
        }
        var map: [String: String] = [:]
        for item in ordered {
            if map[item.key] == nil {
                map[item.key] = item.value
            }
        }
        return (map, bodySection)
    }

    func extractEmailBody(headers: [String: String], body: String, depth: Int) throws -> String {
        try Task.checkCancellation()
        guard depth < 8 else { return "" }
        let disposition = (headers["content-disposition"] ?? "").lowercased()
        if disposition.hasPrefix("attachment") { return "" }

        let contentType = parseContentType(headers["content-type"] ?? "")
        if contentType.mimeType.hasPrefix("multipart/"), let boundary = contentType.boundary, !boundary.isEmpty {
            let parts = splitMultipartParts(body, boundary: boundary)
            if contentType.mimeType == "multipart/alternative" {
                var plainParts: [String] = []
                var htmlParts: [String] = []
                var nestedParts: [String] = []
                for part in parts {
                    let (partHeaders, partBody) = splitEmailHeadersAndBody(part)
                    let partType = parseContentType(partHeaders["content-type"] ?? "").mimeType
                    let extracted = try extractEmailBody(headers: partHeaders, body: partBody, depth: depth + 1)
                    guard !extracted.isEmpty else { continue }
                    if partType == "text/html" {
                        htmlParts.append(extracted)
                    } else if partType.isEmpty || partType == "text/plain" {
                        plainParts.append(extracted)
                    } else {
                        nestedParts.append(extracted)
                    }
                }
                if !plainParts.isEmpty { return plainParts.joined(separator: "\n\n") }
                if !nestedParts.isEmpty { return nestedParts.joined(separator: "\n\n") }
                return htmlParts.joined(separator: "\n\n")
            } else {
                var collected: [String] = []
                for part in parts {
                    let (partHeaders, partBody) = splitEmailHeadersAndBody(part)
                    let extracted = try extractEmailBody(headers: partHeaders, body: partBody, depth: depth + 1)
                    if !extracted.isEmpty { collected.append(extracted) }
                }
                return collected.joined(separator: "\n\n")
            }
        }

        let mime = contentType.mimeType
        guard mime.isEmpty || mime == "text/plain" || mime == "text/html" else { return "" }

        let encoding = (headers["content-transfer-encoding"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let decodedData: Data
        switch encoding {
        case "base64":
            decodedData = Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data(body.utf8)
        case "quoted-printable":
            decodedData = decodeQuotedPrintable(body, headerMode: false)
        default:
            decodedData = Data(body.utf8)
        }

        let text = decodeEmailCharset(decodedData, charset: contentType.charset)
        if mime == "text/html" {
            return collapseBlankLines(try htmlText(text))
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func parseContentType(_ raw: String) -> (mimeType: String, boundary: String?, charset: String?) {
        guard !raw.isEmpty else { return ("", nil, nil) }
        let segments = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let mimeType = (segments.first ?? "").lowercased()
        var boundary: String?
        var charset: String?
        for param in segments.dropFirst() {
            guard let eq = param.firstIndex(of: "=") else { continue }
            let key = param[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var value = param[param.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2 && value.first == "\"" && value.last == "\"" {
                value = String(value.dropFirst().dropLast())
            }
            if key == "boundary" { boundary = value }
            else if key == "charset" { charset = value.lowercased() }
        }
        return (mimeType, boundary, charset)
    }

    func splitMultipartParts(_ body: String, boundary: String) -> [String] {
        let delimiter = "--" + boundary
        let closing = delimiter + "--"
        var parts: [String] = []
        var current: [String] = []
        var inPart = false
        for line in body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if trimmed == closing {
                if inPart { parts.append(current.joined(separator: "\n")) }
                break
            }
            if trimmed == delimiter {
                if inPart { parts.append(current.joined(separator: "\n")) }
                current = []
                inPart = true
                continue
            }
            if inPart {
                current.append(line)
            }
        }
        return parts
    }

    func decodeRFC2047(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        guard let regex = try? NSRegularExpression(pattern: "=\\?([^?\\s]+)\\?([BbQq])\\?([^?\\s]*)\\?=") else {
            return value
        }
        let ns = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return value }
        var result = ""
        var cursor = 0
        var lastWasEncoded = false
        for match in matches {
            let betweenRange = NSRange(location: cursor, length: match.range.location - cursor)
            let between = ns.substring(with: betweenRange)
            if !(lastWasEncoded && between.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                result += between
            }
            let charset = ns.substring(with: match.range(at: 1))
            let mode = ns.substring(with: match.range(at: 2)).lowercased()
            let payload = ns.substring(with: match.range(at: 3))
            let bytes: Data
            if mode == "b" {
                bytes = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) ?? Data(payload.utf8)
            } else {
                bytes = decodeQuotedPrintable(payload, headerMode: true)
            }
            result += decodeEmailCharset(bytes, charset: charset)
            cursor = NSMaxRange(match.range)
            lastWasEncoded = true
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }

    func decodeQuotedPrintable(_ input: String, headerMode: Bool) -> Data {
        let bytes = Array(input.utf8)
        var output = Data()
        output.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if headerMode && byte == 0x5F { // '_'
                output.append(0x20)
                i += 1
                continue
            }
            if byte == 0x3D { // '='
                if !headerMode && i + 2 < bytes.count && bytes[i + 1] == 0x0D && bytes[i + 2] == 0x0A {
                    i += 3
                    continue
                }
                if !headerMode && i + 1 < bytes.count && bytes[i + 1] == 0x0A {
                    i += 2
                    continue
                }
                if i + 2 < bytes.count,
                   let hi = hexNibble(bytes[i + 1]),
                   let lo = hexNibble(bytes[i + 2]) {
                    output.append((hi << 4) | lo)
                    i += 3
                    continue
                }
            }
            output.append(byte)
            i += 1
        }
        return output
    }

    func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    func decodeEmailCharset(_ data: Data, charset: String?) -> String {
        switch charset?.lowercased() {
        case "iso-8859-1", "latin1", "latin-1":
            return String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
        case "windows-1252", "cp1252":
            return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
        case "utf-16", "utf-16le", "utf-16be":
            return String(data: data, encoding: .utf16) ?? String(decoding: data, as: UTF8.self)
        default:
            if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
            if let win = String(data: data, encoding: .windowsCP1252) { return win }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
