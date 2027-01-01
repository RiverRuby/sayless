import Contract
import Look
import SwiftUI

// MARK: - Root Training Flow View

public struct TrainingFlowView: View {
    @ObservedObject public var viewModel: TrainingViewModel

    public init(viewModel: TrainingViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            switch viewModel.screen {
            case .reader:
                ReaderScreenView(viewModel: viewModel)
            case .testSentences:
                TestSentencesScreenView(viewModel: viewModel)
            case .training:
                TrainingProgressScreenView(viewModel: viewModel)
            case .result(let result):
                TrainingResultScreenView(viewModel: viewModel, result: result)
            case .stopped(let run, let roundsDone, let rounds, let why):
                TrainingStoppedScreenView(
                    viewModel: viewModel,
                    run: run,
                    roundsDone: roundsDone,
                    rounds: rounds,
                    why: why
                )
            }
        }
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .environment(\.colorScheme, .light)
    }
}

// MARK: - 08b / 08c / 08d Sentence Reader

struct ReaderScreenView: View {
    @ObservedObject var viewModel: TrainingViewModel

    var body: some View {
        TrainingSplitPane {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    TrainingHeaderTitle()
                    Spacer()
                    Text("\(viewModel.readerDisplayIndex) of \(viewModel.readerTotal)")
                        .font(.system(size: 16, weight: .regular).monospacedDigit())
                        .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                }

                // 444 x 8 progress bar
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Sayless.color(Sayless.Hex.pinkPale))
                        .frame(width: 444, height: 8)
                    Rectangle()
                        .fill(Sayless.color(Sayless.Hex.berry))
                        .frame(width: 444.0 * CGFloat(viewModel.readerProgressFraction), height: 8)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityLabel("\(viewModel.readerCompletedCount) of \(viewModel.readerTotal) sentences read")
            }
        } middle: {
            VStack(alignment: .leading, spacing: 26) {
                Text(viewModel.readerPromptText)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))

                Text(viewModel.readerLineText)
                    .font(Archivo.font(size: 44, weight: 800, width: 100))
                    .tracking(-1.1)
                    .lineSpacing(3)
                    .foregroundColor(Sayless.color(Sayless.Hex.berry))
                    .frame(minHeight: 99, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    switch viewModel.readerPhase {
                    case .ready, .holding:
                        TrainingTactileKey(
                            label: viewModel.settings.key.lowerDisplayName,
                            symbol: viewModel.settings.key.symbol,
                            width: 200,
                            height: 68,
                            style: .palePink,
                            pressed: viewModel.readerPhase == .holding
                        )
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { _ in
                                    if viewModel.readerPhase == .ready {
                                        viewModel.beginReadHold()
                                    }
                                }
                                .onEnded { _ in
                                    viewModel.endReadHold()
                                }
                        )

                    case .gotIt:
                        Button(action: { viewModel.advanceToNextSentence() }) {
                            TrainingTactileKey(
                                label: "Next",
                                symbol: "↩",
                                width: 200,
                                height: 68,
                                style: .berry,
                                pressed: false
                            )
                        }
                        .buttonStyle(.plain)

                    case .finishedBatch:
                        Button(action: { viewModel.startTrainingFromReaderEnd() }) {
                            TrainingTactileKey(
                                label: viewModel.pendingScoreRunID != nil ? "Score now" : "Start training",
                                symbol: "↩",
                                width: 250,
                                height: 68,
                                style: .berry,
                                pressed: false
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } footer: {
            // Exact gap 32px, padding 0 (matches 08b-read-sentence.json)
            HStack(spacing: 32) {
                Button(action: { viewModel.performReaderSecondaryAction() }) {
                    Text(viewModel.readerSecondaryActionTitle)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Sayless.color(Sayless.Hex.berry))
                        .frame(height: 48)
                }
                .buttonStyle(.plain)

                Button(action: { viewModel.finishReaderLater() }) {
                    Text("Finish later")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Sayless.color(Sayless.Hex.berry))
                        .frame(height: 48)
                }
                .buttonStyle(.plain)
            }
        } right: {
            TrainingCameraView(
                previewImage: viewModel.isSnapshot ? nil : viewModel.previewImage,
                faceOpen: viewModel.isSnapshot ? 1.0 : viewModel.faceSignal.open
            )
        }
    }
}

