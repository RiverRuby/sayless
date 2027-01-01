import AppKit
import Combine
import Contract
import Foundation
import Look

/// Every step in the 9-step onboarding flow (plus the camera-blocked branch `03b`).
public enum SetupStep: String, CaseIterable, Equatable, Sendable {
    case opener
    case holdToTest
    case camera
    case cameraBlocked
    case typing
    case getInFrame
    case firstTry
    case pickASpot
    case teach
    case done

    public var stepNumber: Int {
        switch self {
        case .opener: return 1
        case .holdToTest: return 2
        case .camera, .cameraBlocked: return 3
        case .typing: return 4
        case .getInFrame: return 5
        case .firstTry: return 6
        case .pickASpot: return 7
        case .teach: return 8
        case .done: return 9
        }
    }
}

/// Interactive sub-step for screen `06-first-try`.
public enum FirstTryPhase: Equatable, Sendable {
    case hold
    case confirmReturn
    case done
}

/// Drives the interactive 9-step onboarding flow (`01` through `09`).
@MainActor
public final class SetupViewModel: ObservableObject {
    public static let firstTrySentence = "Nobody can hear me type this."
    public static let firstTryWords = ["Nobody", "can", "hear", "me", "type", "this."]

    @Published public var step: SetupStep
    @Published public var settings: AppSettings
    @Published public var permissions: PermissionStatus

    // Screen 02: Hold to test
    @Published public var testKeyHeld: Bool = false
    @Published public var testKeyProgress: Double = 0
    @Published public var testKeyDone: Bool = false
    @Published public var testKeyShort: Bool = false

    // Screen 05: Get in frame
    @Published public var faceSignal: FaceSignal
    @Published public var previewImage: NSImage?
    @Published public var previewFrameCount: Int = 0

    // Screen 06: First try
    @Published public var firstTryPhase: FirstTryPhase = .hold
    @Published public var firstTryHeld: Bool = false
    @Published public var firstTryLitWords: Int = 0
    @Published public var firstTryDraftText: String?

    // Animation control (false during static snapshot rendering)
    public let isSnapshot: Bool

    // Dependencies & callbacks
    private weak var engine: (any EngineClientProtocol)?
    public var onSaveSettings: ((AppSettings) -> Void)?
    public var onRequestCameraAccess: ((@escaping (Bool) -> Void) -> Void)?
    public var onOpenCameraSettings: (() -> Void)?
    public var onOpenInputMonitoringSettings: (() -> Void)?
    public var onOpenAccessibilitySettings: (() -> Void)?
    public var onOpenTrainingReader: (() -> Void)?
    public var onOpenTrainingReaderWithCount: ((Int) -> Void)?
    public var onFinish: (() -> Void)?

    private var keyHoldTimer: Timer?
    private var keyHoldStart: Date?
    private var firstTryWordTimer: Timer?
    private var activeHoldID: String?
    private var holdCounter: Int = 0

    public init(
        step: SetupStep = .opener,
        settings: AppSettings = AppSettings(),
        permissions: PermissionStatus = PermissionStatus(camera: false, inputMonitoring: false, accessibility: false),
        faceSignal: FaceSignal = FaceSignal(seen: false, open: 0, steady: false, distance: .ok, light: .ok),
        engine: (any EngineClientProtocol)? = nil,
        isSnapshot: Bool = false
    ) {
        self.step = step
        self.settings = settings
        self.permissions = permissions
        self.faceSignal = faceSignal
        self.engine = engine
        self.isSnapshot = isSnapshot
    }

    deinit {
        keyHoldTimer?.invalidate()
        firstTryWordTimer?.invalidate()
    }

    // MARK: - Live Checks (Screen 05)

    public var isFaceFound: Bool {
        faceSignal.seen
    }

    public var isDistanceAndLightOK: Bool {
        faceSignal.seen && faceSignal.light == .ok && faceSignal.distance == .ok
    }

    public var isNothingInTheWay: Bool {
        faceSignal.seen && faceSignal.steady
    }

    // MARK: - Navigation

    public func goTo(_ next: SetupStep) {
        let previous = step
        guard previous != next else { return }

        if previous == .getInFrame {
            engine?.send(.preview(on: false))
        }
        if previous == .holdToTest {
            cancelKeyHoldTimer()
        }
        if previous == .firstTry {
            cancelFirstTryTimer()
        }

        step = next

        if next == .getInFrame {
            engine?.send(.preview(on: true))
        }
    }

