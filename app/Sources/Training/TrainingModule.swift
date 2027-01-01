import Contract
import Look
import SwiftUI

/// Snapshot-renderable reader & training screen identifiers (`08b`–`08d`, `40`–`46`).
public enum TrainingSnapshotState: String, CaseIterable {
    case readSentence = "08b-read-sentence"
    case next = "08c-next"
    case startTraining = "08d-start-training"
    case testSentences = "40-test-sentences"
    case training = "41-training"
    case better = "42-better"
    case tooClose = "43-too-close"
    case notBetter = "44-not-better"
    case notTested = "45-not-tested"
    case stopped = "46-stopped"
}

/// Static snapshot preview view for all 10 reader & training screens (`08b`–`08d`, `40`–`46`).
public struct TrainingPreviewView: View {
    public let state: TrainingSnapshotState
    @StateObject private var viewModel: TrainingViewModel

    @MainActor
    public init(state: TrainingSnapshotState) {
        self.state = state
        _viewModel = StateObject(wrappedValue: TrainingViewModel.snapshotModel(for: state))
    }

    public var body: some View {
        TrainingFlowView(viewModel: viewModel)
    }
}
