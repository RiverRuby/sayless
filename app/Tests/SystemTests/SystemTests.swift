import Contract
import Darwin
import Foundation
import SaylessSystem
import State
import XCTest

// MARK: - Test Doubles for TextInserter

private final class MockAccessibilityBridge: AccessibilityBridge {
    var element: FocusedElementInfo?
    var setSelectedTextShouldReturn: Bool = true
    var mutateValueOnSetSelectedText: Bool = true
    var setSelectedRangeShouldReturn: Bool = true
    var setSelectedTextCalls: [String] = []
    var setSelectedRangeCalls: [NSRange] = []

    func focusedElementInfo() -> FocusedElementInfo? {
        element
    }

    func setSelectedText(_ text: String) -> Bool {
        setSelectedTextCalls.append(text)
        guard setSelectedTextShouldReturn else { return false }
        if mutateValueOnSetSelectedText, var el = element, let val = el.value {
            let nsVal = val as NSString
            let range = el.selectedRange ?? NSRange(location: nsVal.length, length: 0)
            let updated = nsVal.replacingCharacters(in: range, with: text)
            let newCaret = range.location + (text as NSString).length
            el.value = updated
            el.selectedRange = NSRange(location: newCaret, length: 0)
            element = el
        }
        return true
    }

    func setSelectedTextRange(_ range: NSRange) -> Bool {
        setSelectedRangeCalls.append(range)
        guard setSelectedRangeShouldReturn, var el = element else { return false }
        el.selectedRange = range
        element = el
        return true
    }
}

private final class MockPasteboardBridge: PasteboardBridge {
    private(set) var changeCount: Int = 1
    var currentSnapshot: PasteboardSnapshot
    var writtenStrings: [String] = []
    var restoreCallCount: Int = 0

    init(initialItems: [PasteboardItemSnapshot] = []) {
        self.currentSnapshot = PasteboardSnapshot(items: initialItems)
    }

    func snapshot() -> PasteboardSnapshot {
        currentSnapshot
    }

    @discardableResult
    func writeString(_ text: String) -> Int {
        changeCount += 1
        writtenStrings.append(text)
        currentSnapshot = PasteboardSnapshot(items: [
            PasteboardItemSnapshot(representations: [
                ("public.utf8-plain-text", Data(text.utf8))
            ])
        ])
        return changeCount
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        changeCount += 1
        restoreCallCount += 1
        currentSnapshot = snapshot
    }

    /// Simulates the user copying something else while the restore delay is pending.
    func simulateExternalUserCopy(_ text: String) {
        _ = writeString(text)
    }
}

private final class MockKeyPosterBridge: KeyPosterBridge {
    struct PostedKey: Equatable {
        let keyCode: UInt16
        let modifiers: KeyModifiers
    }

    private(set) var postedKeys: [PostedKey] = []

    func postPasteCommand() {
        postedKeys.append(PostedKey(keyCode: KeyCode.ansiV, modifiers: [.command]))
    }
}

private final class ManualDelayScheduler: DelayScheduler {
    var scheduled: [(after: TimeInterval, work: () -> Void)] = []

    func schedule(after seconds: TimeInterval, _ work: @escaping () -> Void) {
        scheduled.append((after: seconds, work: work))
    }

    func fireAll() {
        let pending = scheduled
        scheduled.removeAll()
        for item in pending {
            item.work()
        }
    }
}

// MARK: - SystemTests

final class SystemTests: XCTestCase {
    private func fakeHelperURL() throws -> URL {
        // Locate `scripts/fake_helper.py` relative to this test file's path inside `app/Tests/SystemTests/`.
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // SystemTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repo root
        let script = repoRoot.appendingPathComponent("scripts/fake_helper.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw XCTSkip("fake_helper.py not found at \(script.path)")
        }
        return script
    }

    // MARK: - KeyEventProcessor Tests (No Live System Event Tap!)

