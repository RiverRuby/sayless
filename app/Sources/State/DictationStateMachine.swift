import Contract
import Foundation

/// Deterministic, clock-injectable dictation state machine with zero UI dependencies.
/// Implements every row of the Keys table and "Not designed yet" rules in `design/SPEC.md`.
public final class DictationStateMachine {
    // MARK: - Configuration

    public let timing: DictationTiming
    public var configuredKey: DictationKey
    public var afterRelease: AfterReleaseMode
    public var useLocalEditor: Bool

    /// Clock used when callers omit `at:` in `handle(_:at:)`.
    public var now: () -> TimeInterval

    /// Callback used on double-tap with no draft open to verify whether the text
    /// immediately before the cursor in the active app still matches `lastInsertedText`.
    public var canConfirmLastInserted: (String) -> Bool

    // MARK: - Observable State

    public private(set) var phase: DictationPhase = .idle
    public private(set) var cameraState: CameraState = .on
    public private(set) var cameraPermissionGranted: Bool = true
    public private(set) var engineReady: Bool = true
    public private(set) var isTraining: Bool = false
    public private(set) var trainingProgress: Double = 0.0

    public private(set) var activeHoldID: String?
    public private(set) var holdStartedAt: TimeInterval?
    public private(set) var priorDraftSentences: [String] = []
    public private(set) var lockedSentences: [String] = []
    public private(set) var currentGuess: LiveGuess?

    public private(set) var draftID: String?
    public private(set) var draftSentences: [String] = []
    public private(set) var changeHighlightRanges: [TextChangeRange] = []
    public private(set) var replacingLast: Bool = false
    public private(set) var editPending: Bool = false

    public private(set) var lastInsertedText: String?
    public private(set) var previousInsertedText: String?
    public private(set) var lastSaveReplacesLatest: Bool = false
    public private(set) var lastInsertedSentences: [String] = []

    public private(set) var toastMessage: String?
    public private(set) var toastBad: Bool = false
    public private(set) var toastNeedsYou: Bool = false

    public private(set) var lastLipOpen: Double = 1.0
    public private(set) var trainerPausedForHold: Bool = false

    // MARK: - Private Bookkeeping

    private var phaseBeforeKeyDown: DictationPhase = .idle
    private var lastTapReleaseAt: TimeInterval?
    private var holdCounter: Int = 0
    private var draftCounter: Int = 0
    private var cameraOffHoldActive: Bool = false

    // MARK: - Init

