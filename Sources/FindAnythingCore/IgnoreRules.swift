import Darwin
import Foundation
import os

/// Default ignore hygiene for noisy, cloud-stub, temporary, and sensitive files.
/// Applied automatically so discovery and indexing skip download storms, lockfile noise,
/// build artifacts, and private key material without manual per-source rules.
public enum IgnoreRules {
    public static let noIndexMarkerFileName = ".noindex"

    /// macOS virtual/kernel root directories that mirror or alias filesystems and must never be crawled
    /// (whether encountered fresh or resumed from an interrupted scan frontier).
    public static let skippedSystemDirectoryNames: Set<String> = [
        ".nofollow",
        ".resolve",
        ".vol"
    ]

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

    /// Returns true when any path segment is a virtual system directory such as `.nofollow`, `.resolve`, or `.vol`.
    public static func isSkippedSystemPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        for component in path.split(separator: "/") where skippedSystemDirectoryNames.contains(String(component)) {
            return true
        }
        return false
    }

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
        directoryPathHasNoIndexMarker(directory.path)
    }

    static func directoryPathHasNoIndexMarker(_ directoryPath: String) -> Bool {
        let trimmed = directoryPath.count > 1 && directoryPath.hasSuffix("/")
            ? String(directoryPath.dropLast())
            : directoryPath
        let markerPath = trimmed == "/"
            ? "/\(noIndexMarkerFileName)"
            : "\(trimmed)/\(noIndexMarkerFileName)"
        var info = stat()
        return lstat(markerPath, &info) == 0
    }

    /// Returns true if `root` or any directory along `relativePath` contains a `.noindex` marker.
    public static func hasNoIndexAncestor(relativePath: String, root: URL) -> Bool {
        hasNoIndexAncestor(relativePath: relativePath, root: root, cache: nil)
    }

    /// Cached variant used during directory discovery to avoid redundant per-ancestor `lstat` syscalls over SMB.
    public static func hasNoIndexAncestor(
        relativePath: String,
        root: URL,
        cache: NoIndexDirectoryCache?
    ) -> Bool {
        if let cache {
            return cache.hasNoIndexAncestor(relativePath: relativePath, root: root)
        }
        let rootPath = root.path
        if directoryPathHasNoIndexMarker(rootPath) { return true }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let base = rootPath == "/" ? "" : (rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath)
        var current = base
        for component in trimmed.split(separator: "/") {
            current += "/" + component
            if directoryPathHasNoIndexMarker(current) { return true }
        }
        return false
    }
}

/// Thread-safe per-scan cache of directory `.noindex` checks so deep trees and SMB mounts
/// probe each ancestor directory at most once per scan instead of once per child directory.
public final class NoIndexDirectoryCache: @unchecked Sendable {
    private struct State {
        var markers: [String: Bool] = [:]
        var probeCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var probeCount: Int {
        state.withLock { $0.probeCount }
    }

    public func record(relativePath: String, hasMarker: Bool) {
        let key = Self.normalize(relativePath)
        state.withLock { $0.markers[key] = hasMarker }
    }

    public func hasMarker(relativePath: String, root: URL) -> Bool {
        let key = Self.normalize(relativePath)
        if let cached = state.withLock({ $0.markers[key] }) {
            return cached
        }
        let rootPath = root.path
        let base = rootPath == "/" ? "" : (rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath)
        let fullPath = key.isEmpty ? (base.isEmpty ? "/" : base) : "\(base)/\(key)"
        let exists = IgnoreRules.directoryPathHasNoIndexMarker(fullPath)
        state.withLock {
            $0.probeCount += 1
            $0.markers[key] = exists
        }
        return exists
    }

    public func hasNoIndexAncestor(relativePath: String, root: URL) -> Bool {
        if hasMarker(relativePath: "", root: root) { return true }
        let trimmed = Self.normalize(relativePath)
        guard !trimmed.isEmpty else { return false }
        var prefix = ""
        for component in trimmed.split(separator: "/") {
            prefix = prefix.isEmpty ? String(component) : "\(prefix)/\(component)"
            if hasMarker(relativePath: prefix, root: root) { return true }
        }
        return false
    }

    private static func normalize(_ relativePath: String) -> String {
        relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
