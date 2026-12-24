import AppKit
import Combine
import Quartz
import QuartzCore
import SwiftUI

enum QuickSearchLayout {
    static let panelWidth: CGFloat = 720
    static let cornerRadius: CGFloat = 16
    static let compactHeight: CGFloat = 74
    static let maxHeight: CGFloat = 520

    static func isCompact(
        isEmptyQuery: Bool,
        folderPath: String?,
        errorMessage: String?,
        searchStatus: String?
    ) -> Bool {
        isEmptyQuery && folderPath == nil && errorMessage == nil && searchStatus == nil
    }

    static func targetHeight(
        rows: [SearchRow],
        expandedGroups: Set<String>,
        isEmptyQuery: Bool,
        folderPath: String?,
        errorMessage: String?,
        searchStatus: String?
    ) -> CGFloat {
        if isCompact(
            isEmptyQuery: isEmptyQuery,
            folderPath: folderPath,
            errorMessage: errorMessage,
            searchStatus: searchStatus
        ) {
            return compactHeight
        }

        let headerHeight: CGFloat = 68
        let categoryBarHeight: CGFloat = 40
        let footerHeight: CGFloat = 38
        let statusHeight: CGFloat = (searchStatus != nil ? 32 : 0) + (errorMessage != nil ? 34 : 0)

        let resultsHeight: CGFloat
        if rows.isEmpty {
            resultsHeight = 92
        } else {
            var total: CGFloat = 16
            var renderedItems = 0
            for row in rows {
                switch row {
                case .application:
                    total += 54
                    renderedItems += 1
                case .group(let group):
                    let firstHasSnippet = !(group.first.passages.first?.text.isEmpty ?? true)
                    total += firstHasSnippet ? 78 : 54
                    renderedItems += 1
                    if group.results.count > 1 {
                        total += 24
                        if expandedGroups.contains(group.id) {
                            for doc in group.results.dropFirst() {
                                let hasSnippet = !(doc.passages.first?.text.isEmpty ?? true)
                                total += hasSnippet ? 78 : 54
                                renderedItems += 1
                            }
                        }
                    }
                }
            }
            total += CGFloat(max(0, renderedItems - 1)) * 3
            resultsHeight = total
        }

        let computed = headerHeight + categoryBarHeight + resultsHeight + statusHeight + footerHeight
        return min(maxHeight, max(compactHeight, computed))
    }
}

/// Owns the reusable search panel and its keyboard focus without opening the library window.
@MainActor
final class QuickSearchController: NSObject, NSWindowDelegate {
    var showLibrary: (() -> Void)?

    private let state: QuickSearchModel
    private var panel: QuickSearchWindow?
    private weak var searchField: NSTextField?
    private var pendingFocusRequest: UUID?
    private var focusTask: Task<Void, Never>?
    private var layoutSubscription: AnyCancellable?
    private var selectionSubscription: AnyCancellable?
    private var anchorTopY: CGFloat?
    private var anchorMinY: CGFloat = 24