    func testKeyEventProcessorRightHandKeysOnlyAndLeftHandIgnored() {
        for (key, mask) in [
            (DictationKey.rightShift, RightModifierDeviceMask.rightShift),
            (DictationKey.rightOption, RightModifierDeviceMask.rightOption),
            (DictationKey.rightCommand, RightModifierDeviceMask.rightCommand),
        ] {
            let proc = KeyEventProcessor(configuredKey: key, canSwallow: true)

            // Left-hand keys NEVER trigger.
            let leftDown = proc.process(kind: .flagsChanged, keyCode: KeyCode.leftShift, rawFlags: 0x00000002, modifiers: .shift)
            XCTAssertFalse(leftDown.swallow)
            XCTAssertTrue(leftDown.events.isEmpty)

            let leftOptDown = proc.process(kind: .flagsChanged, keyCode: KeyCode.leftOption, rawFlags: 0x00000020, modifiers: .option)
            XCTAssertTrue(leftOptDown.events.isEmpty)

            let leftCmdDown = proc.process(kind: .flagsChanged, keyCode: KeyCode.leftCommand, rawFlags: 0x00000008, modifiers: .command)
            XCTAssertTrue(leftCmdDown.events.isEmpty)

            // Configured right-hand key triggers press & release cleanly.
            let rightDown = proc.process(kind: .flagsChanged, keyCode: key.keyCode, rawFlags: mask, modifiers: [])
            XCTAssertFalse(rightDown.swallow)
            XCTAssertEqual(rightDown.events, [.modifierKeyDown(keyCode: key.keyCode)])

            let rightUp = proc.process(kind: .flagsChanged, keyCode: key.keyCode, rawFlags: 0, modifiers: [])
            XCTAssertFalse(rightUp.swallow)
            XCTAssertEqual(rightUp.events, [.modifierKeyUp(keyCode: key.keyCode)])
        }
    }

    func testKeyEventProcessorChordedKeyCancelsHoldImmediatelyWithoutSwallowing() {
        let proc = KeyEventProcessor(configuredKey: .rightShift, canSwallow: true)

        _ = proc.process(
            kind: .flagsChanged,
            keyCode: KeyCode.rightShift,
            rawFlags: RightModifierDeviceMask.rightShift,
            modifiers: .shift
        )

        let chord = proc.process(kind: .keyDown, keyCode: 0x00, rawFlags: RightModifierDeviceMask.rightShift, modifiers: .shift)
        XCTAssertFalse(chord.swallow)
        XCTAssertEqual(chord.events, [.otherKeyDown(keyCode: 0x00)])
    }

    func testKeyEventProcessorSwallowsReturnAndEscapeDownAndUpEvenAfterDraftCloses() {
        var draftOpen = true
        let proc = KeyEventProcessor(
            configuredKey: .rightShift,
            canSwallow: true,
            shouldSwallow: { code, mods in
                draftOpen && mods.isEmpty && (code == KeyCode.returnKey || code == KeyCode.escape)
            }
        )

        // Modified Return is NOT swallowed.
        let shiftReturn = proc.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: .shift)
        XCTAssertFalse(shiftReturn.swallow)
        XCTAssertTrue(shiftReturn.events.isEmpty)

        // Unmodified Return keyDown IS swallowed, emits .returnPressed.
        let retDown = proc.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertTrue(retDown.swallow)
        XCTAssertEqual(retDown.events, [.returnPressed(modifiers: [])])

        // Draft closes immediately on keyDown before keyUp arrives -> keyUp MUST STILL be swallowed!
        draftOpen = false
        let retUp = proc.process(kind: .keyUp, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertTrue(retUp.swallow)
        XCTAssertTrue(retUp.events.isEmpty)

        // Next Return with draft closed passes through untouched.
        let normalRet = proc.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertFalse(normalRet.swallow)
        XCTAssertTrue(normalRet.events.isEmpty)

        // Same for Escape.
        draftOpen = true
        let escDown = proc.process(kind: .keyDown, keyCode: KeyCode.escape, rawFlags: 0, modifiers: [])
        XCTAssertTrue(escDown.swallow)
        XCTAssertEqual(escDown.events, [.escapePressed(modifiers: [])])
        draftOpen = false
        let escUp = proc.process(kind: .keyUp, keyCode: KeyCode.escape, rawFlags: 0, modifiers: [])
        XCTAssertTrue(escUp.swallow)
    }

