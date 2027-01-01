import AppKit
import Contract
import Foundation
@testable import HUD
import Look
import SwiftUI
import XCTest

@MainActor
final class HUDTests: XCTestCase {
    // MARK: - Snapshot States

    func testSnapshotStatesExistAndMatchExactRawValues() {
        let expected: [String] = [
            "tile-listening",
            "card-right-talking",
            "card-right-draft",
            "card-right-edit",
            "card-right-changed",
            "card-left-draft",
            "bar-draft",
            "bar-edit",
            "toast-inserted",
            "toast-cant-see-you",
        ]
        XCTAssertEqual(HUDSnapshotState.allCases.map(\.rawValue), expected)
    }

    func testSnapshotModelsHaveExpectedCopyAndModes() {
        let talking = HUDViewModel.snapshotModel(for: .cardRightTalking)
        XCTAssertEqual(talking.placement, .right)
        XCTAssertEqual(talking.mode, .talking)
        XCTAssertEqual(talking.formattedTimer, "0:04")
        XCTAssertEqual(talking.lockedSentences, ["Can we move the sync to Thursday?"])
        XCTAssertEqual(talking.liveGuess, "i want to finish")

        let changed = HUDViewModel.snapshotModel(for: .cardRightChanged)
        XCTAssertEqual(changed.mode, .draft)
        XCTAssertEqual(changed.lockedSentences, ["Can we move the sync to Friday?"])
        XCTAssertEqual(changed.changedRanges, [TextChangeRange(start: 24, end: 30)])
        XCTAssertEqual(changed.highlightOpacity, 1.0)

        let cantSee = HUDViewModel.snapshotModel(for: .toastCantSeeYou)
        XCTAssertEqual(cantSee.mode, .toast)
        XCTAssertEqual(cantSee.toastMessage, "Can’t see your face")
        XCTAssertTrue(cantSee.toastIsNeedsYou)
        XCTAssertFalse(cantSee.toastIsBad)

        let inserted = HUDViewModel.snapshotModel(for: .toastInserted)
        XCTAssertEqual(inserted.mode, .toast)
        XCTAssertEqual(inserted.toastMessage, "Inserted")
        XCTAssertFalse(inserted.toastIsNeedsYou)
        XCTAssertFalse(inserted.toastIsBad)
    }

    func testAllSnapshotViewsFitNonZeroSizes() {
        Archivo.registerIfNeeded()
        for state in HUDSnapshotState.allCases {
            let hosting = NSHostingView(rootView: HUDPreviewView(state: state))
            let size = hosting.fittingSize
            XCTAssertGreaterThan(size.width, 0, "Zero width for \(state.rawValue)")
            XCTAssertGreaterThan(size.height, 0, "Zero height for \(state.rawValue)")
        }
    }

    // MARK: - Geometry & Placement Math

    func testRightPlacementGrowsDownwardFrom88BelowMenuBar() {
        // Simulated 1440x900 display with 32pt menu bar and 60pt bottom Dock:
        // visibleFrame is x:0, y:60, w:1440, h:808 (maxY = 868)
        let visible = CGRect(x: 0, y: 60, width: 1440, height: 808)

        let tile = HUDGeometry.hudFrame(size: Sayless.Hud.tile, placement: .right, visibleFrame: visible)
        XCTAssertEqual(tile.maxX, visible.maxX - 24)
        XCTAssertEqual(tile.maxY, visible.maxY - 88)
        XCTAssertEqual(tile.width, 62)
        XCTAssertEqual(tile.height, 56)

        let card = HUDGeometry.hudFrame(size: CGSize(width: 288, height: 249), placement: .right, visibleFrame: visible)
        XCTAssertEqual(card.maxX, visible.maxX - 24)
        // Top edge stays pinned 88pt below menu bar while growing downward.
        XCTAssertEqual(card.maxY, tile.maxY)
        XCTAssertEqual(card.minY, (visible.maxY - 88) - 249)
    }

    func testLeftPlacementRespectsLeftDockAndGrowsDownward() {
        // Dock on left takes 70pt: visibleFrame starts at x=70
        let visible = CGRect(x: 70, y: 0, width: 1370, height: 868)

        let shortCard = HUDGeometry.hudFrame(size: CGSize(width: 288, height: 166), placement: .left, visibleFrame: visible)
        let tallCard = HUDGeometry.hudFrame(size: CGSize(width: 288, height: 271), placement: .left, visibleFrame: visible)

        XCTAssertEqual(shortCard.minX, 70 + 24)
        XCTAssertEqual(tallCard.minX, 70 + 24)
        XCTAssertEqual(shortCard.maxY, visible.maxY - 88)
        XCTAssertEqual(tallCard.maxY, shortCard.maxY)
        XCTAssertLessThan(tallCard.minY, shortCard.minY)
    }

