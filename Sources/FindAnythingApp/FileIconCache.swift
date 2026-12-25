import AppKit
import FindAnythingCore
import SwiftUI
import UniformTypeIdentifiers

/// Shared async cache for native macOS application, file, and folder icons.
@MainActor
final class FileIconCache {
    static let shared = FileIconCache()

    private let cache: NSCache<NSString, NSImage>
    private var inFlight: [String: Task<NSImage, Never>] = [:]

    init(countLimit: Int = 512) {
        let storage = NSCache<NSString, NSImage>()
        storage.countLimit = countLimit
        self.cache = storage
    }

    static func cacheKey(path: String, isFolder: Bool, fileExtension: String, isOffline: Bool) -> String {
        if isOffline {
            return isFolder ? "offline:folder" : "offline:ext:\(fileExtension.lowercased())"
        }
        return "path:\(path)"
    }

    func cachedIcon(path: String, isFolder: Bool = false, fileExtension: String = "", isOffline: Bool = false) -> NSImage? {
        let key = Self.cacheKey(path: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline)
        if let image = cache.object(forKey: key as NSString) {
            return image
        }
        if isOffline {
            let image = Self.typeIcon(isFolder: isFolder, fileExtension: fileExtension)
            cache.setObject(image, forKey: key as NSString)
            return image
        }
        return nil
    }

    func icon(forPath path: String, isFolder: Bool = false, fileExtension: String = "", isOffline: Bool = false) async -> NSImage {
        let key = Self.cacheKey(path: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline)
        if let existing = cache.object(forKey: key as NSString) {
            return existing
        }
        if isOffline {
            let image = Self.typeIcon(isFolder: isFolder, fileExtension: fileExtension)
            cache.setObject(image, forKey: key as NSString)
            return image
        }
        if let task = inFlight[key] {
            return await task.value
        }
        let task = Task<NSImage, Never> {
            let loaded: NSImage = await Task.detached(priority: .utility) {
                Self.loadIconFromSystem(path: path, isFolder: isFolder, fileExtension: fileExtension)
            }.value
            return loaded
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        cache.setObject(image, forKey: key as NSString)
        return image
    }

    func preload(path: String, isFolder: Bool = false, fileExtension: String = "", isOffline: Bool = false) {
        let key = Self.cacheKey(path: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline)
        guard cache.object(forKey: key as NSString) == nil, inFlight[key] == nil else { return }
        Task { [weak self] in
            _ = await self?.icon(forPath: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline)
        }
    }

    nonisolated private static func loadIconFromSystem(path: String, isFolder: Bool, fileExtension: String) -> NSImage {
        if FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        return typeIcon(isFolder: isFolder, fileExtension: fileExtension)
    }

    nonisolated private static func typeIcon(isFolder: Bool, fileExtension: String) -> NSImage {
        if isFolder {
            return NSWorkspace.shared.icon(for: .folder)
        }
        if !fileExtension.isEmpty, let type = UTType(filenameExtension: fileExtension) {
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(for: .data)
    }
}

struct FileIconView: View {
    let path: String
    var isFolder: Bool = false
    var fileExtension: String = ""
    var isOffline: Bool = false
    var size: CGFloat = 28

    @State private var image: NSImage?

    private var cacheKey: String {
        FileIconCache.cacheKey(path: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline)
    }

    var body: some View {
        let resolved = image ?? FileIconCache.shared.cachedIcon(
            path: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline
        )
        Group {
            if let resolved {
                Image(nsImage: resolved)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: isFolder ? "folder.fill" : fileSymbol(fileExtension))
                    .font(.system(size: size * 0.62, weight: .regular))
                    .foregroundStyle(Palette.accent)
            }
        }
        .frame(width: size, height: size)
        .opacity(isOffline ? 0.65 : 1)
        .task(id: cacheKey) {
            if let cached = FileIconCache.shared.cachedIcon(
                path: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline
            ) {
                image = cached
                return
            }
            let loaded = await FileIconCache.shared.icon(
                forPath: path, isFolder: isFolder, fileExtension: fileExtension, isOffline: isOffline
            )
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}

/// Renders either an app bundle icon or a native-style SF Symbol badge for a macOS System Settings pane.
struct LaunchableIconView: View {
    let application: ApplicationRecord
    var size: CGFloat = 32

    var body: some View {
        if application.kind == .systemSetting {
            let tint = badgeColor(application.symbolTint)
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.92), tint],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                Image(systemName: application.symbolName ?? "gear")
                    .font(.system(size: size * 0.50, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        } else {
            FileIconView(path: application.path, isFolder: false, fileExtension: "app", isOffline: false, size: size)
        }
    }

    private func badgeColor(_ name: String?) -> Color {
        switch name {
        case "blue": return Color(red: 0.05, green: 0.48, blue: 1.0)
        case "pink": return Color(red: 0.96, green: 0.18, blue: 0.45)
        case "red": return Color(red: 0.95, green: 0.24, blue: 0.22)
        case "green": return Color(red: 0.18, green: 0.78, blue: 0.35)
        case "indigo": return Color(red: 0.35, green: 0.34, blue: 0.84)
        case "teal": return Color(red: 0.19, green: 0.69, blue: 0.78)
        default: return Color(red: 0.52, green: 0.53, blue: 0.56)
        }
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .followsWindowActiveState

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
    }
}

/// Compact tinted chip for folder or source scoping with clear affordance and hover feedback.
struct ScopeChip: View {
    let title: String
    var symbol: String = "folder.fill"
    var helpText: String
    let onClear: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onClear) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .opacity(isHovered ? 1 : 0.72)
            }
            .foregroundStyle(Palette.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Palette.accent.opacity(isHovered ? 0.19 : 0.12),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Palette.accent.opacity(isHovered ? 0.42 : 0.24), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}