    public init(
        timing: DictationTiming = .default,
        configuredKey: DictationKey = .rightShift,
        afterRelease: AfterReleaseMode = .review,
        useLocalEditor: Bool = false,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSinceReferenceDate },
        canConfirmLastInserted: @escaping (String) -> Bool = { _ in false }
    ) {
        self.timing = timing
        self.configuredKey = configuredKey
        self.afterRelease = afterRelease
        self.useLocalEditor = useLocalEditor
        self.now = now
        self.canConfirmLastInserted = canConfirmLastInserted
    }

    // MARK: - Computed Helpers

    public var draftText: String {
        draftSentences.joined(separator: " ")
    }

    /// All confirmed sentences visible during the current hold or draft (prior + locked during hold).
    public var visibleConfirmedSentences: [String] {
        switch phase {
        case .holding, .finishing:
            return priorDraftSentences + lockedSentences
        case .draft, .editing:
            return draftSentences
        case .idle, .keyDown, .toast:
            return priorDraftSentences
        }
    }

    public var isCameraAvailable: Bool {
        cameraPermissionGranted && cameraState == .on
    }

    public func elapsedHoldDuration(at timestamp: TimeInterval? = nil) -> TimeInterval {
        guard let start = holdStartedAt else { return 0 }
        return max(0, (timestamp ?? now()) - start)
    }

    /// Returns `true` ONLY for Return (`0x24`) or Esc (`0x35`) while a draft is open
    /// and no modifier (`Shift`, `Control`, `Option`, `Command`) is held.
    public func shouldSwallowKey(keyCode: UInt16, modifiers: KeyModifiers) -> Bool {
        guard phase == .draft else { return false }
        guard modifiers.isEmpty else { return false }
        return keyCode == KeyCode.returnKey || keyCode == KeyCode.escape
    }

    public var currentMenuBarIcon: MenuBarIconState {
        if !isCameraAvailable {
            return .needsYou
        }
        if phase == .toast && toastNeedsYou {
            return .needsYou
        }
        if phase == .holding {
            return .reading(lipOpen: lastLipOpen)
        }
        if phase == .finishing {
            return .writing(progress: 0.5)
        }
        if !engineReady {
            return .loading
        }
        if isTraining {
            return .writing(progress: trainingProgress)
        }
        return .ready
    }

    // MARK: - Event Handling

    @discardableResult
    public func handle(_ event: DictationEvent, at timestamp: TimeInterval? = nil) -> [DictationEffect] {
        let at = timestamp ?? now()

        switch event {
        case .modifierKeyDown(let keyCode):
            return handleModifierKeyDown(keyCode: keyCode, at: at)

        case .modifierKeyUp(let keyCode):
            return handleModifierKeyUp(keyCode: keyCode, at: at)

        case .otherKeyDown:
            return handleOtherKeyDown()

        case .returnPressed(let modifiers):
            guard modifiers.isEmpty else { return [] }
            if phase == .draft {
                return insertCurrentDraft()
            }
            return []

        case .escapePressed(let modifiers):
            guard modifiers.isEmpty else { return [] }
            if phase == .draft {
                return closeCurrentDraft()
            } else if phase == .editing {
                return cancelEditing()
            }
            return []

        case .insertClicked:
            guard phase == .draft else { return [] }
            return insertCurrentDraft()

        case .editClicked:
            guard phase == .draft else { return [] }
            return openEditingOnCurrentDraft()

        case .copyClicked:
            guard phase == .draft || phase == .editing else { return [] }
            return copyCurrentDraft()

        case .editSubmitted(let instruction):
            guard phase == .editing else { return [] }
            return submitEdit(instruction: instruction)

        case .editCancelled:
            guard phase == .editing else { return [] }
            return cancelEditing()

        case .localEditSucceeded(let draft, let text, let changed):
            return handleEditedResult(draft: draft, text: text, changed: changed)

        case .localEditFailed(let draft, _):
            return handleEditFailed(draft: draft)

        case .timerFired(let timerID):
            return handleTimerFired(timerID)

        case .engineMessage(let message):
            return handleEngineMessage(message)

        case .engineExited:
            return handleEngineExited()

        case .cameraPermissionChanged(let granted):
            cameraPermissionGranted = granted
            return iconEffectIfNotActivelyDictating()

        case .trainingStateChanged(let active, let progress):
            isTraining = active
            trainingProgress = max(0, min(1, progress))
            return iconEffectIfNotActivelyDictating()
        }
    }

    // MARK: - Private Transition Handlers

    private func handleModifierKeyDown(keyCode: UInt16, at: TimeInterval) -> [DictationEffect] {
        // Left-hand or other modifier keys NEVER trigger dictation.
        // If already holding/keyDown and another modifier is pressed, treat as chord cancel.
        if keyCode != configuredKey.keyCode {
            if phase == .keyDown || phase == .holding {
                return cancelActiveHoldSilently()
            }
            return []
        }

        // Ignore key presses while typing in the edit field, already holding, or finishing.
        if phase == .editing || phase == .keyDown || phase == .holding || phase == .finishing {
            return []
        }

        var effects: [DictationEffect] = []

        if phase == .toast {
            effects.append(.cancelTimer(id: .toastDismiss))
            clearToastState()
            phaseBeforeKeyDown = .idle
        } else if phase == .draft {
            effects.append(.cancelTimer(id: .highlightDismiss))
            changeHighlightRanges = []
            priorDraftSentences = draftSentences
            phaseBeforeKeyDown = .draft
        } else {
            priorDraftSentences = []
            replacingLast = false
            phaseBeforeKeyDown = .idle
        }

        holdStartedAt = at
        lockedSentences = []
        currentGuess = nil
        phase = .keyDown

        // If camera or camera permission is off, still wait the 170 ms debounce so typing
        // capital letters never flashes a toast, and do not start an engine hold.
        if !isCameraAvailable {
            cameraOffHoldActive = true
            activeHoldID = nil
            effects.append(.scheduleTimer(id: .holdDebounce, after: timing.holdBeforeHudShows))
            return effects
        }

        cameraOffHoldActive = false
        let holdID = nextHoldID()
        activeHoldID = holdID

        if isTraining && !trainerPausedForHold {
            trainerPausedForHold = true
            effects.append(.sendTrainer(.pause))
        }

        effects.append(.sendEngine(.holdStart(hold: holdID, purpose: .dictate)))
        effects.append(.scheduleTimer(id: .holdDebounce, after: timing.holdBeforeHudShows))
        return effects
    }

    private func handleOtherKeyDown() -> [DictationEffect] {
        guard phase == .keyDown || phase == .holding else { return [] }
        return cancelActiveHoldSilently()
    }

    private func cancelActiveHoldSilently() -> [DictationEffect] {
        var effects: [DictationEffect] = []
        if phase == .keyDown {
            effects.append(.cancelTimer(id: .holdDebounce))
        }
        if let holdID = activeHoldID {
            effects.append(.sendEngine(.holdCancel(hold: holdID)))
        }
        if trainerPausedForHold {
            trainerPausedForHold = false
            effects.append(.sendTrainer(.resume))
        }

        let restoreDraft = (phaseBeforeKeyDown == .draft)
        activeHoldID = nil
        holdStartedAt = nil
        cameraOffHoldActive = false
        lockedSentences = []
        currentGuess = nil
        // A chorded press (e.g. Right Shift + A) is never part of a double-tap.
        lastTapReleaseAt = nil

        if restoreDraft {
            draftSentences = priorDraftSentences
            priorDraftSentences = []
            phase = .draft
        } else {
            priorDraftSentences = []
            phase = .idle
        }

        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
        return effects
    }

    private func handleModifierKeyUp(keyCode: UInt16, at: TimeInterval) -> [DictationEffect] {
        guard keyCode == configuredKey.keyCode else { return [] }
        guard phase == .keyDown || phase == .holding else { return [] }

        let elapsed = at - (holdStartedAt ?? at)
        let wasKeyDown = (phase == .keyDown)

        // Subcase 1: Released within debounce (< 170 ms) while HUD has not shown.
        if wasKeyDown && elapsed < timing.holdBeforeHudShows {
            var effects: [DictationEffect] = [.cancelTimer(id: .holdDebounce)]

            if let holdID = activeHoldID {
                effects.append(.sendEngine(.holdCancel(hold: holdID)))
            }
            if trainerPausedForHold {
                trainerPausedForHold = false
                effects.append(.sendTrainer(.resume))
            }

            let restoreDraft = (phaseBeforeKeyDown == .draft)
            activeHoldID = nil
            holdStartedAt = nil
            cameraOffHoldActive = false
            lockedSentences = []
            currentGuess = nil

            let isDoubleTap: Bool
            if let prev = lastTapReleaseAt, (at - prev) >= 0, (at - prev) <= timing.doubleTapWindow {
                isDoubleTap = true
            } else {
                isDoubleTap = false
            }

            if isDoubleTap {
                lastTapReleaseAt = nil
                if restoreDraft {
                    draftSentences = priorDraftSentences
                    priorDraftSentences = []
                    phase = .editing
                    editPending = false
                    changeHighlightRanges = []
                    effects.append(.focusEditField)
                    effects.append(.updateMenuBarIcon(currentMenuBarIcon))
                    return effects
                } else {
                    priorDraftSentences = []
                    if let lastText = lastInsertedText, !lastText.isEmpty, canConfirmLastInserted(lastText) {
                        replacingLast = true
                        draftID = nextDraftID()
                        draftSentences = lastInsertedSentences.isEmpty ? [lastText] : lastInsertedSentences
                        changeHighlightRanges = []
                        editPending = false
                        phase = .editing
                        effects.append(.focusEditField)
                        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
                        return effects
                    } else {
                        effects.append(contentsOf: enterToast(DictationToast.nothingToEditYet, bad: true, needsYou: false))
                        return effects
                    }
                }
            } else {
                // Single tap: show nothing, silently return to prior phase.
                lastTapReleaseAt = at
                if restoreDraft {
                    draftSentences = priorDraftSentences
                    priorDraftSentences = []
                    phase = .draft
                } else {
                    priorDraftSentences = []
                    phase = .idle
                }
                return effects
            }
        }

        // If camera was off and we reached >= 170 ms before timer fired, show "Camera is off".
        if cameraOffHoldActive {
            var effects: [DictationEffect] = []
            if wasKeyDown {
                effects.append(.cancelTimer(id: .holdDebounce))
            }
            activeHoldID = nil
            holdStartedAt = nil
            cameraOffHoldActive = false
            priorDraftSentences = []
            lastTapReleaseAt = nil
            effects.append(contentsOf: enterToast(DictationToast.cameraIsOff, bad: true, needsYou: true))
            return effects
        }

        // Subcase 2: Held between 170 ms and 400 ms (too short to read).
        if elapsed < timing.tooShortToRead {
            var effects: [DictationEffect] = []
            if wasKeyDown {
                effects.append(.cancelTimer(id: .holdDebounce))
            }
            if let holdID = activeHoldID {
                effects.append(.sendEngine(.holdCancel(hold: holdID)))
            }
            if trainerPausedForHold {
                trainerPausedForHold = false
                effects.append(.sendTrainer(.resume))
            }

            let restoreDraft = (phaseBeforeKeyDown == .draft)
            activeHoldID = nil
            holdStartedAt = nil
            lockedSentences = []
            currentGuess = nil
            lastTapReleaseAt = nil

            if restoreDraft {
                draftSentences = priorDraftSentences
                priorDraftSentences = []
                phase = .draft
                effects.append(.updateMenuBarIcon(currentMenuBarIcon))
                return effects
            } else {
                priorDraftSentences = []
                effects.append(contentsOf: enterToast(DictationToast.didntCatchThat, bad: true, needsYou: false))
                return effects
            }
        }

        // Subcase 3: Held >= 400 ms -> end hold and wait for engine draft.
        var effects: [DictationEffect] = []
        if wasKeyDown {
            effects.append(.cancelTimer(id: .holdDebounce))
        }
        guard let holdID = activeHoldID else {
            phase = .idle
            return effects
        }
        holdStartedAt = nil
        lastTapReleaseAt = nil
        phase = .finishing
        effects.append(.sendEngine(.holdEnd(hold: holdID)))
        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
        return effects
    }

    private func handleTimerFired(_ timerID: DictationTimerID) -> [DictationEffect] {
        switch timerID {
        case .holdDebounce:
            guard phase == .keyDown else { return [] }
            if cameraOffHoldActive || !isCameraAvailable {
                var effects: [DictationEffect] = []
                if let holdID = activeHoldID {
                    effects.append(.sendEngine(.holdCancel(hold: holdID)))
                }
                if trainerPausedForHold {
                    trainerPausedForHold = false
                    effects.append(.sendTrainer(.resume))
                }
                activeHoldID = nil
                holdStartedAt = nil
                cameraOffHoldActive = false
                priorDraftSentences = []
                lastTapReleaseAt = nil
                effects.append(contentsOf: enterToast(DictationToast.cameraIsOff, bad: true, needsYou: true))
                return effects
            }
            phase = .holding
            lastTapReleaseAt = nil
            return [.updateMenuBarIcon(currentMenuBarIcon)]

        case .toastDismiss:
            guard phase == .toast else { return [] }
            clearToastState()
            phase = .idle
            return [.updateMenuBarIcon(currentMenuBarIcon)]

        case .highlightDismiss:
            changeHighlightRanges = []
            return []
        }
    }

    private func handleEngineMessage(_ message: EngineToApp) -> [DictationEffect] {
        switch message {
        case .loading:
            engineReady = false
            return iconEffectIfNotActivelyDictating()

        case .ready:
            engineReady = true
            return iconEffectIfNotActivelyDictating()

        case .camera(let state, _):
            cameraState = state
            return iconEffectIfNotActivelyDictating()

        case .face(let signal):
            // Dim (0.20) while camera sensor is waking or face not yet seen; bright (0.36...1.0) once live.
            let clamped = signal.seen ? (0.36 + 0.64 * max(0.0, min(1.0, signal.open))) : 0.20
            lastLipOpen = clamped
            if phase == .holding {
                return [.updateMenuBarIcon(currentMenuBarIcon)]
            }
            return []

        case .guess(let hold, let index, let text):
            guard hold == activeHoldID, phase == .keyDown || phase == .holding else { return [] }
            currentGuess = LiveGuess(index: index, text: text)
            return []

        case .sentence(let hold, let index, let text):
            guard hold == activeHoldID, phase == .keyDown || phase == .holding else { return [] }
            if index >= 0 && index < lockedSentences.count {
                lockedSentences[index] = text
            } else {
                lockedSentences.append(text)
            }
            if currentGuess?.index == index {
                currentGuess = nil
            }
            return []

        case .draft(let hold, let sentences, _):
            guard hold == activeHoldID, phase == .finishing else { return [] }
            var effects: [DictationEffect] = []

            if trainerPausedForHold {
                trainerPausedForHold = false
                effects.append(.sendTrainer(.resume))
            }

            let cleanedNew = sentences
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let combined = priorDraftSentences + cleanedNew

            activeHoldID = nil
            priorDraftSentences = []
            lockedSentences = []
            currentGuess = nil

            if combined.isEmpty {
                effects.append(contentsOf: enterToast(DictationToast.didntCatchThat, bad: true, needsYou: false))
                return effects
            }

            let combinedText = combined.joined(separator: " ")
            lastSaveReplacesLatest = replacingLast
            effects.append(.saveDraft(combinedText))

            if afterRelease == .insert {
                let replace = replacingLast
                previousInsertedText = replace ? lastInsertedText : nil
                replacingLast = false
                lastInsertedText = combinedText
                lastInsertedSentences = combined
                draftID = nil
                draftSentences = []
                changeHighlightRanges = []
                let toast = replace ? DictationToast.updated : DictationToast.inserted
                effects.append(.insertText(combinedText, replaceLast: replace))
                effects.append(contentsOf: enterToast(toast, bad: false, needsYou: false))
                return effects
            } else {
                draftID = nextDraftID()
                draftSentences = combined
                changeHighlightRanges = []
                phase = .draft
                effects.append(.updateMenuBarIcon(currentMenuBarIcon))
                return effects
            }

        case .nothing(let hold, let why):
            guard hold == activeHoldID, phase == .finishing || phase == .holding else { return [] }
            var effects: [DictationEffect] = []

            if trainerPausedForHold {
                trainerPausedForHold = false
                effects.append(.sendTrainer(.resume))
            }

            let prior = priorDraftSentences
            activeHoldID = nil
            holdStartedAt = nil
            priorDraftSentences = []
            lockedSentences = []
            currentGuess = nil

            if why == .noFace {
                effects.append(contentsOf: enterToast(DictationToast.cantSeeYourFace, bad: true, needsYou: true))
                return effects
            }

            if !prior.isEmpty {
                draftSentences = prior
                phase = .draft
                effects.append(.updateMenuBarIcon(currentMenuBarIcon))
                return effects
            }

            effects.append(contentsOf: enterToast(DictationToast.didntCatchThat, bad: true, needsYou: false))
            return effects

        case .edited(let draft, let text, let changed):
            return handleEditedResult(draft: draft, text: text, changed: changed)

        case .editFailed(let draft, _):
            return handleEditFailed(draft: draft)

        case .picture, .take, .sentences, .trainingStatus, .inUse, .error:
            return []
        }
    }

    private func handleEngineExited() -> [DictationEffect] {
        engineReady = false
        var effects: [DictationEffect] = []

        if trainerPausedForHold {
            trainerPausedForHold = false
            effects.append(.sendTrainer(.resume))
        }

        switch phase {
        case .draft:
            // Preserve the open draft intact while restarting the engine.
            break

        case .editing:
            // Preserve the edit session; if waiting on engine edit, let user retry.
            if editPending && !useLocalEditor {
                editPending = false
                effects.append(.selectEditText)
            }

        case .keyDown, .holding, .finishing:
            if phase == .keyDown {
                effects.append(.cancelTimer(id: .holdDebounce))
            }
            activeHoldID = nil
            holdStartedAt = nil
            cameraOffHoldActive = false
            lockedSentences = []
            currentGuess = nil
            if !priorDraftSentences.isEmpty {
                draftSentences = priorDraftSentences
                priorDraftSentences = []
                phase = .draft
            } else {
                phase = .idle
            }

        case .idle, .toast:
            break
        }

        effects.append(.restartEngine)
        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
        return effects
    }

    private func insertCurrentDraft() -> [DictationEffect] {
        var effects: [DictationEffect] = []
        if !changeHighlightRanges.isEmpty {
            effects.append(.cancelTimer(id: .highlightDismiss))
        }
        let text = draftText
        let sentences = draftSentences
        let replace = replacingLast

        previousInsertedText = replace ? lastInsertedText : nil
        replacingLast = false
        lastInsertedText = text
        lastInsertedSentences = sentences
        draftID = nil
        draftSentences = []
        changeHighlightRanges = []

        let toast = replace ? DictationToast.updated : DictationToast.inserted
        effects.append(.insertText(text, replaceLast: replace))
        effects.append(contentsOf: enterToast(toast, bad: false, needsYou: false))
        return effects
    }

    private func closeCurrentDraft() -> [DictationEffect] {
        var effects: [DictationEffect] = []
        if !changeHighlightRanges.isEmpty {
            effects.append(.cancelTimer(id: .highlightDismiss))
        }
        replacingLast = false
        draftID = nil
        draftSentences = []
        changeHighlightRanges = []
        phase = .idle
        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
        return effects
    }

    private func openEditingOnCurrentDraft() -> [DictationEffect] {
        var effects: [DictationEffect] = []
        if !changeHighlightRanges.isEmpty {
            effects.append(.cancelTimer(id: .highlightDismiss))
        }
        changeHighlightRanges = []
        editPending = false
        phase = .editing
        effects.append(.focusEditField)
        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
        return effects
    }

    private func copyCurrentDraft() -> [DictationEffect] {
        let wasEditing = (phase == .editing)
        var effects: [DictationEffect] = []
        if !changeHighlightRanges.isEmpty {
            effects.append(.cancelTimer(id: .highlightDismiss))
        }
        let text = draftText
        replacingLast = false
        draftID = nil
        draftSentences = []
        changeHighlightRanges = []
        editPending = false

        if wasEditing {
            effects.append(.blurEditField)
        }
        effects.append(.copyText(text))
        effects.append(contentsOf: enterToast(DictationToast.copied, bad: false, needsYou: false))
        return effects
    }

    private func submitEdit(instruction: String) -> [DictationEffect] {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return cancelEditing()
        }
        let id = draftID ?? nextDraftID()
        draftID = id
        editPending = true
        let text = draftText
        if useLocalEditor {
            return [.requestLocalEdit(draftID: id, text: text, instruction: trimmed)]
        } else {
            return [.sendEngine(.edit(draft: id, text: text, instruction: trimmed))]
        }
    }

    private func cancelEditing() -> [DictationEffect] {
        editPending = false
        if replacingLast {
            replacingLast = false
            draftID = nil
            draftSentences = []
            changeHighlightRanges = []
            phase = .idle
        } else {
            phase = .draft
        }
        return [
            .blurEditField,
            .updateMenuBarIcon(currentMenuBarIcon),
        ]
    }

    private func handleEditedResult(draft: String, text: String, changed: [TextChangeRange]) -> [DictationEffect] {
        guard phase == .editing else { return [] }
        if let currentID = draftID, draft != currentID {
            return []
        }
        editPending = false
        draftSentences = [text]
        changeHighlightRanges = changed
        phase = .draft

        lastSaveReplacesLatest = true
        var effects: [DictationEffect] = [.blurEditField, .saveDraft(text)]
        if !changed.isEmpty {
            effects.append(.scheduleTimer(id: .highlightDismiss, after: timing.changeHighlightDuration))
        }
        effects.append(.updateMenuBarIcon(currentMenuBarIcon))
        return effects
    }

    private func handleEditFailed(draft: String) -> [DictationEffect] {
        guard phase == .editing else { return [] }
        if let currentID = draftID, draft != currentID {
            return []
        }
        editPending = false
        // Keep editing open with text selected per SPEC "Not designed yet".
        return [.selectEditText]
    }

    private func enterToast(_ message: String, bad: Bool, needsYou: Bool) -> [DictationEffect] {
        phase = .toast
        toastMessage = message
        toastBad = bad
        toastNeedsYou = needsYou
        return [
            .showToast(message, bad: bad, needsYou: needsYou),
            .scheduleTimer(id: .toastDismiss, after: timing.toastDuration),
            .updateMenuBarIcon(currentMenuBarIcon),
        ]
    }

    private func clearToastState() {
        toastMessage = nil
        toastBad = false
        toastNeedsYou = false
    }

    private func iconEffectIfNotActivelyDictating() -> [DictationEffect] {
        if phase == .holding || phase == .finishing {
            return []
        }
        return [.updateMenuBarIcon(currentMenuBarIcon)]
    }

    private func nextHoldID() -> String {
        holdCounter += 1
        return "h\(holdCounter)"
    }

    private func nextDraftID() -> String {
        draftCounter += 1
        return "d\(draftCounter)"
    }
}
