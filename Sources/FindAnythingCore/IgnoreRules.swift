import Darwin
import Foundation
import os

/// Default ignore hygiene for noisy, cloud-stub, temporary, installable, and sensitive files.
/// Applied automatically so discovery and indexing skip download storms, lockfile noise,
/// package-manager/environment installables, build artifacts, and private key material without
/// manual per-source rules.
public enum IgnoreRules {
    public static let noIndexMarkerFileName = ".noindex"

    /// Directory marker entries that suppress indexing of the directory and its entire subtree.
    /// Checked during `contentsOfDirectory` with zero extra syscalls.
    public static let directorySkipMarkerFileNames: [String] = [
        noIndexMarkerFileName,
        "pyvenv.cfg",
        "conda-meta",
        "CACHEDIR.TAG"
    ]

    private static let directorySkipMarkerFileNameSet: Set<String> = Set(directorySkipMarkerFileNames)

    /// macOS virtual/kernel root directories that mirror or alias filesystems and must never be crawled
    /// (whether encountered fresh or resumed from an interrupted scan frontier).
    public static let skippedSystemDirectoryNames: Set<String> = [
        ".nofollow",
        ".resolve",
        ".vol"
    ]

    /// Unambiguous package-manager, runtime, virtual-environment, and build-cache directories
    /// matched case-insensitively on any path segment.
    public static let ignoredDirectoryNamesLowercased: Set<String> = [
        // Node / JS / TS / Bun / Deno installables & caches
        "node_modules",
        ".npm",
        ".pnpm",
        ".pnpm-store",
        ".yarn",
        ".pnp",
        ".bun",
        ".deno",
        ".nvm",
        ".fnm",
        ".volta",
        ".nodenv",
        "bower_components",
        "jspm_packages",
        ".next",
        ".nuxt",
        ".turbo",
        ".parcel-cache",
        ".vite",
        ".svelte-kit",
        ".astro",
        ".angular",
        ".expo",
        ".vercel",
        ".netlify",
        ".output",
        ".nyc_output",
        ".eslintcache",
        ".storybook-static",
        ".docusaurus",
        ".nx",
        ".observablehq",
        "_npm",
        "_node",

        // Python / Data Science / Conda / Jupyter / uv / Poetry installables & caches
        ".venv",
        "venv",
        ".virtualenv",
        "virtualenv",
        "site-packages",
        "dist-packages",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        ".hypothesis",
        ".tox",
        ".nox",
        ".ipynb_checkpoints",
        ".conda",
        "conda-meta",
        "miniconda",
        "miniconda3",
        "anaconda",
        "anaconda3",
        "miniforge",
        "miniforge3",
        "mambaforge",
        "micromamba",
        ".pyenv",
        ".uv",
        ".pip",
        ".poetry",
        ".pdm-build",
        ".eggs",

        // R / Julia / other computational & language package stores / toolchains
        ".rproj.user",
        "packrat",
        ".julia",
        ".cargo",
        ".rustup",
        ".gradle",
        ".m2",
        ".ivy2",
        ".sbt",
        ".nuget",
        ".gem",
        ".rbenv",
        ".rvm",
        ".bundler",
        ".composer",
        ".pub-cache",
        ".dart_tool",
        ".elixir_ls",
        ".stack-work",
        ".cabal",
        ".opam",
        ".nix-profile",
        ".asdf",
        ".mise",
        ".sdkman",
        ".jenv",
        ".go",

        // Apple / Homebrew / infra / container / cache stores
        ".cocoapods",
        ".swiftpm",
        ".homebrew",
        ".terraform",
        ".terragrunt-cache",
        ".pulumi",
        ".docker",
        ".colima",
        ".orbstack",
        ".vagrant",
        ".cache",
        ".trash"
    ]

    /// Tool-specific capitalized directory names matched case-sensitively so ordinary lowercase
    /// personal folders (e.g. `pods` or `cellar`) are never falsely skipped.
    public static let ignoredDirectoryNamesCaseSensitive: Set<String> = [
        "Pods",
        "Carthage",
        "DerivedData",
        "xcuserdata",
        "Cellar",
        "Caskroom"
    ]

    public static let ignoredDirectorySuffixes: [String] = [
        ".egg-info",
        ".dist-info",
        ".dsym",
        ".xcarchive"
    ]

