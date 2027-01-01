import Contract
import State
import XCTest

final class StateTests: XCTestCase {
    private func makeMachine(
        clock: @escaping () -> TimeInterval = { 0 },
        key: DictationKey = .rightShift,
        afterRelease: AfterReleaseMode = .review,
        canConfirmLastInserted: @escaping (String) -> Bool = { _ in false }
    ) -> DictationStateMachine {
        DictationStateMachine(
            configuredKey: key,
            afterRelease: afterRelease,
            now: clock,
            canConfirmLastInserted: canConfirmLastInserted
        )
    }

    private func completeDictationToDraft(
        _ sm: DictationStateMachine,
        sentences: [String] = ["Can we move the sync to Thursday?"],
        startAt t0: TimeInterval = 1.0
    ) -> String {
        let downEffects = sm.handle(.modifierKeyDown(keyCode: sm.configuredKey.keyCode), at: t0)
        guard case .sendEngine(.holdStart(let holdID, _, _, _, _)) = downEffects.first(where: {
            if case .sendEngine(.holdStart) = $0 { return true }
            return false
        }) else {
            XCTFail("Expected holdStart effect")
            return ""
        }
        sm.handle(.timerFired(.holdDebounce), at: t0 + 0.17)
        sm.handle(.modifierKeyUp(keyCode: sm.configuredKey.keyCode), at: t0 + 1.0)
        sm.handle(.engineMessage(.draft(hold: holdID, sentences: sentences, ms: 120)), at: t0 + 1.1)
        return holdID
    }

    // MARK: - Row 1: Press key -> 170 ms debounce, holdStart sent immediately, HUD hidden

    func testRow1_PressKeySendsHoldStartAndSchedules170msDebounceWithoutShowingHud() {
        let sm = makeMachine()
        sm.handle(.trainingStateChanged(active: true, progress: 0.4), at: 0.0)

        let effects = sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 10.0)