    func testBottomPlacementCentersAndGrowsUpwardAboveDock() {
        // Dock on bottom takes 64pt: visibleFrame.minY = 64
        let visible = CGRect(x: 0, y: 64, width: 1280, height: 800)

        let draftBar = HUDGeometry.hudFrame(size: CGSize(width: 640, height: 143), placement: .bottom, visibleFrame: visible)
        let editBar = HUDGeometry.hudFrame(size: CGSize(width: 640, height: 155), placement: .bottom, visibleFrame: visible)

        XCTAssertEqual(draftBar.minX, 320)
        XCTAssertEqual(editBar.minX, 320)
        // Bottom edge stays pinned 48pt above visibleFrame.minY while growing upward.
        XCTAssertEqual(draftBar.minY, 64 + 48)
        XCTAssertEqual(editBar.minY, draftBar.minY)
        XCTAssertGreaterThan(editBar.maxY, draftBar.maxY)
    }

    func testWindowFrameShadowInsetCompensation() {
        let hud = CGRect(x: 968, y: 500, width: 288, height: 249)
        let insets = HUDGeometry.ShadowInsets(top: 32, leading: 48, bottom: 68, trailing: 48)
        let win = HUDGeometry.windowFrame(forHudFrame: hud, shadowInsets: insets)

        XCTAssertEqual(win.minX, 968 - 48)
        XCTAssertEqual(win.minY, 500 - 68)
        XCTAssertEqual(win.width, 288 + 96)
        XCTAssertEqual(win.height, 249 + 100)
    }

    func testToastMinWidthMatchesPrototypeFormula() {
        XCTAssertEqual(HUDGeometry.toastMinWidth(for: "Inserted"), 144)
        XCTAssertEqual(HUDGeometry.toastMinWidth(for: "Can’t see your face"), 243)
    }

    // MARK: - HUDPanel Invariants

    func testHUDPanelNonActivatingAndKeyFocusRules() {
        let panel = HUDPanel()
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertFalse(panel.canBecomeMain)

        // Default (not editing): must never become key
        XCTAssertFalse(panel.canBecomeKey)

        // Editing: allowed to become key without becoming main
        panel.allowsKeyFocus = true
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        // Back to draft: cannot become key again
        panel.allowsKeyFocus = false
        XCTAssertFalse(panel.canBecomeKey)
    }

    // MARK: - Highlight Ranges

    func testHighlightSplittingSingleSentence() {
        let vm = HUDViewModel(
            mode: .draft,
            lockedSentences: ["Can we move the sync to Friday?"],
            changedRanges: [TextChangeRange(start: 24, end: 30)],
            highlightOpacity: 1.0
        )
        let paras = vm.buildParagraphs()
        XCTAssertEqual(paras.count, 1)
        XCTAssertEqual(paras[0].runs, [
            HUDTextRun(text: "Can we move the sync to ", kind: .locked),
            HUDTextRun(text: "Friday", kind: .changed),
            HUDTextRun(text: "?", kind: .locked),
        ])
    }

    func testHighlightSplittingAcrossMultipleSentencesAndOverlaps() {
        let vm = HUDViewModel(
            mode: .draft,
            lockedSentences: ["Hello world.", "Make it Friday!"],
            // "Hello world. Make it Friday!" -> "world" is 6..<11, "Friday" is 21..<27
            changedRanges: [
                TextChangeRange(start: 6, end: 9),
                TextChangeRange(start: 8, end: 11),
                TextChangeRange(start: 21, end: 27),
            ],
            highlightOpacity: 0.8
        )
        let paras = vm.buildParagraphs()
        XCTAssertEqual(paras.count, 2)
        XCTAssertEqual(paras[0].runs, [
            HUDTextRun(text: "Hello ", kind: .locked),
            HUDTextRun(text: "world", kind: .changed),
            HUDTextRun(text: ".", kind: .locked),
        ])
        XCTAssertEqual(paras[1].runs, [
            HUDTextRun(text: "Make it ", kind: .locked),
            HUDTextRun(text: "Friday", kind: .changed),
            HUDTextRun(text: "!", kind: .locked),
        ])
    }

