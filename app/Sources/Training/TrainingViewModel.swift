import AppKit
import Combine
import Contract
import Foundation
import Look

/// Active screen inside the 960 x 640 Training & Reader window.
public enum TrainingScreen: Equatable, Sendable {
    case reader
    case testSentences
    case training
    case result(TrainingResult)
    case stopped(run: String, roundsDone: Int, rounds: Int, why: String?)
}

/// Reader sub-phase (`08b`, `08c`, `08d`).
public enum ReaderPhase: Equatable, Sendable {
    case ready
    case holding
    case gotIt
    case finishedBatch
}

/// Parameters emitted when the Training UI launches a trainer run.
public struct TrainerLaunchRequest: Equatable, Sendable {
    public var run: String
    public var mode: ModelProfile
    public var visual: String?
    public var adapter: String?
    public var action: TrainerAction

    public init(run: String, mode: ModelProfile, visual: String?, adapter: String?, action: TrainerAction) {
        self.run = run
        self.mode = mode
        self.visual = visual
        self.adapter = adapter
        self.action = action
    }
}

/// Wording helpers enforcing every dynamic copy rule from `design/SPEC.md`.
public enum TrainingWording {
    private static let numberWords: [Int: String] = [
        1: "One", 2: "Two", 3: "Three", 4: "Four", 5: "Five",
        6: "Six", 7: "Seven", 8: "Eight", 9: "Nine", 10: "Ten",
        11: "Eleven", 12: "Twelve", 13: "Thirteen", 14: "Fourteen", 15: "Fifteen",
        16: "Sixteen", 17: "Seventeen", 18: "Eighteen", 19: "Nineteen", 20: "Twenty",
    ]

    public static func testSentencesHeading(missing: Int) -> String {
        let clamped = max(1, missing)
        let lead = numberWords[clamped] ?? "\(clamped)"
        return "\(lead) more,\nfor the test"
    }

    public static func testSentencesHeadingFlat(missing: Int) -> String {
        let clamped = max(1, missing)
        let lead = numberWords[clamped] ?? "\(clamped)"
        return "\(lead) more, for the test"
    }

    public static func readMissingButtonTitle(missing: Int) -> String {
        "Read \(max(1, missing)) now"
    }

    public static func checkedRecordingsText(count: Int, skipped: Int, finished: Bool) -> String {
        if !finished {
            return "Checking \(count) recordings"
        }
        if skipped > 0 {
            return "Checked \(count) recordings, skipped \(skipped)"
        }
        return "Checked \(count) recordings"
    }

    public static func timeLeftText(secondsLeft: Double?) -> String {
        guard let secs = secondsLeft, secs.isFinite, secs > 0 else {
            return "working out how long"
        }
        let mins = max(1, Int(ceil(secs / 60.0)))
        return "about \(mins) min left"
    }

    public static func untestedCountCaption(testCount: Int, testNeeded: Int) -> String {
        if testCount <= 0 {
            return "No test sentences yet"
        }
        return "\(testCount) of \(testNeeded) test sentences"
    }

    public static func stoppedBodyText(roundsDone: Int, rounds: Int, why: String?) -> String {
        let base: String
        if roundsDone <= 0 {
            base = "Nothing was saved yet. The one you use now hasn’t changed."
        } else {
            base = "It finished round \(roundsDone) of \(rounds), and that’s saved. The one you use now hasn’t changed."
        }
        guard let reasonSentence = fixableReasonSentence(why) else {
            return base
        }
        return "\(reasonSentence) \(base)"
    }

    public static func fixableReasonSentence(_ why: String?) -> String? {
        guard let raw = why?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "user_stopped" || lower == "stopped" || lower == "cancelled" || lower == "canceled" {
            return nil
        }
        if lower == "disk_full" || lower == "no_space" || lower == "enospc" {
            return "Your disk is full."
        }
        if lower == "no_ffmpeg" || lower == "ffmpeg_missing" {
            return "ffmpeg isn’t installed on this Mac."
        }
        if raw.hasSuffix(".") || raw.hasSuffix("!") || raw.hasSuffix("?") {
            return raw
        }
        return "\(raw)."
    }
}

