import Contract
import CoreGraphics
import Foundation
import State

/// Device-dependent modifier flag masks for distinguishing right-hand keys from left-hand keys
/// (from macOS `IOKit/hidsystem/IOLLEvent.h`).
public enum RightModifierDeviceMask {
    public static let rightShift: UInt64 = 0x00000004     // NX_DEVICERSHIFTKEYMASK
    public static let rightCommand: UInt64 = 0x00000010   // NX_DEVICERCMDKEYMASK
    public static let rightOption: UInt64 = 0x00000040    // NX_DEVICERALTKEYMASK

    public static func mask(for key: DictationKey) -> UInt64 {
        switch key {
        case .rightShift: return rightShift
        case .rightOption: return rightOption
        case .rightCommand: return rightCommand
        }
    }

    /// Any device-dependent modifier bit (left or right Shift, Command, Option, Control).
    public static let anyModifierDeviceBits: UInt64 =
        0x00000001 | // NX_DEVICELCTLKEYMASK
        0x00000002 | // NX_DEVICELSHIFTKEYMASK
        0x00000004 | // NX_DEVICERSHIFTKEYMASK
        0x00000008 | // NX_DEVICELCMDKEYMASK
        0x00000010 | // NX_DEVICERCMDKEYMASK
        0x00000020 | // NX_DEVICELALTKEYMASK
        0x00000040 | // NX_DEVICERALTKEYMASK
        0x00002000   // NX_DEVICERCTLKEYMASK
}

/// Active mode of `KeyEventTap`.
public enum KeyEventTapMode: String, Equatable, Sendable {
    case stopped
    case active
    case listenOnly
}

/// Raw keyboard event kind processed by `KeyEventProcessor`.
public enum RawKeyEventKind: Equatable, Sendable {
    case flagsChanged
    case keyDown
    case keyUp
}

/// Decision returned by `KeyEventProcessor` for a single keyboard event.
public struct KeyEventDecision: Equatable, Sendable {
    public var swallow: Bool
    public var events: [DictationEvent]

    public init(swallow: Bool = false, events: [DictationEvent] = []) {
        self.swallow = swallow
        self.events = events
    }
}

/// Pure, unit-testable event processor behind `KeyEventTap`.
/// Tracks right-hand keys strictly by keyCode + device-dependent modifier mask so left-hand
/// keys never trigger, cancels holds immediately on chorded keys, and swallows both `keyDown`
/// and `keyUp` of Return/Esc while a draft is open.
public final class KeyEventProcessor {
    public var configuredKey: DictationKey
    public var canSwallow: Bool
    public var shouldSwallow: (UInt16, KeyModifiers) -> Bool

    private var isConfiguredKeyDown: Bool = false
    private var lastDeviceModifierBits: UInt64 = 0
    private var swallowedKeyCodes: Set<UInt16> = []

    public init(
        configuredKey: DictationKey = .rightShift,
        canSwallow: Bool = true,
        shouldSwallow: @escaping (UInt16, KeyModifiers) -> Bool = { _, _ in false }
    ) {
        self.configuredKey = configuredKey
        self.canSwallow = canSwallow
        self.shouldSwallow = shouldSwallow
    }

    public func reset() {
        isConfiguredKeyDown = false
        lastDeviceModifierBits = 0
        swallowedKeyCodes.removeAll()
    }

    public func process(
        kind: RawKeyEventKind,
        keyCode: UInt16,
        rawFlags: UInt64,
        modifiers: KeyModifiers
    ) -> KeyEventDecision {
        switch kind {
        case .flagsChanged:
            return handleFlagsChanged(keyCode: keyCode, rawFlags: rawFlags)
        case .keyDown:
            return handleKeyDown(keyCode: keyCode, modifiers: modifiers)
        case .keyUp:
            return handleKeyUp(keyCode: keyCode)
        }
    }