    func testKeyEventProcessorListenOnlyFallbackNeverSwallowsOrTriggersReturn() {
        let proc = KeyEventProcessor(
            configuredKey: .rightShift,
            canSwallow: false,
            shouldSwallow: { code, mods in mods.isEmpty && code == KeyCode.returnKey }
        )
        let ret = proc.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertFalse(ret.swallow)
        XCTAssertTrue(ret.events.isEmpty)
    }

    // MARK: - TextInserter Tests

    func testTextInserterUsesAccessibilityWhenReadBackConfirms() {
        let ax = MockAccessibilityBridge()
        ax.element = FocusedElementInfo(
            role: "AXTextArea",
            subrole: "",
            value: "Notes: ",
            selectedRange: NSRange(location: 7, length: 0)
        )
        let pb = MockPasteboardBridge(initialItems: [
            PasteboardItemSnapshot(representations: [("public.utf8-plain-text", Data("keep".utf8))])
        ])
        let poster = MockKeyPosterBridge()
        let scheduler = ManualDelayScheduler()

        let inserter = TextInserter(accessibility: ax, pasteboard: pb, keyPoster: poster, scheduler: scheduler)
        let result = inserter.insert("Hello from sayless.")

        XCTAssertEqual(result, .accessibility)
        XCTAssertEqual(ax.element?.value, "Notes: Hello from sayless.")
        XCTAssertTrue(poster.postedKeys.isEmpty)
        XCTAssertTrue(pb.writtenStrings.isEmpty)
    }

    func testTextInserterFallsBackToPasteWhenAccessibilityLiesOnReadBack() {
        let ax = MockAccessibilityBridge()
        ax.element = FocusedElementInfo(
            role: "AXTextArea",
            subrole: "",
            value: "Electron buffer",
            selectedRange: NSRange(location: 15, length: 0)
        )
        ax.setSelectedTextShouldReturn = true
        ax.mutateValueOnSetSelectedText = false // Simulate Electron returning .success while inserting nothing!

        let originalSnapshot = PasteboardSnapshot(items: [
            PasteboardItemSnapshot(representations: [
                ("public.utf8-plain-text", Data("Original clipboard".utf8)),
                ("public.rtf", Data("{\\rtf1 Original}".utf8)),
                ("com.custom.binary", Data([0xDE, 0xAD, 0xBE, 0xEF])),
            ])
        ])
        let pb = MockPasteboardBridge(initialItems: originalSnapshot.items)
        let poster = MockKeyPosterBridge()
        let scheduler = ManualDelayScheduler()

        let inserter = TextInserter(accessibility: ax, pasteboard: pb, keyPoster: poster, scheduler: scheduler)
        let result = inserter.insert("Hello Electron.")

        XCTAssertEqual(result, .pasted)
        XCTAssertEqual(ax.setSelectedTextCalls, ["Hello Electron."])
        XCTAssertEqual(pb.writtenStrings, ["Hello Electron."])
        // Only Cmd+V posted, NEVER Return!
        XCTAssertEqual(poster.postedKeys, [.init(keyCode: KeyCode.ansiV, modifiers: [.command])])
        XCTAssertFalse(poster.postedKeys.contains { $0.keyCode == KeyCode.returnKey })

        // Clipboard restore scheduled for 0.6 s.
        XCTAssertEqual(scheduler.scheduled.count, 1)
        XCTAssertEqual(scheduler.scheduled[0].after, 0.6, accuracy: 0.001)

        scheduler.fireAll()
        XCTAssertEqual(pb.restoreCallCount, 1)
        XCTAssertEqual(pb.currentSnapshot, originalSnapshot)
    }

    func testTextInserterSkipsClipboardRestoreIfUserCopiedMidPaste() {
        let ax = MockAccessibilityBridge()
        ax.element = nil // Non-AX app -> immediate paste fallback
        let pb = MockPasteboardBridge(initialItems: [
            PasteboardItemSnapshot(representations: [("public.utf8-plain-text", Data("Old".utf8))])
        ])
        let poster = MockKeyPosterBridge()
        let scheduler = ManualDelayScheduler()

        let inserter = TextInserter(accessibility: ax, pasteboard: pb, keyPoster: poster, scheduler: scheduler)
        let result = inserter.insert("Dictated text.")
        XCTAssertEqual(result, .pasted)

        // User copies something else before the 0.6 s restore fires.
        pb.simulateExternalUserCopy("User new copy")
        let snapshotAfterUserCopy = pb.currentSnapshot

        scheduler.fireAll()
        XCTAssertEqual(pb.restoreCallCount, 0)
        XCTAssertEqual(pb.currentSnapshot, snapshotAfterUserCopy)
    }

