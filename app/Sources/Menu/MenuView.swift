import AppKit
import Contract
import Look
import SwiftUI

/// Main menu bar dropdown view matching `design/pieces/menu-*@2x.png` and `design/measurements/20`–`26`.
public struct MenuView: View {
    @ObservedObject public var viewModel: MenuViewModel

    @State private var measuredAllDraftsHeight: CGFloat?

    public init(viewModel: MenuViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerView

            VStack(alignment: .leading, spacing: 0) {
                tabsView

                switch viewModel.route {
                case .drafts:
                    recentDraftsView
                case .allDrafts:
                    allDraftsView
                case .settings:
                    settingsView
                }
            }
            .padding(.horizontal, Sayless.Menu.pad)
            .padding(.bottom, Sayless.Menu.pad)
        }
        .frame(width: Sayless.Menu.width, alignment: .topLeading)
        .background(Sayless.color(Sayless.Hex.menuPanel))
        .clipShape(RoundedRectangle(cornerRadius: Sayless.Menu.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Sayless.Menu.radius, style: .continuous)
                .strokeBorder(Sayless.color(Sayless.Hex.berry, alpha: 0.08), lineWidth: 1)
        )
        .environment(\.colorScheme, .light)
    }

    // MARK: - Header (48pt)

    private var headerView: some View {
        HStack(spacing: 9) {
            headerLogo
                .frame(width: 16, height: 16)

            Text(headerTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Sayless.color(Sayless.Hex.ink))
                .lineLimit(1)

            Spacer(minLength: 8)

            headerTrailing
        }
        .padding(.horizontal, 16)
        .frame(height: Sayless.Menu.header)
    }

    @ViewBuilder
    private var headerLogo: some View {
        switch viewModel.headerStatus {
        case .ready, .trainingFinished:
            MenuHeaderMark(
                topOpacity: 1.0,
                trackOpacity: 1.0,
                lineProgress: 1.0,
                color: Sayless.color(Sayless.Hex.ink)
            )
        case .cameraOff, .missingPermission:
            MenuHeaderMark(
                topOpacity: 1.0,
                trackOpacity: 1.0,
                lineProgress: 1.0,
                color: Sayless.color(Sayless.Hex.needsYouOnLight)
            )
        case .training(_, _, let progress):
            MenuHeaderMark(
                topOpacity: 0.35,
                trackOpacity: 0.35,
                lineProgress: CGFloat(progress),
                color: Sayless.color(Sayless.Hex.ink)
            )
        }
    }

    private var headerTitle: String {
        switch viewModel.headerStatus {
        case .ready:
            return "Ready"
        case .cameraOff:
            return "Camera is off"
        case .missingPermission(let title, _):
            return title
        case .training(let round, let total, _):
            return "Training, round \(round) of \(total)"
        case .trainingFinished:
            return "Training finished"
        }
    }

    @ViewBuilder
    private var headerTrailing: some View {
        switch viewModel.headerStatus {
        case .ready, .training:
            HStack(spacing: 7) {
                Text("hold")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                SaylessKeyBadge(key: viewModel.settings.key)
            }
        case .cameraOff:
            Button(action: { viewModel.onTurnCameraOn?() }) {
                Text("Turn it on")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Sayless.color(Sayless.Hex.needsYouOnLight))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
        case .missingPermission(_, let buttonTitle):
            Button(action: { viewModel.onFixMissingPermission?() }) {
                Text(buttonTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Sayless.color(Sayless.Hex.needsYouOnLight))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
        case .trainingFinished:
            Button(action: { viewModel.onSeeTrainingResult?() }) {
                Text("See how it did")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Sayless.color(Sayless.Hex.berry))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Tabs (40pt)

    private var tabsView: some View {
        HStack(spacing: 0) {
            tabButton(title: "Drafts", isSelected: viewModel.route.isDraftsTab) {
                viewModel.selectDraftsTab()
            }
            tabButton(title: "Settings", isSelected: viewModel.route == .settings) {
                viewModel.selectSettingsTab()
            }
        }
        .padding(3)
        .frame(height: Sayless.Menu.tabsHeight)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func tabButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(isSelected ? .white : Sayless.color(Sayless.Hex.ink))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? Sayless.color(Sayless.Hex.berry) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Drafts Tab (Recent 3)

    private var recentDraftsView: some View {
        let rows = viewModel.visibleDraftRows
        return VStack(alignment: .leading, spacing: Sayless.Menu.cardGap) {
            if rows.isEmpty {
                emptyDraftsPlaceholder
            } else {
                ForEach(rows) { row in
                    draftCard(row)
                }

                Button(action: { viewModel.openAllDrafts() }) {
                    HStack {
                        Text("All drafts")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.ink))
                        Spacer()
                        MenuChevronRightShape()
                            .stroke(
                                Sayless.color(Sayless.Hex.ink),
                                style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                            )
                            .frame(width: 16, height: 16)
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 16)
                    .frame(height: 42)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, -4)
            }
        }
        .padding(.top, 12)
    }

    // MARK: - All Drafts View

    private var allDraftsView: some View {
        let rows = viewModel.visibleDraftRows
        let estimatedListHeight: CGFloat = {
            if rows.isEmpty {
                return 12 + 65
            }
            return min(442, 12 + CGFloat(rows.count) * 82 + CGFloat(max(0, rows.count - 1)) * 8)
        }()
        let scrollHeight = min(442, measuredAllDraftsHeight ?? estimatedListHeight)

        return VStack(alignment: .leading, spacing: 0) {
            // Back header (44pt)
            HStack(spacing: 4) {
                Button(action: { viewModel.selectDraftsTab() }) {
                    MenuChevronLeftShape()
                        .stroke(
                            Sayless.color(Sayless.Hex.ink),
                            style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: 17, height: 17)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to recent drafts")

                Text("All drafts")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Sayless.color(Sayless.Hex.ink))
                Spacer()
            }
            .frame(height: 44)

            // Search box (36pt)
            HStack(spacing: 8) {
                MenuSearchIconShape()
                    .stroke(
                        Sayless.color(Sayless.Hex.menuTime),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 16, height: 16)

                MenuSearchField(
                    text: $viewModel.searchQuery,
                    placeholder: "Search",
                    onFocusChange: { focused in
                        viewModel.onSearchFocusChanged?(focused)
                    },
                    onEscape: {
                        viewModel.onRequestClose?()
                    }
                )
            }
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            // Scrollable list (12pt top padding + max 430pt content = 442pt max)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Sayless.Menu.cardGap) {
                    if rows.isEmpty {
                        emptyDraftsPlaceholder
                    } else {
                        ForEach(rows) { row in
                            draftCard(row)
                        }
                    }
                }
                .padding(.top, 12)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: MenuListHeightKey.self, value: proxy.size.height)
                    }
                )
            }
            .scrollIndicators(.hidden)
            .frame(height: scrollHeight)
            .onPreferenceChange(MenuListHeightKey.self) { height in
                if height > 0 {
                    measuredAllDraftsHeight = height
                }
            }

            // Footer (12pt top padding + 20pt row = 32pt)
            HStack {
                Text(viewModel.draftsCountLabel)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                Spacer()
                Button(action: { viewModel.clearAllDrafts() }) {
                    Text("Clear all")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                }
                .buttonStyle(.plain)
            }
            .frame(height: 20)
            .padding(.horizontal, 4)
            .padding(.top, 12)
        }
    }

    private var emptyDraftsPlaceholder: some View {
        Text(viewModel.emptyDraftsText)
            .font(.system(size: 15, weight: .regular))
            .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
    }

    private func draftCard(_ row: MenuDraftRowItem) -> some View {
        MenuCard {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.text)
                        .font(.system(size: 15, weight: .medium))
                        .lineSpacing(3)
                        .foregroundColor(Sayless.color(Sayless.Hex.ink))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(row.timeLabel)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundColor(Sayless.color(Sayless.Hex.menuTime))
                        .frame(height: 18, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: { viewModel.copyDraft(id: row.id) }) {
                    Group {
                        if row.isCopied {
                            MenuCheckIconShape()
                                .stroke(
                                    Color.white,
                                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                                )
                        } else {
                            MenuCopyIconShape()
                                .stroke(
                                    Sayless.color(Sayless.Hex.ink),
                                    style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                                )
                        }
                    }
                    .frame(width: 16, height: 16)
                    .frame(width: Sayless.Menu.draftCopySize, height: Sayless.Menu.draftCopySize)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(row.isCopied ? Sayless.color(Sayless.Hex.berry) : Sayless.color(Sayless.Hex.pinkPale))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(row.isCopied ? "Copied" : "Copy")
            }
            .padding(.top, 10)
            .padding(.trailing, 12)
            .padding(.bottom, 10)
            .padding(.leading, 14)
        }
    }

    // MARK: - Settings Tab

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: Sayless.Menu.cardGap) {
            // Card 1: Placement, After release, Model, Hold to talk
            MenuCard {
                VStack(spacing: 0) {
                    settingRow("Show it on the") {
                        segmentedControl(
                            options: HudPlacement.allCases.map { ($0.label, $0, CGFloat(1)) },
                            selection: viewModel.settings.placement
                        ) { viewModel.setPlacement($0) }
                    }

                    menuDivider

                    settingRow("When I let go") {
                        segmentedControl(
                            options: AfterReleaseMode.allCases.map { ($0.label, $0, CGFloat(1)) },
                            selection: viewModel.settings.afterRelease
                        ) { viewModel.setAfterRelease($0) }
                    }

                    menuDivider

                    settingRow("Model") {
                        segmentedControl(
                            options: [
                                (ModelProfile.faster.label, ModelProfile.faster, CGFloat(2)),
                                (ModelProfile.moreAccurate.label, ModelProfile.moreAccurate, CGFloat(3)),
                            ],
                            selection: viewModel.settings.profile
                        ) { viewModel.setProfile($0) }
                    }

                    menuDivider

                    settingRow("Hold to talk") {
                        MenuDropdownControl(
                            title: viewModel.settings.key.menuDisplayName,
                            items: DictationKey.allCases.map { key in
                                MenuDropdownItem(
                                    title: key.menuDisplayName,
                                    isSelected: key == viewModel.settings.key,
                                    action: { viewModel.selectKey(key) }
                                )
                            }
                        )
                    }
                }
            }

            // Card 2: Train on more data (+ optional Go back row)
            MenuCard {
                VStack(spacing: 0) {
                    Button(action: { viewModel.onOpenTraining?() }) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text("Train on more data")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(Sayless.color(Sayless.Hex.berry))
                                    .frame(height: 20, alignment: .leading)
                                Text(viewModel.trainingSubtitle)
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundColor(Sayless.color(Sayless.Hex.berry))
                                    .frame(height: 18, alignment: .leading)
                            }
                            Spacer()
                            MenuDiagonalArrowShape()
                                .stroke(
                                    Sayless.color(Sayless.Hex.berry),
                                    style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                                )
                                .frame(width: 18, height: 18)
                        }
                        .padding(.top, 11)
                        .padding(.trailing, 16)
                        .padding(.bottom, 11)
                        .padding(.leading, 14)
                        .frame(height: 60)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if viewModel.canGoBack {
                        menuDivider

                        settingRow(viewModel.trainedDateLabel) {
                            pickActionButton(title: "Go back to the old one", trailingIcon: .none) {
                                viewModel.onGoBackToPreviousModel?()
                            }
                        }
                    }
                }
            }

            // Card 3: Camera, Open at login, Permissions, Data folder
            MenuCard {
                VStack(spacing: 0) {
                    settingRow("Camera") {
                        MenuDropdownControl(
                            title: viewModel.selectedCameraName,
                            items: viewModel.cameras.map { cam in
                                MenuDropdownItem(
                                    title: cam.name,
                                    isSelected: (viewModel.settings.cameraID ?? viewModel.cameras.first?.id) == cam.id,
                                    action: { viewModel.selectCamera(id: cam.id) }
                                )
                            }
                        )
                    }

                    menuDivider

                    settingRow("Open at login") {
                        segmentedControl(
                            options: [("On", true, CGFloat(1)), ("Off", false, CGFloat(1))],
                            selection: viewModel.settings.openAtLogin
                        ) { viewModel.setOpenAtLogin($0) }
                    }

                    menuDivider

                    settingRow("Permissions") {
                        pickActionButton(title: viewModel.permissionsLabel, trailingIcon: .chevronRight) {
                            viewModel.onOpenPermissionsSettings?()
                        }
                    }

                    menuDivider

                    settingRow("Data folder") {
                        pickActionButton(title: "Show in Finder", trailingIcon: .diagonalArrow) {
                            viewModel.onShowDataFolder?()
                        }
                    }

                    if let restartOnboarding = viewModel.onRestartOnboarding {
                        menuDivider

                        settingRow("Onboarding") {
                            pickActionButton(title: "Run setup again", trailingIcon: .chevronRight) {
                                restartOnboarding()
                            }
                        }
                    }
                }
            }

            // Card 4: Quit
            MenuCard {
                Button(action: { viewModel.onQuit?() }) {
                    HStack {
                        Text("Quit")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.needsYouOnLight))
                        Spacer()
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 16)
                    .frame(height: 42)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 12)
    }

    // MARK: - Reusable Setting Components

    private var menuDivider: some View {
        Rectangle()
            .fill(Sayless.color(Sayless.Hex.menuLine))
            .frame(height: 1)
    }

    private func settingRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 0) {
            Text(label)
                .font(.system(size: 15, weight: .regular))
                .foregroundColor(Sayless.color(Sayless.Hex.ink))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 6)
            control()
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: Sayless.Menu.settingRowHeight)
    }

    private func segmentedControl<T: Equatable>(
        options: [(String, T, CGFloat)],
        selection: T,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        let totalWeight = options.reduce(CGFloat(0)) { $0 + $1.2 }
        let innerWidth = Sayless.Menu.controlWidth - 6

        return HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = option.1 == selection
                let segWidth = innerWidth * (option.2 / totalWeight)
                Button(action: { onSelect(option.1) }) {
                    Text(option.0)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(isSelected ? .white : Sayless.color(Sayless.Hex.ink))
                        .lineLimit(1)
                        .frame(width: segWidth, height: Sayless.Menu.controlHeight - 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Sayless.color(Sayless.Hex.berry) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .frame(width: Sayless.Menu.controlWidth, height: Sayless.Menu.controlHeight)
        .background(Sayless.color(Sayless.Hex.menuPanel))
        .clipShape(RoundedRectangle(cornerRadius: Sayless.Menu.controlRadius, style: .continuous))
    }

    fileprivate enum PickTrailingIcon {
        case none
        case chevronDown
        case chevronRight
        case diagonalArrow
    }

    private func pickActionButton(
        title: String,
        trailingIcon: PickTrailingIcon,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            pickButtonFace(title: title, trailingIcon: trailingIcon)
        }
        .buttonStyle(.plain)
    }

    fileprivate static func pickButtonFace(title: String, trailingIcon: PickTrailingIcon) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Sayless.color(Sayless.Hex.ink))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            switch trailingIcon {
            case .none:
                EmptyView()
            case .chevronDown:
                MenuChevronDownShape()
                    .stroke(
                        Sayless.color(Sayless.Hex.ink),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 16, height: 16)
            case .chevronRight:
                MenuChevronRightShape()
                    .stroke(
                        Sayless.color(Sayless.Hex.ink),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 16, height: 16)
            case .diagonalArrow:
                MenuDiagonalArrowShape()
                    .stroke(
                        Sayless.color(Sayless.Hex.ink),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 16, height: 16)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(width: Sayless.Menu.controlWidth, height: Sayless.Menu.controlHeight)
        .background(Sayless.color(Sayless.Hex.menuPanel))
        .clipShape(RoundedRectangle(cornerRadius: Sayless.Menu.controlRadius, style: .continuous))
        .contentShape(Rectangle())
    }

    private func pickButtonFace(title: String, trailingIcon: PickTrailingIcon) -> some View {
        Self.pickButtonFace(title: title, trailingIcon: trailingIcon)
    }
}

