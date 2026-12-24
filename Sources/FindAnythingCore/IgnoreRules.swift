import Darwin
import Foundation

/// Default ignore hygiene for noisy, cloud-stub, temporary, and sensitive files.
/// Applied automatically so discovery and indexing skip download storms, lockfile noise,
/// build artifacts, and private key material without manual per-source rules.
public enum IgnoreRules {
    public static let noIndexMarkerFileName = ".noindex"

    public static let lockfileNames: Set<String> = [
        "package-lock.json",
        "yarn.lock",
        "pnpm-lock.yaml",
        "cargo.lock",
        "podfile.lock",
        "package.resolved",
        "poetry.lock",
        "composer.lock"
    ]

    public static let minifiedOrMapSuffixes: [String] = [
        ".min.js",
        ".min.css",
        ".js.map",
        ".css.map"
    ]

    public static let sensitiveExtensions: Set<String> = [
        "pem",
        "key",
        "p12",
        "pfx"
    ]

    public static let sensitiveFileNames: Set<String> = [
        "id_rsa",
        "id_ed25519",
        "id_ecdsa"
    ]

    /// Returns true when a single filename should be skipped by default hygiene rules.
    public static func shouldIgnoreFile(name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let lower = name.lowercased()

        // iCloud Drive placeholder stubs (e.g. ".Report.pdf.icloud") must never be opened.
        if lower.hasSuffix(".icloud") { return true }

        // Microsoft Office and LibreOffice lock/temporary files.
        if lower.hasPrefix("~$") || lower.hasPrefix(".~lock.") { return true }

        // Dependency lockfiles.
        if lockfileNames.contains(lower) { return true }

        // Minified bundles and source maps.
        if minifiedOrMapSuffixes.contains(where: { lower.hasSuffix($0) && lower.count > $0.count }) {
            return true
        }

        // Sensitive private key files.
        if sensitiveFileNames.contains(lower) { return true }
        let ext = (lower as NSString).pathExtension
        if !ext.isEmpty && sensitiveExtensions.contains(ext) { return true }

        return false
    }

    /// Returns true when a relative path's leaf entry should be skipped by default hygiene rules.
    public static func shouldIgnore(relativePath: String) -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let name = (trimmed as NSString).lastPathComponent
        return shouldIgnoreFile(name: name)
    }

    /// Checks an already-listed directory's entry names for a `.noindex` marker without extra syscalls.
    public static func containsNoIndexMarker<S: Sequence>(entryNames: S) -> Bool where S.Element == String {
        entryNames.contains { $0 == noIndexMarkerFileName }
    }

    /// Returns true if `directory` directly contains a `.noindex` marker entry.
    public static func directoryHasNoIndexMarker(_ directory: URL) -> Bool {
        var info = stat()
        return lstat(directory.appendingPathComponent(noIndexMarkerFileName).path, &info) == 0
    }

    /// Returns true if `root` or any directory along `relativePath` contains a `.noindex` marker.
    public static func hasNoIndexAncestor(relativePath: String, root: URL) -> Bool {
        if directoryHasNoIndexMarker(root) { return true }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        var current = root
        for component in trimmed.split(separator: "/") {
            current = current.appendingPathComponent(String(component), isDirectory: true)
            if directoryHasNoIndexMarker(current) { return true }
        }
        return false
    }
}