    init(model: AppModel) {
        state = QuickSearchModel(library: model)
        super.init()
        state.dismiss = { [weak self] in self?.hide() }
        state.openLibrary = { [weak self] in
            guard let self else { return }
            self.state.transferToLibrary()
            self.hide()
            self.showLibrary?()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification, object: NSApp
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification, object: NSApp
        )
        layoutSubscription = state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePanelHeight(animated: true)
            }
        selectionSubscription = state.$selectedID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.panel?.isVisible == true, QuickLookController.shared.isVisible else { return }
                QuickLookController.shared.update(url: self.state.selectedQuickLookURL)
            }
    }

    func toggle() {
        if panel?.isVisible == true { hide() }
        else { show() }
    }

    func show() {
        let window = searchWindow()
        state.beginSession()
        let desiredHeight = currentTargetHeight()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            let x = frame.midX - QuickSearchLayout.panelWidth / 2
            let topY = frame.maxY - 110
            anchorTopY = topY
            anchorMinY = frame.minY + 24
            let y = max(anchorMinY, topY - desiredHeight)
            window.setFrame(
                NSRect(x: x, y: y, width: QuickSearchLayout.panelWidth, height: desiredHeight),
                display: true
            )
            window.invalidateShadow()
        }
        pendingFocusRequest = UUID()
        searchField?.stringValue = state.query
        // A nonactivating panel takes keyboard focus without activating another
        // library window, which could immediately steal the field editor back.
        window.makeKeyAndOrderFront(nil)
        focusSearchFieldWhenReady()
    }

    func hide() {
        pendingFocusRequest = nil
        focusTask?.cancel()
        focusTask = nil
        if QuickLookController.shared.isVisible {
            QuickLookController.shared.close()
        }
        state.endSession()
        panel?.orderOut(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        focusSearchFieldWhenReady()
    }

    func windowDidResignKey(_ notification: Notification) {
        if QuickLookController.shared.isVisible && NSApp.isActive {
            return
        }
        hide()
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        guard panel?.isVisible == true else { return }
        hide()
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        guard pendingFocusRequest != nil, let panel, panel.isVisible else { return }
        panel.makeKeyAndOrderFront(nil)
        focusSearchFieldWhenReady()
    }

    private func registerSearchField(_ field: NSTextField) {
        searchField = field
        focusSearchFieldWhenReady()
    }

    private func currentTargetHeight() -> CGFloat {
        QuickSearchLayout.targetHeight(
            rows: state.rows,
            expandedGroups: state.expandedGroups,
            isEmptyQuery: state.isEmptyQuery,
            folderPath: state.folderPath,
            errorMessage: state.errorMessage,
            searchStatus: state.searchStatus
        )
    }

    private func updatePanelHeight(animated: Bool) {
        guard let panel, panel.isVisible else { return }
        let desiredHeight = currentTargetHeight()
        guard abs(panel.frame.height - desiredHeight) > 0.5 else { return }

        let topY = anchorTopY ?? panel.frame.maxY
        let newY = max(anchorMinY, topY - desiredHeight)
        let targetFrame = NSRect(
            x: panel.frame.origin.x,
            y: newY,
            width: QuickSearchLayout.panelWidth,
            height: desiredHeight
        )

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(targetFrame, display: true)
            } completionHandler: { [weak panel] in
                Task { @MainActor in panel?.invalidateShadow() }
            }
        } else {
            panel.setFrame(targetFrame, display: true)
            panel.invalidateShadow()
        }
    }

    private func focusSearchFieldWhenReady() {
        guard let request = pendingFocusRequest else { return }
        if let panel, panel.isKeyWindow, let field = searchField, field.window === panel,
           panel.makeFirstResponder(field) {
            pendingFocusRequest = nil
            return
        }
        focusTask?.cancel()
        focusTask = Task { @MainActor [weak self] in
            // Wait until AppKit has finished attaching the native field and activating its window.
            await Task.yield()
            guard !Task.isCancelled, let self, self.pendingFocusRequest == request,
                  let panel = self.panel, panel.isVisible, panel.isKeyWindow,
                  let field = self.searchField, field.window === panel else { return }
            guard panel.makeFirstResponder(field) else { return }
            // Consume only a successful request. Attachment and activation callbacks retry failures.
            self.pendingFocusRequest = nil
            self.focusTask = nil
        }
    }

    private func searchWindow() -> QuickSearchWindow {
        if let panel { return panel }
        let initialRect = NSRect(x: 0, y: 0, width: QuickSearchLayout.panelWidth, height: QuickSearchLayout.compactHeight)
        let window = QuickSearchWindow(
            contentRect: initialRect,
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        window.scopeSelected = { [weak self] in self?.state.scopeSelection() ?? false }
        window.revealSelected = { [weak self] in self?.state.revealSelection() }
        window.openSelected = { [weak self] in self?.state.openSelection() }
        window.toggleQuickLook = { [weak self] in
            if QuickLookController.shared.isVisible {
                QuickLookController.shared.close()
            } else {
                self?.state.quickLookSelection()
            }
        }
        window.isQuickLookVisible = { QuickLookController.shared.isVisible }
        window.closeQuickLook = { QuickLookController.shared.close() }
        window.selectCategory = { [weak self] category in self?.state.setCategory(category) }
        window.title = "Trove Search"
        window.setAccessibilityLabel("Trove Search")
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = false
        window.delegate = self

        let vibrancy = NSVisualEffectView(frame: initialRect)
        vibrancy.material = .hudWindow
        vibrancy.blendingMode = .behindWindow
        vibrancy.state = .active
        vibrancy.wantsLayer = true
        vibrancy.layer?.cornerRadius = QuickSearchLayout.cornerRadius
        vibrancy.layer?.masksToBounds = true
        vibrancy.autoresizingMask = [.width, .height]

        let content = NSHostingView(rootView: QuickSearchView(model: state, registerSearchField: { [weak self] field in
            self?.registerSearchField(field)
        }))
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        vibrancy.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: vibrancy.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: vibrancy.trailingAnchor),
            content.topAnchor.constraint(equalTo: vibrancy.topAnchor),
            content.bottomAnchor.constraint(equalTo: vibrancy.bottomAnchor)
        ])

        window.contentView = vibrancy
        panel = window
        return window
    }
}

