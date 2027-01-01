import AppKit
import Contract
import Look
import SwiftUI

/// Fixed 960 x 640 onboarding window controller with a local key monitor (no global permissions needed).
@MainActor
public final class SetupWindowController: NSWindowController, NSWindowDelegate {
    public let viewModel: SetupViewModel
    private var localKeyMonitor: Any?
    private var heldKeyCode: UInt16?

    public init(viewModel: SetupViewModel) {
        self.viewModel = viewModel
        Archivo.registerIfNeeded()

        let hosting = NSHostingView(rootView: SetupFlowView(viewModel: viewModel))
        let contentRect = NSRect(x: 0, y: 0, width: Sayless.Window.width, height: Sayless.Window.height)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "sayless"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .white
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.setContentSize(contentRect.size)
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public func present() {
        installLocalKeyMonitorIfNeeded()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        removeLocalKeyMonitor()
        if viewModel.step == .getInFrame {
            viewModel.goTo(.done)
        }
    }

    // MARK: - Local Event Monitor (works on Step 02 & Step 06 without Input Monitoring permission)

    private func installLocalKeyMonitorIfNeeded() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
            guard let self, let win = self.window, win.isKeyWindow else {
                return event
            }
            return self.handleLocalEvent(event)
        }
    }

    private func removeLocalKeyMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        heldKeyCode = nil
    }

    /// Exposed internally for unit testing local modifier & Return key handling.
    public func handleKeyCodeEvent(keyCode: UInt16, isFlagsChanged: Bool, flags: NSEvent.ModifierFlags, isKeyDown: Bool) -> Bool {
        switch viewModel.step {
        case .holdToTest:
            guard isFlagsChanged, let rightKey = Self.rightHandKey(for: keyCode) else {
                return false
            }
            let pressed = Self.isModifierActive(rightKey, in: flags)
            if pressed {
                heldKeyCode = keyCode
                viewModel.beginKeyTestHold(key: rightKey)
            } else if heldKeyCode == keyCode || viewModel.testKeyHeld {
                heldKeyCode = nil
                viewModel.endKeyTestHold()
            }
            return true

        case .firstTry:
            if isFlagsChanged, keyCode == viewModel.settings.key.keyCode {
                let pressed = Self.isModifierActive(viewModel.settings.key, in: flags)
                if pressed {
                    heldKeyCode = keyCode
                    viewModel.beginFirstTryHold()
                } else if heldKeyCode == keyCode || viewModel.firstTryHeld {
                    heldKeyCode = nil
                    viewModel.endFirstTryHold()
                }
                return true
            }
            if !isFlagsChanged && isKeyDown && keyCode == UInt16(Sayless.Key.returnKey) {
                if viewModel.firstTryPhase == .confirmReturn {
                    viewModel.confirmFirstTryReturn()
                    return true
                }
            }
            return false

        default:
            return false
        }
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        let handled = handleKeyCodeEvent(
            keyCode: event.keyCode,
            isFlagsChanged: event.type == .flagsChanged,
            flags: event.modifierFlags,
            isKeyDown: event.type == .keyDown
        )
        return handled ? nil : event
    }

    private static func rightHandKey(for keyCode: UInt16) -> DictationKey? {
        switch keyCode {
        case DictationKey.rightShift.keyCode: return .rightShift
        case DictationKey.rightOption.keyCode: return .rightOption
        case DictationKey.rightCommand.keyCode: return .rightCommand
        default: return nil
        }
    }

    private static func isModifierActive(_ key: DictationKey, in flags: NSEvent.ModifierFlags) -> Bool {
        switch key {
        case .rightShift: return flags.contains(.shift)
        case .rightOption: return flags.contains(.option)
        case .rightCommand: return flags.contains(.command)
        }
    }
}