    func testTextInserterSecureFieldCopiesOnlyAndNeverPastesOrWritesAX() {
        let ax = MockAccessibilityBridge()
        ax.element = FocusedElementInfo(
            role: "AXTextField",
            subrole: "AXSecureTextField",
            value: "",
            selectedRange: NSRange(location: 0, length: 0)
        )
        let pb = MockPasteboardBridge()
        let poster = MockKeyPosterBridge()
        let scheduler = ManualDelayScheduler()

        let inserter = TextInserter(accessibility: ax, pasteboard: pb, keyPoster: poster, scheduler: scheduler)
        let result = inserter.insert("Not typed into password")

        XCTAssertEqual(result, .copiedSecureField)
        XCTAssertTrue(ax.setSelectedTextCalls.isEmpty)
        XCTAssertTrue(poster.postedKeys.isEmpty)
        XCTAssertEqual(pb.writtenStrings, ["Not typed into password"])
        XCTAssertTrue(scheduler.scheduled.isEmpty)
    }

    func testTextInserterConfirmAndReplaceLastInserted() {
        let ax = MockAccessibilityBridge()
        let initial = "Earlier line.\nCan we move the sync to Thursday?"
        ax.element = FocusedElementInfo(
            role: "AXTextArea",
            subrole: "",
            value: initial,
            selectedRange: NSRange(location: (initial as NSString).length, length: 0)
        )
        let pb = MockPasteboardBridge()
        let poster = MockKeyPosterBridge()
        let scheduler = ManualDelayScheduler()
        let inserter = TextInserter(accessibility: ax, pasteboard: pb, keyPoster: poster, scheduler: scheduler)

        XCTAssertTrue(inserter.canConfirmLastInserted(oldText: "Can we move the sync to Thursday?"))
        XCTAssertFalse(inserter.canConfirmLastInserted(oldText: "Different text"))

        let result = inserter.replaceLastInserted(
            oldText: "Can we move the sync to Thursday?",
            newText: "Can we move the sync to Friday?"
        )
        XCTAssertEqual(result, .accessibility)
        XCTAssertEqual(ax.element?.value, "Earlier line.\nCan we move the sync to Friday?")
        XCTAssertTrue(poster.postedKeys.isEmpty)

        // If user moved cursor away, confirmation must return false and replace must refuse.
        ax.element?.selectedRange = NSRange(location: 5, length: 0)
        XCTAssertFalse(inserter.canConfirmLastInserted(oldText: "Can we move the sync to Friday?"))
        let refused = inserter.replaceLastInserted(
            oldText: "Can we move the sync to Friday?",
            newText: "Should not overwrite"
        )
        XCTAssertEqual(refused, .failedNotConfirmed)
        XCTAssertEqual(ax.element?.value, "Earlier line.\nCan we move the sync to Friday?")
    }

    func testTextInserterReplaceLastFallsBackToPasteWhenAXLiesAfterSelectingRange() {
        let ax = MockAccessibilityBridge()
        let initial = "Prefix: Old phrase."
        ax.element = FocusedElementInfo(
            role: "AXTextArea",
            subrole: "",
            value: initial,
            selectedRange: NSRange(location: (initial as NSString).length, length: 0)
        )
        ax.setSelectedTextShouldReturn = true
        ax.mutateValueOnSetSelectedText = false // Lies on AX insert after range selection

        let originalClipboard = PasteboardSnapshot(items: [
            PasteboardItemSnapshot(representations: [("public.utf8-plain-text", Data("Saved clip".utf8))])
        ])
        let pb = MockPasteboardBridge(initialItems: originalClipboard.items)
        let poster = MockKeyPosterBridge()
        let scheduler = ManualDelayScheduler()
        let inserter = TextInserter(accessibility: ax, pasteboard: pb, keyPoster: poster, scheduler: scheduler)

        let result = inserter.replaceLastInserted(oldText: "Old phrase.", newText: "New phrase.")
        XCTAssertEqual(result, .pasted)
        XCTAssertEqual(ax.setSelectedRangeCalls, [NSRange(location: 8, length: 11)])
        XCTAssertEqual(poster.postedKeys, [.init(keyCode: KeyCode.ansiV, modifiers: [.command])])
        scheduler.fireAll()
        XCTAssertEqual(pb.currentSnapshot, originalClipboard)
    }

