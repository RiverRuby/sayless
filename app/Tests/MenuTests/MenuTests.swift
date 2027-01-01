import AppKit
import Contract
import Foundation
import Look
import Menu
import XCTest

final class MenuTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayless-menu-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - DraftStore Tests

    func testDraftStoreSaveReloadNewestFirstAndISO8601() throws {
        let url = tempDir.appendingPathComponent("app/drafts.jsonl")
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_120)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        var copied: [String] = []
        let store = DraftStore(url: url, copyHandler: { copied.append($0) })
        let d1 = store.add(text: "First draft.", id: "id-1", at: t1)
        let d2 = store.add(text: "Second draft.", id: "id-2", at: t2)
        let d3 = store.add(text: "Third draft.", id: "id-3", at: t3)

        XCTAssertEqual(store.drafts.map(\.id), [d3.id, d2.id, d1.id])

        // Verify ISO-8601 encoding in raw JSONL file.
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = raw.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(raw.contains("T"))
        XCTAssertTrue(raw.contains("Z"))

        // Reload in a fresh store instance.
        let reloaded = DraftStore(url: url, copyHandler: { copied.append($0) })
        XCTAssertEqual(reloaded.drafts.count, 3)
        XCTAssertEqual(reloaded.drafts.map(\.id), ["id-3", "id-2", "id-1"])
        XCTAssertEqual(reloaded.drafts.map(\.text), ["Third draft.", "Second draft.", "First draft."])
        XCTAssertEqual(reloaded.drafts[0].createdAt.timeIntervalSince1970, t3.timeIntervalSince1970, accuracy: 0.01)
    }

    func testDraftStoreUpdateLatestSearchCopyClear() {
        let url = tempDir.appendingPathComponent("drafts.jsonl")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var copiedText: String?

        let store = DraftStore(url: url, now: { t0 }, copyHandler: { copiedText = $0 })
        XCTAssertNil(store.updateLatest(text: "Nothing yet"))

        let first = store.add(text: "Sync on Thursday?", id: "a", at: t0)
        let second = store.add(text: "Demo works offline now.", id: "b", at: t0.addingTimeInterval(60))

        // Update latest
        let updated = store.updateLatest(text: "Demo works offline tonight.", at: t0.addingTimeInterval(120))
        XCTAssertEqual(updated?.id, second.id)
        XCTAssertEqual(store.drafts.first?.text, "Demo works offline tonight.")

        // Reload verifies update persisted
        let reloaded = DraftStore(url: url, copyHandler: { copiedText = $0 })
        XCTAssertEqual(reloaded.drafts.first?.text, "Demo works offline tonight.")

        // Search (case-insensitive substring)
        XCTAssertEqual(reloaded.search("OFFLINE").map(\.id), [second.id])
        XCTAssertEqual(reloaded.search("thursday").map(\.id), [first.id])
        XCTAssertEqual(reloaded.search("   ").count, 2)
        XCTAssertTrue(reloaded.search("nonexistent").isEmpty)

        // Copy
        let result = reloaded.copy(id: first.id)
        XCTAssertEqual(result, "Sync on Thursday?")
        XCTAssertEqual(copiedText, "Sync on Thursday?")
        XCTAssertNil(reloaded.copy(id: "missing"))

        // Clear all
        reloaded.clearAll()
        XCTAssertTrue(reloaded.drafts.isEmpty)
        let afterClear = DraftStore(url: url)
        XCTAssertTrue(afterClear.drafts.isEmpty)
    }

    func testDraftStoreFormattingAndCountLabels() {
        var cal = Calendar(identifier: .gregorian)
        let tz = TimeZone(secondsFromGMT: 0)!
        cal.timeZone = tz

        let ref = cal.date(from: DateComponents(year: 2026, month: 4, day: 15, hour: 15, minute: 30, second: 0))!
        let justNow = ref.addingTimeInterval(-20)
        let twoMin = ref.addingTimeInterval(-125)
        let earlierToday = cal.date(from: DateComponents(year: 2026, month: 4, day: 15, hour: 11, minute: 52, second: 0))!
        let previousDay = cal.date(from: DateComponents(year: 2026, month: 4, day: 12, hour: 9, minute: 0, second: 0))!
        let previousYear = cal.date(from: DateComponents(year: 2025, month: 12, day: 3, hour: 9, minute: 0, second: 0))!

        XCTAssertEqual(DraftStore.formatTimestamp(justNow, relativeTo: ref, calendar: cal, timeZone: tz), "Just now")
        XCTAssertEqual(DraftStore.formatTimestamp(twoMin, relativeTo: ref, calendar: cal, timeZone: tz), "2 min ago")
        XCTAssertEqual(DraftStore.formatTimestamp(earlierToday, relativeTo: ref, calendar: cal, timeZone: tz), "11:52 AM")
        XCTAssertEqual(DraftStore.formatTimestamp(previousDay, relativeTo: ref, calendar: cal, timeZone: tz), "Apr 12")
        XCTAssertEqual(DraftStore.formatTimestamp(previousYear, relativeTo: ref, calendar: cal, timeZone: tz), "Dec 3, 2025")

        XCTAssertEqual(DraftStore.countLabel(for: 0), "0 drafts, kept on this Mac")
        XCTAssertEqual(DraftStore.countLabel(for: 1), "1 draft, kept on this Mac")
        XCTAssertEqual(DraftStore.countLabel(for: 6), "6 drafts, kept on this Mac")
    }

    // MARK: - SettingsStore Tests

    func testSettingsStoreSaveReloadAndNeverTouchesConfigJSON() throws {
        let settingsURL = tempDir.appendingPathComponent("app/settings.json")
        let configURL = tempDir.appendingPathComponent("config.json")

        let store = SettingsStore(url: settingsURL)
        XCTAssertEqual(store.settings, AppSettings())

        var observed: [AppSettings] = []
        store.onChange = { observed.append($0) }

        store.update { s in
            s.placement = .bottom
            s.afterRelease = .insert
            s.profile = .moreAccurate
            s.key = .rightOption
            s.cameraID = "ext-cam-1"
            s.openAtLogin = false
            s.onboardingComplete = true
        }

        XCTAssertEqual(observed.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))

        let reloaded = SettingsStore(url: settingsURL)
        XCTAssertEqual(reloaded.settings.placement, .bottom)
        XCTAssertEqual(reloaded.settings.afterRelease, .insert)
        XCTAssertEqual(reloaded.settings.profile, .moreAccurate)
        XCTAssertEqual(reloaded.settings.key, .rightOption)
        XCTAssertEqual(reloaded.settings.cameraID, "ext-cam-1")
        XCTAssertEqual(reloaded.settings.openAtLogin, false)
        XCTAssertEqual(reloaded.settings.onboardingComplete, true)
    }

    // MARK: - MenuSnapshotState & MenuViewModel Tests

    func testSnapshotStatesExist() {
        XCTAssertEqual(MenuSnapshotState.allCases.count, 7)
        XCTAssertEqual(
            MenuSnapshotState.allCases.map(\.rawValue),
            [
                "menu-drafts",
                "menu-all-drafts",
                "menu-settings",
                "menu-camera-off",
                "menu-training",
                "menu-training-finished",
                "menu-go-back",
            ]
        )
    }

    @MainActor
    func testAllSevenSnapshotViewModels() {
        let draftsVM = MenuViewModel.snapshot(.menuDrafts)
        XCTAssertEqual(draftsVM.route, .drafts)
        XCTAssertEqual(draftsVM.headerStatus, .ready)
        XCTAssertEqual(draftsVM.visibleDraftRows.count, 3)

        let allDraftsVM = MenuViewModel.snapshot(.menuAllDrafts)
        XCTAssertEqual(allDraftsVM.route, .allDrafts)
        XCTAssertEqual(allDraftsVM.visibleDraftRows.count, 6)
        XCTAssertEqual(allDraftsVM.draftsCountLabel, "6 drafts, kept on this Mac")

        let settingsVM = MenuViewModel.snapshot(.menuSettings)
        XCTAssertEqual(settingsVM.route, .settings)
        XCTAssertEqual(settingsVM.headerStatus, .ready)
        XCTAssertFalse(settingsVM.canGoBack)
        XCTAssertEqual(settingsVM.trainingSubtitle, "Read sentences, get fewer mistakes")

        let cameraOffVM = MenuViewModel.snapshot(.menuCameraOff)
        XCTAssertEqual(cameraOffVM.route, .drafts)
        XCTAssertEqual(cameraOffVM.headerStatus, .cameraOff)

        let trainingVM = MenuViewModel.snapshot(.menuTraining)
        XCTAssertEqual(trainingVM.route, .settings)
        if case .training(let round, let total, let progress) = trainingVM.headerStatus {
            XCTAssertEqual(round, 2)
            XCTAssertEqual(total, 3)
            XCTAssertEqual(progress, 9.0 / 16.0, accuracy: 0.001)
        } else {
            XCTFail("Expected training header status")
        }
        XCTAssertEqual(trainingVM.trainingSubtitle, "Round 2 of 3, about 5 min left")

        let finishedVM = MenuViewModel.snapshot(.menuTrainingFinished)
        XCTAssertEqual(finishedVM.route, .drafts)
        XCTAssertEqual(finishedVM.headerStatus, .trainingFinished)
        // Training finished stays visible regardless of active tab.
        finishedVM.selectSettingsTab()
        XCTAssertEqual(finishedVM.route, .settings)
        XCTAssertEqual(finishedVM.headerStatus, .trainingFinished)

        let goBackVM = MenuViewModel.snapshot(.menuGoBack)
        XCTAssertEqual(goBackVM.route, .settings)
        XCTAssertTrue(goBackVM.canGoBack)
        XCTAssertEqual(goBackVM.trainedDateLabel, "Trained today")
    }

    @MainActor
    func testViewModelCopyFeedbackAndReset() async throws {
        let url = tempDir.appendingPathComponent("drafts.jsonl")
        var copiedValue: String?
        let store = DraftStore(url: url, copyHandler: { copiedValue = $0 })
        let entry = store.add(text: "Hello world.", id: "d1")

        let vm = MenuViewModel(draftStore: store, copiedResetDelay: 0.05)
        XCTAssertEqual(vm.visibleDraftRows.first?.isCopied, false)

        vm.copyDraft(id: entry.id)
        XCTAssertEqual(copiedValue, "Hello world.")
        XCTAssertEqual(vm.copiedDraftID, entry.id)
        XCTAssertEqual(vm.visibleDraftRows.first?.isCopied, true)
        XCTAssertEqual(vm.visibleDraftRows.first?.timeLabel, "Copied")

        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(vm.copiedDraftID)
        XCTAssertEqual(vm.visibleDraftRows.first?.isCopied, false)
    }

    @MainActor
    func testViewModelEmptyStatesSearchAndSettingsSync() {
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let draftsURL = tempDir.appendingPathComponent("drafts.jsonl")
        let settingsStore = SettingsStore(url: settingsURL)
        let draftStore = DraftStore(url: draftsURL, copyHandler: { _ in })

        let vm = MenuViewModel(draftStore: draftStore, settingsStore: settingsStore)
        XCTAssertEqual(vm.emptyDraftsText, "No drafts yet")

        draftStore.add(text: "Alpha beta gamma", id: "1")
        vm.openAllDrafts()
        vm.searchQuery = "zzz"
        XCTAssertTrue(vm.visibleDraftRows.isEmpty)
        XCTAssertEqual(vm.emptyDraftsText, "No drafts match")

        vm.setPlacement(.left)
        vm.setAfterRelease(.insert)
        vm.setProfile(.moreAccurate)
        vm.selectKey(.rightCommand)
        vm.setOpenAtLogin(false)

        XCTAssertEqual(settingsStore.settings.placement, .left)
        XCTAssertEqual(settingsStore.settings.afterRelease, .insert)
        XCTAssertEqual(settingsStore.settings.profile, .moreAccurate)
        XCTAssertEqual(settingsStore.settings.key, .rightCommand)
        XCTAssertEqual(settingsStore.settings.openAtLogin, false)
    }

    @MainActor
    func testMenuPanelAppearanceKeyFocusAndPositioning() {
        let panel = MenuPanel()
        XCTAssertEqual(panel.appearance?.name, .aqua)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        panel.setSearchActive(true)
        XCTAssertTrue(panel.canBecomeKey)

        panel.setSearchActive(false)
        XCTAssertFalse(panel.canBecomeKey)

        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let anchor = NSRect(x: 1180, y: 875, width: 32, height: 25)
        let computed = MenuPanel.panelFrame(
            contentHeight: 420,
            anchorScreenRect: anchor,
            screenVisibleFrame: screenFrame
        )
        XCTAssertEqual(computed.width, 364)
        XCTAssertEqual(computed.height, 420)
        // Top of panel is 6pt below anchor.minY
        XCTAssertEqual(computed.maxY, anchor.minY - 6)
        XCTAssertLessThanOrEqual(computed.maxX, screenFrame.maxX - 8)
    }

    // MARK: - Wording Rule Verification

    func testForbiddenWordDoesNotAppearAnywhereInMenuSources() throws {
        let forbidden = "m" + "outh"
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MenuTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .appendingPathComponent("Sources/Menu")

        let files = try FileManager.default.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }

        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(
                text.localizedCaseInsensitiveContains(forbidden),
                "Forbidden wording found in \(file.lastPathComponent)"
            )
        }
    }

    func testFormatTrainedDateLabelFormatsISODates() {
        let iso = DateFormatter()
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.calendar = Calendar(identifier: .gregorian)
        iso.dateFormat = "yyyy-MM-dd"
        let ref = iso.date(from: "2026-04-12")!

        XCTAssertEqual(MenuViewModel.formatTrainedDateLabel("2026-04-12", now: ref), "Trained today")
        XCTAssertEqual(MenuViewModel.formatTrainedDateLabel("2026-04-11", now: ref), "Trained yesterday")
        XCTAssertEqual(MenuViewModel.formatTrainedDateLabel("2026-03-28", now: ref), "Trained Mar 28")
        XCTAssertEqual(MenuViewModel.formatTrainedDateLabel("Trained today", now: ref), "Trained today")
    }
}
