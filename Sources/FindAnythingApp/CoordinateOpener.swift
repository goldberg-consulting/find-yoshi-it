import AppKit
import FindAnythingCore
import Foundation

struct FileCoordinate: Equatable, Sendable {
    let page: Int?
    let line: Int?

    init(page: Int? = nil, line: Int? = nil) {
        self.page = page.flatMap { $0 > 0 ? $0 : nil }
        self.line = line.flatMap { $0 > 0 ? $0 : nil }
    }

    init(passage: Passage?) {
        self.init(page: passage?.page, line: passage?.line)
    }

    var isEmpty: Bool { page == nil && line == nil }
}

enum CodeEditor: String, CaseIterable, Equatable, Sendable {
    case cursor
    case vscode
    case zed

    var displayName: String {
        switch self {
        case .cursor: return "Cursor"
        case .vscode: return "Visual Studio Code"
        case .zed: return "Zed"
        }
    }

    var cliName: String {
        switch self {
        case .cursor: return "cursor"
        case .vscode: return "code"
        case .zed: return "zed"
        }
    }

    func arguments(path: String, line: Int) -> [String] {
        let target = "\(path):\(line)"
        switch self {
        case .cursor, .vscode:
            return ["-g", target]
        case .zed:
            return [target]
        }
    }