    /// Multi-segment package/cache subtrees matched case-insensitively as contiguous path components.
    public static let ignoredDirectoryPathSequences: [[String]] = [
        ["opt", "homebrew"],
        ["renv", "library"],
        ["pkg", "mod"],
        ["vendor", "bundle"],
        ["library", "caches"],
        ["library", "pnpm"],
        ["library", "yarn"],
        ["library", "python"],
        ["library", "developer"],
        ["library", "application support", "pip"],
        ["library", "application support", "uv"]
    ]

    public static let lockfileNames: Set<String> = [
        "package-lock.json",
        "npm-shrinkwrap.json",
        "yarn.lock",
        "pnpm-lock.yaml",
        "bun.lock",
        "bun.lockb",
        "cargo.lock",
        "podfile.lock",
        "package.resolved",
        "poetry.lock",
        "uv.lock",
        "pdm.lock",
        "pipfile.lock",
        "composer.lock",
        "gemfile.lock",
        "flake.lock",
        "mix.lock",
        "pubspec.lock",
        "renv.lock",
        ".pnp.cjs",
        ".pnp.loader.mjs"
    ]

    public static let minifiedOrMapSuffixes: [String] = [
        ".min.js",
        ".min.mjs",
        ".min.cjs",
        ".min.css",
        ".js.map",
        ".mjs.map",
        ".cjs.map",
        ".d.ts.map",
        ".css.map",
        ".bundle.js",
        ".chunk.js"
    ]

    public static let compiledArtifactExtensions: Set<String> = [
        "pyc",
        "pyo",
        "whl",
        "tsbuildinfo",
        "eslintcache"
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

    /// Returns true when a single directory name is a known installable, virtual environment, or cache folder.
    public static func shouldIgnoreDirectory(name: String) -> Bool {
        guard !name.isEmpty else { return false }
        if skippedSystemDirectoryNames.contains(name) { return true }
        if ignoredDirectoryNamesCaseSensitive.contains(name) { return true }
        let lower = name.lowercased()
        if ignoredDirectoryNamesLowercased.contains(lower) { return true }
        if lower.hasPrefix(".venv") || lower.hasPrefix("venv-") || lower.hasPrefix("venv_") {
            let ext = (lower as NSString).pathExtension
            if ext.isEmpty || ext.allSatisfy(\.isNumber) { return true }
        }
        if ignoredDirectorySuffixes.contains(where: { lower.hasSuffix($0) && lower.count > $0.count }) {
            return true
        }
        return false
    }

    /// Returns true when `relativePath` contains an ignored installable/cache directory segment or subtree sequence.
    public static func shouldIgnoreDirectoryPath(_ relativePath: String) -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let rawComponents = trimmed.split(separator: "/")
        var lowerComponents: [String] = []
        lowerComponents.reserveCapacity(rawComponents.count)
        for segment in rawComponents {
            let name = String(segment)
            if shouldIgnoreDirectory(name: name) { return true }
            lowerComponents.append(name.lowercased())
        }
        return containsIgnoredDirectorySequence(lowerComponents)
    }

