import Contract
import Look
import State
import SwiftUI

/// Snapshot-renderable HUD state identifiers used by `--show` and `--snapshot`.
public enum HUDSnapshotState: String, CaseIterable {
    case tileListening = "tile-listening"
    case cardRightTalking = "card-right-talking"
    case cardRightDraft = "card-right-draft"
    case cardRightEdit = "card-right-edit"
    case cardRightChanged = "card-right-changed"
    case cardLeftDraft = "card-left-draft"
    case barDraft = "bar-draft"
    case barEdit = "bar-edit"
    case toastInserted = "toast-inserted"
    case toastCantSeeYou = "toast-cant-see-you"
}

/// Renders any `HUDSnapshotState` using the live `HUDView` and exact prototype copy.
@MainActor
public struct HUDPreviewView: View {
    public let state: HUDSnapshotState
    @StateObject private var viewModel: HUDViewModel

    public init(state: HUDSnapshotState) {
        self.state = state
        _viewModel = StateObject(wrappedValue: HUDViewModel.snapshotModel(for: state))
    }

    public var body: some View {
        HUDView(viewModel: viewModel, allowAutoFocus: false)
    }
}
