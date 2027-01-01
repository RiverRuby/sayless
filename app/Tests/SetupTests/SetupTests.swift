import AppKit
import Contract
import Foundation
import Look
import Setup
import XCTest

// MARK: - Recording Mock Engine

private final class MockEngineClient: EngineClientProtocol {
    var onMessage: ((EngineToApp) -> Void)?
    var onExit: ((Int32) -> Void)?
    private(set) var sent: [AppToEngine] = []

    func send(_ message: AppToEngine) {
        sent.append(message)
    }

    func start() throws {}
    func stop() {}
}

// MARK: - Live Subprocess Client for `scripts/fake_helper.py --fast`

private final class FakeHelperEngineProcess: EngineClientProtocol {
    var onMessage: ((EngineToApp) -> Void)?
    var onExit: ((Int32) -> Void)?

    private let scriptURL: URL
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private var lineBuffer = Data()
    private let lock = NSLock()

    init(scriptURL: URL) {
        self.scriptURL = scriptURL
    }

    func start() throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", scriptURL.path, "--fast"]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.consume(chunk)
        }

        process.terminationHandler = { [weak self] proc in
            self?.onExit?(proc.terminationStatus)
        }

        try process.run()
    }

    private func consume(_ chunk: Data) {
        var lines: [String] = []
        lock.lock()
        lineBuffer.append(chunk)
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let lineData = lineBuffer.subdata(in: 0..<nl)
            lineBuffer.removeSubrange(0...nl)
            if let s = String(data: lineData, encoding: .utf8), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(s)
            }
        }
        lock.unlock()

        for line in lines {
            if let msg = try? EngineToApp.decodeLine(line) {
                DispatchQueue.main.async { [weak self] in
                    self?.onMessage?(msg)
                }
            }
        }
    }

    func send(_ message: AppToEngine) {
        guard let line = try? message.encodeLine(), let data = (line + "\n").data(using: .utf8) else { return }
        stdinPipe.fileHandleForWriting.write(data)
    }

    func stop() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            send(.quit)
            process.terminate()
        }
    }
}

// MARK: - SetupTests

@MainActor
final class SetupTests: XCTestCase {
    private static func repoRootURL() -> URL {
        // #filePath is .../app/Tests/SetupTests/SetupTests.swift -> up 4 levels = repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testSnapshotStatesExist() {
        XCTAssertEqual(SetupSnapshotState.allCases.count, 10)
        for state in SetupSnapshotState.allCases {
            _ = SetupPreviewView(state: state)
        }
    }

    func testFullOnboardingTransitions01Through09() {
        let engine = MockEngineClient()
        var savedSettings: [AppSettings] = []
        var finished = false
        var openedReader = false

        let vm = SetupViewModel(
            step: .opener,
            settings: AppSettings(),
            permissions: PermissionStatus(camera: false, inputMonitoring: false, accessibility: false),
            engine: engine,
            isSnapshot: true
        )
        vm.onSaveSettings = { savedSettings.append($0) }
        vm.onFinish = { finished = true }
        vm.onOpenTrainingReader = { openedReader = true }

        // 01 -> 02
        XCTAssertEqual(vm.step, .opener)
        vm.beginSetup()
        XCTAssertEqual(vm.step, .holdToTest)

        // 02: Hold right shift for 1.4s -> done -> 03
        let t0 = Date()
        vm.beginKeyTestHold(key: .rightShift, now: t0)
        XCTAssertTrue(vm.testKeyHeld)
        vm.tickKeyTestHold(now: t0.addingTimeInterval(0.7))
        XCTAssertFalse(vm.testKeyDone)
        XCTAssertEqual(vm.testKeyProgress, 0.5, accuracy: 0.02)
        vm.tickKeyTestHold(now: t0.addingTimeInterval(1.4))
        XCTAssertTrue(vm.testKeyDone)
        vm.endKeyTestHold()
        XCTAssertFalse(vm.testKeyShort)

        vm.continueFromKeyTest()
        XCTAssertEqual(vm.step, .camera)

        // 03 -> camera refused -> 03b -> permission later granted -> auto-advances to 04
        vm.onRequestCameraAccess = { reply in reply(false) }
        vm.allowCamera()
        let refusedExp = expectation(description: "camera refused transitions to cameraBlocked")
        DispatchQueue.main.async {
            XCTAssertEqual(vm.step, .cameraBlocked)
            refusedExp.fulfill()
        }
        wait(for: [refusedExp], timeout: 1.0)

        vm.updatePermissions(PermissionStatus(camera: true, inputMonitoring: true, accessibility: false))
        XCTAssertEqual(vm.step, .typing)
        XCTAssertTrue(engine.sent.contains(.camera(on: true, device: nil)))

        // 04 -> 05 (starts preview)
        vm.continueFromTyping()
        XCTAssertEqual(vm.step, .getInFrame)
        XCTAssertTrue(engine.sent.contains(.preview(on: true)))

        // 05: FaceSignal drives all 3 checks
        XCTAssertFalse(vm.isFaceFound)
        XCTAssertFalse(vm.isDistanceAndLightOK)
        XCTAssertFalse(vm.isNothingInTheWay)

        vm.handleEngineMessage(.face(FaceSignal(seen: true, open: 0.4, steady: false, distance: .ok, light: .dark)))
        XCTAssertTrue(vm.isFaceFound)
        XCTAssertFalse(vm.isDistanceAndLightOK)
        XCTAssertFalse(vm.isNothingInTheWay)

        vm.handleEngineMessage(.face(FaceSignal(seen: true, open: 0.4, steady: true, distance: .ok, light: .ok)))
        XCTAssertTrue(vm.isFaceFound)
        XCTAssertTrue(vm.isDistanceAndLightOK)
        XCTAssertTrue(vm.isNothingInTheWay)

        // 05 -> 06 (stops preview)
        vm.continueFromFrame()
        XCTAssertEqual(vm.step, .firstTry)
        XCTAssertTrue(engine.sent.contains(.preview(on: false)))

        // 06: Hold -> draft arrives -> confirmReturn -> Return -> done -> 07
        vm.beginFirstTryHold()
        XCTAssertTrue(vm.firstTryHeld)
        vm.endFirstTryHold()
        vm.handleEngineMessage(.draft(hold: "setup-try-1", sentences: ["Nobody can hear me type this."], ms: 120))
        XCTAssertEqual(vm.firstTryPhase, .confirmReturn)
        vm.confirmFirstTryReturn()
        XCTAssertEqual(vm.firstTryPhase, .done)

        vm.continueFromFirstTry()
        XCTAssertEqual(vm.step, .pickASpot)

        // 07: Pick Left -> saves AppSettings.placement -> 08
        vm.selectPlacement(.left)
        XCTAssertEqual(vm.settings.placement, .left)
        XCTAssertEqual(savedSettings.last?.placement, .left)
        vm.continueFromPickASpot()
        XCTAssertEqual(vm.step, .teach)

        // 08: Read 50 invokes callback; Later goes to 09
        vm.startReadingFromTeach()
        XCTAssertTrue(openedReader)
        vm.skipTeachForLater()
        XCTAssertEqual(vm.step, .done)

        // 09: Finish marks onboarding complete
        vm.finishOnboarding()
        XCTAssertTrue(finished)
        XCTAssertTrue(vm.settings.onboardingComplete)
        XCTAssertEqual(savedSettings.last?.onboardingComplete, true)
    }