        XCTAssertEqual(sm.phase, .keyDown)
        XCTAssertNotNil(sm.activeHoldID)
        XCTAssertTrue(effects.contains(.sendTrainer(.pause)))
        XCTAssertTrue(effects.contains(.sendEngine(.holdStart(hold: sm.activeHoldID!, purpose: .dictate))))
        XCTAssertTrue(effects.contains(.scheduleTimer(id: .holdDebounce, after: 0.170)))
        // Nothing visual shown yet during debounce (no reading icon, no toast).
        XCTAssertFalse(effects.contains {
            if case .showToast = $0 { return true }
            if case .updateMenuBarIcon(.reading) = $0 { return true }
            return false
        })
    }

    // MARK: - Row 2: Press another key while holding -> cancels immediately and silently

    func testRow2_ChordedKeyDuringDebounceCancelsImmediatelyAndSilently() {
        let sm = makeMachine()
        sm.handle(.trainingStateChanged(active: true, progress: 0.5), at: 0.0)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)

        // User presses 'A' (0x00) to type capital 'A' after 50 ms.
        let cancelEffects = sm.handle(.otherKeyDown(keyCode: 0x00), at: 1.05)

        XCTAssertEqual(sm.phase, .idle)
        XCTAssertNil(sm.activeHoldID)
        XCTAssertTrue(cancelEffects.contains(.cancelTimer(id: .holdDebounce)))
        XCTAssertTrue(cancelEffects.contains(.sendEngine(.holdCancel(hold: holdID))))
        XCTAssertTrue(cancelEffects.contains(.sendTrainer(.resume)))
        XCTAssertFalse(cancelEffects.contains { if case .showToast = $0 { return true }; return false })

        // Subsequent release of Right Shift is a clean no-op and does not count as a tap.
        let upEffects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 1.12)
        XCTAssertTrue(upEffects.isEmpty)
        XCTAssertEqual(sm.phase, .idle)
    }

    func testRow2_ChordedKeyWhileHoldingCancelsImmediatelyAndPreservesPriorDraft() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["First sentence."], startAt: 1.0)
        XCTAssertEqual(sm.phase, .draft)

        // Start appending, cross 170 ms into .holding, then press another key.
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 5.17)
        XCTAssertEqual(sm.phase, .holding)

        let cancelEffects = sm.handle(.otherKeyDown(keyCode: 0x00), at: 5.30)
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftSentences, ["First sentence."])
        XCTAssertTrue(cancelEffects.contains(.sendEngine(.holdCancel(hold: holdID))))
    }

    // MARK: - Row 3 & Row 4: Hold + Pause while holding + 60 second hold

    func testRow3And4_DebounceFiresEntersHoldingAnd60SecondHoldLocksMultipleSentences() {
        let sm = makeMachine()
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 0.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)

        let debounceEffects = sm.handle(.timerFired(.holdDebounce), at: 0.17)
        XCTAssertEqual(sm.phase, .holding)
        XCTAssertTrue(debounceEffects.contains(.updateMenuBarIcon(.reading(lipOpen: 1.0))))

        // Face updates modulate reading icon opacity linearly across 0.36...1.0.
        let faceEffects = sm.handle(
            .engineMessage(.face(FaceSignal(seen: true, open: 0.72, steady: true, distance: .ok, light: .ok))),
            at: 1.0
        )
        XCTAssertEqual(faceEffects, [.updateMenuBarIcon(.reading(lipOpen: 0.36 + 0.64 * 0.72))])

        // Simulate a 60-second hold locking 5 sentences along the way with live guesses.
        let lockedTexts = [
            "First sentence locked.",
            "Second sentence locked.",
            "Third sentence locked.",
            "Fourth sentence locked.",
            "Fifth sentence locked.",
        ]
        for (i, text) in lockedTexts.enumerated() {
            let t = Double(i + 1) * 10.0
            sm.handle(.engineMessage(.guess(hold: holdID, index: i, text: text.lowercased())), at: t - 2.0)
            XCTAssertEqual(sm.currentGuess, LiveGuess(index: i, text: text.lowercased()))

            sm.handle(.engineMessage(.sentence(hold: holdID, index: i, text: text)), at: t)
            XCTAssertNil(sm.currentGuess)
            XCTAssertEqual(sm.lockedSentences.count, i + 1)
            XCTAssertEqual(sm.phase, .holding)
        }

        // Release at 60 seconds -> holdEnd, enters finishing.
        let releaseEffects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 60.0)
        XCTAssertEqual(sm.phase, .finishing)
        XCTAssertTrue(releaseEffects.contains(.sendEngine(.holdEnd(hold: holdID))))

        // Engine returns full 5-sentence draft.
        let draftEffects = sm.handle(.engineMessage(.draft(hold: holdID, sentences: lockedTexts, ms: 185)), at: 60.2)
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftSentences, lockedTexts)
        XCTAssertTrue(draftEffects.contains(.saveDraft(lockedTexts.joined(separator: " "))))
    }

    // MARK: - Row 5: Let go -> finishes, shows draft ("Let me check") or inserts ("Just type it")

    func testRow5_LetGoInReviewModeShowsDraftAndResumesTrainer() {
        let sm = makeMachine(afterRelease: .review)
        sm.handle(.trainingStateChanged(active: true, progress: 0.3), at: 0.0)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        let endEffects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 2.0)

        XCTAssertEqual(sm.phase, .finishing)
        XCTAssertTrue(endEffects.contains(.sendEngine(.holdEnd(hold: holdID))))

        let draftEffects = sm.handle(
            .engineMessage(.draft(hold: holdID, sentences: ["Hello world."], ms: 110)),
            at: 2.15
        )
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftText, "Hello world.")
        XCTAssertTrue(draftEffects.contains(.sendTrainer(.resume)))
        XCTAssertTrue(draftEffects.contains(.saveDraft("Hello world.")))
        XCTAssertFalse(draftEffects.contains { if case .insertText = $0 { return true }; return false })
    }

    func testRow5_LetGoInJustTypeItModeInsertsImmediatelyAndShowsInsertedToast() {
        let sm = makeMachine(afterRelease: .insert)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 2.0)

        let draftEffects = sm.handle(
            .engineMessage(.draft(hold: holdID, sentences: ["Direct text."], ms: 90)),
            at: 2.1
        )
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertEqual(sm.lastInsertedText, "Direct text.")
        XCTAssertTrue(draftEffects.contains(.saveDraft("Direct text.")))
        XCTAssertTrue(draftEffects.contains(.insertText("Direct text.", replaceLast: false)))
        XCTAssertTrue(draftEffects.contains(.showToast(DictationToast.inserted, bad: false, needsYou: false)))
        XCTAssertTrue(draftEffects.contains(.scheduleTimer(id: .toastDismiss, after: 1.5)))
    }

    // MARK: - Row 6: Let go within 400 ms (and engine `nothing`)

    func testRow6_ReleaseBetween170msAnd400msCancelsAndShowsDidntCatchThat() {
        let sm = makeMachine()
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        XCTAssertEqual(sm.phase, .holding)

        let effects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 1.32)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(effects.contains(.sendEngine(.holdCancel(hold: holdID))))
        XCTAssertTrue(effects.contains(.showToast(DictationToast.didntCatchThat, bad: true, needsYou: false)))
        XCTAssertTrue(effects.contains(.scheduleTimer(id: .toastDismiss, after: 1.5)))
    }

    func testRow6_ReleaseBetween170msAnd400msWhileAppendingReturnsToDraft() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Keep me."], startAt: 1.0)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.0)
        sm.handle(.timerFired(.holdDebounce), at: 5.17)
        let effects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.30)

        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftSentences, ["Keep me."])
        XCTAssertFalse(effects.contains { if case .showToast = $0 { return true }; return false })
    }

    func testRow6_NothingNoFaceShowsHotPinkCantSeeYourFaceAndResumesTrainer() {
        let sm = makeMachine()
        sm.handle(.trainingStateChanged(active: true, progress: 0.2), at: 0.0)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 2.0)

        let effects = sm.handle(.engineMessage(.nothing(hold: holdID, why: .noFace)), at: 2.1)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(effects.contains(.sendTrainer(.resume)))
        XCTAssertTrue(effects.contains(.showToast(DictationToast.cantSeeYourFace, bad: true, needsYou: true)))
        XCTAssertTrue(effects.contains(.updateMenuBarIcon(.needsYou)))
    }

    func testRow6_NothingShortOrStillShowsDidntCatchThat() {
        let sm = makeMachine()
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 2.0)

        let effects = sm.handle(.engineMessage(.nothing(hold: holdID, why: .still)), at: 2.1)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(effects.contains(.showToast(DictationToast.didntCatchThat, bad: true, needsYou: false)))
    }

    // MARK: - Row 7: Hold again while a draft is open -> appends to same draft

    func testRow7_HoldAgainWhileDraftOpenAppendsSentences() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Can we move the sync to Thursday?"], startAt: 1.0)
        XCTAssertEqual(sm.phase, .draft)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.0)
        let hold2 = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.timerFired(.holdDebounce), at: 5.17)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.2)

        let effects = sm.handle(
            .engineMessage(.draft(hold: hold2, sentences: ["I want to finish the eval first."], ms: 105)),
            at: 6.3
        )
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftSentences, [
            "Can we move the sync to Thursday?",
            "I want to finish the eval first.",
        ])
        XCTAssertEqual(sm.draftText, "Can we move the sync to Thursday? I want to finish the eval first.")
        XCTAssertTrue(effects.contains(.saveDraft("Can we move the sync to Thursday? I want to finish the eval first.")))
    }

    // MARK: - Row 8: Return, draft open -> inserts text (never presses Return), toast "Inserted"

    func testRow8_ReturnWithDraftOpenInsertsAndShowsToast() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Ship it."], startAt: 1.0)

        // Modified Return must be ignored.
        XCTAssertTrue(sm.handle(.returnPressed(modifiers: .shift), at: 3.0).isEmpty)
        XCTAssertEqual(sm.phase, .draft)

        // Unmodified Return inserts text and transitions to toast -> idle.
        let effects = sm.handle(.returnPressed(modifiers: []), at: 3.1)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertEqual(sm.lastInsertedText, "Ship it.")
        XCTAssertTrue(effects.contains(.insertText("Ship it.", replaceLast: false)))
        XCTAssertTrue(effects.contains(.showToast(DictationToast.inserted, bad: false, needsYou: false)))
        XCTAssertTrue(effects.contains(.scheduleTimer(id: .toastDismiss, after: 1.5)))

        sm.handle(.timerFired(.toastDismiss), at: 4.6)
        XCTAssertEqual(sm.phase, .idle)
    }

    // MARK: - Row 9: Esc, draft open -> closes without typing (draft already saved in Drafts)

    func testRow9_EscapeWithDraftOpenClosesWithoutInserting() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Keep in drafts only."], startAt: 1.0)

        // Modified Esc ignored.
        XCTAssertTrue(sm.handle(.escapePressed(modifiers: .command), at: 3.0).isEmpty)
        XCTAssertEqual(sm.phase, .draft)

        let effects = sm.handle(.escapePressed(modifiers: []), at: 3.1)
        XCTAssertEqual(sm.phase, .idle)
        XCTAssertTrue(sm.draftSentences.isEmpty)
        XCTAssertFalse(effects.contains { if case .insertText = $0 { return true }; return false })
        XCTAssertFalse(effects.contains { if case .showToast = $0 { return true }; return false })
    }

    // MARK: - Row 10: Double-tap with draft open -> opens edit field

    func testRow10_DoubleTapWithDraftOpenOpensEditing() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Can we move the sync to Thursday?"], startAt: 1.0)

        // First tap: 60 ms (< 170 ms)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.00)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.06)
        XCTAssertEqual(sm.phase, .draft)

        // Second tap: 60 ms, released 200 ms after first release (<= 420 ms)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.20)
        let effects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.26)

        XCTAssertEqual(sm.phase, .editing)
        XCTAssertFalse(sm.replacingLast)
        XCTAssertTrue(effects.contains(.focusEditField))
    }

    func testRow10_TwoTapsOutside420msWindowDoNotOpenEditing() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Draft text."], startAt: 1.0)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.00)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.05)

        // Second tap releases 500 ms after first release (> 420 ms)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.50)
        let effects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.55)

        XCTAssertEqual(sm.phase, .draft)
        XCTAssertFalse(effects.contains(.focusEditField))
    }

    // MARK: - Row 11: Single tap -> nothing shown

    func testRow11_SingleTapDoesNothing() {
        let sm = makeMachine()
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.00)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        let effects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 1.08)

        XCTAssertEqual(sm.phase, .idle)
        XCTAssertTrue(effects.contains(.cancelTimer(id: .holdDebounce)))
        XCTAssertTrue(effects.contains(.sendEngine(.holdCancel(hold: holdID))))
        XCTAssertFalse(effects.contains { if case .showToast = $0 { return true }; return false })
    }

    // MARK: - Row 12: Double-tap with no draft -> confirmed replaces last, unconfirmed shows toast

    func testRow12_DoubleTapWithNoDraftWhenUnconfirmedShowsNothingToEditYet() {
        let sm = makeMachine(canConfirmLastInserted: { _ in false })

        // Even if we previously inserted something, if cursor text can't be confirmed -> toast.
        _ = completeDictationToDraft(sm, sentences: ["Old text."], startAt: 1.0)
        sm.handle(.returnPressed(modifiers: []), at: 3.0)
        sm.handle(.timerFired(.toastDismiss), at: 4.5)
        XCTAssertEqual(sm.phase, .idle)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 6.00)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.05)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 6.18)
        let effects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.23)

        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(effects.contains(.showToast(DictationToast.nothingToEditYet, bad: true, needsYou: false)))
    }

    func testRow12_DoubleTapWithNoDraftWhenConfirmedEditsAndUpdatesLastInserted() {
        var confirmedText: String?
        let sm = makeMachine(canConfirmLastInserted: { text in
            confirmedText = text
            return true
        })

        _ = completeDictationToDraft(sm, sentences: ["Can we move the sync to Thursday?"], startAt: 1.0)
        sm.handle(.returnPressed(modifiers: []), at: 3.0)
        sm.handle(.timerFired(.toastDismiss), at: 4.5)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 6.00)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.05)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 6.18)
        let openEffects = sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.23)

        XCTAssertEqual(confirmedText, "Can we move the sync to Thursday?")
        XCTAssertEqual(sm.phase, .editing)
        XCTAssertTrue(sm.replacingLast)
        XCTAssertTrue(openEffects.contains(.focusEditField))

        // Submit edit instruction, receive edited result, press Return -> Updated!
        let submitEffects = sm.handle(.editSubmitted(instruction: "make it Friday"), at: 7.0)
        let draftID = try! XCTUnwrap(sm.draftID)
        XCTAssertTrue(submitEffects.contains(.sendEngine(.edit(
            draft: draftID,
            text: "Can we move the sync to Thursday?",
            instruction: "make it Friday"
        ))))

        let editedEffects = sm.handle(
            .engineMessage(.edited(
                draft: draftID,
                text: "Can we move the sync to Friday?",
                changed: [TextChangeRange(start: 24, end: 30)]
            )),
            at: 7.4
        )
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftText, "Can we move the sync to Friday?")
        XCTAssertEqual(sm.changeHighlightRanges, [TextChangeRange(start: 24, end: 30)])
        XCTAssertTrue(editedEffects.contains(.blurEditField))
        XCTAssertTrue(editedEffects.contains(.scheduleTimer(id: .highlightDismiss, after: 2.6)))

        let insertEffects = sm.handle(.returnPressed(modifiers: []), at: 8.0)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(insertEffects.contains(.insertText("Can we move the sync to Friday?", replaceLast: true)))
        XCTAssertTrue(insertEffects.contains(.showToast(DictationToast.updated, bad: false, needsYou: false)))
    }

    // MARK: - Row 13 & Row 14: Edit field Return (apply / empty / failed / local) & Esc

    func testRow13_EditSubmitEmptyReturnsToDraftWithoutChanging() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Original text."], startAt: 1.0)
        sm.handle(.editClicked, at: 3.0)
        XCTAssertEqual(sm.phase, .editing)

        let effects = sm.handle(.editSubmitted(instruction: "   \n "), at: 3.5)
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftText, "Original text.")
        XCTAssertTrue(effects.contains(.blurEditField))
        XCTAssertFalse(effects.contains { if case .sendEngine(.edit) = $0 { return true }; return false })
    }

    func testRow13_EditFailedKeepsEditingOpenAndSelectsEditText() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Original text."], startAt: 1.0)
        sm.handle(.editClicked, at: 3.0)
        let draftID = try! XCTUnwrap(sm.draftID)

        sm.handle(.editSubmitted(instruction: "do something impossible"), at: 3.5)
        let failEffects = sm.handle(.engineMessage(.editFailed(draft: draftID, why: "could_not_apply")), at: 4.0)

        XCTAssertEqual(sm.phase, .editing)
        XCTAssertFalse(sm.editPending)
        XCTAssertEqual(failEffects, [.selectEditText])
    }

    func testRow13_LocalEditorModeEmitsRequestLocalEditAndAppliesResult() {
        let sm = makeMachine()
        sm.useLocalEditor = true
        _ = completeDictationToDraft(sm, sentences: ["See you Monday."], startAt: 1.0)
        sm.handle(.editClicked, at: 3.0)
        let draftID = try! XCTUnwrap(sm.draftID)

        let effects = sm.handle(.editSubmitted(instruction: "make it Friday"), at: 3.5)
        XCTAssertEqual(effects, [.requestLocalEdit(draftID: draftID, text: "See you Monday.", instruction: "make it Friday")])

        let applied = sm.handle(
            .localEditSucceeded(draftID: draftID, text: "See you Friday.", changed: [TextChangeRange(start: 8, end: 14)]),
            at: 3.9
        )
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftText, "See you Friday.")
        XCTAssertTrue(applied.contains(.scheduleTimer(id: .highlightDismiss, after: 2.6)))

        sm.handle(.timerFired(.highlightDismiss), at: 6.5)
        XCTAssertTrue(sm.changeHighlightRanges.isEmpty)
    }

    func testRow14_EscapeInEditFieldReturnsToDraftOrIdleIfReplacingLast() {
        // Case A: normal draft edit -> Esc returns to .draft
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Keep unchanged."], startAt: 1.0)
        sm.handle(.editClicked, at: 3.0)
        XCTAssertEqual(sm.phase, .editing)

        // Pressing Right Shift while typing in edit field (e.g. capital letters) is ignored!
        XCTAssertTrue(sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 3.2).isEmpty)
        XCTAssertEqual(sm.phase, .editing)

        let escEffects = sm.handle(.escapePressed(modifiers: []), at: 3.5)
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftText, "Keep unchanged.")
        XCTAssertTrue(escEffects.contains(.blurEditField))

        // Case B: replacingLast edit -> Esc returns to .idle
        sm.canConfirmLastInserted = { _ in true }
        sm.handle(.returnPressed(modifiers: []), at: 4.0)
        sm.handle(.timerFired(.toastDismiss), at: 5.5)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 6.0)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.05)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 6.15)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 6.20)
        XCTAssertEqual(sm.phase, .editing)
        XCTAssertTrue(sm.replacingLast)

        let cancelEffects = sm.handle(.editCancelled, at: 6.5)
        XCTAssertEqual(sm.phase, .idle)
        XCTAssertFalse(sm.replacingLast)
        XCTAssertTrue(cancelEffects.contains(.blurEditField))
    }

    // MARK: - Row 15: Copy icon -> copies and closes immediately (fixes bug #2)

    func testRow15_CopyIconCopiesAndClosesToToastThenIdleNeverStuck() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Copy this text."], startAt: 1.0)

        let effects = sm.handle(.copyClicked, at: 3.0)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(sm.draftSentences.isEmpty)
        XCTAssertTrue(effects.contains(.copyText("Copy this text.")))
        XCTAssertTrue(effects.contains(.showToast(DictationToast.copied, bad: false, needsYou: false)))
        XCTAssertTrue(effects.contains(.scheduleTimer(id: .toastDismiss, after: 1.5)))

        sm.handle(.timerFired(.toastDismiss), at: 4.5)
        XCTAssertEqual(sm.phase, .idle)
    }

    // MARK: - Stress Test: Copy, Esc, Insert, Hold 20x in a row

    func testCopyEscInsertHoldTwentyTimesInARow() {
        let sm = makeMachine()
        var t: TimeInterval = 1.0

        for i in 0..<20 {
            // 1. Hold -> Draft -> Copy -> Toast dismiss -> Idle
            _ = completeDictationToDraft(sm, sentences: ["Copy cycle \(i)."], startAt: t)
            XCTAssertEqual(sm.phase, .draft)
            let copyEff = sm.handle(.copyClicked, at: t + 1.5)
            XCTAssertTrue(copyEff.contains(.copyText("Copy cycle \(i).")))
            XCTAssertEqual(sm.phase, .toast)
            if i % 2 == 0 {
                // Half the time let toast dismiss naturally; half the time hold immediately during toast!
                sm.handle(.timerFired(.toastDismiss), at: t + 3.0)
                XCTAssertEqual(sm.phase, .idle)
            }
            t += 4.0

            // 2. Hold -> Draft -> Esc -> Idle
            _ = completeDictationToDraft(sm, sentences: ["Esc cycle \(i)."], startAt: t)
            XCTAssertEqual(sm.phase, .draft)
            sm.handle(.escapePressed(modifiers: []), at: t + 1.5)
            XCTAssertEqual(sm.phase, .idle)
            t += 3.0

            // 3. Hold -> Draft -> Insert -> Toast -> Idle
            _ = completeDictationToDraft(sm, sentences: ["Insert cycle \(i)."], startAt: t)
            XCTAssertEqual(sm.phase, .draft)
            let insEff = sm.handle(.returnPressed(modifiers: []), at: t + 1.5)
            XCTAssertTrue(insEff.contains(.insertText("Insert cycle \(i).", replaceLast: false)))
            XCTAssertEqual(sm.phase, .toast)
            sm.handle(.timerFired(.toastDismiss), at: t + 3.0)
            XCTAssertEqual(sm.phase, .idle)
            t += 4.0
        }
    }

    // MARK: - Left-Hand Modifiers Ignored & Alternate Right-Hand Keys

    func testLeftHandModifierKeysNeverTrigger() {
        let sm = makeMachine(key: .rightShift)
        let leftKeys: [UInt16] = [
            KeyCode.leftShift,
            KeyCode.leftOption,
            KeyCode.leftCommand,
            KeyCode.leftControl,
            KeyCode.rightOption,
            KeyCode.rightCommand,
        ]
        for code in leftKeys {
            XCTAssertTrue(sm.handle(.modifierKeyDown(keyCode: code), at: 1.0).isEmpty)
            XCTAssertEqual(sm.phase, .idle)
            XCTAssertTrue(sm.handle(.modifierKeyUp(keyCode: code), at: 2.0).isEmpty)
            XCTAssertEqual(sm.phase, .idle)
        }
    }

    func testAlternateRightOptionAndRightCommandKeysWork() {
        for key in [DictationKey.rightOption, DictationKey.rightCommand] {
            let sm = makeMachine(key: key)
            let effects = sm.handle(.modifierKeyDown(keyCode: key.keyCode), at: 1.0)
            XCTAssertEqual(sm.phase, .keyDown)
            XCTAssertTrue(effects.contains { if case .sendEngine(.holdStart) = $0 { return true }; return false })
            // Right shift should not trigger when another key is configured.
            let sm2 = makeMachine(key: key)
            XCTAssertTrue(sm2.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0).isEmpty)
        }
    }

    // MARK: - Engine Crash Preserves Open Draft

    func testEngineCrashDuringDraftKeepsDraftIntactAndTriggersRestart() {
        let sm = makeMachine()
        _ = completeDictationToDraft(sm, sentences: ["Do not lose this draft."], startAt: 1.0)
        XCTAssertEqual(sm.phase, .draft)

        let crashEffects = sm.handle(.engineExited(exitCode: 137), at: 5.0)
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertEqual(sm.draftText, "Do not lose this draft.")
        XCTAssertFalse(sm.engineReady)
        XCTAssertTrue(crashEffects.contains(.restartEngine))
        XCTAssertTrue(crashEffects.contains(.updateMenuBarIcon(.loading)))

        // User can still insert the preserved draft even before the engine finishes restarting!
        let insertEffects = sm.handle(.returnPressed(modifiers: []), at: 5.5)
        XCTAssertTrue(insertEffects.contains(.insertText("Do not lose this draft.", replaceLast: false)))
    }

    // MARK: - Camera Off / Permission Off Toast

    func testHoldingKeyWhileCameraPermissionOffShowsHotPinkCameraIsOffToast() {
        let sm = makeMachine()
        let permEffects = sm.handle(.cameraPermissionChanged(granted: false), at: 0.0)
        XCTAssertEqual(permEffects, [.updateMenuBarIcon(.needsYou)])

        // Pressing key enters debounce without sending holdStart to engine.
        let downEffects = sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        XCTAssertEqual(sm.phase, .keyDown)
        XCTAssertFalse(downEffects.contains { if case .sendEngine(.holdStart) = $0 { return true }; return false })

        // Typing a capital letter while camera is off still cancels silently (no toast!).
        let chordEffects = sm.handle(.otherKeyDown(keyCode: 0x00), at: 1.05)
        XCTAssertEqual(sm.phase, .idle)
        XCTAssertFalse(chordEffects.contains { if case .showToast = $0 { return true }; return false })

        // Holding past 170 ms shows "Camera is off" with hot pink logo (needsYou: true).
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 2.0)
        let toastEffects = sm.handle(.timerFired(.holdDebounce), at: 2.17)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(toastEffects.contains(.showToast(DictationToast.cameraIsOff, bad: true, needsYou: true)))
        XCTAssertTrue(toastEffects.contains(.updateMenuBarIcon(.needsYou)))
    }

    func testHoldingKeyWhileCameraStateOffShowsHotPinkCameraIsOffToast() {
        let sm = makeMachine()
        sm.handle(.engineMessage(.camera(state: .off, devices: nil)), at: 0.0)

        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        let effects = sm.handle(.timerFired(.holdDebounce), at: 1.17)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertTrue(effects.contains(.showToast(DictationToast.cameraIsOff, bad: true, needsYou: true)))
    }

    // MARK: - shouldSwallowKey Strict Matrix

    func testShouldSwallowKeyOnlyForUnmodifiedReturnOrEscapeInDraftPhase() {
        let sm = makeMachine()

        // idle
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))

        // keyDown
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        XCTAssertEqual(sm.phase, .keyDown)
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))

        // holding
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        XCTAssertEqual(sm.phase, .holding)
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))

        // finishing
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 2.0)
        XCTAssertEqual(sm.phase, .finishing)
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))

        // draft -> TRUE only for unmodified Return or Esc!
        sm.handle(.engineMessage(.draft(hold: holdID, sentences: ["Test."], ms: 80)), at: 2.1)
        XCTAssertEqual(sm.phase, .draft)
        XCTAssertTrue(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertTrue(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: 0x00, modifiers: [])) // 'A'
        for mod in [KeyModifiers.shift, .control, .option, .command] {
            XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: mod))
            XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: mod))
        }

        // editing -> FALSE (edit text field handles Return/Esc directly)
        sm.handle(.editClicked, at: 3.0)
        XCTAssertEqual(sm.phase, .editing)
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))

        // toast -> FALSE
        sm.handle(.copyClicked, at: 3.5)
        XCTAssertEqual(sm.phase, .toast)
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.returnKey, modifiers: []))
        XCTAssertFalse(sm.shouldSwallowKey(keyCode: KeyCode.escape, modifiers: []))
    }

    func testDoubleTapReplaceLastPreservesPreviousInsertedTextForInserter() {
        let sm = makeMachine(canConfirmLastInserted: { $0 == "Move to Thursday." })
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 1.0)
        sm.handle(.timerFired(.holdDebounce), at: 1.17)
        let holdID = try! XCTUnwrap(sm.activeHoldID)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 2.0)
        sm.handle(.engineMessage(.draft(hold: holdID, sentences: ["Move to Thursday."], ms: 80)), at: 2.1)
        sm.handle(.returnPressed(modifiers: []), at: 3.0)
        XCTAssertEqual(sm.lastInsertedText, "Move to Thursday.")

        // Dismiss toast, then double-tap Right Shift to edit last inserted text
        sm.handle(.timerFired(.toastDismiss), at: 4.6)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.0)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.05)
        sm.handle(.modifierKeyDown(keyCode: KeyCode.rightShift), at: 5.20)
        sm.handle(.modifierKeyUp(keyCode: KeyCode.rightShift), at: 5.25)
        XCTAssertEqual(sm.phase, .editing)

        let submitEffects = sm.handle(.editSubmitted(instruction: "make it Friday"), at: 6.0)
        guard case .sendEngine(.edit(let draftID, _, _)) = submitEffects.first else {
            XCTFail("Expected .edit engine message")
            return
        }
        let editedEffects = sm.handle(
            .engineMessage(.edited(draft: draftID, text: "Move to Friday.", changed: [TextChangeRange(start: 8, end: 14)])),
            at: 6.1
        )
        XCTAssertTrue(editedEffects.contains(.saveDraft("Move to Friday.")))
        XCTAssertTrue(sm.lastSaveReplacesLatest)

        let insertEffects = sm.handle(.returnPressed(modifiers: []), at: 7.0)
        XCTAssertTrue(insertEffects.contains(.insertText("Move to Friday.", replaceLast: true)))
        XCTAssertEqual(sm.previousInsertedText, "Move to Thursday.")
        XCTAssertEqual(sm.lastInsertedText, "Move to Friday.")
    }
}
