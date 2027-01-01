import Contract
import Foundation

/// Top-level dictation lifecycle phase. Pure Swift (no AppKit/SwiftUI).
public enum DictationPhase: String, Equatable, Sendable {
    case idle
    case keyDown
    case holding
    case finishing
    case draft
    case editing
    case toast
}

/// Exact timing constants from `design/tokens.json` (in seconds).
public struct DictationTiming: Equatable, Sendable {
    public var holdBeforeHudShows: TimeInterval
    public var tooShortToRead: TimeInterval
    public var doubleTapWindow: TimeInterval
    public var toastDuration: TimeInterval
    public var changeHighlightDuration: TimeInterval

    public static let `default` = DictationTiming(
        holdBeforeHudShows: 0.170,
        tooShortToRead: 0.400,
        doubleTapWindow: 0.420,
        toastDuration: 1.500,
        changeHighlightDuration: 2.600
    )

    public init(
        holdBeforeHudShows: TimeInterval = 0.170,
        tooShortToRead: TimeInterval = 0.400,
        doubleTapWindow: TimeInterval = 0.420,
        toastDuration: TimeInterval = 1.500,
        changeHighlightDuration: TimeInterval = 2.600
    ) {
        self.holdBeforeHudShows = holdBeforeHudShows
        self.tooShortToRead = tooShortToRead
        self.doubleTapWindow = doubleTapWindow
        self.toastDuration = toastDuration
        self.changeHighlightDuration = changeHighlightDuration
    }
}

/// Exact user-facing toast strings from `design/SPEC.md` and `design/measurements/`.
public enum DictationToast {
    public static let inserted = "Inserted"
    public static let updated = "Updated"
    public static let copied = "Copied"
    public static let didntCatchThat = "Didn’t catch that"
    public static let nothingToEditYet = "Nothing to edit yet"
    public static let cantSeeYourFace = "Can’t see your face"
    public static let cameraIsOff = "Camera is off"
}

/// macOS virtual key codes used by the state machine and key tap (pure Swift, no CoreGraphics).
public enum KeyCode {
    public static let ansiV: UInt16 = 0x09
    public static let returnKey: UInt16 = 0x24
    public static let escape: UInt16 = 0x35
    public static let rightCommand: UInt16 = 0x36
    public static let leftCommand: UInt16 = 0x37
    public static let leftShift: UInt16 = 0x38
    public static let leftOption: UInt16 = 0x3A
    public static let leftControl: UInt16 = 0x3B
    public static let rightShift: UInt16 = 0x3C
    public static let rightOption: UInt16 = 0x3D
    public static let rightControl: UInt16 = 0x3E
}

/// Modifier flags checked when deciding whether Return/Esc should be swallowed.
public struct KeyModifiers: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
}

/// Menu bar icon state driven by dictation, camera, engine, and training status.
public enum MenuBarIconState: Equatable, Sendable {
    case loading
    case ready
    case reading(lipOpen: Double)
    case writing(progress: Double)
    case needsYou
}

/// Logical timers requested by `DictationStateMachine` via effects.
public enum DictationTimerID: String, Equatable, Hashable, Sendable {
    case holdDebounce
    case toastDismiss
    case highlightDismiss
}

/// Live unconfirmed guess currently being read by the engine.
public struct LiveGuess: Equatable, Sendable {
    public var index: Int
    public var text: String

    public init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

/// Side effects emitted by `DictationStateMachine` for the host app to execute.
public enum DictationEffect: Equatable, Sendable {
    case sendEngine(AppToEngine)
    case sendTrainer(AppToTrainer)
    case insertText(String, replaceLast: Bool)
    case copyText(String)
    case saveDraft(String)
    case showToast(String, bad: Bool, needsYou: Bool)
    case focusEditField
    case blurEditField
    case selectEditText
    case scheduleTimer(id: DictationTimerID, after: TimeInterval)
    case cancelTimer(id: DictationTimerID)
    case updateMenuBarIcon(MenuBarIconState)
    case restartEngine
    case requestLocalEdit(draftID: String, text: String, instruction: String)
}

/// All inputs accepted by `DictationStateMachine`.
public enum DictationEvent: Equatable, Sendable {
    case modifierKeyDown(keyCode: UInt16)
    case modifierKeyUp(keyCode: UInt16)
    case otherKeyDown(keyCode: UInt16)
    case returnPressed(modifiers: KeyModifiers)
    case escapePressed(modifiers: KeyModifiers)
    case insertClicked
    case editClicked
    case copyClicked
    case editSubmitted(instruction: String)
    case editCancelled
    case localEditSucceeded(draftID: String, text: String, changed: [TextChangeRange])
    case localEditFailed(draftID: String, why: String?)
    case timerFired(DictationTimerID)
    case engineMessage(EngineToApp)
    case engineExited(exitCode: Int32)
    case cameraPermissionChanged(granted: Bool)
    case trainingStateChanged(active: Bool, progress: Double)
}
