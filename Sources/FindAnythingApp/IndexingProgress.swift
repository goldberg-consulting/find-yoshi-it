import FindAnythingCore
import Foundation

struct IndexingProgressSnapshot: Equatable, Sendable {
    let sourceID: String
    let phase: String
    let discovered: Int
    let processed: Int
    let fraction: Double?
    let percentageText: String?
    let currentFileName: String?
    let currentPath: String
    let etaText: String?

    var countsText: String {
        if fraction != nil, discovered > 0 {
            return "\(processed.formatted()) / \(discovered.formatted()) files"
        }
        if phase.lowercased().hasPrefix("discovering"), discovered > 0 {
            return "\(discovered.formatted()) discovered"
        }
        return "\(processed.formatted()) processed · \(discovered.formatted()) discovered"
    }
}

enum IndexingProgressFormatting {
    static func isDeterminatePhase(_ phase: String) -> Bool {
        let lower = phase.lowercased()
        if lower.hasPrefix("discovering") || lower.hasPrefix("preparing") || lower.hasPrefix("indexing meaning") {
            return false
        }
        return true
    }

    static func fraction(for progress: IndexProgress) -> Double? {
        guard progress.discovered > 0, isDeterminatePhase(progress.phase) else { return nil }
        return min(1.0, max(0.0, Double(progress.processed) / Double(progress.discovered)))
    }

    static func percentageText(for fraction: Double) -> String {
        let clamped = min(1.0, max(0.0, fraction))
        return "\(Int((clamped * 100).rounded()))%"
    }

    static func currentFileName(from currentPath: String) -> String? {
        let trimmed = currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let name = (trimmed as NSString).lastPathComponent
        guard !name.isEmpty, name != "/", name != "." else { return nil }
        return name
    }

    static func formatETA(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < 86_400 * 7 else { return nil }
        if seconds < 10 {
            return "< 10s left"
        }
        if seconds < 60 {
            return "~\(Int(seconds.rounded()))s left"
        }
        if seconds < 3600 {
            let minutes = max(1, Int((seconds / 60).rounded()))
            return "~\(minutes)m left"
        }
        let totalMinutes = Int((seconds / 60).rounded())
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return minutes > 0 ? "~\(hours)h \(minutes)m left" : "~\(hours)h left"
    }
}

struct IndexingProgressTracker: Sendable {
    private var activeSourceID: String?
    private var activePhase: String?
    private var phaseStartedAt: Date?
    private var phaseStartProcessed: Int = 0

    mutating func reset() {
        activeSourceID = nil
        activePhase = nil
        phaseStartedAt = nil
        phaseStartProcessed = 0
    }

    mutating func update(with progress: IndexProgress, now: Date = Date()) -> IndexingProgressSnapshot {
        let fraction = IndexingProgressFormatting.fraction(for: progress)
        let percentageText = fraction.map(IndexingProgressFormatting.percentageText)
        let fileName = IndexingProgressFormatting.currentFileName(from: progress.currentPath)

        var etaText: String?
        if fraction != nil, progress.discovered > 0, progress.processed < progress.discovered {
            let phaseChanged = activeSourceID != progress.sourceID || activePhase != progress.phase
            let processedReset = progress.processed < phaseStartProcessed
            if phaseChanged || processedReset || phaseStartedAt == nil {
                activeSourceID = progress.sourceID
                activePhase = progress.phase
                phaseStartedAt = now
                phaseStartProcessed = progress.processed
            } else if let startedAt = phaseStartedAt {
                let elapsed = now.timeIntervalSince(startedAt)
                let delta = progress.processed - phaseStartProcessed
                if elapsed >= 1.5, delta >= 2 {
                    let rate = Double(delta) / elapsed
                    if rate > 0 {
                        let remaining = Double(progress.discovered - progress.processed)
                        etaText = IndexingProgressFormatting.formatETA(remaining / rate)
                    }
                }
            }
        } else {
            activeSourceID = progress.sourceID
            activePhase = progress.phase
            phaseStartedAt = nil
            phaseStartProcessed = progress.processed
        }

        return IndexingProgressSnapshot(
            sourceID: progress.sourceID,
            phase: progress.phase,
            discovered: progress.discovered,
            processed: progress.processed,
            fraction: fraction,
            percentageText: percentageText,
            currentFileName: fileName,
            currentPath: progress.currentPath,
            etaText: etaText
        )
    }
}

enum FolderDropHandler {
    static func filterFolderURLs(_ urls: [URL], fileManager: FileManager = .default) -> [URL] {
        var seen = Set<String>()
        var folders: [URL] = []
        for url in urls where url.isFileURL {
            let standardized = url.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let isPackage = (try? standardized.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            guard !isPackage else { continue }
            if seen.insert(standardized.path).inserted {
                folders.append(standardized)
            }
        }
        return folders
    }

    static func extractURLs(from providers: [NSItemProvider], completion: @escaping @Sendable ([URL]) -> Void) {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier("public.file-url") }
        guard !matching.isEmpty else {
            completion([])
            return
        }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in matching {
            group.enter()
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                defer { group.leave() }
                let resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let nsurl = item as? NSURL {
                    resolved = nsurl as URL
                } else if let path = item as? String {
                    resolved = URL(string: path)
                } else {
                    resolved = nil
                }
                if let resolved {
                    lock.lock()
                    urls.append(resolved)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            completion(urls)
        }
    }
}