/// Drives the interactive 960 x 640 Reader & Training window (`08b`–`08d`, `40`–`46`).
@MainActor
public final class TrainingViewModel: ObservableObject {
    @Published public var screen: TrainingScreen
    @Published public var settings: AppSettings
    @Published public var trainingStatus: TrainingStatus

    // Reader state (08b, 08c, 08d)
    @Published public var readerSplit: SentenceSplit = .train
    @Published public var sentences: [ReaderSentence] = []
    @Published public var sentenceIndex: Int = 0
    @Published public var readerTotal: Int = 50
    @Published public var readerBaseCompleted: Int = 47
    @Published public var readerPhase: ReaderPhase = .ready
    @Published public var readerTooShort: Bool = false
    @Published public var lastTakeID: String?
    @Published public var previewImage: NSImage?
    @Published public var faceSignal: FaceSignal = FaceSignal(seen: true, open: 1.0, steady: true, distance: .ok, light: .ok)

    // Training progress state (41)
    @Published public var activeStage: TrainerStageKind = .check
    @Published public var trainingFinished: Bool = false
    @Published public var recordingsCount: Int = 0
    @Published public var skippedCount: Int = 0
    @Published public var skippedReasons: [String] = []
    @Published public var currentRound: Int = 1
    @Published public var totalRounds: Int = 3
    @Published public var stepDone: Int = 0
    @Published public var stepTotal: Int = 1
    @Published public var secondsLeft: Double? = nil
    @Published public var testRecordingsCount: Int = 0
    @Published public var trainingProgress: Double = 0.0
    @Published public var finishedResult: TrainingResult?

    // Pending score run when user reads test sentences from screen `45`
    @Published public var pendingScoreRunID: String?

    // Active model paths for trainer launches
    public var activeVisualPath: String?
    public var activeAdapterPath: String?
    public let isSnapshot: Bool

    private weak var engine: (any EngineClientProtocol)?
    private weak var trainer: (any TrainerClientProtocol)?

    public var onClose: (() -> Void)?
    public var onTrainerStarted: ((TrainerLaunchRequest) -> Void)?
    public var onTrainerError: ((String) -> Void)?

    private var activeHoldID: String?
    private var holdCounter: Int = 0
    private var runCounter: Int = 0
    private var currentRunID: String = "run-1"

    public init(
        screen: TrainingScreen = .reader,
        settings: AppSettings = AppSettings(),
        trainingStatus: TrainingStatus = TrainingStatus(trainCount: 50, testCount: 0, testNeeded: 20, place: 47),
        engine: (any EngineClientProtocol)? = nil,
        trainer: (any TrainerClientProtocol)? = nil,
        isSnapshot: Bool = false
    ) {
        self.screen = screen
        self.settings = settings
        self.trainingStatus = trainingStatus
        self.recordingsCount = trainingStatus.trainCount
        self.testRecordingsCount = trainingStatus.testCount
        self.engine = engine
        self.trainer = trainer
        self.isSnapshot = isSnapshot
    }

    // MARK: - Computed Reader Helpers

    public var currentSentence: ReaderSentence? {
        guard sentenceIndex >= 0 && sentenceIndex < sentences.count else { return nil }
        return sentences[sentenceIndex]
    }

    public var readerDisplayIndex: Int {
        if readerPhase == .finishedBatch {
            return readerTotal
        }
        return min(readerTotal, readerBaseCompleted + sentenceIndex + 1)
    }

    public var readerCompletedCount: Int {
        if readerPhase == .finishedBatch {
            return readerTotal
        }
        let extra = (readerPhase == .gotIt) ? 1 : 0
        return min(readerTotal, readerBaseCompleted + sentenceIndex + extra)
    }