    public func beginSetup() {
        goTo(.holdToTest)
    }

    public func continueFromKeyTest() {
        persistSettings()
        goTo(.camera)
    }

    public func allowCamera() {
        if let onRequestCameraAccess {
            onRequestCameraAccess { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    self.permissions.camera = granted
                    if granted {
                        // AppCoordinator's onRequestCameraAccess already started the preferred built-in camera.
                        self.goTo(.typing)
                    } else {
                        self.goTo(.cameraBlocked)
                    }
                }
            }
        } else {
            if permissions.camera {
                engine?.send(.camera(on: true, device: settings.cameraID))
                goTo(.typing)
            } else {
                goTo(.cameraBlocked)
            }
        }
    }

    public func openCameraSettings() {
        onOpenCameraSettings?()
    }

    public func skipBlockedCamera() {
        goTo(.typing)
    }

    public func openInputMonitoringSettings() {
        onOpenInputMonitoringSettings?()
    }

    public func openAccessibilitySettings() {
        onOpenAccessibilitySettings?()
    }

    public func continueFromTyping() {
        goTo(.getInFrame)
    }

    public func continueFromFrame() {
        goTo(.firstTry)
    }

    public func continueFromFirstTry() {
        goTo(.pickASpot)
    }

    public func selectPlacement(_ placement: HudPlacement) {
        settings.placement = placement
        persistSettings()
    }

    public func continueFromPickASpot() {
        persistSettings()
        goTo(.teach)
    }

    public func startReadingFromTeach(count: Int = 50) {
        if let onOpenTrainingReaderWithCount {
            onOpenTrainingReaderWithCount(count)
        } else {
            onOpenTrainingReader?()
        }
    }

    public func skipTeachForLater() {
        goTo(.done)
    }

    public func finishOnboarding() {
        settings.onboardingComplete = true
        persistSettings()
        onFinish?()
    }

    public func updatePermissions(_ status: PermissionStatus) {
        permissions = status
        if step == .cameraBlocked && status.camera {
            engine?.send(.camera(on: true, device: settings.cameraID))
            goTo(.typing)
        }
    }

    // MARK: - Screen 02: Hold-to-test key logic

    public func beginKeyTestHold(key: DictationKey, now: Date = Date()) {
        if testKeyHeld { return }
        if settings.key != key {
            settings.key = key
            persistSettings()
        }
        testKeyHeld = true
        testKeyProgress = 0
        testKeyDone = false
        testKeyShort = false
        keyHoldStart = now

        guard !isSnapshot else { return }
        keyHoldTimer?.invalidate()
        keyHoldTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickKeyTestHold()
            }
        }
    }

    public func tickKeyTestHold(now: Date = Date()) {
        guard testKeyHeld, let start = keyHoldStart else { return }
        let elapsed = now.timeIntervalSince(start)
        let progress = min(1.0, max(0.0, elapsed / Sayless.Time.keyTestHold))
        if elapsed >= Sayless.Time.keyTestHold - 1e-6 || progress >= 1.0 - 1e-6 {
            testKeyProgress = 1.0
            testKeyDone = true
            keyHoldTimer?.invalidate()
            keyHoldTimer = nil
        } else {
            testKeyProgress = progress
        }
    }

    public func endKeyTestHold() {
        guard testKeyHeld else { return }
        cancelKeyHoldTimer()
        testKeyHeld = false
        if testKeyDone {
            testKeyProgress = 1.0
            testKeyShort = false
        } else {
            testKeyProgress = 0
            testKeyShort = true
        }
    }

    private func cancelKeyHoldTimer() {
        keyHoldTimer?.invalidate()
        keyHoldTimer = nil
        keyHoldStart = nil
    }

    // MARK: - Screen 06: First try logic

    public func beginFirstTryHold() {
        guard !firstTryHeld else { return }
        cancelFirstTryTimer()
        firstTryHeld = true
        firstTryLitWords = 0
        firstTryPhase = .hold
        firstTryDraftText = nil

        holdCounter += 1
        let hid = "setup-try-\(holdCounter)"
        activeHoldID = hid
        engine?.send(.holdStart(hold: hid, purpose: .dictate, sentence: nil, sentenceID: nil, split: nil))

        if engine == nil && !isSnapshot {
            firstTryWordTimer = Timer.scheduledTimer(withTimeInterval: 0.33, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.firstTryHeld else { return }
                    self.firstTryLitWords = min(Self.firstTryWords.count, self.firstTryLitWords + 1)
                }
            }
        }
    }

    public func endFirstTryHold() {
        guard firstTryHeld else { return }
        cancelFirstTryTimer()
        firstTryHeld = false

        if let hid = activeHoldID, engine != nil {
            engine?.send(.holdEnd(hold: hid))
            // Wait for engine `.draft` or `.nothing` response
            return
        }

        if firstTryLitWords >= Self.firstTryWords.count {
            firstTryPhase = .confirmReturn
        } else {
            firstTryLitWords = 0
        }
    }

    public func confirmFirstTryReturn() {
        guard firstTryPhase == .confirmReturn else { return }
        firstTryPhase = .done
    }

    private func cancelFirstTryTimer() {
        firstTryWordTimer?.invalidate()
        firstTryWordTimer = nil
    }

    // MARK: - Engine message handling

    public func handleEngineMessage(_ message: EngineToApp) {
        switch message {
        case .camera(let state, _):
            if state == .on {
                permissions.camera = true
                if step == .cameraBlocked {
                    goTo(.typing)
                }
            } else if state == .refused {
                permissions.camera = false
                if step == .camera {
                    goTo(.cameraBlocked)
                }
            }
        case .face(let signal):
            faceSignal = signal
        case .picture(let jpegBase64):
            previewFrameCount += 1
            if let data = Data(base64Encoded: jpegBase64), let image = NSImage(data: data) {
                previewImage = image
            }
        case .guess(let hold, _, let text):
            guard step == .firstTry, hold == activeHoldID else { return }
            let wordCount = text.split(separator: " ").count
            firstTryLitWords = min(Self.firstTryWords.count, max(firstTryLitWords, wordCount))
        case .sentence(let hold, _, let text):
            guard step == .firstTry, hold == activeHoldID else { return }
            let wordCount = text.split(separator: " ").count
            firstTryLitWords = min(Self.firstTryWords.count, max(firstTryLitWords, wordCount))
        case .draft(let hold, let sentences, _):
            guard step == .firstTry, hold == activeHoldID else { return }
            firstTryHeld = false
            firstTryLitWords = Self.firstTryWords.count
            firstTryDraftText = sentences.joined(separator: " ")
            firstTryPhase = .confirmReturn
            activeHoldID = nil
        case .nothing(let hold, _):
            guard step == .firstTry, hold == activeHoldID else { return }
            firstTryHeld = false
            firstTryLitWords = 0
            firstTryPhase = .hold
            activeHoldID = nil
        default:
            break
        }
    }

    private func persistSettings() {
        onSaveSettings?(settings)
    }

    // MARK: - Snapshot factory

    public static func snapshotModel(for state: SetupSnapshotState) -> SetupViewModel {
        switch state {
        case .opener:
            return SetupViewModel(step: .opener, isSnapshot: true)
        case .holdToTest:
            return SetupViewModel(step: .holdToTest, isSnapshot: true)
        case .camera:
            return SetupViewModel(step: .camera, isSnapshot: true)
        case .cameraBlocked:
            return SetupViewModel(step: .cameraBlocked, isSnapshot: true)
        case .typing:
            return SetupViewModel(
                step: .typing,
                permissions: PermissionStatus(camera: true, inputMonitoring: true, accessibility: false),
                isSnapshot: true
            )
        case .getInFrame:
            return SetupViewModel(
                step: .getInFrame,
                permissions: PermissionStatus(camera: true, inputMonitoring: true, accessibility: true),
                faceSignal: FaceSignal(seen: true, open: 0.2, steady: true, distance: .ok, light: .ok),
                isSnapshot: true
            )
        case .firstTry:
            return SetupViewModel(step: .firstTry, isSnapshot: true)
        case .pickASpot:
            return SetupViewModel(step: .pickASpot, settings: AppSettings(placement: .right), isSnapshot: true)
        case .teach:
            return SetupViewModel(step: .teach, isSnapshot: true)
        case .done:
            return SetupViewModel(step: .done, isSnapshot: true)
        }
    }
}
