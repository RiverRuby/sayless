import Contract
import Look
import SwiftUI

/// Snapshot-renderable onboarding screen identifiers (`01` through `09`).
public enum SetupSnapshotState: String, CaseIterable {
    case opener = "01-opener"
    case holdToTest = "02-hold-to-test"
    case camera = "03-camera"
    case cameraBlocked = "03b-camera-blocked"
    case typing = "04-typing"
    case getInFrame = "05-get-in-frame"
    case firstTry = "06-first-try"
    case pickASpot = "07-pick-a-spot"
    case teach = "08-teach"
    case done = "09-done"
}

/// Static snapshot preview view for all 10 onboarding screens (`01` through `09`).
public struct SetupPreviewView: View {
    public let state: SetupSnapshotState
    @StateObject private var viewModel: SetupViewModel

    @MainActor
    public init(state: SetupSnapshotState) {
        self.state = state
        _viewModel = StateObject(wrappedValue: SetupViewModel.snapshotModel(for: state))
    }

    public var body: some View {
        SetupFlowView(viewModel: viewModel)
    }
}