    public var readerProgressFraction: Double {
        guard readerTotal > 0 else { return 0 }
        return min(1.0, max(0.0, Double(readerCompletedCount) / Double(readerTotal)))
    }

    public var readerPromptText: String {
        switch readerPhase {
        case .finishedBatch:
            return "That was the last one"
        case .gotIt:
            return "Got it"
        case .holding:
            return "Reading you. Let go when you’re done"
        case .ready:
            return readerTooShort ? "Hold it for the whole sentence" : "Hold and say this silently"
        }
    }

    public var readerLineText: String {
        if readerPhase == .finishedBatch {
            if readerSplit == .test {
                return "Ready to\ntest on all \(readerTotal)."
            }
            return "Ready to\ntrain on all \(readerTotal)."
        }
        return currentSentence?.text ?? ""
    }

    public var readerSecondaryActionTitle: String {
        switch readerPhase {
        case .finishedBatch: return "Redo last"
        case .gotIt: return "Redo"
        case .ready, .holding: return "Skip"
        }
    }

    public var missingTestSentences: Int {
        max(0, trainingStatus.testNeeded - trainingStatus.testCount)
    }

    // MARK: - Reader Lifecycle & Actions (`08b` - `08d`)

    public func openReader(for split: SentenceSplit, count: Int? = nil) {
        readerSplit = split
        let savedPlace = min(50, max(0, trainingStatus.place))
        let wantCount: Int
        if let count {
            wantCount = max(1, count)
        } else if split == .test {
            wantCount = max(1, missingTestSentences)
        } else {
            // Resume from saved `place` within the 50-sentence sitting (or start a fresh 50 if >= 50).
            wantCount = (savedPlace > 0 && savedPlace < 50) ? (50 - savedPlace) : 50
        }
        if split == .test {
            readerTotal = trainingStatus.testNeeded
            readerBaseCompleted = trainingStatus.testCount
        } else if let explicit = count {
            readerTotal = max(1, explicit)
            readerBaseCompleted = 0
        } else {
            readerTotal = max(50, wantCount)
            readerBaseCompleted = (savedPlace > 0 && savedPlace < 50) ? savedPlace : 0
        }
        sentenceIndex = 0
        readerPhase = .ready
        readerTooShort = false
        lastTakeID = nil
        screen = .reader

        engine?.send(.preview(on: true))
        engine?.send(.sentences(forSplit: split, count: wantCount))
    }

    public func beginReadHold() {
        guard screen == .reader, readerPhase == .ready, let sentence = currentSentence else { return }
        readerTooShort = false
        readerPhase = .holding
        holdCounter += 1
        let hid = "reader-\(holdCounter)"
        activeHoldID = hid
        engine?.send(.holdStart(
            hold: hid,
            purpose: .read,
            sentence: sentence.text,
            sentenceID: sentence.id,
            split: readerSplit
        ))
    }

    public func endReadHold() {
        guard screen == .reader, readerPhase == .holding else { return }
        if let hid = activeHoldID {
            engine?.send(.holdEnd(hold: hid))
            activeHoldID = nil
            if engine == nil {
                // Offline/local fallback when no engine attached
                readerPhase = .gotIt
            }
        } else {
            readerPhase = .ready
        }
    }

    public func advanceToNextSentence() {
        guard screen == .reader, readerPhase == .gotIt else { return }
        if sentenceIndex + 1 >= sentences.count || readerCompletedCount >= readerTotal {
            readerPhase = .finishedBatch
        } else {
            sentenceIndex += 1
            readerPhase = .ready
            readerTooShort = false
        }
    }