// MARK: - 40 Test Sentences

struct TestSentencesScreenView: View {
    @ObservedObject var viewModel: TrainingViewModel

    var body: some View {
        let missing = max(1, viewModel.missingTestSentences)
        let trainDisplayCount = max(50, viewModel.trainingStatus.trainCount)
        let testNeeded = max(Sayless.Window.minTestSentences, viewModel.trainingStatus.testNeeded)
        let testHave = min(testNeeded, max(0, viewModel.trainingStatus.testCount))

        TrainingSplitPane {
            TrainingHeaderTitle()
        } middle: {
            VStack(alignment: .leading, spacing: 20) {
                TrainingHeading(text: TrainingWording.testSentencesHeading(missing: missing))
                TrainingBodyText(text: "It never trains on these, so the score is honest. Another day in different light is best, but now works too.")
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton(
                    TrainingWording.readMissingButtonTitle(missing: missing),
                    showReturn: true
                ) {
                    viewModel.readMissingTestSentencesNow()
                }
                SaylessSecondaryButton("Train without a score") {
                    viewModel.trainWithoutScore()
                }
            }
        } right: {
            VStack(alignment: .leading, spacing: 44) {
                VStack(alignment: .leading, spacing: 14) {
                    TrainingSquareGrid(
                        total: 50,
                        filledCount: 50,
                        fillColor: Sayless.color(Sayless.Hex.pink),
                        outlineColor: Sayless.color(Sayless.Hex.pink)
                    )
                    (
                        Text("\(trainDisplayCount)")
                            .fontWeight(.semibold)
                        + Text(" to learn from")
                    )
                    .font(.system(size: 17, weight: .regular))
                    .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 14) {
                    TrainingSquareGrid(
                        total: testNeeded,
                        filledCount: testHave,
                        fillColor: Sayless.color(Sayless.Hex.pink),
                        outlineColor: Sayless.color(Sayless.Hex.pink)
                    )
                    (
                        Text("\(testNeeded)")
                            .fontWeight(.semibold)
                        + Text(" kept apart for the test")
                    )
                    .font(.system(size: 17, weight: .regular))
                    .foregroundColor(.white)
                }
            }
        }
    }
}

// MARK: - 41 Training Progress

struct TrainingProgressScreenView: View {
    @ObservedObject var viewModel: TrainingViewModel

    private var stageRank: Int {
        if viewModel.trainingFinished { return 3 }
        switch viewModel.activeStage {
        case .check: return 0
        case .train: return 1
        case .test: return 2
        }
    }