    func testHoldToTestKeySelectionAndShortRelease() {
        let vm = SetupViewModel(step: .holdToTest, isSnapshot: true)
        let controller = SetupWindowController(viewModel: vm)
        XCTAssertEqual(controller.window?.appearance?.name, .aqua)

        // Short tap on right option selects option and shows short feedback
        let handledDown = controller.handleKeyCodeEvent(
            keyCode: DictationKey.rightOption.keyCode,
            isFlagsChanged: true,
            flags: .option,
            isKeyDown: false
        )
        XCTAssertTrue(handledDown)
        XCTAssertEqual(vm.settings.key, .rightOption)
        XCTAssertTrue(vm.testKeyHeld)

        let handledUp = controller.handleKeyCodeEvent(
            keyCode: DictationKey.rightOption.keyCode,
            isFlagsChanged: true,
            flags: [],
            isKeyDown: false
        )
        XCTAssertTrue(handledUp)
        XCTAssertFalse(vm.testKeyHeld)
        XCTAssertFalse(vm.testKeyDone)
        XCTAssertTrue(vm.testKeyShort)

        // Holding right command switches to right command and finishes after 1.4s
        let t0 = Date()
        vm.beginKeyTestHold(key: .rightCommand, now: t0)
        XCTAssertEqual(vm.settings.key, .rightCommand)
        vm.tickKeyTestHold(now: t0.addingTimeInterval(1.45))
        XCTAssertTrue(vm.testKeyDone)
        vm.endKeyTestHold()
        XCTAssertFalse(vm.testKeyShort)
        XCTAssertEqual(vm.testKeyProgress, 1.0)
    }

    func testClickThroughAgainstFakeHelperEngine() throws {
        let scriptURL = Self.repoRootURL().appendingPathComponent("scripts/fake_helper.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: scriptURL.path))

        let client = FakeHelperEngineProcess(scriptURL: scriptURL)
        let vm = SetupViewModel(step: .getInFrame, engine: client, isSnapshot: true)

        let faceAndPictureExp = expectation(description: "Receives steady face signal and JPEG picture from fake_helper")
        let draftExp = expectation(description: "Receives draft on step 06 first try from fake_helper")
        var fulfilledFrame = false
        var fulfilledDraft = false

        client.onMessage = { msg in
            vm.handleEngineMessage(msg)
            if !fulfilledFrame && vm.isFaceFound && vm.isDistanceAndLightOK && vm.isNothingInTheWay && vm.previewFrameCount > 0 {
                fulfilledFrame = true
                faceAndPictureExp.fulfill()
            }
            if !fulfilledDraft && vm.step == .firstTry && vm.firstTryPhase == .confirmReturn {
                fulfilledDraft = true
                draftExp.fulfill()
            }
        }

        try client.start()
        defer { client.stop() }

        client.send(.hello(protocolVersion: 1))
        client.send(.preview(on: true))

        wait(for: [faceAndPictureExp], timeout: 5.0)
        XCTAssertNotNil(vm.previewImage)

        // Move to 06 First Try and perform a hold
        vm.continueFromFrame()
        XCTAssertEqual(vm.step, .firstTry)
        vm.beginFirstTryHold()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            vm.endFirstTryHold()
        }

        wait(for: [draftExp], timeout: 5.0)
        XCTAssertEqual(vm.firstTryPhase, .confirmReturn)
        vm.confirmFirstTryReturn()
        XCTAssertEqual(vm.firstTryPhase, .done)
    }

    func testForbiddenWordAbsentFromSetupSources() throws {
        let setupDir = Self.repoRootURL().appendingPathComponent("app/Sources/Setup")
        let forbidden = "mo" + "uth"
        let files = try FileManager.default.contentsOfDirectory(at: setupDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8).lowercased()
            XCTAssertFalse(text.contains(forbidden), "Forbidden word found in \(file.lastPathComponent)")
        }
    }
}