    func candidatePaths(homeDirectory: String = NSHomeDirectory(), environmentPATH: String? = ProcessInfo.processInfo.environment["PATH"]) -> [String] {
        var paths: [String] = []
        if let environmentPATH {
            for dir in environmentPATH.split(separator: ":") where !dir.isEmpty {
                paths.append(String(dir) + "/" + cliName)
            }
        }
        switch self {
        case .cursor:
            paths.append(contentsOf: [
                "/usr/local/bin/cursor",
                "/opt/homebrew/bin/cursor",
                "/Applications/Cursor.app/Contents/Resources/app/bin/cursor",
                homeDirectory + "/Applications/Cursor.app/Contents/Resources/app/bin/cursor"
            ])
        case .vscode:
            paths.append(contentsOf: [
                "/usr/local/bin/code",
                "/opt/homebrew/bin/code",
                "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
                homeDirectory + "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
            ])
        case .zed:
            paths.append(contentsOf: [
                "/usr/local/bin/zed",
                "/opt/homebrew/bin/zed",
                "/Applications/Zed.app/Contents/MacOS/cli",
                homeDirectory + "/Applications/Zed.app/Contents/MacOS/cli"
            ])
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}

struct InstalledEditor: Equatable, Sendable {
    let editor: CodeEditor
    let executablePath: String
}

enum LaunchPlan: Equatable, Sendable {
    case process(executable: String, arguments: [String])
    case appleScript(script: String)
    case workspace(url: URL)
}

enum CoordinateOpener {
    static let previewBundleID = "com.apple.Preview"
    static let skimBundleID = "net.sourceforge.skim-app.skim"

    /// Extensions that should never be routed to a code editor even if a passage carries a line number.
    private static let nonEditorExtensions: Set<String> = [
        "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "rtf", "rtfd",
        "pages", "numbers", "key", "epub", "odt", "ods", "odp",
        "png", "jpg", "jpeg", "webp", "heic", "gif", "tiff", "tif", "bmp", "svg",
        "mp3", "wav", "m4a", "flac", "mp4", "mov", "mkv", "zip", "tar", "gz", "dmg", "app"
    ]

    static func isLineJumpable(fileExtension: String, isFolder: Bool) -> Bool {
        guard !isFolder else { return false }
        let ext = fileExtension.lowercased()
        if ext.isEmpty { return true }
        return !nonEditorExtensions.contains(ext)
    }

    static func detectEditor(
        preferredOrder: [CodeEditor] = CodeEditor.allCases,
        homeDirectory: String = NSHomeDirectory(),
        environmentPATH: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> InstalledEditor? {
        for editor in preferredOrder {
            for candidate in editor.candidatePaths(homeDirectory: homeDirectory, environmentPATH: environmentPATH) {
                if isExecutable(candidate) {
                    return InstalledEditor(editor: editor, executablePath: candidate)
                }
            }
        }
        return nil
    }

    static func plan(
        forPath path: String,
        fileExtension: String,
        isFolder: Bool = false,
        coordinate: FileCoordinate,
        installedEditor: InstalledEditor? = nil,
        defaultAppBundleID: String? = nil
    ) -> LaunchPlan {
        let url = URL(fileURLWithPath: path, isDirectory: isFolder)
        guard !isFolder else { return .workspace(url: url) }

        if let line = coordinate.line,
           isLineJumpable(fileExtension: fileExtension, isFolder: false),
           let installedEditor {
            return .process(
                executable: installedEditor.executablePath,
                arguments: installedEditor.editor.arguments(path: path, line: line)
            )
        }

        if fileExtension.lowercased() == "pdf", let page = coordinate.page {
            if defaultAppBundleID == skimBundleID {
                return .appleScript(script: skimGoToPageScript(path: path, page: page))
            }
            if defaultAppBundleID == nil || defaultAppBundleID == previewBundleID {
                return .appleScript(script: previewGoToPageScript(path: path, page: page))
            }
        }

        return .workspace(url: url)
    }

    static func escapeAppleScriptString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    static func previewGoToPageScript(path: String, page: Int) -> String {
        let escapedPath = escapeAppleScriptString(path)
        let targetPage = max(1, page)
        return """
        set targetFile to POSIX file "\(escapedPath)"
        tell application "Preview"
            activate
            open targetFile
        end tell
        try
            delay 0.35
            tell application "System Events"
                tell process "Preview"
                    keystroke "g" using {option down, command down}
                    delay 0.15
                    keystroke "\(targetPage)"
                    key code 36
                end tell
            end tell
        end try
        """
    }

    static func skimGoToPageScript(path: String, page: Int) -> String {
        let escapedPath = escapeAppleScriptString(path)
        let targetPage = max(1, page)
        return """
        set targetFile to POSIX file "\(escapedPath)"
        tell application "Skim"
            activate
            open targetFile
            if (count of documents) > 0 then
                try
                    go front document to page \(targetPage) of front document
                end try
            end if
        end tell
        """
    }

    static func defaultApplicationBundleID(for url: URL) -> String? {
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        return Bundle(url: appURL)?.bundleIdentifier
    }

    @MainActor
    static func open(
        path: String,
        fileExtension: String,
        isFolder: Bool = false,
        coordinate: FileCoordinate,
        completion: @escaping @MainActor (Error?) -> Void
    ) {
        let url = URL(fileURLWithPath: path, isDirectory: isFolder)
        let installedEditor = coordinate.line != nil ? detectEditor() : nil
        let bundleID = fileExtension.lowercased() == "pdf" && coordinate.page != nil
            ? defaultApplicationBundleID(for: url)
            : nil

        let launchPlan = plan(
            forPath: path,
            fileExtension: fileExtension,
            isFolder: isFolder,
            coordinate: coordinate,
            installedEditor: installedEditor,
            defaultAppBundleID: bundleID
        )

        switch launchPlan {
        case .workspace(let targetURL):
            openWithWorkspace(targetURL, completion: completion)

        case .process(let executable, let arguments):
            Task.detached(priority: .userInitiated) {
                let succeeded = runProcess(executable: executable, arguments: arguments)
                await MainActor.run {
                    if succeeded {
                        completion(nil)
                    } else {
                        openWithWorkspace(url, completion: completion)
                    }
                }
            }

        case .appleScript(let script):
            Task.detached(priority: .userInitiated) {
                let succeeded = runProcess(executable: "/usr/bin/osascript", arguments: ["-e", script])
                await MainActor.run {
                    if succeeded {
                        completion(nil)
                    } else {
                        openWithWorkspace(url, completion: completion)
                    }
                }
            }
        }
    }

    @MainActor
    private static func openWithWorkspace(_ url: URL, completion: @escaping @MainActor (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(url, configuration: configuration) { _, error in
            Task { @MainActor in completion(error) }
        }
    }

    private nonisolated static func runProcess(executable: String, arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