    private func handleFlagsChanged(keyCode: UInt16, rawFlags: UInt64) -> KeyEventDecision {
        let targetCode = configuredKey.keyCode
        let targetMask = RightModifierDeviceMask.mask(for: configuredKey)
        let currentDeviceBits = rawFlags & RightModifierDeviceMask.anyModifierDeviceBits
        let newlyPressedBits = currentDeviceBits & ~lastDeviceModifierBits
        lastDeviceModifierBits = currentDeviceBits

        if keyCode == targetCode {
            let isDownNow = (rawFlags & targetMask) != 0
            if isDownNow && !isConfiguredKeyDown {
                isConfiguredKeyDown = true
                return KeyEventDecision(swallow: false, events: [.modifierKeyDown(keyCode: keyCode)])
            } else if !isDownNow && isConfiguredKeyDown {
                isConfiguredKeyDown = false
                return KeyEventDecision(swallow: false, events: [.modifierKeyUp(keyCode: keyCode)])
            }
            return KeyEventDecision()
        }

        // Another modifier key changed (e.g. Left Shift, Left Command, etc.).
        // Left-hand keys NEVER trigger dictation. If our configured right-hand key is
        // already held and another modifier was pressed down, cancel immediately.
        let nonTargetNewBits = newlyPressedBits & ~targetMask
        if isConfiguredKeyDown && nonTargetNewBits != 0 {
            return KeyEventDecision(swallow: false, events: [.otherKeyDown(keyCode: keyCode)])
        }

        // Defensive check: if our target mask dropped unexpectedly during another flagsChanged,
        // emit keyUp so we never get stuck held.
        if isConfiguredKeyDown && (rawFlags & targetMask) == 0 {
            isConfiguredKeyDown = false
            return KeyEventDecision(swallow: false, events: [.modifierKeyUp(keyCode: targetCode)])
        }

        return KeyEventDecision()
    }

    private func handleKeyDown(keyCode: UInt16, modifiers: KeyModifiers) -> KeyEventDecision {
        // Swallow autorepeat keyDowns for any Return/Esc we already swallowed until keyUp arrives.
        if swallowedKeyCodes.contains(keyCode) {
            return KeyEventDecision(swallow: true, events: [])
        }

        if isConfiguredKeyDown {
            // Chorded typing (e.g. Right Shift + A for capital A): cancel hold immediately,
            // never swallow the key.
            return KeyEventDecision(swallow: false, events: [.otherKeyDown(keyCode: keyCode)])
        }

        if canSwallow && shouldSwallow(keyCode, modifiers) {
            swallowedKeyCodes.insert(keyCode)
            if keyCode == KeyCode.returnKey {
                return KeyEventDecision(swallow: true, events: [.returnPressed(modifiers: modifiers)])
            } else if keyCode == KeyCode.escape {
                return KeyEventDecision(swallow: true, events: [.escapePressed(modifiers: modifiers)])
            }
            return KeyEventDecision(swallow: true, events: [])
        }

        return KeyEventDecision()
    }

    private func handleKeyUp(keyCode: UInt16) -> KeyEventDecision {
        // Always swallow the matching keyUp for any keyDown we swallowed, even if the
        // state machine already transitioned out of `.draft` on keyDown.
        if swallowedKeyCodes.remove(keyCode) != nil {
            return KeyEventDecision(swallow: true, events: [])
        }
        return KeyEventDecision()
    }

    public static func modifiers(from flags: CGEventFlags) -> KeyModifiers {
        var result: KeyModifiers = []
        if flags.contains(.maskShift) { result.insert(.shift) }
        if flags.contains(.maskControl) { result.insert(.control) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskCommand) { result.insert(.command) }
        return result
    }
}

/// Global macOS `CGEventTap` running on a dedicated background `Thread` + `CFRunLoop`.
/// Uses `.defaultTap` when Accessibility is granted so Return and Esc can be swallowed while
/// a draft is open; falls back cleanly to `.listenOnly` when active tap creation fails.
public final class KeyEventTap {
    public typealias EventHandler = (DictationEvent) -> Void
    public typealias SwallowPredicate = (UInt16, KeyModifiers) -> Bool

    private let lock = NSLock()
    private let processor: KeyEventProcessor
    private var eventHandler: EventHandler?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var retainedContext: UnsafeMutableRawPointer?
    private var _mode: KeyEventTapMode = .stopped

    public var mode: KeyEventTapMode {
        lock.lock()
        defer { lock.unlock() }
        return _mode
    }

    public var configuredKey: DictationKey {
        get {
            lock.lock()
            defer { lock.unlock() }
            return processor.configuredKey
        }
        set {
            lock.lock()
            processor.configuredKey = newValue
            processor.reset()
            lock.unlock()
        }
    }

    public init(
        configuredKey: DictationKey = .rightShift,
        shouldSwallow: @escaping SwallowPredicate,
        onEvent: @escaping EventHandler
    ) {
        self.processor = KeyEventProcessor(
            configuredKey: configuredKey,
            canSwallow: true,
            shouldSwallow: shouldSwallow
        )
        self.eventHandler = onEvent
    }

    deinit {
        stop()
    }