    public func performReaderSecondaryAction() {
        guard screen == .reader else { return }
        switch readerPhase {
        case .finishedBatch:
            if let takeID = lastTakeID {
                engine?.send(.takeRedo(take: takeID))
                lastTakeID = nil
            }
            readerPhase = .ready
            readerTooShort = false
        case .gotIt:
            if let takeID = lastTakeID {
                engine?.send(.takeRedo(take: takeID))
                lastTakeID = nil
            }
            readerPhase = .ready
            readerTooShort = false
        case .ready, .holding:
            if let sentence = currentSentence {
                engine?.send(.takeSkip(sentence: sentence.id, forSplit: readerSplit))
            }
            if sentenceIndex + 1 < sentences.count {
                sentenceIndex += 1
                readerPhase = .ready
                readerTooShort = false
            } else {
                readerPhase = .finishedBatch
            }
        }
    }

    public func stopReaderPreview() {
        engine?.send(.preview(on: false))
    }

    public func finishReaderLater() {
        stopReaderPreview()
        onClose?()
    }

    public func startTrainingFromReaderEnd() {
        engine?.send(.preview(on: false))
        if let scoreRun = pendingScoreRunID {
            pendingScoreRunID = nil
            launchTrainer(run: scoreRun, action: .score)
            return
        }
        if readerSplit == .train && trainingStatus.testCount < trainingStatus.testNeeded {
            screen = .testSentences
        } else {
            launchNewTrainingRun()
        }
    }

    // MARK: - Screen `40` Actions

    public func readMissingTestSentencesNow() {
        let missing = max(1, missingTestSentences)
        openReader(for: .test, count: missing)
    }

    public func trainWithoutScore() {
        launchNewTrainingRun()
    }

    // MARK: - Screen `41` Actions

    public func carryOnWhileTraining() {
        onClose?()
    }

    public func stopTraining() {
        trainer?.send(.stop)
    }

    public func seeHowItDid() {
        guard let result = finishedResult else { return }
        screen = .result(result)
    }

    // MARK: - Screens `42`–`45` Actions

    public func useNewModel(run: String) {
        engine?.send(.use(run: run))
        onClose?()
    }

    public func keepOldModel(run: String) {
        engine?.send(.resultSeen(run: run))
        onClose?()
    }

    public func readTestSentencesForUntestedRun(run: String) {
        pendingScoreRunID = run
        let missing = max(1, missingTestSentences)
        openReader(for: .test, count: missing)
    }

    // MARK: - Screen `46` Actions

    public func carryOnStoppedRun(run: String) {
        launchTrainer(run: run, action: .continue)
    }

    public func startOverTraining() {
        launchNewTrainingRun()
    }

    public func dismissStoppedScreen() {
        onClose?()
    }

    // MARK: - Keyboard Return Primary Action (08c, 08d, 40-46)

    public func triggerPrimaryAction() {
        switch screen {
        case .reader:
            if readerPhase == .gotIt {
                advanceToNextSentence()
            } else if readerPhase == .finishedBatch {
                startTrainingFromReaderEnd()
            }
        case .testSentences:
            readMissingTestSentencesNow()
        case .training:
            if trainingFinished {
                seeHowItDid()
            } else {
                carryOnWhileTraining()
            }
        case .result(let res):
            switch res.verdict {
            case .better:
                useNewModel(run: res.run)
            case .tooClose, .notBetter:
                keepOldModel(run: res.run)
            case .untested:
                readTestSentencesForUntestedRun(run: res.run)
            }
        case .stopped(let run, let roundsDone, _, _):
            if roundsDone > 0 {
                carryOnStoppedRun(run: run)
            } else {
                startOverTraining()
            }
        }
    }

    // MARK: - Trainer Launch

    private func launchNewTrainingRun() {
        runCounter += 1
        let runID = "run-\(Int(Date().timeIntervalSince1970))-\(runCounter)"
        launchTrainer(run: runID, action: .new)
    }

