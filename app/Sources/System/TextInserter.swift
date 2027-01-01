import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import State

// MARK: - Result & Bridges

public enum TextInsertResult: Equatable, Sendable {
    case accessibility
    case pasted
    case copiedSecureField
    case failedNotConfirmed
}

/// Snapshot of a single pasteboard item preserving every type and its raw bytes.
public struct PasteboardItemSnapshot: Equatable, Sendable {
    public var representations: [(type: String, data: Data)]

    public init(representations: [(type: String, data: Data)]) {
        self.representations = representations
    }

    public static func == (lhs: PasteboardItemSnapshot, rhs: PasteboardItemSnapshot) -> Bool {
        guard lhs.representations.count == rhs.representations.count else { return false }
        for (a, b) in zip(lhs.representations, rhs.representations) {
            if a.type != b.type || a.data != b.data { return false }
        }
        return true
    }
}

/// Snapshot of the entire macOS pasteboard across all items and types.
public struct PasteboardSnapshot: Equatable, Sendable {
    public var items: [PasteboardItemSnapshot]

    public init(items: [PasteboardItemSnapshot]) {
        self.items = items
    }
}

/// Snapshot of the currently focused UI element read via Accessibility.
public struct FocusedElementInfo: Equatable, Sendable {
    public var role: String
    public var subrole: String
    public var value: String?
    public var selectedRange: NSRange?

    public var isSecureField: Bool {
        subrole == "AXSecureTextField"
    }

    public init(
        role: String = "",
        subrole: String = "",
        value: String? = nil,
        selectedRange: NSRange? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.value = value
        self.selectedRange = selectedRange
    }
}

public protocol AccessibilityBridge: AnyObject {
    func focusedElementInfo() -> FocusedElementInfo?
    func setSelectedText(_ text: String) -> Bool
    func setSelectedTextRange(_ range: NSRange) -> Bool
}

public protocol PasteboardBridge: AnyObject {
    var changeCount: Int { get }
    func snapshot() -> PasteboardSnapshot
    @discardableResult
    func writeString(_ text: String) -> Int
    func restore(_ snapshot: PasteboardSnapshot)
}

public protocol KeyPosterBridge: AnyObject {
    func postPasteCommand()
}

public protocol DelayScheduler: AnyObject {
    func schedule(after seconds: TimeInterval, _ work: @escaping () -> Void)
}

// MARK: - Real macOS Implementations

public final class SystemAccessibilityBridge: AccessibilityBridge {
    public init() {}

    private func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &ref
        )
        guard status == .success, let element = ref else { return nil }
        return (element as! AXUIElement)
    }

    public func focusedElementInfo() -> FocusedElementInfo? {
        guard let element = focusedElement() else { return nil }

        var roleRef: CFTypeRef?
        let role = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success
            ? (roleRef as? String ?? "")
            : ""

        var subroleRef: CFTypeRef?
        let subrole = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success
            ? (subroleRef as? String ?? "")
            : ""

        var valueRef: CFTypeRef?
        let value = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success
            ? (valueRef as? String)
            : nil

        var rangeRef: CFTypeRef?
        var selectedRange: NSRange?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let axVal = rangeRef,
           CFGetTypeID(axVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange), cfRange.location >= 0, cfRange.length >= 0 {
                selectedRange = NSRange(location: cfRange.location, length: cfRange.length)
            }
        }

        return FocusedElementInfo(
            role: role,
            subrole: subrole,
            value: value,
            selectedRange: selectedRange
        )
    }

    public func setSelectedText(_ text: String) -> Bool {
        guard let element = focusedElement() else { return false }
        let status = AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            text as CFTypeRef
        )
        return status == .success
    }

    public func setSelectedTextRange(_ range: NSRange) -> Bool {
        guard let element = focusedElement() else { return false }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let axVal = AXValueCreate(.cfRange, &cfRange) else { return false }
        let status = AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            axVal
        )
        return status == .success
    }
}

