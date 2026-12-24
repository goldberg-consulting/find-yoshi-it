import AppKit
import FindAnythingCore
import Quartz
import SwiftUI

/// Ordered navigable entries matching `SearchPane` rendering.
enum SearchPaneNavItem: Equatable {
    case application(ApplicationRecord)
    case document(SearchResult)
}

enum SearchPaneNavigation {
    static func items(rows: [SearchRow], expandedGroups: Set<String>) -> [SearchPaneNavItem] {
        rows.flatMap { row -> [SearchPaneNavItem] in
            switch row {
            case .application(let app):
                return [.application(app)]
            case .group(let group):
                if expandedGroups.contains(group.id) {
                    return group.results.map(SearchPaneNavItem.document)
                }
                return [.document(group.first)]
            }
        }
    }

    static func step(
        offset: Int,
        in items: [SearchPaneNavItem],
        selectedFileID: Int64?,
        selectedAppPath: String?
    ) -> SearchPaneNavItem? {
        guard !items.isEmpty else { return nil }
        let currentIndex: Int?
        if let selectedAppPath {
            currentIndex = items.firstIndex {
                if case .application(let app) = $0 { return app.path == selectedAppPath }
                return false
            }
        } else if let selectedFileID {
            currentIndex = items.firstIndex {
                if case .document(let doc) = $0 { return doc.id == selectedFileID }
                return false
            }
        } else {
            currentIndex = nil
        }

        let start = currentIndex ?? (offset > 0 ? -1 : items.count)
        let target = min(max(start + offset, 0), items.count - 1)
        return items[target]
    }

    /// Resolve Enter-to-open target immediately whenever a displayed result is selected,
    /// without blocking on in-flight background search channels.
    static func resolveOpenTarget(
        selectedApplicationPath: String?,
        applicationResults: [ApplicationRecord],
        selectedResult: SearchResult?
    ) -> SearchPaneNavItem? {
        if let appPath = selectedApplicationPath,
           let app = applicationResults.first(where: { $0.path == appPath }) {
            return .application(app)
        }
        if let result = selectedResult {
            return .document(result)
        }
        return nil
    }
}

/// Coordinates macOS Quick Look (`QLPreviewPanel`) for the Library window.
@MainActor
final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookController()

    private var previewURL: URL?

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    func toggle(url: URL?, keepKeyWindow: Bool = false) {
        if isVisible {
            close()
            return
        }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        if keepKeyWindow {
            panel.orderFront(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func update(url: URL?) {
        guard isVisible else { return }
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            close()
            return
        }
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    func close() {
        guard isVisible else { return }
        QLPreviewPanel.shared().orderOut(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }
}

/// Installs window-scoped keyboard navigation (`↑`/`↓`, `Return`, `Space`/`⌘Y` Quick Look)
/// and participates in the responder chain for `QLPreviewPanel`.
struct SearchPaneKeyboardBridge: NSViewRepresentable {
    let isActive: Bool
    let isSearchFieldFocused: Bool
    let onMove: (Int) -> Void
    let onOpen: () -> Bool
    let onQuickLook: () -> Void
    let onBlurSearch: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> KeyboardHostView {
        let view = KeyboardHostView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ view: KeyboardHostView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(to: view)
    }

    static func dismantleNSView(_ nsView: KeyboardHostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        var parent: SearchPaneKeyboardBridge
        private weak var hostView: KeyboardHostView?
        private var monitor: Any?

        init(_ parent: SearchPaneKeyboardBridge) {
            self.parent = parent
        }

        func attach(to view: KeyboardHostView) {
            hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event) ? nil : event
            }
        }

        func detach() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard parent.isActive,
                  let window = hostView?.window,
                  event.window === window,
                  window.isKeyWindow,
                  window.attachedSheet == nil else { return false }

            let textView = window.firstResponder as? NSTextView
            if textView?.hasMarkedText() == true { return false }

            let isEditingText = textView != nil
            let isEditingOtherField = isEditingText && !parent.isSearchFieldFocused
            if isEditingOtherField { return false }

            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])

            // ⌘Y toggles Quick Look even when the search field has focus (Finder convention).
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "y" {
                if !event.isARepeat { parent.onQuickLook() }
                return true
            }

            guard modifiers.isEmpty else { return false }

            switch event.keyCode {
            case 125: // Down arrow
                parent.onMove(1)
                return true
            case 126: // Up arrow
                parent.onMove(-1)
                return true
            case 36, 76: // Return / Keypad Enter
                if !event.isARepeat, parent.onOpen() {
                    return true
                }
                return false
            case 49: // Space (Quick Look only when not typing in a text field)
                guard !isEditingText else { return false }
                if !event.isARepeat { parent.onQuickLook() }
                return true
            case 53: // Escape
                if QuickLookController.shared.isVisible {
                    QuickLookController.shared.close()
                    return true
                }
                if parent.isSearchFieldFocused {
                    parent.onBlurSearch()
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}

final class KeyboardHostView: NSView {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = QuickLookController.shared
        panel.delegate = QuickLookController.shared
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}
