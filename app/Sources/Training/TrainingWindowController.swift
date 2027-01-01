import AppKit
import Contract
import Look
import SwiftUI

/// Fixed 960 x 640 Reader & Training window controller with local right-hand key & Return handling.
@MainActor
public final class TrainingWindowController: NSWindowController, NSWindowDelegate {
    public let viewModel: TrainingViewModel
    public var onWindowWillClose: (() -> Void)?
    private var localKeyMonitor: Any?
    private var heldKeyCode: UInt16?

    public init(viewModel: TrainingViewModel) {
        self.viewModel = viewModel
        Archivo.registerIfNeeded()

        let hosting = NSHostingView(rootView: TrainingFlowView(viewModel: viewModel))
        let contentRect = NSRect(x: 0, y: 0, width: Sayless.Window.width, height: Sayless.Window.height)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Train on more data"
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
        if viewModel.screen == .reader {
            viewModel.stopReaderPreview()
        }
        onWindowWillClose?()
    }

    // MARK: - Local Event Monitor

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

    /// Exposed publicly for unit testing Return & dictation-key handling without global permissions.
    public func handleKeyCodeEvent(keyCode: UInt16, isFlagsChanged: Bool, flags: NSEvent.ModifierFlags, isKeyDown: Bool) -> Bool {
        if viewModel.screen == .reader {
            if isFlagsChanged && keyCode == viewModel.settings.key.keyCode {
                let pressed = Self.isModifierActive(viewModel.settings.key, in: flags)
                if pressed {
                    heldKeyCode = keyCode
                    viewModel.beginReadHold()
                } else if heldKeyCode == keyCode || viewModel.readerPhase == .holding {
                    heldKeyCode = nil
                    viewModel.endReadHold()
                }
                return true
            }
            if !isFlagsChanged && isKeyDown && keyCode == UInt16(Sayless.Key.returnKey) {
                if viewModel.readerPhase == .gotIt || viewModel.readerPhase == .finishedBatch {
                    viewModel.triggerPrimaryAction()
                    return true
                }
            }
            return false
        }

        // Return presses the primary button on screens 40-46 (when no modifier held)
        let activeModifiers = flags.intersection([.command, .option, .control, .shift])
        if !isFlagsChanged && isKeyDown && keyCode == UInt16(Sayless.Key.returnKey) && activeModifiers.isEmpty {
            viewModel.triggerPrimaryAction()
            return true
        }
        return false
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

    private static func isModifierActive(_ key: DictationKey, in flags: NSEvent.ModifierFlags) -> Bool {
        switch key {
        case .rightShift: return flags.contains(.shift)
        case .rightOption: return flags.contains(.option)
        case .rightCommand: return flags.contains(.command)
        }
    }
}
