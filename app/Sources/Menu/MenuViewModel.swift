import Combine
import Contract
import Foundation
import Look

/// Active view inside the menu panel.
public enum MenuRoute: Equatable, Sendable {
    case drafts
    case allDrafts
    case settings

    public var isDraftsTab: Bool {
        switch self {
        case .drafts, .allDrafts: return true
        case .settings: return false
        }
    }
}

/// Top header status for the menu panel.
public enum MenuHeaderStatus: Equatable, Sendable {
    case ready
    case cameraOff
    /// Per SPEC "Not designed yet": same layout as "Camera is off".
    case missingPermission(title: String = "Typing is off", buttonTitle: String = "Allow")
    case training(round: Int, totalRounds: Int, progress: Double)
    case trainingFinished
}

/// Rendered item for a single draft card.
public struct MenuDraftRowItem: Identifiable, Equatable {
    public let id: String
    public let text: String
    public let timeLabel: String
    public let isCopied: Bool

    public init(id: String, text: String, timeLabel: String, isCopied: Bool) {
        self.id = id
        self.text = text
        self.timeLabel = timeLabel
        self.isCopied = isCopied
    }
}

/// View model driving `MenuView`, shared by the live app and deterministic snapshots.
@MainActor
public final class MenuViewModel: ObservableObject {
    @Published public var route: MenuRoute
    @Published public var headerStatus: MenuHeaderStatus
    @Published public var searchQuery: String = ""
    @Published public var copiedDraftID: String?
    @Published public var settings: AppSettings
    @Published public var cameras: [CameraDeviceInfo]
    @Published public var permissions: PermissionStatus
    @Published public var trainingSubtitleOverride: String?
    @Published public var canGoBack: Bool
    @Published public var trainedDateLabel: String
    @Published public private(set) var drafts: [DraftEntry]

    /// Optional per-draft time label overrides (used for deterministic snapshots).
    private var timeLabelOverrides: [String: String]
    private var draftStore: DraftStore?
    private var settingsStore: SettingsStore?
    private var cancellables: Set<AnyCancellable> = []
    private var copiedClearTask: Task<Void, Never>?
    private let now: () -> Date
    private let copiedResetDelay: TimeInterval

    // MARK: - Action Callbacks

    public var onTurnCameraOn: (() -> Void)?
    public var onFixMissingPermission: (() -> Void)?
    public var onSeeTrainingResult: (() -> Void)?
    public var onOpenTraining: (() -> Void)?
    public var onGoBackToPreviousModel: (() -> Void)?
    public var onOpenPermissionsSettings: (() -> Void)?
    public var onShowDataFolder: (() -> Void)?
    public var onRestartOnboarding: (() -> Void)?
    public var onQuit: (() -> Void)?
    public var onSettingsChanged: ((AppSettings) -> Void)?
    public var onSearchFocusChanged: ((Bool) -> Void)?
    public var onRequestClose: (() -> Void)?
    public var onCopyFallback: ((String) -> Void)?

    public init(
        route: MenuRoute = .drafts,
        headerStatus: MenuHeaderStatus = .ready,
        draftStore: DraftStore? = nil,
        settingsStore: SettingsStore? = nil,
        initialDrafts: [DraftEntry] = [],
        timeLabelOverrides: [String: String] = [:],
        settings: AppSettings = AppSettings(),
        cameras: [CameraDeviceInfo] = [CameraDeviceInfo(id: "builtin", name: "Built-in camera", index: 0)],
        permissions: PermissionStatus = PermissionStatus(),
        trainingSubtitleOverride: String? = nil,
        canGoBack: Bool = false,
        trainedDateLabel: String = "Trained today",
        now: @escaping () -> Date = Date.init,
        copiedResetDelay: TimeInterval = Sayless.Time.copiedTick
    ) {
        self.route = route
        self.headerStatus = headerStatus
        self.draftStore = draftStore
        self.settingsStore = settingsStore
        self.drafts = draftStore?.drafts ?? initialDrafts
        self.timeLabelOverrides = timeLabelOverrides
        self.settings = settingsStore?.settings ?? settings
        self.cameras = cameras
        self.permissions = permissions
        self.trainingSubtitleOverride = trainingSubtitleOverride
        self.canGoBack = canGoBack
        self.trainedDateLabel = trainedDateLabel
        self.now = now
        self.copiedResetDelay = copiedResetDelay

        if let draftStore {
            draftStore.$drafts
                .receive(on: RunLoop.main)
                .sink { [weak self] updated in
                    self?.drafts = updated
                }
                .store(in: &cancellables)
        }
        if let settingsStore {
            settingsStore.$settings
                .receive(on: RunLoop.main)
                .sink { [weak self] updated in
                    guard let self, self.settings != updated else { return }
                    self.settings = updated
                }
                .store(in: &cancellables)
        }
    }