    var body: some View {
        let rank = stageRank
        let finished = viewModel.trainingFinished

        TrainingSplitPane {
            TrainingHeaderTitle()
        } middle: {
            VStack(alignment: .leading, spacing: 20) {
                TrainingHeading(text: finished ? "Training finished" : "Training on this Mac")
                TrainingBodyText(
                    text: finished
                        ? "Nothing has changed yet. You choose which one to use."
                        : "You can close this and keep using sayless. The menu bar tells you when it’s done."
                )

                VStack(spacing: 0) {
                    stepRow(
                        state: stepVisualState(for: 0, rank: rank),
                        text: TrainingWording.checkedRecordingsText(
                            count: viewModel.recordingsCount,
                            skipped: viewModel.skippedCount,
                            finished: rank > 0
                        ),
                        side: ""
                    )

                    stepRow(
                        state: stepVisualState(for: 1, rank: rank),
                        text: rank == 1
                            ? "Training, round \(viewModel.currentRound) of \(viewModel.totalRounds)"
                            : (rank > 1 ? "Trained for \(viewModel.totalRounds) rounds" : "Training, \(viewModel.totalRounds) rounds"),
                        side: rank == 1 ? TrainingWording.timeLeftText(secondsLeft: viewModel.secondsLeft) : ""
                    )

                    stepRow(
                        state: stepVisualState(for: 2, rank: rank),
                        text: viewModel.testRecordingsCount == 0
                            ? "No test sentences yet"
                            : (rank > 2
                                ? "Tested on \(viewModel.testRecordingsCount) new sentences"
                                : "Testing on \(viewModel.testRecordingsCount) sentences it hasn’t seen"),
                        side: rank == 2 ? "almost done" : ""
                    )
                }
                .padding(.top, 4)
            }
        } footer: {
            HStack(spacing: 4) {
                if finished {
                    SaylessPrimaryButton("See how it did", showReturn: true) {
                        viewModel.seeHowItDid()
                    }
                } else {
                    SaylessPrimaryButton("Carry on while it trains", showReturn: false) {
                        viewModel.carryOnWhileTraining()
                    }
                    SaylessSecondaryButton("Stop") {
                        viewModel.stopTraining()
                    }
                }
            }
        } right: {
            SaylessMark(
                top: finished ? 1.0 : 0.3,
                line: CGFloat(finished ? 1.0 : viewModel.trainingProgress),
                trackOpacity: 0.22,
                color: Sayless.color(Sayless.Hex.pink)
            )
            .frame(width: Sayless.Window.trainingLogoSize, height: Sayless.Window.trainingLogoSize)
            .accessibilityLabel(
                finished ? "Training finished" : "Training, \(Int(round(viewModel.trainingProgress * 100))) percent done"
            )
        }
    }

    private func stepVisualState(for index: Int, rank: Int) -> TrainingStepVisualState {
        if rank > index { return .done }
        if rank == index { return .active }
        return .pending
    }

    private func stepRow(state: TrainingStepVisualState, text: String, side: String) -> some View {
        let weight: Font.Weight = (state == .active) ? .semibold : .regular
        let color: Color = (state == .pending)
            ? Sayless.color(Sayless.Hex.menuTime)
            : Sayless.color(Sayless.Hex.ink)

        return VStack(spacing: 0) {
            Rectangle()
                .fill(Sayless.color(Sayless.Hex.stepOff))
                .frame(height: 1)

            HStack(spacing: 14) {
                TrainingStepCircle(state: state)
                Text(text)
                    .font(.system(size: 17, weight: weight))
                    .foregroundColor(color)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !side.isEmpty {
                    Text(side)
                        .font(.system(size: 15, weight: .regular).monospacedDigit())
                        .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                }
            }
            .padding(.vertical, 14)
        }
    }
}

// MARK: - 42 Better / 43 Too Close / 44 Not Better / 45 Not Tested

struct TrainingResultScreenView: View {
    @ObservedObject var viewModel: TrainingViewModel
    let result: TrainingResult

    private var titleText: String {
        switch result.verdict {
        case .better: return "It got better"
        case .tooClose: return "Too close to call"
        case .notBetter: return "This one isn’t better"
        case .untested: return "Trained, but\nnot tested"
        }
    }

    private var subtitleText: String {
        let missing = max(1, viewModel.missingTestSentences)
        switch result.verdict {
        case .better:
            return "Both read the same \(result.sentences) sentences. Neither had seen them before."
        case .tooClose:
            return "The difference is too small to trust. Read some more, then train again."
        case .notBetter:
            return "Both read the same \(result.sentences) sentences. Your recordings are saved for next time."
        case .untested:
            return "Read \(missing) sentences it hasn’t seen, and sayless can tell you if it’s better."
        }
    }