public final class SystemPasteboardBridge: PasteboardBridge {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int {
        pasteboard.changeCount
    }

    public func snapshot() -> PasteboardSnapshot {
        let pbItems = pasteboard.pasteboardItems ?? []
        var captured: [PasteboardItemSnapshot] = []
        captured.reserveCapacity(pbItems.count)

        for item in pbItems {
            var reps: [(type: String, data: Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    reps.append((type: type.rawValue, data: data))
                }
            }
            if !reps.isEmpty {
                captured.append(PasteboardItemSnapshot(representations: reps))
            }
        }
        return PasteboardSnapshot(items: captured)
    }

    @discardableResult
    public func writeString(_ text: String) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }

    public func restore(_ snapshot: PasteboardSnapshot) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }

        var restoredItems: [NSPasteboardItem] = []
        restoredItems.reserveCapacity(snapshot.items.count)
        for itemSnap in snapshot.items {
            let pbItem = NSPasteboardItem()
            for rep in itemSnap.representations {
                pbItem.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.type))
            }
            restoredItems.append(pbItem)
        }
        pasteboard.writeObjects(restoredItems)
    }
}

public final class SystemKeyPosterBridge: KeyPosterBridge {
    public init() {}

    /// Posts Cmd+V (`keyCode: 9`, `.maskCommand`) and NEVER posts Return.
    public func postPasteCommand() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vCode = CGKeyCode(KeyCode.ansiV) // 0x09 = kVK_ANSI_V
        let down = CGEvent(keyboardEventSource: source, virtualKey: vCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vCode, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

public final class DispatchDelayScheduler: DelayScheduler {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    public func schedule(after seconds: TimeInterval, _ work: @escaping () -> Void) {
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

// MARK: - TextInserter

/// Safely inserts dictated text into the active app without ever pressing Return.
///
/// Order of operations:
/// 1. Check `AXSecureTextField` subrole -> copy-only (never pastes into password fields).
/// 2. Try Accessibility `kAXSelectedTextAttribute` on text roles, then read back `AXValue`
///    to confirm the insertion actually took effect (Electron/Chrome can return `.success`
///    while inserting nothing).
/// 3. Fall back to multi-type pasteboard snapshot -> write text -> `Cmd+V` -> restore after
///    `0.6 s` ONLY if `pasteboard.changeCount` has not changed.
public final class TextInserter {
    public static let directTextRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXSearchField",
        "AXComboBox",
    ]

    public let accessibility: AccessibilityBridge
    public let pasteboard: PasteboardBridge
    public let keyPoster: KeyPosterBridge
    public let scheduler: DelayScheduler
    public let clipboardRestoreDelay: TimeInterval

    public init(
        accessibility: AccessibilityBridge = SystemAccessibilityBridge(),
        pasteboard: PasteboardBridge = SystemPasteboardBridge(),
        keyPoster: KeyPosterBridge = SystemKeyPosterBridge(),
        scheduler: DelayScheduler = DispatchDelayScheduler(),
        clipboardRestoreDelay: TimeInterval = 0.6
    ) {
        self.accessibility = accessibility
        self.pasteboard = pasteboard
        self.keyPoster = keyPoster
        self.scheduler = scheduler
        self.clipboardRestoreDelay = clipboardRestoreDelay
    }

    /// Copies text directly to the clipboard (used by Copy button and password fields).
    public func copyToClipboard(_ text: String) {
        pasteboard.writeString(text)
    }

    /// Inserts `text` into the currently focused application. Never presses Return.
    @discardableResult
    public func insert(_ text: String) -> TextInsertResult {
        if let info = accessibility.focusedElementInfo() {
            if info.isSecureField {
                pasteboard.writeString(text)
                return .copiedSecureField
            }

            if Self.directTextRoles.contains(info.role) {
                if tryAccessibilityInsert(text, before: info) {
                    return .accessibility
                }
            }
        }

        pasteWithClipboardRestore(text)
        return .pasted
    }

    /// Returns `true` ONLY when the focused element is not a secure field and we can
    /// confirm via Accessibility that the text immediately preceding the cursor equals `oldText`.
    public func canConfirmLastInserted(oldText: String) -> Bool {
        rangeOfLastInserted(oldText: oldText) != nil
    }

    /// Replaces the previously inserted `oldText` immediately before the cursor with `newText`.
    /// Only acts if `oldText` is confirmed directly before the cursor via Accessibility.
    @discardableResult
    public func replaceLastInserted(oldText: String, newText: String) -> TextInsertResult {
        guard let info = accessibility.focusedElementInfo() else {
            return .failedNotConfirmed
        }
        if info.isSecureField {
            pasteboard.writeString(newText)
            return .copiedSecureField
        }
        guard let oldRange = rangeOfLastInserted(oldText: oldText, in: info) else {
            return .failedNotConfirmed
        }
        guard accessibility.setSelectedTextRange(oldRange) else {
            return .failedNotConfirmed
        }

        let beforeWithSelection = FocusedElementInfo(
            role: info.role,
            subrole: info.subrole,
            value: info.value,
            selectedRange: oldRange
        )

        if Self.directTextRoles.contains(info.role),
           tryAccessibilityInsert(newText, before: beforeWithSelection) {
            return .accessibility
        }

        // Selection succeeded, so Cmd+V replaces exactly `oldRange` safely.
        pasteWithClipboardRestore(newText)
        return .pasted
    }

    // MARK: - Helpers

    private func rangeOfLastInserted(oldText: String) -> NSRange? {
        guard let info = accessibility.focusedElementInfo() else { return nil }
        return rangeOfLastInserted(oldText: oldText, in: info)
    }

    private func rangeOfLastInserted(oldText: String, in info: FocusedElementInfo) -> NSRange? {
        guard !info.isSecureField, !oldText.isEmpty else { return nil }
        guard let value = info.value, let selectedRange = info.selectedRange else { return nil }

        // Only confirm when cursor is collapsed (no active text selection).
        guard selectedRange.length == 0 else { return nil }

        let nsValue = value as NSString
        let oldLength = (oldText as NSString).length
        guard selectedRange.location >= oldLength,
              selectedRange.location <= nsValue.length else {
            return nil
        }

        let candidateRange = NSRange(location: selectedRange.location - oldLength, length: oldLength)
        let candidate = nsValue.substring(with: candidateRange)
        return candidate == oldText ? candidateRange : nil
    }

    private func tryAccessibilityInsert(_ text: String, before: FocusedElementInfo) -> Bool {
        guard accessibility.setSelectedText(text) else {
            return false
        }

        // Read back the field value to verify AX actually changed the text.
        guard let after = accessibility.focusedElementInfo(),
              let afterValue = after.value else {
            return false
        }

        if let beforeValue = before.value {
            if let range = before.selectedRange {
                let nsBefore = beforeValue as NSString
                if range.location >= 0, range.location + range.length <= nsBefore.length {
                    let expected = nsBefore.replacingCharacters(in: range, with: text)
                    if afterValue == expected {
                        return true
                    }
                    // If the field normalized nothing and stayed identical when we expected a change,
                    // AX lied about succeeding.
                    if expected != beforeValue && afterValue == beforeValue {
                        return false
                    }
                }
            }
            // Fallback verification when selection range wasn't available: value must actually change
            // and contain the inserted text.
            if afterValue != beforeValue && afterValue.contains(text) {
                return true
            }
            return false
        }

        return false
    }

    private func pasteWithClipboardRestore(_ text: String) {
        let savedSnapshot = pasteboard.snapshot()
        let changeCountAfterWrite = pasteboard.writeString(text)
        keyPoster.postPasteCommand()

        scheduler.schedule(after: clipboardRestoreDelay) { [weak self] in
            guard let self else { return }
            // Only restore if the user / another app did not modify the clipboard in the meantime.
            if self.pasteboard.changeCount == changeCountAfterWrite {
                self.pasteboard.restore(savedSnapshot)
            }
        }
    }
}
