import AppKit
import Combine
import Contract
import Foundation
import HUD
import Look
import Menu
import SaylessSystem
import ServiceManagement
import Setup
import State
import Training

/// Thread-safe mirror of whether `KeyEventTap`'s background thread may swallow Return/Esc.
/// Updated exclusively on `@MainActor` so the tap thread never touches AppKit or unsynchronized state.
private final class SwallowGate: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed: Bool = false

    func set(_ value: Bool) {
        lock.lock()
        allowed = value
        lock.unlock()
    }

    func isAllowed() -> Bool {
        lock.lock()
        let v = allowed
        lock.unlock()
        return v
    }
}

/// Top-level native macOS coordinator wiring Menu Bar, HUD, Menu, Setup, Training,
/// KeyEventTap, TextInserter, FocusManager, LocalTextEditor, Engine, and Trainer.
@MainActor
public final class AppCoordinator: NSObject, NSApplicationDelegate {
    private let useFakeHelper: Bool
    private let forceOnboarding: Bool
    private let fakeHelperScriptURL: URL?

    private var instanceLock: SingleInstanceLock?
    private let settingsStore = SettingsStore()
    private var lastAppliedSettings = AppSettings()
    private let swallowGate = SwallowGate()
    private let draftStore = DraftStore()
    private let focusManager = FocusManager()
    private let textInserter = TextInserter()
    private let localEditor = LocalTextEditor()

    private var stateMachine: DictationStateMachine!
    private var hudModel: HUDViewModel!
    private var hudController: HUDPanelController!
    private var menuModel: MenuViewModel!
    private var menuPanel: MenuPanel!

    private var setupController: SetupWindowController?
    private var trainingController: TrainingWindowController?
    private var activeTrainingViewModel: TrainingViewModel?
    private var lastAppliedHighlightRanges: [TextChangeRange] = []

    private var engineClient: SubprocessEngineClient!
    private var trainerClient: SubprocessTrainerClient!
    private var keyTap: KeyEventTap?

    private var statusItem: NSStatusItem?
    private var statusAppearanceObs: NSKeyValueObservation?
    private var loadingPulseTimer: Timer?
    private var loadingPulsePhase: Double = 0
    private var holdClockTimer: Timer?
    private var holdClockStart: Date?
    private var finishAnimTimer: Timer?
    private var permissionPollTimer: Timer?
    private var scheduledTimers: [DictationTimerID: DispatchWorkItem] = [:]

    private var currentIconState: MenuBarIconState = .loading
    private var lastRenderedIsDark: Bool?
    private var latestTrainingStatus = TrainingStatus()
    private var activeVisualPath: String?
    private var activeAdapterPath: String?
    private var isCameraWantedOn: Bool = true
    private var pausedCameraForLock: Bool = false
    private var lastEngineCameraState: CameraState = .off
    private var isTrainerRunning: Bool = false
    private var pendingEditRequest: (draftID: String, text: String, instruction: String)?

    public init(useFakeHelper: Bool = false, forceOnboarding: Bool = false, fakeHelperScriptURL: URL? = nil) {
        self.useFakeHelper = useFakeHelper
        self.forceOnboarding = forceOnboarding
        self.fakeHelperScriptURL = fakeHelperScriptURL
        super.init()
    }

    // MARK: - NSApplicationDelegate

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Archivo.registerIfNeeded()
        NSApp.setActivationPolicy(.accessory)

        // Take the shared app.lock so old and new apps can't run simultaneously.
        if !useFakeHelper {
            let lock = SingleInstanceLock()
            do {
                try lock.acquire()
            } catch {
                FileHandle.standardError.write(Data("sayless is already running.\n".utf8))
                NSApp.terminate(nil)
                return
            }
            self.instanceLock = lock
        }

        draftStore.load()
        let settings = settingsStore.settings
        lastAppliedSettings = settings

        // Build Engine & Trainer clients
        engineClient = makeEngineClient()
        trainerClient = makeTrainerClient()

        // Build State Machine
        // Primary typed-edit path goes through the Python engine's offline MLX editor
        // (Qwen2.5-1.5B-Instruct-4bit). If no MLX model is installed on this Mac,
        // AppCoordinator automatically falls back to Apple FoundationModels.
        stateMachine = DictationStateMachine(
            configuredKey: settings.key,
            afterRelease: settings.afterRelease,
            useLocalEditor: false,
            canConfirmLastInserted: { [weak self] oldText in
                guard let self else { return false }
                return self.textInserter.canConfirmLastInserted(oldText: oldText)
            }
        )
        _ = stateMachine.handle(.cameraPermissionChanged(granted: useFakeHelper || PermissionsManager.isCameraAuthorized()))

        // Build HUD
        hudModel = HUDViewModel(
            placement: settings.placement,
            mode: .idle,
            dictationKey: settings.key
        )
        hudController = HUDPanelController(viewModel: hudModel)
        wireHUDCallbacks()

