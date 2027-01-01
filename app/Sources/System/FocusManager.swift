import AppKit
import ApplicationServices
import Foundation

/// Snapshot of the frontmost external application and focused Accessibility element.
public struct CapturedFocus {
    public let pid: pid_t
    public let bundleIdentifier: String?
    public let application: NSRunningApplication
    public let focusedElement: AXUIElement?

    public init(
        pid: pid_t,
        bundleIdentifier: String?,
        application: NSRunningApplication,
        focusedElement: AXUIElement?
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.application = application
        self.focusedElement = focusedElement
    }
}

/// Captures the active app and focused field before the non-activating edit panel becomes key,
/// and restores focus cleanly before inserting dictated or edited text.
public final class FocusManager {
    private let lock = NSLock()
    private var _captured: CapturedFocus?

    public var capturedFocus: CapturedFocus? {
        lock.lock()
        defer { lock.unlock() }
        return _captured
    }

    public init() {}

    /// Captures the currently frontmost external app (never sayless itself) and its focused AX element.
    @discardableResult
    public func captureCurrentFocus() -> CapturedFocus? {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.processIdentifier != myPID else {
            return capturedFocus
        }

        let sysElement = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let focusedElement: AXUIElement?
        if AXUIElementCopyAttributeValue(sysElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            focusedElement = (ref as! AXUIElement)
        } else {
            focusedElement = nil
        }

        let snapshot = CapturedFocus(
            pid: frontApp.processIdentifier,
            bundleIdentifier: frontApp.bundleIdentifier,
            application: frontApp,
            focusedElement: focusedElement
        )

        lock.lock()
        _captured = snapshot
        lock.unlock()
        return snapshot
    }

    /// Clears the stored focus target.
    public func clear() {
        lock.lock()
        _captured = nil
        lock.unlock()
    }

    /// Restores focus to the previously captured external application and focused AX element.
    /// Returns `true` if a target app was present and activation was requested.
    @discardableResult
    public func restoreFocus() -> Bool {
        guard let target = capturedFocus else { return false }
        guard !target.application.isTerminated else {
            clear()
            return false
        }

        let activated = target.application.activate(options: [])
        if let element = target.focusedElement {
            _ = AXUIElementSetAttributeValue(
                element,
                kAXFocusedAttribute as CFString,
                kCFBooleanTrue
            )
        }
        return activated
    }
}
