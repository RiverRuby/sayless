import AppKit
import Contract
import Foundation
import Look
import Training
import XCTest

// MARK: - Recording Mock Clients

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

private final class MockTrainerClient: TrainerClientProtocol {
    var onMessage: ((TrainerToApp) -> Void)?
    var onExit: ((Int32) -> Void)?
    private(set) var sent: [AppToTrainer] = []
    private(set) var launches: [TrainerLaunchRequest] = []

    func send(_ message: AppToTrainer) {
        sent.append(message)
    }

    func start(run: String, mode: ModelProfile, visual: String?, adapter: String?, action: TrainerAction) throws {
        launches.append(TrainerLaunchRequest(run: run, mode: mode, visual: visual, adapter: adapter, action: action))
    }

    func stop() {}
}

// MARK: - Live Subprocess Clients for `scripts/fake_helper.py --fast`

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

private final class FakeHelperTrainerProcess: TrainerClientProtocol {
    var onMessage: ((TrainerToApp) -> Void)?
    var onExit: ((Int32) -> Void)?

    private let scriptURL: URL
    private let verdict: String
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var lineBuffer = Data()
    private let lock = NSLock()

    init(scriptURL: URL, verdict: String) {
        self.scriptURL = scriptURL
        self.verdict = verdict
    }

    func start(run: String, mode: ModelProfile, visual: String?, adapter: String?, action: TrainerAction) throws {
        stop()
        let proc = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [
            "python3", scriptURL.path,
            "--trainer", "--fast",
            "--run", run,
            "--mode", mode.rawValue,
            "--do", action.rawValue,
            "--verdict", verdict,
        ]
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.consume(chunk)
        }

        proc.terminationHandler = { [weak self] p in
            self?.onExit?(p.terminationStatus)
        }
        try proc.run()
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
            if let msg = try? TrainerToApp.decodeLine(line) {
                DispatchQueue.main.async { [weak self] in
                    self?.onMessage?(msg)
                }
            }
        }
    }

    func send(_ message: AppToTrainer) {
        guard let data = (message.encodeLine() + "\n").data(using: .utf8) else { return }
        stdinPipe?.fileHandleForWriting.write(data)
    }

    func stop() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
    }
}

// MARK: - TrainingTests

@MainActor
final class TrainingTests: XCTestCase {
    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testSnapshotStatesExist() {
        XCTAssertEqual(TrainingSnapshotState.allCases.count, 10)
        for state in TrainingSnapshotState.allCases {
            _ = TrainingPreviewView(state: state)
        }
    }

    func testDynamicWordingRules40_41_45_46() {
        // Screen 40: remaining test count wording
        XCTAssertEqual(TrainingWording.testSentencesHeadingFlat(missing: 20), "Twenty more, for the test")
        XCTAssertEqual(TrainingWording.readMissingButtonTitle(missing: 20), "Read 20 now")
        XCTAssertEqual(TrainingWording.testSentencesHeadingFlat(missing: 12), "Twelve more, for the test")
        XCTAssertEqual(TrainingWording.readMissingButtonTitle(missing: 12), "Read 12 now")
        XCTAssertEqual(TrainingWording.testSentencesHeadingFlat(missing: 1), "One more, for the test")

        // Screen 41: checked recordings + skipped wording + nil time left
        XCTAssertEqual(TrainingWording.checkedRecordingsText(count: 145, skipped: 0, finished: false), "Checking 145 recordings")
        XCTAssertEqual(TrainingWording.checkedRecordingsText(count: 145, skipped: 0, finished: true), "Checked 145 recordings")
        XCTAssertEqual(TrainingWording.checkedRecordingsText(count: 145, skipped: 3, finished: true), "Checked 145 recordings, skipped 3")
        XCTAssertEqual(TrainingWording.timeLeftText(secondsLeft: nil), "working out how long")
        XCTAssertEqual(TrainingWording.timeLeftText(secondsLeft: 290), "about 5 min left")

        // Screen 45: 0 vs partial test sentences
        XCTAssertEqual(TrainingWording.untestedCountCaption(testCount: 0, testNeeded: 20), "No test sentences yet")
        XCTAssertEqual(TrainingWording.untestedCountCaption(testCount: 8, testNeeded: 20), "8 of 20 test sentences")

        // Screen 46: 0 rounds saved vs partial rounds saved + fixable reason in first sentence
        XCTAssertEqual(
            TrainingWording.stoppedBodyText(roundsDone: 0, rounds: 3, why: "user_stopped"),
            "Nothing was saved yet. The one you use now hasn’t changed."
        )
        XCTAssertEqual(
            TrainingWording.stoppedBodyText(roundsDone: 2, rounds: 3, why: "user_stopped"),
            "It finished round 2 of 3, and that’s saved. The one you use now hasn’t changed."
        )
        XCTAssertEqual(
            TrainingWording.stoppedBodyText(roundsDone: 0, rounds: 3, why: "disk_full"),
            "Your disk is full. Nothing was saved yet. The one you use now hasn’t changed."
        )
        XCTAssertEqual(
            TrainingWording.stoppedBodyText(roundsDone: 1, rounds: 3, why: "Your disk ran out of space"),
            "Your disk ran out of space. It finished round 1 of 3, and that’s saved. The one you use now hasn’t changed."
        )
    }