        // Build Menu
        let discoveredCameras = CameraDiscovery.availableCameras().map(\.deviceInfo)
        menuModel = MenuViewModel(
            route: .drafts,
            headerStatus: .ready,
            draftStore: draftStore,
            settingsStore: settingsStore,
            cameras: discoveredCameras.isEmpty
                ? [CameraDeviceInfo(id: "builtin", name: "Built-in camera", index: 0)]
                : discoveredCameras,
            permissions: currentEffectivePermissions()
        )
        menuPanel = MenuPanel()
        menuPanel.attach(viewModel: menuModel)
        wireMenuCallbacks()

        // Menu Bar Status Item
        setupStatusItem()

        // Wire Engine & Trainer message dispatch
        wireSubprocessCallbacks()

        // Observe screen lock/unlock, sleep/wake, and modal window key focus
        observeSystemPowerAndLock()
        observeWindowKeyChanges()

        // Start global key tap (active if Accessibility allowed, listen-only if Input Monitoring only)
        startKeyTapIfPermitted()

        // Start Engine & say hello
        startEngine()

        // Onboarding on first launch (or --onboarding)
        if forceOnboarding || !settings.onboardingComplete {
            openSetupWindow()
        } else {
            ensureCameraEnabledOnLaunch()
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        permissionPollTimer?.invalidate()
        loadingPulseTimer?.invalidate()
        holdClockTimer?.invalidate()
        finishAnimTimer?.invalidate()
        keyTap?.stop()
        trainerClient?.stop()
        engineClient?.stop()
        instanceLock?.unlock()
    }

    // MARK: - Subprocess Setup

    private func makeEngineClient() -> SubprocessEngineClient {
        if useFakeHelper, let script = resolveFakeHelperScript() {
            return SubprocessEngineClient(config: .fakeEngine(scriptURL: script, autoRestart: true))
        }
        let pyPath = resolvePythonPath()
        return SubprocessEngineClient(
            config: .realEngine(
                pythonURL: SaylessAppPaths.venvPythonURL,
                pythonPath: pyPath,
                saylessHome: SaylessAppPaths.saylessHome,
                autoRestart: true
            )
        )
    }

    private func makeTrainerClient() -> SubprocessTrainerClient {
        if useFakeHelper, let script = resolveFakeHelperScript() {
            return SubprocessTrainerClient(mode: .fake(
                scriptURL: script,
                pythonURL: URL(fileURLWithPath: "/usr/bin/python3"),
                fast: false,
                verdict: "better"
            ))
        }
        return SubprocessTrainerClient(
            mode: .real(
                pythonURL: SaylessAppPaths.venvPythonURL,
                pythonPath: resolvePythonPath(),
                saylessHome: SaylessAppPaths.saylessHome
            )
        )
    }