    /// Fast suffix check for a child whose parent directory path was already checked.
    static func matchesIgnoredDirectoryPathSuffix(_ relativePath: String) -> Bool {
        guard relativePath.contains("/") else { return false }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let lowerComponents = trimmed.split(separator: "/").map { $0.lowercased() }
        for sequence in ignoredDirectoryPathSequences where lowerComponents.count >= sequence.count {
            let offset = lowerComponents.count - sequence.count
            var matched = true
            for index in 0..<sequence.count where lowerComponents[offset + index] != sequence[index] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    private static func containsIgnoredDirectorySequence(_ lowerComponents: [String]) -> Bool {
        for sequence in ignoredDirectoryPathSequences where lowerComponents.count >= sequence.count {
            let lastStart = lowerComponents.count - sequence.count
            for start in 0...lastStart {
                var matched = true
                for index in 0..<sequence.count where lowerComponents[start + index] != sequence[index] {
                    matched = false
                    break
                }
                if matched { return true }
            }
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

        // Dependency lockfiles and generated package manifests.
        if lockfileNames.contains(lower) { return true }

        // Minified bundles, generated JS chunks, and source maps.
        if minifiedOrMapSuffixes.contains(where: { lower.hasSuffix($0) && lower.count > $0.count }) {
            return true
        }

        // Sensitive private key files and compiled/installable artifacts.
        if sensitiveFileNames.contains(lower) { return true }
        let ext = (lower as NSString).pathExtension
        if !ext.isEmpty && (sensitiveExtensions.contains(ext) || compiledArtifactExtensions.contains(ext)) {
            return true
        }

        return false
    }

    /// Default directory/path exclusion patterns for Node/JS, Python/Conda, R/Julia,
    /// Homebrew, language package stores, and build/runtime caches.
    /// Included in `SourceRecord.defaultExclusions` so sources can still explicitly override them.
    public static let defaultInstallableDirectoryExclusions: [String] = [
        // Node / JS / TS / Bun / Deno installables & build caches
        "node_modules", ".npm", ".pnpm", ".pnpm-store", ".yarn", ".pnp",
        ".bun", ".deno", ".nvm", ".fnm", ".volta", ".nodenv",
        "bower_components", "jspm_packages",
        ".next", ".nuxt", ".turbo", ".parcel-cache", ".vite", ".svelte-kit",
        ".astro", ".angular", ".expo", ".vercel", ".netlify", ".output",
        ".nyc_output", ".eslintcache", ".storybook-static", ".docusaurus", ".nx",
        ".observablehq", "_npm", "_node",

        // Python / Data Science / Conda / Jupyter / uv / Poetry installables & caches
        ".venv", ".venv-*", ".venv_*", "venv", "venv-*/", "venv_*/", ".virtualenv", "virtualenv",
        "site-packages", "dist-packages", "__pycache__",
        ".pytest_cache", ".mypy_cache", ".ruff_cache", ".hypothesis",
        ".tox", ".nox", ".ipynb_checkpoints",
        ".conda", "conda-meta", "miniconda", "miniconda3", "anaconda", "anaconda3",
        "miniforge", "miniforge3", "mambaforge", "micromamba",
        ".pyenv", ".uv", ".pip", ".poetry", ".pdm-build", ".eggs",
        "*.egg-info", "*.dist-info",

        // R / Julia / other computational & language package stores / toolchains
        ".Rproj.user", "renv/library", "packrat", ".julia",
        ".cargo", ".rustup", "pkg/mod", ".go",
        ".gradle", ".m2", ".ivy2", ".sbt", ".nuget",
        ".gem", ".rbenv", ".rvm", ".bundler", "vendor/bundle", ".composer",
        ".pub-cache", ".dart_tool", ".elixir_ls", ".stack-work", ".cabal", ".opam",
        ".nix-profile", ".asdf", ".mise", ".sdkman", ".jenv",

        // Apple / Homebrew / infra / container / cache stores
        "Pods", "Carthage", ".cocoapods", ".swiftpm", "DerivedData", "xcuserdata",
        "*.dSYM", "*.xcarchive",
        "opt/homebrew", "Cellar", "Caskroom", ".homebrew",
        ".terraform", ".terragrunt-cache", ".pulumi",
        ".docker", ".colima", ".orbstack", ".vagrant",
        ".cache", ".Trash",
        "Library/Caches", "Library/pnpm", "Library/Yarn", "Library/Python", "Library/Developer",
        "Library/Application Support/pip", "Library/Application Support/uv"
    ]

    /// Toggleable exclusion patterns for Outlook unpacked dumps, calendar invites, email stores, and contact cards.
    public static let defaultEmailAndCalendarExclusions: [String] = [
        "com.microsoft.__*",
        "Library/Mail",
        "*.ics", "*.ical", "*.ifb", "*.vcs",
        "*.pst", "*.ost", "*.olm",
        "*.eml", "*.emlx", "*.msg", "*.mbox", "*.vcf",
        "*.olk14Message", "*.olk15Message",
        "*.olk14Event", "*.olk15Event",
        "*.olk14Contact", "*.olk15Contact",
        "*.olk14Attachment", "*.olk15Attachment"
    ]

    /// Toggleable exclusion patterns for macOS OS/system subtrees and system telemetry/metadata files.
    /// Uses multi-segment macOS paths so personal folders like `Documents/System` or `Documents/Library` stay indexed.
    public static let defaultMacOSSystemExclusions: [String] = [
        "System/Library", "System/Volumes", "System/DriverKit", "System/iOSSupport",
        "System/KernelKit", "System/Cryptexes",
        "usr/share", "usr/bin", "usr/sbin", "usr/lib", "usr/libexec", "usr/include", "usr/standalone", "usr/local",
        "private/var", "private/etc",
        "Library/Audio", "Library/WebServer", "Library/Documentation", "Library/User Template",
        "Library/Ruby", "Library/Apple", "Library/Updates", "Library/ColorSync",
        "Library/Extensions", "Library/SystemExtensions", "Library/StagedExtensions",
        "Library/LaunchDaemons", "Library/LaunchAgents", "Library/Frameworks", "Library/PrivateFrameworks",
        "Library/Receipts", "Library/CoreMediaIO", "Library/Sandbox", "Library/InstallerSandboxes",
        "Library/Fonts", "Library/Spotlight",
        "*.plist", "*.tracev3", "*.madanalytics"
    ]

    /// Toggleable exclusion patterns for `~/Library` app internals and TinyTeX (preserving `Library/Mobile Documents`).
    public static let defaultUserLibraryAndTeXExclusions: [String] = [
        "Library/TinyTeX",
        "Library/Application Support",
        "Library/Passes",
        "Library/Logs",
        "Library/Containers",
        "Library/Group Containers",
        "Library/Daemon Containers",
        "Library/Biome",
        "Library/Trial",
        "Library/Suggestions",
        "Library/PersonalizationPortrait",
        "Library/Preferences",
        "Library/HTTPStorages",
        "Library/Keychains",
        "Library/WebKit",
        "Library/Saved Application State",
        "Library/Metadata",
        "Library/Cookies",
        "Library/Speech",
        "Library/Spelling",
        "Library/Assistant",
        "Library/Intents",
        "Library/LanguageModeling",
        "Library/Translation"
    ]

    /// Returns true when a relative path is a virtual system path or its leaf file should be skipped
    /// by unconditional default hygiene rules.
    public static func shouldIgnore(relativePath: String) -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        if isSkippedSystemPath(trimmed) { return true }
        let name = (trimmed as NSString).lastPathComponent
        return shouldIgnoreFile(name: name)
    }

    /// Checks an already-listed directory's entry names for a `.noindex` marker without extra syscalls.
    public static func containsNoIndexMarker<S: Sequence>(entryNames: S) -> Bool where S.Element == String {
        entryNames.contains { $0 == noIndexMarkerFileName }
    }

    /// Checks an already-listed directory's entry names for any skip marker (`.noindex`, `pyvenv.cfg`,
    /// `conda-meta`, `CACHEDIR.TAG`) without extra syscalls.
    public static func containsDirectorySkipMarker<S: Sequence>(entryNames: S) -> Bool where S.Element == String {
        entryNames.contains { directorySkipMarkerFileNameSet.contains($0) }
    }

    /// Returns true if `directory` directly contains a `.noindex` marker entry.
    public static func directoryHasNoIndexMarker(_ directory: URL) -> Bool {
        directoryPathHasNoIndexMarker(directory.path)
    }

    /// Returns true if `directory` directly contains any directory skip marker (`.noindex`, `pyvenv.cfg`,
    /// `conda-meta`, or `CACHEDIR.TAG`).
    public static func directoryHasSkipMarker(_ directory: URL) -> Bool {
        directoryPathHasSkipMarker(directory.path)
    }

    static func directoryPathHasNoIndexMarker(_ directoryPath: String) -> Bool {
        directoryPathContainsEntry(directoryPath, entryName: noIndexMarkerFileName)
    }

    static func directoryPathHasSkipMarker(_ directoryPath: String) -> Bool {
        for marker in directorySkipMarkerFileNames {
            if directoryPathContainsEntry(directoryPath, entryName: marker) { return true }
        }
        return false
    }

    private static func directoryPathContainsEntry(_ directoryPath: String, entryName: String) -> Bool {
        let trimmed = directoryPath.count > 1 && directoryPath.hasSuffix("/")
            ? String(directoryPath.dropLast())
            : directoryPath
        let markerPath = trimmed == "/"
            ? "/\(entryName)"
            : "\(trimmed)/\(entryName)"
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

    /// Returns true if `root` or any directory along `relativePath` contains any directory skip marker
    /// (`.noindex`, `pyvenv.cfg`, `conda-meta`, or `CACHEDIR.TAG`).
    public static func hasDirectorySkipAncestor(
        relativePath: String,
        root: URL,
        cache: NoIndexDirectoryCache? = nil
    ) -> Bool {
        if let cache {
            return cache.hasNoIndexAncestor(relativePath: relativePath, root: root)
        }
        let rootPath = root.path
        if directoryPathHasSkipMarker(rootPath) { return true }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        let base = rootPath == "/" ? "" : (rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath)
        var current = base
        for component in trimmed.split(separator: "/") {
            current += "/" + component
            if directoryPathHasSkipMarker(current) { return true }
        }
        return false
    }
}

/// Thread-safe per-scan cache of directory skip-marker checks (`.noindex`, `pyvenv.cfg`,
/// `conda-meta`, `CACHEDIR.TAG`) so deep trees and SMB mounts probe each ancestor directory
/// at most once per scan instead of once per child directory.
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
        let exists = IgnoreRules.directoryPathHasSkipMarker(fullPath)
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