    // MARK: - CameraDiscovery & PermissionsManager & Environment Tests

    func testCameraDiscoveryPrefersBuiltInAndNeverDefaultsToContinuityCamera() {
        let iphone = DiscoveredCamera(
            uniqueID: "iphone-continuity",
            localizedName: "Vivek’s iPhone Camera",
            isBuiltIn: false,
            isContinuityCamera: true,
            index: 0
        )
        let builtIn = DiscoveredCamera(
            uniqueID: "facetime-hd",
            localizedName: "FaceTime HD Camera",
            isBuiltIn: true,
            isContinuityCamera: false,
            index: 1
        )
        let external = DiscoveredCamera(
            uniqueID: "logitech-usb",
            localizedName: "Logitech Brio",
            isBuiltIn: false,
            isContinuityCamera: false,
            index: 2
        )

        // Even when Continuity Camera is index 0, built-in wins.
        XCTAssertEqual(CameraDiscovery.preferredDefault(from: [iphone, builtIn, external]), builtIn)
        // Without built-in, non-Continuity external beats Continuity Camera.
        XCTAssertEqual(CameraDiscovery.preferredDefault(from: [iphone, external]), external)
        // Saved uniqueID is honored when present, otherwise falls back to default.
        XCTAssertEqual(CameraDiscovery.resolve(savedUniqueID: "logitech-usb", available: [iphone, builtIn, external]), external)
        XCTAssertEqual(CameraDiscovery.resolve(savedUniqueID: "unplugged-id", available: [iphone, builtIn]), builtIn)
    }