    public func launchTrainer(run: String, action: TrainerAction) {
        currentRunID = run
        activeStage = (action == .score) ? .test : .check
        trainingFinished = false
        finishedResult = nil
        skippedCount = 0
        skippedReasons = []
        currentRound = (action == .continue) ? max(1, (trainingStatus.unfinishedRoundsDone ?? 0) + 1) : 1
        totalRounds = trainingStatus.unfinishedRounds ?? 3
        secondsLeft = nil
        trainingProgress = (action == .score) ? 0.84 : 0.02
        screen = .training

        let request = TrainerLaunchRequest(
            run: run,
            mode: settings.profile,
            visual: activeVisualPath,
            adapter: activeAdapterPath,
            action: action
        )
        onTrainerStarted?(request)

        if let trainer {
            do {
                try trainer.start(
                    run: request.run,
                    mode: request.mode,
                    visual: request.visual,
                    adapter: request.adapter,
                    action: request.action
                )
            } catch {
                onTrainerError?(error.localizedDescription)
                screen = .stopped(
                    run: run,
                    roundsDone: 0,
                    rounds: totalRounds,
                    why: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Incoming Contract Messages

    public func handleEngineMessage(_ message: EngineToApp) {
        switch message {
        case .ready(_, let visual, let adapter):
            activeVisualPath = visual
            activeAdapterPath = adapter
        case .inUse(let visual, let adapter, _, _):
            activeVisualPath = visual
            activeAdapterPath = adapter
        case .face(let signal):
            faceSignal = signal
        case .picture(let jpegBase64):
            if let data = Data(base64Encoded: jpegBase64), let image = NSImage(data: data) {
                previewImage = image
            }
        case .sentences(let forSplit, let items, let have, let need):
            readerSplit = forSplit
            sentences = items
            sentenceIndex = 0
            if forSplit == .test {
                readerBaseCompleted = have
                readerTotal = max(have + need, trainingStatus.testNeeded)
            } else {
                // Preserve `readerBaseCompleted` (e.g. resumed `place`) and explicit small demo batch size (e.g. 5).
                if readerBaseCompleted == 0 && readerTotal < 50 && items.count > 0 {
                    readerTotal = min(readerTotal, items.count)
                } else {
                    readerTotal = max(50, readerBaseCompleted + items.count)
                }
            }
            readerPhase = items.isEmpty ? .finishedBatch : .ready
            readerTooShort = false
        case .take(let ok, let take, _, _):
            guard screen == .reader else { return }
            if ok {
                lastTakeID = take
                readerTooShort = false
                readerPhase = .gotIt
            } else {
                readerTooShort = true
                readerPhase = .ready
            }
        case .trainingStatus(let status):
            trainingStatus = status
            testRecordingsCount = status.testCount
            if recordingsCount == 0 && status.trainCount > 0 {
                recordingsCount = status.trainCount
            }
        default:
            break
        }
    }

    public func handleTrainerMessage(_ message: TrainerToApp) {
        switch message {
        case .stage(let stage, let recordings):
            activeStage = stage
            trainingFinished = false
            switch stage {
            case .check:
                recordingsCount = recordings
                trainingProgress = 0.03
            case .train:
                recordingsCount = recordings
                trainingProgress = max(trainingProgress, 0.06)
            case .test:
                testRecordingsCount = max(recordings, trainingStatus.testCount)
                trainingProgress = max(trainingProgress, 0.84)
            }
        case .skipped(let count, let reasons):
            skippedCount = count
            skippedReasons = reasons
        case .progress(let round, let rounds, let done, let of, let secs):
            activeStage = .train
            currentRound = round
            totalRounds = max(1, rounds)
            stepDone = done
            stepTotal = max(1, of)
            secondsLeft = secs
            let roundSpan = 0.76 / Double(totalRounds)
            let roundFraction = Double(done) / Double(stepTotal)
            let overall = 0.06 + (Double(max(0, round - 1)) + roundFraction) * roundSpan
            trainingProgress = min(0.82, max(0.06, overall))
        case .result(let res):
            finishedResult = res
            if res.sentences > 0 {
                testRecordingsCount = res.sentences
            }
            trainingFinished = true
            trainingProgress = 1.0
        case .stopped(let run, let roundsDone, let rounds, let why):
            screen = .stopped(run: run, roundsDone: roundsDone, rounds: rounds, why: why)
        case .failed(let run, let roundsDone, let rounds, let why):
            screen = .stopped(run: run, roundsDone: roundsDone, rounds: rounds, why: why)
        }
    }

    // MARK: - Snapshot Factory

    public static func snapshotModel(for state: TrainingSnapshotState) -> TrainingViewModel {
        let sampleSentences = [
            ReaderSentence(id: "s-48", text: "The last train leaves a little after nine."),
            ReaderSentence(id: "s-49", text: "Could you send me the file again?"),
            ReaderSentence(id: "s-50", text: "We ran out of coffee this morning."),
        ]

        switch state {
        case .readSentence:
            let vm = TrainingViewModel(screen: .reader, isSnapshot: true)
            vm.sentences = sampleSentences
            vm.sentenceIndex = 0
            vm.readerTotal = 50
            vm.readerBaseCompleted = 47
            vm.readerPhase = .ready
            return vm

        case .next:
            let vm = TrainingViewModel(screen: .reader, isSnapshot: true)
            vm.sentences = sampleSentences
            vm.sentenceIndex = 0
            vm.readerTotal = 50
            vm.readerBaseCompleted = 47
            vm.readerPhase = .gotIt
            return vm

        case .startTraining:
            let vm = TrainingViewModel(screen: .reader, isSnapshot: true)
            vm.sentences = sampleSentences
            vm.sentenceIndex = 2
            vm.readerTotal = 50
            vm.readerBaseCompleted = 47
            vm.readerPhase = .finishedBatch
            return vm

        case .testSentences:
            let status = TrainingStatus(trainCount: 50, testCount: 0, testNeeded: 20, place: 50)
            return TrainingViewModel(screen: .testSentences, trainingStatus: status, isSnapshot: true)

        case .training:
            let vm = TrainingViewModel(screen: .training, isSnapshot: true)
            vm.activeStage = .train
            vm.trainingFinished = false
            vm.recordingsCount = 145
            vm.skippedCount = 0
            vm.currentRound = 2
            vm.totalRounds = 3
            vm.secondsLeft = 300 // "about 5 min left"
            vm.testRecordingsCount = 40
            vm.trainingProgress = 0.45
            return vm

        case .better:
            let result = TrainingResult(
                run: "run-snap",
                verdict: .better,
                sentences: 40,
                words: 278,
                wrongNow: 113,
                wrongNew: 70,
                perfectNow: 10,
                perfectNew: 16
            )
            return TrainingViewModel(screen: .result(result), isSnapshot: true)

        case .tooClose:
            let result = TrainingResult(
                run: "run-snap",
                verdict: .tooClose,
                sentences: 40,
                words: 278,
                wrongNow: 63,
                wrongNew: 52,
                perfectNow: 19,
                perfectNew: 20
            )
            return TrainingViewModel(screen: .result(result), isSnapshot: true)

        case .notBetter:
            let result = TrainingResult(
                run: "run-snap",
                verdict: .notBetter,
                sentences: 40,
                words: 278,
                wrongNow: 63,
                wrongNew: 64,
                perfectNow: 19,
                perfectNew: 19
            )
            return TrainingViewModel(screen: .result(result), isSnapshot: true)

        case .notTested:
            let result = TrainingResult(
                run: "run-snap",
                verdict: .untested,
                sentences: 0,
                words: 0,
                wrongNow: 0,
                wrongNew: 0,
                perfectNow: 0,
                perfectNew: 0
            )
            let status = TrainingStatus(trainCount: 50, testCount: 0, testNeeded: 20, place: 50)
            return TrainingViewModel(screen: .result(result), trainingStatus: status, isSnapshot: true)

        case .stopped:
            return TrainingViewModel(
                screen: .stopped(run: "run-snap", roundsDone: 2, rounds: 3, why: "user_stopped"),
                isSnapshot: true
            )
        }
    }
}
