import Contract
import Look
import SwiftUI

/// Snapshot-renderable menu state identifiers used by `--show` and `--snapshot`.
public enum MenuSnapshotState: String, CaseIterable {
    case menuDrafts = "menu-drafts"
    case menuAllDrafts = "menu-all-drafts"
    case menuSettings = "menu-settings"
    case menuCameraOff = "menu-camera-off"
    case menuTraining = "menu-training"
    case menuTrainingFinished = "menu-training-finished"
    case menuGoBack = "menu-go-back"
}

/// Deterministic preview wrapper used by `SnapshotRunner` for `--show` and `--snapshot`.
public struct MenuPreviewView: View {
    public let state: MenuSnapshotState
    @StateObject private var viewModel: MenuViewModel

    @MainActor
    public init(state: MenuSnapshotState) {
        self.state = state
        _viewModel = StateObject(wrappedValue: MenuViewModel.snapshot(state))
    }

    public var body: some View {
        MenuView(viewModel: viewModel)
    }
}