    func testPermissionsManagerSettingsURLs() {
        XCTAssertEqual(
            PermissionsManager.SettingsPane.camera.url.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        )
        XCTAssertEqual(
            PermissionsManager.SettingsPane.inputMonitoring.url.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        )
        XCTAssertEqual(
            PermissionsManager.SettingsPane.accessibility.url.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
    }

    func testSubprocessEnvironmentSetsRequiredVariables() {
        let env = SubprocessEnvironment.build(base: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(env["OPENCV_AVFOUNDATION_SKIP_AUTH"], "1")
        XCTAssertEqual(env["HF_HUB_OFFLINE"], "1")
        XCTAssertEqual(env["TRANSFORMERS_OFFLINE"], "1")
        XCTAssertEqual(env["PYTORCH_ENABLE_MPS_FALLBACK"], "1")
        XCTAssertEqual(env["PYTHONUNBUFFERED"], "1")
        XCTAssertTrue(env["PATH"]?.hasPrefix("/opt/homebrew/bin:/usr/local/bin:") == true)
    }

    // MARK: - SingleInstanceLock Tests

    func testSingleInstanceLockBlocksSecondInstanceAndReleasesCleanly() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayless-lock-test-\(UUID().uuidString)", isDirectory: true)
        let lockURL = tmpDir.appendingPathComponent("app.lock")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let lock1 = SingleInstanceLock(lockURL: lockURL)
        let lock2 = SingleInstanceLock(lockURL: lockURL)

        try lock1.acquire()
        XCTAssertTrue(lock1.isLocked)

        XCTAssertThrowsError(try lock2.acquire()) { error in
            XCTAssertEqual(error as? SingleInstanceLockError, .alreadyRunning)
        }
        XCTAssertFalse(lock2.isLocked)

        lock1.unlock()
        XCTAssertFalse(lock1.isLocked)

        try lock2.acquire()
        XCTAssertTrue(lock2.isLocked)
        lock2.unlock()
    }

    // MARK: - SubprocessEngineClient & SubprocessTrainerClient Round-Trips Against fake_helper.py

    func testSubprocessEngineClientRoundTripAgainstFakeHelper() throws {
        let script = try fakeHelperURL()
        let client = SubprocessEngineClient(
            config: .fakeEngine(scriptURL: script, fast: true, autoRestart: false)
        )
        defer { client.stop() }

        let readyExp = expectation(description: "Engine sends ready + camera + trainingStatus")
        let draftExp = expectation(description: "Engine returns draft for hold")
        let editedExp = expectation(description: "Engine returns edited draft")
        let editFailedExp = expectation(description: "Engine returns edit_failed for unrecognized instruction")

        let lock = NSLock()
        var sawLoading = false
        var sawReady = false
        var sawCamera = false
        var sawStatus = false
        var draftText: String?
        var editedText: String?

        client.onMessage = { msg in
            lock.lock()
            defer { lock.unlock() }
            switch msg {
            case .loading:
                sawLoading = true
            case .ready:
                sawReady = true
            case .camera(let state, _):
                if state == .on { sawCamera = true }
            case .trainingStatus:
                if !sawStatus {
                    sawStatus = true
                    if sawLoading && sawReady && sawCamera {
                        readyExp.fulfill()
                    }
                }
            case .draft(let hold, let sentences, _):
                if hold == "h-test-1" {
                    draftText = sentences.joined(separator: " ")
                    draftExp.fulfill()
                }
            case .edited(let draft, let text, let changed):
                if draft == "d-test-1" && !changed.isEmpty {
                    editedText = text
                    editedExp.fulfill()
                }
            case .editFailed(let draft, _):
                if draft == "d-test-2" {
                    editFailedExp.fulfill()
                }
            default:
                break
            }
        }

        try client.start()
        client.send(.hello(protocolVersion: 1))
        wait(for: [readyExp], timeout: 5.0)

        // Hold >= 50 ms in --fast mode -> should produce a scripted draft.
        client.send(.holdStart(hold: "h-test-1", purpose: .dictate))
        Thread.sleep(forTimeInterval: 0.12)
        client.send(.holdEnd(hold: "h-test-1"))
        wait(for: [draftExp], timeout: 5.0)
        XCTAssertEqual(draftText, "Can we move the sync to Thursday?")

        // Edit succeeds for "make it Friday" and fails for nonsense instruction.
        client.send(.edit(draft: "d-test-1", text: draftText!, instruction: "make it Friday"))
        wait(for: [editedExp], timeout: 5.0)
        XCTAssertEqual(editedText, "Can we move the sync to Friday?")

        client.send(.edit(draft: "d-test-2", text: draftText!, instruction: "xyzzy gibberish"))
        wait(for: [editFailedExp], timeout: 5.0)
    }

    func testSubprocessEngineClientAutoRestartsAfterUnexpectedCrash() throws {
        let script = try fakeHelperURL()
        var config = SubprocessLaunchConfig.fakeEngine(scriptURL: script, fast: true, autoRestart: true)
        config.restartBackoffBase = 0.05
        config.maxRestartBackoff = 0.2
        let client = SubprocessEngineClient(config: config)
        defer { client.stop() }

        let initialReadyExp = expectation(description: "Initial engine ready")
        let exitExp = expectation(description: "Unexpected exit callback fired")
        let restartedExp = expectation(description: "Auto-restart callback fired")
        let secondReadyExp = expectation(description: "Restarted engine responds to hello")

        let lock = NSLock()
        var readyCount = 0

        client.onMessage = { msg in
            if case .ready = msg {
                lock.lock()
                readyCount += 1
                let count = readyCount
                lock.unlock()
                if count == 1 {
                    initialReadyExp.fulfill()
                } else if count == 2 {
                    secondReadyExp.fulfill()
                }
            }
        }
        client.onExit = { _ in
            exitExp.fulfill()
        }
        client.onRestarted = {
            restartedExp.fulfill()
            client.send(.hello(protocolVersion: 1))
        }

        try client.start()
        client.send(.hello(protocolVersion: 1))
        wait(for: [initialReadyExp], timeout: 5.0)

        let pid = try XCTUnwrap(client.currentPID)
        Darwin.kill(pid, SIGKILL)

        wait(for: [exitExp, restartedExp, secondReadyExp], timeout: 5.0)
    }

    func testSubprocessTrainerClientRoundTripAgainstFakeHelper() throws {
        let script = try fakeHelperURL()
        let trainer = SubprocessTrainerClient(
            mode: .fake(
                scriptURL: script,
                pythonURL: URL(fileURLWithPath: "/usr/bin/python3"),
                fast: true,
                verdict: "better"
            )
        )
        defer { trainer.stop() }

        let resultExp = expectation(description: "Trainer completes with verdict better")
        let exitExp = expectation(description: "Trainer exits cleanly")

        let lock = NSLock()
        var stages: [TrainerStageKind] = []
        var progressCount = 0
        var finalResult: TrainingResult?
        var exitCode: Int32 = -1

        trainer.onMessage = { msg in
            lock.lock()
            defer { lock.unlock() }
            switch msg {
            case .stage(let stage, _):
                stages.append(stage)
            case .progress:
                progressCount += 1
            case .result(let res):
                finalResult = res
                resultExp.fulfill()
            default:
                break
            }
        }
        trainer.onExit = { code in
            lock.lock()
            exitCode = code
            lock.unlock()
            exitExp.fulfill()
        }

        try trainer.start(
            run: "run-sys-test",
            mode: .faster,
            visual: "visual-95.pt",
            adapter: "lora.pt",
            action: .new
        )

        wait(for: [resultExp, exitExp], timeout: 10.0)
        XCTAssertEqual(stages, [.check, .train, .test])
        XCTAssertGreaterThan(progressCount, 0)
        XCTAssertEqual(finalResult?.verdict, .better)
        XCTAssertEqual(finalResult?.run, "run-sys-test")
        XCTAssertEqual(exitCode, 0)
    }

    func testSubprocessTrainerClientPauseResumeAndStop() throws {
        let script = try fakeHelperURL()
        let trainer = SubprocessTrainerClient(
            mode: .fake(
                scriptURL: script,
                pythonURL: URL(fileURLWithPath: "/usr/bin/python3"),
                fast: false,
                verdict: "better"
            )
        )
        defer { trainer.stop() }

        let firstProgressExp = expectation(description: "Received first progress message")
        let stoppedExp = expectation(description: "Received stopped message")

        let lock = NSLock()
        var gotFirst = false
        var stoppedWhy: String?

        trainer.onMessage = { msg in
            lock.lock()
            defer { lock.unlock() }
            switch msg {
            case .progress:
                if !gotFirst {
                    gotFirst = true
                    firstProgressExp.fulfill()
                }
            case .stopped(_, _, _, let why):
                stoppedWhy = why
                stoppedExp.fulfill()
            default:
                break
            }
        }

        try trainer.start(
            run: "run-stop-test",
            mode: .faster,
            visual: "visual-95.pt",
            adapter: "lora.pt",
            action: .new
        )

        wait(for: [firstProgressExp], timeout: 5.0)
        trainer.send(.pause)
        Thread.sleep(forTimeInterval: 0.08)
        trainer.send(.resume)
        trainer.send(.stop)

        wait(for: [stoppedExp], timeout: 5.0)
        XCTAssertEqual(stoppedWhy, "user_stopped")
    }

    func testKeyEventProcessorSwallowsReturnAutorepeatUntilKeyUp() {
        var draftOpen = true
        let processor = KeyEventProcessor(
            configuredKey: .rightShift,
            canSwallow: true,
            shouldSwallow: { keyCode, modifiers in
                draftOpen && modifiers.isEmpty && keyCode == KeyCode.returnKey
            }
        )

        // Initial Return keyDown swallowed; draft immediately transitions to closed (e.g. .toast).
        let down1 = processor.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertTrue(down1.swallow)
        XCTAssertEqual(down1.events, [.returnPressed(modifiers: [])])

        draftOpen = false

        // Autorepeat Return keyDown while key is still physically held MUST stay swallowed.
        let repeatDown = processor.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertTrue(repeatDown.swallow)
        XCTAssertTrue(repeatDown.events.isEmpty)

        // Matching keyUp stays swallowed and clears state.
        let up = processor.process(kind: .keyUp, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertTrue(up.swallow)

        // Subsequent fresh Return press with no draft passes through normally.
        let freshDown = processor.process(kind: .keyDown, keyCode: KeyCode.returnKey, rawFlags: 0, modifiers: [])
        XCTAssertFalse(freshDown.swallow)
    }
}
