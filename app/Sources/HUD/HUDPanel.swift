import AppKit
import Combine
import Contract
import Look
import SwiftUI

/// Non-activating floating panel that hosts the sayless HUD without stealing focus from
/// the active application, except becoming key (without activating the app) while editing.
public final class HUDPanel: NSPanel {
    /// Set to `true` ONLY while the HUD is in `.editing` mode so keystrokes enter the edit field.
    public var allowsKeyFocus: Bool = false

    public init(contentRect: NSRect = NSRect(x: 0, y: 0, width: 62, height: 56)) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override public var canBecomeKey: Bool {
        allowsKeyFocus
    }

    override public var canBecomeMain: Bool {
        false
    }
}

/// Shadow-padded container used inside `HUDPanel` so the exact design drop shadow
/// (`0 18 44 rgba(74,6,32,.38)`) renders cleanly without affecting snapshot piece dimensions.
private struct HUDPanelContainerView: View {
    @ObservedObject var viewModel: HUDViewModel
    let shadowInsets: HUDGeometry.ShadowInsets

    var body: some View {
        HUDView(viewModel: viewModel, allowAutoFocus: true)
            .shadow(
                color: Sayless.color(Sayless.Hex.berry, alpha: 0.38),
                radius: 22,
                x: 0,
                y: 18
            )
            .padding(.top, shadowInsets.top)
            .padding(.leading, shadowInsets.leading)
            .padding(.bottom, shadowInsets.bottom)
            .padding(.trailing, shadowInsets.trailing)
    }
}

/// Coordinates a live `HUDPanel` with a `HUDViewModel`, keeping placement, sizing,
/// key-window focus, and 160 ms ease-out resizing synchronized.
@MainActor
public final class HUDPanelController {
    public let viewModel: HUDViewModel
    public let panel: HUDPanel

    private let hostingView: NSHostingView<HUDPanelContainerView>
    private let shadowInsets: HUDGeometry.ShadowInsets
    private var cancellables = Set<AnyCancellable>()
    private var pinnedScreen: NSScreen?
    private var lastSyncedMode: HUDMode = .idle
    private var lastSyncedFrame: NSRect = .zero

    public init(
        viewModel: HUDViewModel,
        shadowInsets: HUDGeometry.ShadowInsets = .panel
    ) {
        self.viewModel = viewModel
        self.shadowInsets = shadowInsets
        self.panel = HUDPanel()
        self.hostingView = NSHostingView(
            rootView: HUDPanelContainerView(viewModel: viewModel, shadowInsets: shadowInsets)
        )
        self.hostingView.wantsLayer = true
        self.hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        self.panel.contentView = self.hostingView

        Archivo.registerIfNeeded()
        observeViewModel()
    }

    private func observeViewModel() {
        viewModel.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncPanel()
                }
            }
            .store(in: &cancellables)
    }

    /// Recomputes panel visibility, key-focus eligibility, size, and on-screen frame.
    public func syncPanel(screen overrideScreen: NSScreen? = nil) {
        guard viewModel.isVisible else {
            if panel.isVisible || lastSyncedMode != .idle {
                panel.allowsKeyFocus = false
                panel.orderOut(nil)
                pinnedScreen = nil
                lastSyncedMode = .idle
                lastSyncedFrame = .zero
            }
            return
        }

        let targetScreen = overrideScreen ?? pinnedScreen ?? HUDGeometry.activeScreen() ?? NSScreen.main
        if pinnedScreen == nil {
            pinnedScreen = targetScreen
        }
        guard let visibleFrame = targetScreen?.visibleFrame else { return }

        let wasVisible = panel.isVisible
        let previousMode = lastSyncedMode
        panel.allowsKeyFocus = (viewModel.mode == .editing)

        hostingView.layoutSubtreeIfNeeded()
        let fullSize = hostingView.fittingSize
        let hudSize = CGSize(
            width: max(1, ceil(fullSize.width) - shadowInsets.leading - shadowInsets.trailing),
            height: max(1, ceil(fullSize.height) - shadowInsets.top - shadowInsets.bottom)
        )
        let hudRect = HUDGeometry.hudFrame(
            size: hudSize,
            placement: viewModel.placement,
            visibleFrame: visibleFrame
        )
        let winRect = HUDGeometry.windowFrame(forHudFrame: hudRect, shadowInsets: shadowInsets)

        let enteringOrLeavingEdit = (viewModel.mode == .editing || previousMode == .editing)
        let frameChanged = abs(panel.frame.origin.x - winRect.origin.x) > 0.5
            || abs(panel.frame.origin.y - winRect.origin.y) > 0.5
            || abs(panel.frame.size.width - winRect.size.width) > 0.5
            || abs(panel.frame.size.height - winRect.size.height) > 0.5

        if frameChanged || !wasVisible {
            let shouldAnimate = wasVisible && !enteringOrLeavingEdit && !viewModel.effectiveReduceMotion && panel.frame.size != winRect.size
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = Sayless.Time.hudResize
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(winRect, display: true)
                }
            } else {
                panel.setFrame(winRect, display: true)
            }
        }

        if viewModel.mode == .editing {
            // Become key immediately without activating the app so typing enters the field on frame 1.
            if !panel.isKeyWindow || !wasVisible {
                panel.makeKeyAndOrderFront(nil)
            }
        } else if !wasVisible {
            panel.orderFrontRegardless()
        } else if previousMode == .editing {
            if panel.isKeyWindow {
                panel.resignKey()
            }
            panel.orderFrontRegardless()
        }

        lastSyncedMode = viewModel.mode
        lastSyncedFrame = winRect
    }

    public func hide() {
        viewModel.reset()
        panel.allowsKeyFocus = false
        panel.orderOut(nil)
        pinnedScreen = nil
    }
}