    private func resolvePythonPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("python"),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("sayless").path) {
            return bundled.path
        }
        if let envSrc = ProcessInfo.processInfo.environment["SAYLESS_SRC"], !envSrc.isEmpty {
            return envSrc
        }
        return nil
    }

    private func resolveFakeHelperScript() -> URL? {
        if let explicit = fakeHelperScriptURL, FileManager.default.fileExists(atPath: explicit.path) {
            return explicit
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for cand in [
            cwd.appendingPathComponent("scripts/fake_helper.py"),
            cwd.deletingLastPathComponent().appendingPathComponent("scripts/fake_helper.py"),
        ] {
            if FileManager.default.fileExists(atPath: cand.path) {
                return cand
            }
        }
        return nil
    }

    private func startEngine() {
        do {
            try engineClient.start()
            engineClient.send(.hello(protocolVersion: 1))
            updateStatusIcon(.loading)
        } catch {
            FileHandle.standardError.write(Data("[sayless] Failed to start engine: \(error)\n".utf8))
            updateStatusIcon(.needsYou)
        }
    }

    private func preferredCameraID() -> String? {
        if useFakeHelper {
            return settingsStore.settings.cameraID
        }
        return CameraDiscovery.resolve(
            savedUniqueID: settingsStore.settings.cameraID,
            available: CameraDiscovery.availableCameras()
        )?.uniqueID ?? settingsStore.settings.cameraID
    }

    private func ensureCameraEnabledOnLaunch() {
        if useFakeHelper {
            engineClient.send(.camera(on: true, device: settingsStore.settings.cameraID))
            return
        }
        let status = PermissionsManager.cameraAuthorizationStatus()
        if status == .authorized {
            dispatchStateMachine(.cameraPermissionChanged(granted: true))
            engineClient.send(.camera(on: true, device: preferredCameraID()))
        } else {
            dispatchStateMachine(.cameraPermissionChanged(granted: false))
            updateMenuHeaderForCurrentState()
            updateStatusIcon(.needsYou)
        }
    }

    // MARK: - Status Bar Icon

    private func setupStatusItem() {
        // Place sayless as far right as macOS allows (immediately left of Control Center)
        // unless the user manually Cmd-dragged it elsewhere, so it stays visible beside the notch.
        let autosaveName = "sayless.statusItem"
        let posKey = "NSStatusItem Preferred Position \(autosaveName)"
        if UserDefaults.standard.object(forKey: posKey) == nil {
            UserDefaults.standard.set(10.0, forKey: posKey)
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = autosaveName
        item.isVisible = true
        if let button = item.button {
            button.target = self
            button.action = #selector(toggleMenuPanel(_:))
            button.toolTip = "sayless"
            statusAppearanceObs = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, let btn = self.statusItem?.button else { return }
                    let isDark = btn.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    // Only re-render if dark/light actually flipped while showing non-template hot pink.
                    if isDark != self.lastRenderedIsDark, case .needsYou = self.currentIconState {
                        self.renderStatusIcon()
                    }
                }
            }
        }
        statusItem = item
        renderStatusIcon()
    }

    private func updateStatusIcon(_ state: MenuBarIconState) {
        let changed = (state != currentIconState)
        currentIconState = state
        if case .loading = state {
            startLoadingPulseIfNeeded()
        } else {
            stopLoadingPulse()
        }
        if changed {
            renderStatusIcon()
        }
    }

    private func startLoadingPulseIfNeeded() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopLoadingPulse()
            return
        }
        guard loadingPulseTimer == nil else { return }
        loadingPulseTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loadingPulsePhase += 0.45
                self.renderStatusIcon()
            }
        }
    }

    private func stopLoadingPulse() {
        loadingPulseTimer?.invalidate()
        loadingPulseTimer = nil
    }

    private func renderStatusIcon() {
        guard let button = statusItem?.button else { return }
        let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        lastRenderedIsDark = isDark
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        let iconState: SaylessStatusIcon.State
        switch currentIconState {
        case .loading:
            let alpha: CGFloat = reduceMotion ? 0.35 : CGFloat(0.35 + 0.35 * (0.5 + 0.5 * sin(loadingPulsePhase)))
            iconState = .loading(pulseOpacity: alpha)
        case .ready:
            iconState = .ready
        case .reading(let lipOpen):
            iconState = .reading(topOpacity: reduceMotion ? 1.0 : CGFloat(max(0.36, min(1.0, lipOpen))))
        case .writing(let progress):
            iconState = .writing(progress: CGFloat(max(0, min(1, progress))))
        case .needsYou:
            iconState = .needsYou
        }
        button.image = SaylessStatusIcon.image(iconState, darkMenuBar: isDark)
    }

    @objc private func toggleMenuPanel(_ sender: Any?) {
        if menuPanel.isVisible {
            menuPanel.dismiss()
            stopPermissionPollingIfIdle()
        } else {
            refreshPermissionsAndCameras()
            updateMenuHeaderForCurrentState()
            menuPanel.show(relativeTo: statusItem?.button)
            startPermissionPolling()
        }
    }

    // MARK: - Global Key Tap

    private func startKeyTapIfPermitted() {
        keyTap?.stop()
        syncSwallowGate()
        let gate = swallowGate
        let tap = KeyEventTap(
            configuredKey: settingsStore.settings.key,
            shouldSwallow: { keyCode, modifiers in
                guard gate.isAllowed() else { return false }
                guard modifiers.isEmpty else { return false }
                return keyCode == KeyCode.returnKey || keyCode == KeyCode.escape
            },
            onEvent: { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isModalFlowWindowKey() {
                        return
                    }
                    // Capture frontmost external app on key down before HUD/edit opens
                    if case .modifierKeyDown = event {
                        self.focusManager.captureCurrentFocus()
                        if self.menuPanel.isVisible {
                            self.menuPanel.dismiss()
                        }
                    }
                    self.dispatchStateMachine(event)
                }
            }
        )
        let mode = tap.start()
        keyTap = (mode == .stopped) ? nil : tap
    }

    private func isModalFlowWindowKey() -> Bool {
        if let w = setupController?.window, w.isVisible, w.isKeyWindow { return true }
        if let w = trainingController?.window, w.isVisible, w.isKeyWindow { return true }
        return false
    }

    private func syncSwallowGate() {
        let canSwallow = (stateMachine?.phase == .draft) && !isModalFlowWindowKey()
        swallowGate.set(canSwallow)
    }

    private func observeWindowKeyChanges() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncSwallowGate() }
        }
        nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncSwallowGate() }
        }
        nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncSwallowGate() }
        }
    }

    // MARK: - State Machine -> Effects & HUD Sync

    private func dispatchStateMachine(_ event: DictationEvent) {
        let effects = stateMachine.handle(event)
        syncSwallowGate()
        syncHUDFromStateMachine()
        for effect in effects {
            executeEffect(effect)
        }
    }

    private func executeEffect(_ effect: DictationEffect) {
        switch effect {
        case .sendEngine(let msg):
            if case .edit(let draft, let text, let instruction) = msg {
                pendingEditRequest = (draftID: draft, text: text, instruction: instruction)
            }
            engineClient.send(msg)

        case .sendTrainer(let msg):
            if isTrainerRunning {
                trainerClient.send(msg)
            }

        case .insertText(let text, let replaceLast):
            let previousText = stateMachine.previousInsertedText
            hudController.panel.allowsKeyFocus = false
            if hudController.panel.isKeyWindow {
                hudController.panel.resignKey()
            }
            _ = focusManager.restoreFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                if replaceLast, let oldText = previousText {
                    _ = self.textInserter.replaceLastInserted(oldText: oldText, newText: text)
                } else {
                    let result = self.textInserter.insert(text)
                    if result == .copiedSecureField {
                        self.hudModel.showToast(DictationToast.copied, isBad: false, isNeedsYou: false, autoDismiss: false)
                        self.hudController.syncPanel()
                    }
                }
            }

        case .copyText(let text):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)

        case .saveDraft(let text):
            if stateMachine.lastSaveReplacesLatest {
                if draftStore.updateLatest(text: text) == nil {
                    _ = draftStore.add(text: text)
                }
            } else {
                _ = draftStore.add(text: text)
            }

        case .showToast(let msg, let bad, let needsYou):
            hudModel.showToast(msg, isBad: bad, isNeedsYou: needsYou, autoDismiss: false)
            hudController.syncPanel()

        case .focusEditField:
            focusManager.captureCurrentFocus()
            hudModel.editText = ""
            hudModel.editFailed = false
            hudModel.mode = .editing
            hudController.syncPanel()

        case .blurEditField:
            hudController.panel.allowsKeyFocus = false
            if hudController.panel.isKeyWindow {
                hudController.panel.resignKey()
            }
            _ = focusManager.restoreFocus()

        case .selectEditText:
            hudModel.markEditFailed()

        case .scheduleTimer(let id, let delay):
            scheduledTimers[id]?.cancel()
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduledTimers[id] = nil
                    self?.dispatchStateMachine(.timerFired(id))
                }
            }
            scheduledTimers[id] = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)

        case .cancelTimer(let id):
            scheduledTimers[id]?.cancel()
            scheduledTimers[id] = nil

        case .updateMenuBarIcon(let icon):
            updateStatusIcon(icon)

        case .restartEngine:
            engineClient.send(.hello(protocolVersion: 1))

        case .requestLocalEdit(let draftID, let text, let instruction):
            Task { [weak self] in
                guard let self else { return }
                if let outcome = await self.localEditor.apply(draft: text, instruction: instruction) {
                    self.dispatchStateMachine(.localEditSucceeded(draftID: draftID, text: outcome.text, changed: outcome.changed))
                } else {
                    // Fallback to Python engine's MLX editor (Phase 3)
                    self.engineClient.send(.edit(draft: draftID, text: text, instruction: instruction))
                }
            }
        }
    }

    private func syncHUDFromStateMachine() {
        // Apply placement change only on next hold (SPEC.md: "takes effect on the next hold").
        if stateMachine.phase == .idle || stateMachine.phase == .keyDown {
            hudModel.placement = settingsStore.settings.placement
        }
        hudModel.dictationKey = settingsStore.settings.key

        switch stateMachine.phase {
        case .idle:
            stopHoldClock()
            stopFinishAnim()
            lastAppliedHighlightRanges = []
            if hudModel.mode != .idle {
                hudModel.reset()
                hudController.syncPanel()
            }

        case .keyDown:
            // Preserve whatever HUD is already visible (e.g. an open draft during double-tap
            // or hold-to-append) so pressing Right Shift never flickers the card away.
            break

        case .holding:
            stopFinishAnim()
            startHoldClockIfNeeded()
            lastAppliedHighlightRanges = []
            let confirmed = stateMachine.visibleConfirmedSentences
            let guess = stateMachine.currentGuess?.text ?? ""
            hudModel.lockedSentences = confirmed
            hudModel.liveGuess = guess
            hudModel.lipOpening = stateMachine.lastLipOpen
            hudModel.mode = (confirmed.isEmpty && guess.isEmpty) ? .listening : .talking
            hudController.syncPanel()

        case .finishing:
            stopHoldClock()
            hudModel.lockedSentences = stateMachine.visibleConfirmedSentences
            hudModel.liveGuess = stateMachine.currentGuess?.text ?? ""
            hudModel.mode = .finishing
            startFinishAnim()
            hudController.syncPanel()

        case .draft:
            stopHoldClock()
            stopFinishAnim()
            hudModel.lockedSentences = stateMachine.draftSentences
            hudModel.liveGuess = ""
            hudModel.mode = .draft
            if stateMachine.changeHighlightRanges != lastAppliedHighlightRanges {
                lastAppliedHighlightRanges = stateMachine.changeHighlightRanges
                if !stateMachine.changeHighlightRanges.isEmpty {
                    hudModel.applyChangedHighlight(ranges: stateMachine.changeHighlightRanges, autoFade: true)
                }
            }
            hudController.syncPanel()

        case .editing:
            stopHoldClock()
            stopFinishAnim()
            hudModel.lockedSentences = stateMachine.draftSentences
            hudModel.liveGuess = ""
            hudModel.mode = .editing
            hudController.syncPanel()

        case .toast:
            stopHoldClock()
            stopFinishAnim()
            if let msg = stateMachine.toastMessage {
                hudModel.showToast(msg, isBad: stateMachine.toastBad, isNeedsYou: stateMachine.toastNeedsYou, autoDismiss: false)
                hudController.syncPanel()
            }
        }
    }

    private func startHoldClockIfNeeded() {
        guard holdClockTimer == nil else { return }
        holdClockStart = Date()
        hudModel.elapsedSeconds = 0
        holdClockTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.holdClockStart else { return }
                self.hudModel.elapsedSeconds = Int(Date().timeIntervalSince(start))
            }
        }
    }

    private func stopHoldClock() {
        holdClockTimer?.invalidate()
        holdClockTimer = nil
        holdClockStart = nil
    }

    private func startFinishAnim() {
        stopFinishAnim()
        if hudModel.effectiveReduceMotion {
            hudModel.finishProgress = 1.0
            return
        }
        hudModel.finishProgress = 0.05
        let start = Date()
        finishAnimTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let p = min(1.0, Date().timeIntervalSince(start) / 0.28)
                self.hudModel.finishProgress = CGFloat(p)
                if p >= 1.0 {
                    self.stopFinishAnim()
                }
            }
        }
    }

    private func stopFinishAnim() {
        finishAnimTimer?.invalidate()
        finishAnimTimer = nil
    }

    // MARK: - HUD & Menu Callbacks

    private func wireHUDCallbacks() {
        hudModel.onInsert = { [weak self] in
            self?.dispatchStateMachine(.insertClicked)
        }
        hudModel.onEdit = { [weak self] in
            self?.dispatchStateMachine(.editClicked)
        }
        hudModel.onCopy = { [weak self] in
            self?.dispatchStateMachine(.copyClicked)
        }
        hudModel.onBack = { [weak self] in
            self?.dispatchStateMachine(.editCancelled)
        }
        hudModel.onSubmitEdit = { [weak self] instruction in
            self?.dispatchStateMachine(.editSubmitted(instruction: instruction))
        }
    }

    private func wireMenuCallbacks() {
        menuModel.onSettingsChanged = { [weak self] updated in
            guard let self else { return }
            let previous = self.lastAppliedSettings
            self.lastAppliedSettings = updated

            self.settingsStore.update { $0 = updated }
            self.stateMachine.configuredKey = updated.key
            self.stateMachine.afterRelease = updated.afterRelease
            if self.stateMachine.phase == .idle || self.stateMachine.phase == .keyDown {
                self.hudModel.placement = updated.placement
            }
            self.hudModel.dictationKey = updated.key

            if previous.key != updated.key {
                self.keyTap?.configuredKey = updated.key
            }
            if previous.profile != updated.profile {
                self.engineClient.send(.load(profile: updated.profile.rawValue, visual: self.activeVisualPath, adapter: self.activeAdapterPath))
            }
            if previous.cameraID != updated.cameraID, self.isCameraWantedOn {
                self.engineClient.send(.camera(on: true, device: updated.cameraID))
            }
            if previous.openAtLogin != updated.openAtLogin {
                self.applyOpenAtLogin(updated.openAtLogin)
            }
        }

        menuModel.onTurnCameraOn = { [weak self] in
            guard let self else { return }
            if !self.useFakeHelper && !PermissionsManager.isCameraAuthorized() {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let granted = await PermissionsManager.requestCameraAccess()
                    if granted {
                        self.dispatchStateMachine(.cameraPermissionChanged(granted: true))
                        self.isCameraWantedOn = true
                        self.engineClient.send(.camera(on: true, device: self.preferredCameraID()))
                    } else {
                        _ = PermissionsManager.openSystemSettings(for: .camera)
                    }
                    self.refreshPermissionsAndCameras()
                }
            } else {
                self.isCameraWantedOn = true
                self.engineClient.send(.camera(on: true, device: self.preferredCameraID()))
            }
        }

        menuModel.onFixMissingPermission = {
            _ = PermissionsManager.openFirstMissingPermissionPane()
        }

        menuModel.onOpenPermissionsSettings = {
            _ = PermissionsManager.openFirstMissingPermissionPane()
        }

        menuModel.onShowDataFolder = {
            let url = SaylessAppPaths.saylessHome
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }

        menuModel.onRestartOnboarding = { [weak self] in
            guard let self else { return }
            self.menuPanel.dismiss()
            if !self.isTrainerRunning, let existingTraining = self.trainingController {
                self.trainingController = nil
                existingTraining.close()
                self.handleTrainingWindowClosed()
            }
            self.openSetupWindow()
        }

        menuModel.onOpenTraining = { [weak self] in
            self?.menuPanel.dismiss()
            self?.openTrainingWindow(showResultIfUnseen: false)
        }

        menuModel.onSeeTrainingResult = { [weak self] in
            self?.menuPanel.dismiss()
            self?.openTrainingWindow(showResultIfUnseen: true)
        }

        menuModel.onGoBackToPreviousModel = { [weak self] in
            self?.engineClient.send(.goBack)
        }

        menuModel.onQuit = {
            NSApp.terminate(nil)
        }
    }

    private func applyOpenAtLogin(_ enabled: Bool) {
        guard !useFakeHelper else { return }
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                FileHandle.standardError.write(Data("[sayless] Open at login update failed: \(error)\n".utf8))
            }
        }
    }

    // MARK: - Subprocess Message Dispatch

    private func wireSubprocessCallbacks() {
        engineClient.onMessage = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.handleEngineMessage(msg)
            }
        }
        engineClient.onExit = { [weak self] code in
            Task { @MainActor [weak self] in
                self?.dispatchStateMachine(.engineExited(exitCode: code))
            }
        }
        engineClient.onRestarted = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.engineClient.send(.hello(protocolVersion: 1))
                if self.isCameraWantedOn && (self.useFakeHelper || PermissionsManager.isCameraAuthorized()) {
                    self.engineClient.send(.camera(on: true, device: self.preferredCameraID()))
                }
            }
        }

        trainerClient.onMessage = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.handleTrainerMessage(msg)
            }
        }
        trainerClient.onExit = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTrainerRunning = false
                self.dispatchStateMachine(.trainingStateChanged(active: false, progress: 0))
                self.engineClient.send(.trainingStatus)
            }
        }
    }

    private func handleEngineMessage(_ msg: EngineToApp) {
        switch msg {
        case .loading(let profile, let visual, let adapter):
            _ = profile
            activeVisualPath = visual
            activeAdapterPath = adapter

        case .ready(let profile, let visual, let adapter):
            activeVisualPath = visual
            activeAdapterPath = adapter
            activeTrainingViewModel?.activeVisualPath = visual
            activeTrainingViewModel?.activeAdapterPath = adapter
            trainingController?.viewModel.activeVisualPath = visual
            trainingController?.viewModel.activeAdapterPath = adapter
            // Sync saved Swift profile (e.g. More accurate) if engine booted on a different profile.
            let desiredProfile = settingsStore.settings.profile.rawValue
            if profile != desiredProfile {
                engineClient.send(.load(profile: desiredProfile, visual: visual, adapter: adapter))
            }

        case .camera(let state, let devices):
            lastEngineCameraState = state
            if let devices, !devices.isEmpty {
                menuModel.cameras = devices
            }
            updateMenuHeaderForCurrentState()

        case .trainingStatus(let status):
            latestTrainingStatus = status
            menuModel.applyTrainingStatus(status)
            updateMenuHeaderForCurrentState()
            if status.unfinished != nil && !isTrainerRunning && trainingController == nil && settingsStore.settings.onboardingComplete {
                // Spec §6: On launch, an unfinished run shows screen 46.
                openTrainingWindow(showResultIfUnseen: false)
            }

        case .inUse(let visual, let adapter, let since, let canGoBack):
            activeVisualPath = visual
            activeAdapterPath = adapter
            menuModel.canGoBack = canGoBack
            if let since, !since.isEmpty {
                menuModel.trainedDateLabel = MenuViewModel.formatTrainedDateLabel(since)
            }

        case .edited:
            pendingEditRequest = nil

        case .editFailed(let draft, let why):
            if why == "no_editor_configured",
               !useFakeHelper,
               localEditor.isAvailable,
               let req = pendingEditRequest,
               req.draftID == draft {
                pendingEditRequest = nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let outcome = await self.localEditor.apply(draft: req.text, instruction: req.instruction) {
                        self.dispatchStateMachine(.localEditSucceeded(draftID: req.draftID, text: outcome.text, changed: outcome.changed))
                    } else {
                        self.dispatchStateMachine(.localEditFailed(draftID: req.draftID, why: "local_edit_failed"))
                    }
                }
                return
            }
            pendingEditRequest = nil

        default:
            break
        }

        setupController?.viewModel.handleEngineMessage(msg)
        if let activeVM = activeTrainingViewModel {
            activeVM.handleEngineMessage(msg)
        } else {
            trainingController?.viewModel.handleEngineMessage(msg)
        }

        if !isModalFlowWindowKey() {
            dispatchStateMachine(.engineMessage(msg))
        } else {
            // Keep state machine informed about camera/ready even while Setup/Training is open
            switch msg {
            case .loading, .ready, .camera:
                dispatchStateMachine(.engineMessage(msg))
            default:
                break
            }
        }
    }

    private func handleTrainerMessage(_ msg: TrainerToApp) {
        switch msg {
        case .stage:
            isTrainerRunning = true
        case .progress(let round, let rounds, let done, let of, let secondsLeft):
            isTrainerRunning = true
            let stepFrac = of > 0 ? Double(done) / Double(of) : 0
            let totalFrac = rounds > 0 ? (Double(round - 1) + stepFrac) / Double(rounds) : 0
            menuModel.updateTrainingProgress(round: round, totalRounds: rounds, progress: totalFrac, secondsLeft: secondsLeft)
            dispatchStateMachine(.trainingStateChanged(active: true, progress: totalFrac))
        case .result(let res):
            isTrainerRunning = false
            latestTrainingStatus.unseen = res.run
            latestTrainingStatus.unseenResult = res
            menuModel.headerStatus = .trainingFinished
            menuModel.trainingSubtitleOverride = nil
            dispatchStateMachine(.trainingStateChanged(active: false, progress: 1.0))
        case .stopped, .failed:
            isTrainerRunning = false
            menuModel.trainingSubtitleOverride = nil
            dispatchStateMachine(.trainingStateChanged(active: false, progress: 0))
            updateMenuHeaderForCurrentState()
        case .skipped:
            break
        }
        if let activeVM = activeTrainingViewModel {
            activeVM.handleTrainerMessage(msg)
        } else {
            trainingController?.viewModel.handleTrainerMessage(msg)
        }
    }

    // MARK: - Setup & Training Windows

    private func openSetupWindow() {
        if let existing = setupController {
            setupController = nil
            existing.close()
        }
        let vm = SetupViewModel(
            step: .opener,
            settings: settingsStore.settings,
            permissions: currentEffectivePermissions(),
            engine: engineClient
        )
        vm.onSaveSettings = { [weak self] updated in
            guard let self else { return }
            self.settingsStore.update { $0 = updated }
            self.stateMachine.configuredKey = updated.key
            self.stateMachine.afterRelease = updated.afterRelease
            self.hudModel.placement = updated.placement
            self.hudModel.dictationKey = updated.key
            self.keyTap?.configuredKey = updated.key
        }
        vm.onRequestCameraAccess = { [weak self] done in
            guard let self else { done(false); return }
            if self.useFakeHelper {
                self.engineClient.send(.camera(on: true, device: self.settingsStore.settings.cameraID))
                done(true)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { done(false); return }
                let granted = await PermissionsManager.requestCameraAccess()
                self.dispatchStateMachine(.cameraPermissionChanged(granted: granted))
                if granted {
                    let preferredID = CameraDiscovery.resolve(
                        savedUniqueID: self.settingsStore.settings.cameraID,
                        available: CameraDiscovery.availableCameras()
                    )?.uniqueID
                    self.engineClient.send(.camera(on: true, device: preferredID))
                }
                done(granted)
            }
        }
        vm.onOpenCameraSettings = { _ = PermissionsManager.openSystemSettings(for: .camera) }
        vm.onOpenInputMonitoringSettings = {
            _ = PermissionsManager.requestInputMonitoringAccess()
            _ = PermissionsManager.openSystemSettings(for: .inputMonitoring)
        }
        vm.onOpenAccessibilitySettings = {
            _ = PermissionsManager.requestAccessibilityAccess(prompt: true)
            _ = PermissionsManager.openSystemSettings(for: .accessibility)
        }
        vm.onOpenTrainingReaderWithCount = { [weak self] batchCount in
            guard let self else { return }
            self.settingsStore.update { $0.onboardingComplete = true }
            self.lastAppliedSettings = self.settingsStore.settings
            let setup = self.setupController
            self.setupController = nil
            setup?.close()
            self.stopPermissionPollingIfIdle()
            self.startKeyTapIfPermitted()
            self.ensureCameraEnabledOnLaunch()
            self.syncSwallowGate()
            self.openTrainingWindow(showResultIfUnseen: false, readerBatchCount: batchCount)
        }
        vm.onOpenTrainingReader = { [weak self] in
            self?.openTrainingWindow(showResultIfUnseen: false, readerBatchCount: 50)
        }
        vm.onFinish = { [weak self] in
            guard let self else { return }
            self.settingsStore.update { $0.onboardingComplete = true }
            let setup = self.setupController
            self.setupController = nil
            setup?.close()
            self.stopPermissionPollingIfIdle()
            self.startKeyTapIfPermitted()
            self.ensureCameraEnabledOnLaunch()
        }

        let ctrl = SetupWindowController(viewModel: vm)
        setupController = ctrl
        ctrl.present()
        startPermissionPolling()
    }

    private func openTrainingWindow(showResultIfUnseen: Bool, readerBatchCount: Int? = nil) {
        if let existing = trainingController {
            if showResultIfUnseen, let res = latestTrainingStatus.unseenResult {
                existing.viewModel.screen = .result(res)
                engineClient.send(.resultSeen(run: res.run))
                latestTrainingStatus.unseen = nil
                updateMenuHeaderForCurrentState()
            } else if isTrainerRunning {
                existing.viewModel.screen = .training
            }
            existing.present()
            syncSwallowGate()
            return
        }

        // Reuse live TrainingViewModel if training is running in the background after closing the window.
        if let liveVM = activeTrainingViewModel, isTrainerRunning {
            liveVM.screen = .training
            let ctrl = TrainingWindowController(viewModel: liveVM)
            ctrl.onWindowWillClose = { [weak self] in
                self?.handleTrainingWindowClosed()
            }
            trainingController = ctrl
            ctrl.present()
            syncSwallowGate()
            return
        }

        let initialScreen: TrainingScreen
        if showResultIfUnseen, let res = latestTrainingStatus.unseenResult {
            initialScreen = .result(res)
            engineClient.send(.resultSeen(run: res.run))
            latestTrainingStatus.unseen = nil
            updateMenuHeaderForCurrentState()
        } else if isTrainerRunning {
            initialScreen = .training
        } else if let unfinished = latestTrainingStatus.unfinished {
            initialScreen = .stopped(
                run: unfinished,
                roundsDone: latestTrainingStatus.unfinishedRoundsDone ?? 0,
                rounds: latestTrainingStatus.unfinishedRounds ?? 3,
                why: latestTrainingStatus.unfinishedWhy
            )
        } else {
            initialScreen = .reader
        }

        let vm = TrainingViewModel(
            screen: initialScreen,
            settings: settingsStore.settings,
            trainingStatus: latestTrainingStatus,
            engine: engineClient,
            trainer: trainerClient
        )
        vm.activeVisualPath = activeVisualPath
        vm.activeAdapterPath = activeAdapterPath
        activeTrainingViewModel = vm
        vm.onClose = { [weak self] in
            guard let self else { return }
            let ctrl = self.trainingController
            self.trainingController = nil
            ctrl?.close()
            self.handleTrainingWindowClosed()
        }
        vm.onTrainerStarted = { [weak self] _ in
            self?.isTrainerRunning = true
            self?.dispatchStateMachine(.trainingStateChanged(active: true, progress: 0))
        }

        let ctrl = TrainingWindowController(viewModel: vm)
        ctrl.onWindowWillClose = { [weak self] in
            self?.handleTrainingWindowClosed()
        }
        trainingController = ctrl
        if initialScreen == .reader {
            vm.openReader(for: .train, count: readerBatchCount)
        }
        ctrl.present()
        syncSwallowGate()
    }

    private func handleTrainingWindowClosed() {
        trainingController = nil
        if !isTrainerRunning {
            activeTrainingViewModel = nil
        }
        engineClient.send(.preview(on: false))
        syncSwallowGate()
    }

    // MARK: - Permissions, Screen Lock, and Header Sync

    private func currentEffectivePermissions() -> PermissionStatus {
        if useFakeHelper {
            return PermissionStatus(camera: true, inputMonitoring: true, accessibility: true)
        }
        return PermissionsManager.currentStatus()
    }

    private func refreshPermissionsAndCameras() {
        let perms = currentEffectivePermissions()
        menuModel.permissions = perms
        setupController?.viewModel.updatePermissions(perms)
        dispatchStateMachine(.cameraPermissionChanged(granted: perms.camera))

        // Upgrade key tap to active if Accessibility was just granted
        if !useFakeHelper && perms.accessibility && (keyTap == nil || keyTap?.mode != .active) {
            startKeyTapIfPermitted()
        } else if !useFakeHelper && perms.inputMonitoring && keyTap == nil {
            startKeyTapIfPermitted()
        }

        if !useFakeHelper {
            let cams = CameraDiscovery.availableCameras().map(\.deviceInfo)
            if !cams.isEmpty {
                menuModel.cameras = cams
            }
        }
        updateMenuHeaderForCurrentState()
    }

    private func updateMenuHeaderForCurrentState() {
        if latestTrainingStatus.unseen != nil {
            menuModel.headerStatus = .trainingFinished
            return
        }
        if isTrainerRunning {
            return
        }
        let perms = currentEffectivePermissions()
        if !perms.camera || lastEngineCameraState == .off || lastEngineCameraState == .refused || lastEngineCameraState == .missing || lastEngineCameraState == .busy {
            menuModel.headerStatus = .cameraOff
            updateStatusIcon(.needsYou)
            return
        }
        if !perms.inputMonitoring || !perms.accessibility {
            menuModel.headerStatus = .missingPermission(title: "Typing is off", buttonTitle: "Allow")
            updateStatusIcon(.needsYou)
            return
        }
        menuModel.headerStatus = .ready
        if stateMachine.phase == .idle {
            updateStatusIcon(stateMachine.engineReady ? .ready : .loading)
        }
    }

    private func startPermissionPolling() {
        guard permissionPollTimer == nil else { return }
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissionsAndCameras()
            }
        }
    }

    private func stopPermissionPollingIfIdle() {
        if !menuPanel.isVisible && (setupController?.window?.isVisible != true) {
            permissionPollTimer?.invalidate()
            permissionPollTimer = nil
        }
    }

    private func observeSystemPowerAndLock() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isCameraWantedOn {
                    self.pausedCameraForLock = true
                    self.engineClient.send(.camera(on: false, device: nil))
                }
            }
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pausedCameraForLock {
                    self.pausedCameraForLock = false
                    self.engineClient.send(.camera(on: true, device: self.preferredCameraID()))
                }
            }
        }
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isCameraWantedOn {
                    self.pausedCameraForLock = true
                    self.engineClient.send(.camera(on: false, device: nil))
                }
            }
        }
        wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pausedCameraForLock {
                    self.pausedCameraForLock = false
                    self.engineClient.send(.camera(on: true, device: self.preferredCameraID()))
                }
            }
        }
    }
}