// MARK: - White Menu Card Container

private struct MenuCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: Sayless.Menu.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Sayless.Menu.cardRadius, style: .continuous)
                    .strokeBorder(Sayless.color(Sayless.Hex.berry, alpha: 0.08), lineWidth: 1)
            )
    }
}

// MARK: - List Height Preference

private struct MenuListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

// MARK: - Native Dropdown Control (Visual-Matched .pickkey + NSMenu)

private struct MenuDropdownItem {
    let title: String
    let isSelected: Bool
    let action: () -> Void
}

private struct MenuDropdownControl: View {
    let title: String
    let items: [MenuDropdownItem]

    @State private var anchorView: NSView?

    var body: some View {
        Button(action: showMenu) {
            MenuView.pickButtonFace(title: title, trailingIcon: .chevronDown)
        }
        .buttonStyle(.plain)
        .background(MenuAnchorResolver { view in
            anchorView = view
        })
    }

    private func showMenu() {
        guard !items.isEmpty else { return }
        let menu = NSMenu()
        let proxy = MenuActionProxy()
        for (idx, item) in items.enumerated() {
            let menuItem = NSMenuItem(title: item.title, action: #selector(MenuActionProxy.invoke(_:)), keyEquivalent: "")
            menuItem.tag = idx
            menuItem.target = proxy
            menuItem.state = item.isSelected ? .on : .off
            proxy.actions[idx] = item.action
            menu.addItem(menuItem)
        }

        if let anchorView {
            let origin = NSPoint(x: 0, y: anchorView.bounds.height + 4)
            _ = withExtendedLifetime(proxy) {
                menu.popUp(positioning: nil, at: origin, in: anchorView)
            }
        } else {
            let loc = NSEvent.mouseLocation
            _ = withExtendedLifetime(proxy) {
                menu.popUp(positioning: nil, at: loc, in: nil)
            }
        }
    }
}

private final class MenuActionProxy: NSObject {
    var actions: [Int: () -> Void] = [:]