    /// Starts the event tap on its own background thread. Returns the active tap mode
    /// (`.active`, `.listenOnly`, or `.stopped` if neither permission is available).
    @discardableResult
    public func start() -> KeyEventTapMode {
        lock.lock()
        if _mode != .stopped {
            let current = _mode
            lock.unlock()
            return current
        }
        lock.unlock()

        let startedSemaphore = DispatchSemaphore(value: 0)
        var resolvedMode: KeyEventTapMode = .stopped

        let worker = Thread { [weak self] in
            guard let self else {
                startedSemaphore.signal()
                return
            }
            resolvedMode = self.runTapLoop(onReady: {
                startedSemaphore.signal()
            })
        }
        worker.name = "com.sayless.key-event-tap"
        worker.qualityOfService = .userInteractive

        lock.lock()
        self.thread = worker
        lock.unlock()

        worker.start()
        startedSemaphore.wait()
        return resolvedMode
    }

    public func stop() {
        lock.lock()
        let activeRunLoop = self.runLoop
        let activeTap = self.tap
        self._mode = .stopped
        self.processor.reset()
        lock.unlock()

        if let activeTap {
            CGEvent.tapEnable(tap: activeTap, enable: false)
        }
        if let activeRunLoop {
            CFRunLoopStop(activeRunLoop)
            CFRunLoopWakeUp(activeRunLoop)
        }

        // Wait briefly for the background thread to exit cleanly.
        let deadline = Date().addingTimeInterval(0.5)
        while let t = currentThread(), t.isExecuting, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func currentThread() -> Thread? {
        lock.lock()
        defer { lock.unlock() }
        return thread
    }

    private final class TapCallbackContext {
        weak var owner: KeyEventTap?
        var tap: CFMachPort?
        init(owner: KeyEventTap) {
            self.owner = owner
        }
    }

    private func runTapLoop(onReady: () -> Void) -> KeyEventTapMode {
        let mask = CGEventMask(
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)
        )

        let context = TapCallbackContext(owner: self)
        let refcon = Unmanaged.passRetained(context).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let ctx = Unmanaged<TapCallbackContext>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = ctx.tap {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            guard let owner = ctx.owner else {
                return Unmanaged.passUnretained(event)
            }

            let swallow = owner.handleCGEvent(type: type, event: event)
            return swallow ? nil : Unmanaged.passUnretained(event)
        }

        var createdTap: CFMachPort?
        var mode: KeyEventTapMode = .stopped

        // Try active tap first so Return/Esc can be swallowed while a draft is open.
        if let activeTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) {
            createdTap = activeTap
            mode = .active
        } else if let listenTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) {
            createdTap = listenTap
            mode = .listenOnly
        }

        guard let port = createdTap else {
            Unmanaged<TapCallbackContext>.fromOpaque(refcon).release()
            lock.lock()
            self._mode = .stopped
            self.thread = nil
            lock.unlock()
            onReady()
            return .stopped
        }

        context.tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        let currentRL = CFRunLoopGetCurrent()

        lock.lock()
        self.tap = port
        self.runLoopSource = source
        self.runLoop = currentRL
        self.retainedContext = refcon
        self._mode = mode
        self.processor.canSwallow = (mode == .active)
        self.processor.reset()
        lock.unlock()

        if let source {
            CFRunLoopAddSource(currentRL, source, .commonModes)
        }
        CGEvent.tapEnable(tap: port, enable: true)
        onReady()

        CFRunLoopRun()

        // Clean teardown on the tap thread.
        CGEvent.tapEnable(tap: port, enable: false)
        if let source {
            CFRunLoopRemoveSource(currentRL, source, .commonModes)
        }
        CFMachPortInvalidate(port)

        lock.lock()
        self.tap = nil
        self.runLoopSource = nil
        self.runLoop = nil
        self.thread = nil
        self._mode = .stopped
        if let ptr = self.retainedContext {
            self.retainedContext = nil
            Unmanaged<TapCallbackContext>.fromOpaque(ptr).release()
        }
        lock.unlock()

        return mode
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Bool {
        let kind: RawKeyEventKind
        switch type {
        case .flagsChanged: kind = .flagsChanged
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        default: return false
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let rawFlags = event.flags.rawValue
        let modifiers = KeyEventProcessor.modifiers(from: event.flags)

        lock.lock()
        let decision = processor.process(
            kind: kind,
            keyCode: keyCode,
            rawFlags: rawFlags,
            modifiers: modifiers
        )
        let handler = eventHandler
        lock.unlock()

        if let handler, !decision.events.isEmpty {
            for emitted in decision.events {
                handler(emitted)
            }
        }

        return decision.swallow
    }
}