    func testEveryVerdictScreenButtonsAndReturnKeyEmitValidContractMessages() {
        let engine = MockEngineClient()
        let trainer = MockTrainerClient()
        var closedCount = 0

        let status = TrainingStatus(trainCount: 50, testCount: 8, testNeeded: 20, place: 50)
        let vm = TrainingViewModel(screen: .testSentences, trainingStatus: status, engine: engine, trainer: trainer, isSnapshot: true)
        vm.onClose = { closedCount += 1 }
        let windowController = TrainingWindowController(viewModel: vm)
        XCTAssertEqual(windowController.window?.appearance?.name, .aqua)

        // Screen 40: Return triggers Read 12 now -> sends preview + sentences(forSplit: .test, count: 12)
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertEqual(vm.screen, .reader)
        XCTAssertTrue(engine.sent.contains(.sentences(forSplit: .test, count: 12)))

        // Screen 40 secondary: Train without a score launches trainer(.new)
        vm.screen = .testSentences
        vm.trainWithoutScore()
        XCTAssertEqual(vm.screen, .training)
        XCTAssertEqual(trainer.launches.last?.action, .new)

        // Screen 41: Stop sends .stop
        vm.stopTraining()
        XCTAssertEqual(trainer.sent.last, .stop)

        // Screen 42 (Better): Return triggers primary ("Use the new one") -> sends .use ONLY
        // (helper marks result seen & cleans up artifacts atomically once the new model loads cleanly).
        let better = TrainingResult(run: "run-42", verdict: .better, sentences: 40, words: 278, wrongNow: 113, wrongNew: 70, perfectNow: 10, perfectNew: 16)
        vm.screen = .result(better)
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertTrue(engine.sent.contains(.use(run: "run-42")))
        XCTAssertFalse(engine.sent.contains(.resultSeen(run: "run-42")))

        // Screen 43 (Too close): Return triggers primary ("Keep the old one") -> sends .resultSeen ONLY (no .use)
        let tooClose = TrainingResult(run: "run-43", verdict: .tooClose, sentences: 40, words: 278, wrongNow: 63, wrongNew: 52, perfectNow: 19, perfectNew: 20)
        vm.screen = .result(tooClose)
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertFalse(engine.sent.contains(.use(run: "run-43")))
        XCTAssertTrue(engine.sent.contains(.resultSeen(run: "run-43")))

        // Screen 44 (Not better): Return triggers primary ("Keep the old one"); secondary ("Use it anyway") sends .use
        let notBetter = TrainingResult(run: "run-44", verdict: .notBetter, sentences: 40, words: 278, wrongNow: 63, wrongNew: 64, perfectNow: 19, perfectNew: 19)
        vm.screen = .result(notBetter)
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertFalse(engine.sent.contains(.use(run: "run-44")))
        XCTAssertTrue(engine.sent.contains(.resultSeen(run: "run-44")))
        vm.useNewModel(run: "run-44")
        XCTAssertTrue(engine.sent.contains(.use(run: "run-44")))

        // Screen 45 (Untested): Return opens test reader and sets pendingScoreRunID -> finishing batch launches .score
        let untested = TrainingResult(run: "run-45", verdict: .untested, sentences: 0, words: 0, wrongNow: 0, wrongNew: 0, perfectNow: 0, perfectNew: 0)
        vm.screen = .result(untested)
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertEqual(vm.screen, .reader)
        XCTAssertEqual(vm.pendingScoreRunID, "run-45")
        vm.readerPhase = .finishedBatch
        vm.startTrainingFromReaderEnd()
        XCTAssertEqual(trainer.launches.last?.action, .score)
        XCTAssertEqual(trainer.launches.last?.run, "run-45")

        // Screen 46 (Stopped): roundsDone > 0 -> Return triggers Carry on (.continue); roundsDone == 0 -> Return triggers Start over (.new)
        vm.screen = .stopped(run: "run-46a", roundsDone: 2, rounds: 3, why: "user_stopped")
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertEqual(trainer.launches.last?.action, .continue)
        XCTAssertEqual(trainer.launches.last?.run, "run-46a")

        vm.screen = .stopped(run: "run-46b", roundsDone: 0, rounds: 3, why: "disk_full")
        XCTAssertTrue(windowController.handleKeyCodeEvent(keyCode: UInt16(Sayless.Key.returnKey), isFlagsChanged: false, flags: [], isKeyDown: true))
        XCTAssertEqual(trainer.launches.last?.action, .new)

        XCTAssertGreaterThan(closedCount, 0)
    }