    @objc func invoke(_ sender: NSMenuItem) {
        actions[sender.tag]?()
    }
}

private struct MenuAnchorResolver: NSViewRepresentable {
    var onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onResolve(view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onResolve(nsView)
        }
    }
}

// MARK: - Search Field (NSTextField with Non-Activating Key Focus Handshake)

private struct MenuSearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onFocusChange: (Bool) -> Void
    var onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusAwareTextField {
        let field = FocusAwareTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        field.textColor = Sayless.nsColor(Sayless.Hex.ink)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .regular),
                .foregroundColor: Sayless.nsColor(Sayless.Hex.menuTime, alpha: 0.78),
            ]
        )
        field.stringValue = text
        field.onWillActivateSearch = {
            context.coordinator.parent.onFocusChange(true)
        }
        field.setAccessibilityLabel("Search drafts")
        return field
    }

    func updateNSView(_ nsView: FocusAwareTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MenuSearchField

        init(_ parent: MenuSearchField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChange(true)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onFocusChange(false)
                parent.onEscape()
                return true
            }
            return false
        }
    }
}

private final class FocusAwareTextField: NSTextField {
    var onWillActivateSearch: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onWillActivateSearch?()
        if let panel = window as? MenuPanel {
            panel.setSearchActive(true)
        }
        window?.makeKey()
        super.mouseDown(with: event)
    }
}