    private var primaryTitle: String {
        switch result.verdict {
        case .better: return "Use the new one"
        case .tooClose, .notBetter: return "Keep the old one"
        case .untested: return TrainingWording.readMissingButtonTitle(missing: max(1, viewModel.missingTestSentences))
        }
    }

    private var secondaryTitle: String {
        switch result.verdict {
        case .better: return "Keep the old one"
        case .tooClose: return "Use the new one"
        case .notBetter: return "Use it anyway"
        case .untested: return "Keep the old one for now"
        }
    }

    var body: some View {
        let testNeeded = max(Sayless.Window.minTestSentences, viewModel.trainingStatus.testNeeded)
        let testHave = min(testNeeded, max(0, viewModel.trainingStatus.testCount))

        TrainingSplitPane {
            TrainingHeaderTitle()
        } middle: {
            VStack(alignment: .leading, spacing: 20) {
                TrainingHeading(text: titleText)
                TrainingBodyText(text: subtitleText)
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton(primaryTitle, showReturn: true) {
                    performPrimary()
                }
                SaylessSecondaryButton(secondaryTitle) {
                    performSecondary()
                }
            }
        } right: {
            if result.verdict == .untested {
                VStack(alignment: .leading, spacing: 14) {
                    TrainingSquareGrid(
                        total: testNeeded,
                        filledCount: testHave,
                        fillColor: Sayless.color(Sayless.Hex.pink),
                        outlineColor: Sayless.color(Sayless.Hex.barOld)
                    )
                    Text(TrainingWording.untestedCountCaption(testCount: testHave, testNeeded: testNeeded))
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
                }
            } else {
                TrainingScoreComparisonChart(result: result)
            }
        }
    }

    private func performPrimary() {
        switch result.verdict {
        case .better:
            viewModel.useNewModel(run: result.run)
        case .tooClose, .notBetter:
            viewModel.keepOldModel(run: result.run)
        case .untested:
            viewModel.readTestSentencesForUntestedRun(run: result.run)
        }
    }

    private func performSecondary() {
        switch result.verdict {
        case .better, .untested:
            viewModel.keepOldModel(run: result.run)
        case .tooClose, .notBetter:
            viewModel.useNewModel(run: result.run)
        }
    }
}

// MARK: - 46 Stopped

struct TrainingStoppedScreenView: View {
    @ObservedObject var viewModel: TrainingViewModel
    let run: String
    let roundsDone: Int
    let rounds: Int
    let why: String?

    var body: some View {
        TrainingSplitPane {
            TrainingHeaderTitle()
        } middle: {
            VStack(alignment: .leading, spacing: 20) {
                TrainingHeading(text: "Training stopped")
                TrainingBodyText(text: TrainingWording.stoppedBodyText(roundsDone: roundsDone, rounds: rounds, why: why))
            }
        } footer: {
            HStack(spacing: 4) {
                if roundsDone > 0 {
                    SaylessPrimaryButton("Carry on", showReturn: true) {
                        viewModel.carryOnStoppedRun(run: run)
                    }
                    SaylessSecondaryButton("Start over") {
                        viewModel.startOverTraining()
                    }
                    SaylessSecondaryButton("Not now") {
                        viewModel.dismissStoppedScreen()
                    }
                } else {
                    SaylessPrimaryButton("Start over", showReturn: true) {
                        viewModel.startOverTraining()
                    }
                    SaylessSecondaryButton("Not now") {
                        viewModel.dismissStoppedScreen()
                    }
                }
            }
        } right: {
            SaylessMark(
                top: 1.0,
                line: 1.0,
                trackOpacity: 0.22,
                color: Sayless.color(Sayless.Hex.needsYouOnDark)
            )
            .frame(width: Sayless.Window.trainingLogoSize, height: Sayless.Window.trainingLogoSize)
            .accessibilityLabel("The whole logo is hot pink")
        }
    }
}