    deinit {
        copiedClearTask?.cancel()
    }

    // MARK: - Computed Display Data

    public var visibleDraftRows: [MenuDraftRowItem] {
        let source: [DraftEntry]
        switch route {
        case .drafts:
            source = Array(drafts.prefix(3))
        case .allDrafts:
            let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                source = drafts
            } else {
                source = drafts.filter { $0.text.localizedCaseInsensitiveContains(trimmed) }
            }
        case .settings:
            source = []
        }

        let currentNow = now()
        return source.map { entry in
            let isCopied = copiedDraftID == entry.id
            let timeText: String
            if isCopied {
                timeText = "Copied"
            } else if let override = timeLabelOverrides[entry.id] {
                timeText = override
            } else {
                timeText = DraftStore.formatTimestamp(entry.createdAt, relativeTo: currentNow)
            }
            return MenuDraftRowItem(
                id: entry.id,
                text: entry.text,
                timeLabel: timeText,
                isCopied: isCopied
            )
        }
    }

    public var emptyDraftsText: String {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "No drafts yet" : "No drafts match"
    }

    public var draftsCountLabel: String {
        DraftStore.countLabel(for: drafts.count)
    }

    public var trainingSubtitle: String {
        if let override = trainingSubtitleOverride {
            return override
        }
        switch headerStatus {
        case .training(let round, let total, _):
            return "Round \(round) of \(total), working out how long"
        default:
            return "Read sentences, get fewer mistakes"
        }
    }

    public var selectedCameraName: String {
        if let selectedID = settings.cameraID,
           let match = cameras.first(where: { $0.id == selectedID }) {
            return match.name
        }
        return cameras.first?.name ?? "Built-in camera"
    }

    public var permissionsLabel: String {
        permissions.allAllowed ? "All allowed" : permissions.missingSummary
    }

    // MARK: - Navigation & Actions

    public func selectDraftsTab() {
        searchQuery = ""
        route = .drafts
        onSearchFocusChanged?(false)
    }

    public func selectSettingsTab() {
        searchQuery = ""
        route = .settings
        onSearchFocusChanged?(false)
    }

    public func openAllDrafts() {
        searchQuery = ""
        route = .allDrafts
    }

    public func copyDraft(id: String) {
        if let draftStore {
            guard draftStore.copy(id: id) != nil else { return }
        } else if let entry = drafts.first(where: { $0.id == id }) {
            if let onCopyFallback {
                onCopyFallback(entry.text)
            } else {
                DraftStore.defaultCopyToPasteboard(entry.text)
            }
        } else {
            return
        }

        copiedDraftID = id
        copiedClearTask?.cancel()
        let delayNanos = UInt64(max(0, copiedResetDelay) * 1_000_000_000)
        copiedClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled else { return }
            self?.copiedDraftID = nil
        }
    }

    public func clearAllDrafts() {
        copiedDraftID = nil
        copiedClearTask?.cancel()
        if let draftStore {
            draftStore.clearAll()
        } else {
            drafts = []
        }
    }

    // MARK: - Settings Mutations

    public func setPlacement(_ placement: HudPlacement) {
        applySettingsChange { $0.placement = placement }
    }

    public func setAfterRelease(_ mode: AfterReleaseMode) {
        applySettingsChange { $0.afterRelease = mode }
    }

    public func setProfile(_ profile: ModelProfile) {
        applySettingsChange { $0.profile = profile }
    }

    public func selectKey(_ key: DictationKey) {
        applySettingsChange { $0.key = key }
    }

    public func cycleKey() {
        selectKey(settings.key.next())
    }

    public func selectCamera(id: String) {
        applySettingsChange { $0.cameraID = id }
    }

    public func setOpenAtLogin(_ enabled: Bool) {
        applySettingsChange { $0.openAtLogin = enabled }
    }

    private func applySettingsChange(_ mutate: (inout AppSettings) -> Void) {
        var next = settings
        mutate(&next)
        guard next != settings else { return }
        settings = next
        if let settingsStore {
            settingsStore.settings = next
        }
        onSettingsChanged?(next)
    }

    // MARK: - Training / Status Updates

    public func updateTrainingProgress(round: Int, totalRounds: Int, progress: Double, secondsLeft: Double?) {
        headerStatus = .training(round: round, totalRounds: totalRounds, progress: progress)
        if let secondsLeft {
            let mins = max(1, Int((secondsLeft / 60.0).rounded()))
            trainingSubtitleOverride = "Round \(round) of \(totalRounds), about \(mins) min left"
        } else {
            trainingSubtitleOverride = "Round \(round) of \(totalRounds), working out how long"
        }
    }

    public func applyTrainingStatus(_ status: TrainingStatus) {
        canGoBack = status.canGoBack
        if let trainedOn = status.trainedOn, !trainedOn.isEmpty {
            trainedDateLabel = Self.formatTrainedDateLabel(trainedOn)
        } else {
            trainedDateLabel = "Trained today"
        }
        if status.unseen != nil {
            headerStatus = .trainingFinished
            trainingSubtitleOverride = nil
        }
    }

    /// Formats ISO `"YYYY-MM-DD"` dates from `reader.py` into `"Trained today"`,
    /// `"Trained yesterday"`, or `"Trained Apr 12"`, leaving pre-formatted labels intact.
    nonisolated public static func formatTrainedDateLabel(_ raw: String, now: Date = Date()) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Trained today" }
        if trimmed.lowercased().hasPrefix("trained ") {
            return trimmed
        }
        let iso = DateFormatter()
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.calendar = Calendar(identifier: .gregorian)
        iso.dateFormat = "yyyy-MM-dd"
        guard let parsed = iso.date(from: trimmed) else {
            return "Trained \(trimmed)"
        }
        let cal = Calendar.current
        if cal.isDate(parsed, inSameDayAs: now) {
            return "Trained today"
        }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(parsed, inSameDayAs: yesterday) {
            return "Trained yesterday"
        }
        let pretty = DateFormatter()
        pretty.locale = Locale(identifier: "en_US")
        pretty.dateFormat = "MMM d"
        return "Trained \(pretty.string(from: parsed))"
    }

    // MARK: - Snapshot Factory

    public static func snapshot(_ state: MenuSnapshotState) -> MenuViewModel {
        let prototypeDrafts: [(String, String, String)] = [
            ("d0", "Can we move the sync to Thursday? I want to finish the eval first.", "2 min ago"),
            ("d1", "The demo works offline now, so I will record a clean take tonight.", "9 min ago"),
            ("d2", "Write a test for clips where the camera loses my face.", "14 min ago"),
            ("d3", "Then we can post the numbers together.", "11:52 AM"),
            ("d4", "Nobody in the office will hear a thing.", "11:20 AM"),
            ("d5", "Rerun the adapter on the clips it has never seen.", "10:04 AM"),
        ]
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = prototypeDrafts.enumerated().map { idx, item in
            DraftEntry(id: item.0, text: item.1, createdAt: baseDate.addingTimeInterval(Double(-idx * 600)))
        }
        let overrides = Dictionary(uniqueKeysWithValues: prototypeDrafts.map { ($0.0, $0.2) })

        let defaultSettings = AppSettings(
            placement: .right,
            afterRelease: .review,
            profile: .faster,
            key: .rightShift,
            cameraID: "builtin",
            openAtLogin: true,
            onboardingComplete: true
        )

        switch state {
        case .menuDrafts:
            return MenuViewModel(
                route: .drafts,
                headerStatus: .ready,
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings
            )
        case .menuAllDrafts:
            return MenuViewModel(
                route: .allDrafts,
                headerStatus: .ready,
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings
            )
        case .menuSettings:
            return MenuViewModel(
                route: .settings,
                headerStatus: .ready,
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings
            )
        case .menuCameraOff:
            return MenuViewModel(
                route: .drafts,
                headerStatus: .cameraOff,
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings
            )
        case .menuTraining:
            return MenuViewModel(
                route: .settings,
                headerStatus: .training(round: 2, totalRounds: 3, progress: 9.0 / 16.0),
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings,
                trainingSubtitleOverride: "Round 2 of 3, about 5 min left"
            )
        case .menuTrainingFinished:
            return MenuViewModel(
                route: .drafts,
                headerStatus: .trainingFinished,
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings
            )
        case .menuGoBack:
            return MenuViewModel(
                route: .settings,
                headerStatus: .ready,
                initialDrafts: entries,
                timeLabelOverrides: overrides,
                settings: defaultSettings,
                canGoBack: true,
                trainedDateLabel: "Trained today"
            )
        }
    }
}
