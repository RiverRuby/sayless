import AppKit
import Combine
import Look
import SwiftUI

/// Floating non-activating menu panel anchored 6pt below the menu bar status item.
/// Always uses light appearance (per SPEC "Not designed yet") and can become key
/// ONLY when the Search field in "All drafts" is active.
@MainActor
public final class MenuPanel: NSPanel {
    /// Only `true` while the Search field in "All drafts" is active.
    public private(set) var allowsKeyFocus: Bool = false

    public var onClose: (() -> Void)?

    private var hostingView: NSHostingView<MenuView>?
    private var viewModel: MenuViewModel?
    private var anchorRectInScreen: NSRect?
    private var statusButton: NSStatusBarButton?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var layoutCancellables: Set<AnyCancellable> = []

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Sayless.Menu.width, height: 420),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    deinit {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m) }
        if let m = localClickMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
    }

    public override var canBecomeKey: Bool {
        allowsKeyFocus
    }

    public override var canBecomeMain: Bool {
        false
    }

    public override func cancelOperation(_ sender: Any?) {
        dismiss()
    }

    /// Enables or disables key focus (must only be `true` while the All drafts search field is active).
    public func setSearchActive(_ active: Bool) {
        allowsKeyFocus = active
        if active {
            makeKey()
        } else if isKeyWindow {
            makeFirstResponder(nil)
            resignKey()
        }
    }

    /// Attaches a `MenuViewModel` and observes route/content changes to keep panel height & top edge pinned.
    public func attach(viewModel: MenuViewModel) {
        self.viewModel = viewModel
        layoutCancellables.removeAll()

        let previousFocus = viewModel.onSearchFocusChanged
        viewModel.onSearchFocusChanged = { [weak self] focused in
            self?.setSearchActive(focused)
            previousFocus?(focused)
        }

        let previousClose = viewModel.onRequestClose
        viewModel.onRequestClose = { [weak self] in
            self?.dismiss()
            previousClose?()
        }

        let hosting = NSHostingView(rootView: MenuView(viewModel: viewModel))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hosting
        hostingView = hosting

        viewModel.$route
            .combineLatest(viewModel.$drafts, viewModel.$canGoBack, viewModel.$searchQuery)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.repositionPreservingTop()
            }
            .store(in: &layoutCancellables)
    }

    /// Shows the panel anchored 6pt below `statusItemButton`.
    public func show(relativeTo statusItemButton: NSStatusBarButton?) {
        statusButton = statusItemButton
        if let button = statusItemButton, let buttonWindow = button.window {
            let rectInWindow = button.convert(button.bounds, to: nil)
            anchorRectInScreen = buttonWindow.convertToScreen(rectInWindow)
        } else {
            anchorRectInScreen = nil
        }

        allowsKeyFocus = false
        repositionPreservingTop()
        installEventMonitors()
        orderFrontRegardless()
    }

    /// Shows the panel anchored 6pt below an explicit screen rect (useful for tests/previews).
    public func show(belowScreenRect rect: NSRect) {
        statusButton = nil
        anchorRectInScreen = rect
        allowsKeyFocus = false
        repositionPreservingTop()
        installEventMonitors()
        orderFrontRegardless()
    }

    /// Dismisses the panel, resigning key focus and removing event monitors.
    public func dismiss() {
        removeEventMonitors()
        allowsKeyFocus = false
        if isKeyWindow {
            makeFirstResponder(nil)
            resignKey()
        }
        orderOut(nil)
        onClose?()
    }

    /// Computes the exact panel frame (364pt wide, 6pt below the anchor rect, clamped inside the screen).
    public static func panelFrame(
        contentHeight: CGFloat,
        anchorScreenRect: NSRect?,
        screenVisibleFrame: NSRect
    ) -> NSRect {
        let width = Sayless.Menu.width
        let height = max(120, ceil(contentHeight))

        let topY: CGFloat
        let proposedX: CGFloat

        if let anchor = anchorScreenRect {
            topY = anchor.minY - Sayless.Menu.belowMenuBar
            proposedX = anchor.maxX - width
        } else {
            topY = screenVisibleFrame.maxY - Sayless.Menu.belowMenuBar
            proposedX = screenVisibleFrame.maxX - width - 12
        }

        let minX = screenVisibleFrame.minX + 8
        let maxX = screenVisibleFrame.maxX - width - 8
        let clampedX = max(minX, min(maxX, proposedX))
        let clampedY = max(screenVisibleFrame.minY + 8, topY - height)

        return NSRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    // MARK: - Private Layout & Monitors

    private func repositionPreservingTop() {
        guard let hosting = hostingView else { return }
        hosting.layoutSubtreeIfNeeded()
        let fitting = hosting.fittingSize
        let screen = screenForAnchor() ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetFrame = Self.panelFrame(
            contentHeight: fitting.height,
            anchorScreenRect: anchorRectInScreen,
            screenVisibleFrame: visibleFrame
        )
        setFrame(targetFrame, display: true)
    }

    private func screenForAnchor() -> NSScreen? {
        guard let anchor = anchorRectInScreen else { return NSScreen.main }
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
    }

    private func installEventMonitors() {
        removeEventMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss()
            }
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if event.window === self {
                return event
            }
            if let buttonWindow = self.statusButton?.window, event.window === buttonWindow {
                return event
            }
            self.dismiss()
            return event
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if event.keyCode == Sayless.Key.escape {
                self.dismiss()
                return nil
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localClickMonitor {
            NSEvent.removeMonitor(m)
            localClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}