    func testHighlightsHiddenWhenOpacityZeroOrNotInDraftMode() {
        let vm = HUDViewModel(
            mode: .editing,
            lockedSentences: ["Can we move the sync to Friday?"],
            changedRanges: [TextChangeRange(start: 24, end: 30)],
            highlightOpacity: 1.0
        )
        let editParas = vm.buildParagraphs()
        XCTAssertEqual(editParas[0].runs, [HUDTextRun(text: "Can we move the sync to Friday?", kind: .locked)])

        vm.mode = .draft
        vm.highlightOpacity = 0.0
        let fadedParas = vm.buildParagraphs()
        XCTAssertEqual(fadedParas[0].runs, [HUDTextRun(text: "Can we move the sync to Friday?", kind: .locked)])
    }

    // MARK: - Reduce Motion, Timer, Edit Failed, Dictation Keys

    func testReduceMotionLocksTopOpacityAndDisablesResizeAnimation() {
        let vm = HUDViewModel(
            mode: .talking,
            lipOpening: 0.5,
            isSpeaking: true,
            reduceMotionOverride: false
        )
        XCTAssertEqual(vm.logoTopOpacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(vm.resizeAnimationDuration, Sayless.Time.hudResize, accuracy: 0.001)

        // Clamped below 0.36 when Reduce Motion is off
        vm.lipOpening = 0.1
        XCTAssertEqual(vm.logoTopOpacity, 0.36, accuracy: 0.001)

        // Paused between sentences drops to 0.3 when Reduce Motion is off
        vm.isSpeaking = false
        XCTAssertEqual(vm.logoTopOpacity, 0.3, accuracy: 0.001)

        // With Reduce Motion ON: top held at 1.0, resize duration 0
        vm.reduceMotionOverride = true
        XCTAssertEqual(vm.logoTopOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(vm.resizeAnimationDuration, 0, accuracy: 0.0001)
    }

    func testTimerFormattingTabularMinutesAndSeconds() {
        let vm = HUDViewModel()
        vm.elapsedSeconds = 0
        XCTAssertEqual(vm.formattedTimer, "0:00")
        vm.elapsedSeconds = 4
        XCTAssertEqual(vm.formattedTimer, "0:04")
        vm.elapsedSeconds = 65
        XCTAssertEqual(vm.formattedTimer, "1:05")
        vm.elapsedSeconds = 754
        XCTAssertEqual(vm.formattedTimer, "12:34")
    }

    func testEditFailedKeepsEditingOpenAndBumpsSelectionRevision() {
        let vm = HUDViewModel(mode: .editing, editText: "bad instruction")
        let rev0 = vm.editFailedRevision
        vm.markEditFailed()
        XCTAssertEqual(vm.mode, .editing)
        XCTAssertTrue(vm.editFailed)
        XCTAssertEqual(vm.editText, "bad instruction")
        XCTAssertEqual(vm.editFailedRevision, rev0 + 1)

        vm.markEditFailed()
        XCTAssertEqual(vm.editFailedRevision, rev0 + 2)
    }

    func testDictationKeyBadges() {
        XCTAssertEqual(DictationKey.rightShift.badgeText, "R ⇧")
        XCTAssertEqual(DictationKey.rightOption.badgeText, "R ⌥")
        XCTAssertEqual(DictationKey.rightCommand.badgeText, "R ⌘")
    }

    // MARK: - Wording Rule: Never Use Forbidden Anatomical Word

    func testHUDContainsNoForbiddenWordInSourceOrUI() throws {
        let forbidden = "m" + "outh"
        // Check all accessibility labels and toast/snapshot strings
        for state in HUDSnapshotState.allCases {
            let vm = HUDViewModel.snapshotModel(for: state)
            XCTAssertFalse(vm.logoAccessibilityLabel.localizedCaseInsensitiveContains(forbidden))
            XCTAssertFalse(vm.toastMessage.localizedCaseInsensitiveContains(forbidden))
        }

        // Also scan all Swift source files in app/Sources/HUD/
        let testFileURL = URL(fileURLWithPath: #filePath)
        let hudDir = testFileURL
            .deletingLastPathComponent() // HUDTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .appendingPathComponent("Sources/HUD")

        let files = try FileManager.default.contentsOfDirectory(at: hudDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(
                content.localizedCaseInsensitiveContains(forbidden),
                "Forbidden word found in \(file.lastPathComponent)"
            )
        }
    }
}