    func testReaderAndTrainerClickThroughAgainstFakeHelper() throws {
        let scriptURL = Self.repoRootURL().appendingPathComponent("scripts/fake_helper.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: scriptURL.path))

        let engine = FakeHelperEngineProcess(scriptURL: scriptURL)
        let trainer = FakeHelperTrainerProcess(scriptURL: scriptURL, verdict: "better")
        let vm = TrainingViewModel(screen: .reader, engine: engine, trainer: trainer, isSnapshot: true)

        let sentencesExp = expectation(description: "Engine returns reader sentences")
        let takeExp = expectation(description: "Engine confirms take ok")
        let inUseExp = expectation(description: "Engine confirms switching to new model")
        let trainFinishedExp = expectation(description: "Trainer reaches finished result")

        var gotSentences = false
        var gotTake = false
        var gotInUse = false
        var gotResult = false

        engine.onMessage = { msg in
            vm.handleEngineMessage(msg)
            if !gotSentences, case .sentences = msg {
                gotSentences = true
                sentencesExp.fulfill()
            }
            if !gotTake, case .take(let ok, _, _, _) = msg, ok {
                gotTake = true
                takeExp.fulfill()
            }
            if !gotInUse, case .inUse(_, let adapter, _, let canGoBack) = msg, canGoBack, adapter != nil {
                gotInUse = true
                inUseExp.fulfill()
            }
        }

        trainer.onMessage = { msg in
            vm.handleTrainerMessage(msg)
            if !gotResult, case .result = msg {
                gotResult = true
                trainFinishedExp.fulfill()
            }
        }

        try engine.start()
        defer {
            engine.stop()
            trainer.stop()
        }

        engine.send(.hello(protocolVersion: 1))
        vm.openReader(for: .train, count: 2)
        wait(for: [sentencesExp], timeout: 5.0)
        XCTAssertEqual(vm.sentences.count, 2)

        // Hold & release to record a take
        vm.beginReadHold()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            vm.endReadHold()
        }
        wait(for: [takeExp], timeout: 5.0)
        XCTAssertEqual(vm.readerPhase, .gotIt)

        // Redo, Skip, then train without a score against live fake trainer
        vm.performReaderSecondaryAction() // Redo
        XCTAssertEqual(vm.readerPhase, .ready)
        vm.performReaderSecondaryAction() // Skip to sentence 2
        vm.performReaderSecondaryAction() // Skip past end -> finishedBatch
        XCTAssertEqual(vm.readerPhase, .finishedBatch)

        vm.startTrainingFromReaderEnd()
        XCTAssertEqual(vm.screen, .testSentences)

        vm.trainWithoutScore()
        XCTAssertEqual(vm.screen, .training)
        wait(for: [trainFinishedExp], timeout: 10.0)
        XCTAssertTrue(vm.trainingFinished)
        XCTAssertEqual(vm.finishedResult?.verdict, .better)

        // See how it did -> Use the new one
        vm.seeHowItDid()
        guard case .result(let res) = vm.screen else {
            return XCTFail("Expected .result screen")
        }
        XCTAssertEqual(res.verdict, .better)
        vm.useNewModel(run: res.run)
        wait(for: [inUseExp], timeout: 5.0)
    }

    func testFinishReaderLaterClosesWindowWithoutRecursion() {
        let vm = TrainingViewModel(
            screen: .reader,
            settings: AppSettings(),
            trainingStatus: TrainingStatus(trainCount: 5),
            isSnapshot: true
        )
        var ctrl: TrainingWindowController? = TrainingWindowController(viewModel: vm)
        var closeCount = 0
        var willCloseCount = 0
        ctrl?.onWindowWillClose = {
            willCloseCount += 1
        }
        vm.onClose = {
            closeCount += 1
            let current = ctrl
            ctrl = nil
            current?.close()
        }
        ctrl?.showWindow(nil)
        vm.finishReaderLater()
        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(willCloseCount, 1)
        XCTAssertNil(ctrl)
    }

    func testForbiddenWordAbsentFromTrainingSources() throws {
        let trainingDir = Self.repoRootURL().appendingPathComponent("app/Sources/Training")
        let forbidden = "mo" + "uth"
        let files = try FileManager.default.contentsOfDirectory(at: trainingDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8).lowercased()
            XCTAssertFalse(text.contains(forbidden), "Forbidden word found in \(file.lastPathComponent)")
        }
    }
}