final class QuickSearchWindow: NSPanel {
    var selectCategory: ((QuickSearchCategory) -> Void)?
    var scopeSelected: (() -> Bool)?
    var revealSelected: (() -> Void)?
    var openSelected: (() -> Void)?
    var toggleQuickLook: (() -> Void)?
    var isQuickLookVisible: (() -> Bool)?
    var closeQuickLook: (() -> Void)?

    func handleQuickLookKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              (firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])

        // ⌘Y toggles Quick Look even while typing (Finder convention).
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "y", let toggleQuickLook {
            if !event.isARepeat { toggleQuickLook() }
            return true
        }

        // Shift+Space toggles Quick Look without conflicting with spaces inside queries.
        if flags == .shift, event.keyCode == 49, let toggleQuickLook {
            if !event.isARepeat { toggleQuickLook() }
            return true
        }

        // Bare Space toggles Quick Look when not editing text or when Quick Look is already open.
        if flags.isEmpty, event.keyCode == 49, let toggleQuickLook {
            let quickLookOpen = isQuickLookVisible?() ?? false
            let isEditingText = firstResponder is NSTextView
            if quickLookOpen || !isEditingText {
                if !event.isARepeat { toggleQuickLook() }
                return true
            }
        }

        // Escape closes Quick Look first without dismissing the Quick Search panel.
        if flags.isEmpty, event.keyCode == 53, isQuickLookVisible?() == true, let closeQuickLook {
            if !event.isARepeat { closeQuickLook() }
            return true
        }

        return false
    }

    func handleOpenKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
              event.keyCode == 36 || event.keyCode == 76,
              (firstResponder as? NSTextView)?.hasMarkedText() != true,
              let openSelected else { return false }
        if !event.isARepeat { openSelected() }
        return true
    }

    func handleFolderKey(_ event: NSEvent) -> Bool {
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if flags.isEmpty, event.keyCode == 48, !event.isARepeat, scopeSelected?() == true { return true }
            if flags == .command, [36, 76].contains(event.keyCode), let revealSelected {
                if !event.isARepeat { revealSelected() }
                return true
            }
        }
        return false
    }

    override func sendEvent(_ event: NSEvent) {
        if handleQuickLookKey(event) || handleFolderKey(event) || handleOpenKey(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "y",
           let toggleQuickLook {
            toggleQuickLook()
            return true
        }
        if modifiers == .command,
           let category = QuickSearchCategory.allCases.first(where: { $0.shortcut == event.charactersIgnoringModifiers }),
           let selectCategory {
            selectCategory(category)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = QuickLookController.shared
        panel.delegate = QuickLookController.shared
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    override var canBecomeKey: Bool { true }
    // If the app is subsequently activated, restore this panel rather than the library.
    override var canBecomeMain: Bool { true }
}
