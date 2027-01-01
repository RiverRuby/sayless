import AppKit
import Contract
import Look
import SwiftUI

// MARK: - Root Onboarding Flow View

public struct SetupFlowView: View {
    @ObservedObject public var viewModel: SetupViewModel

    public init(viewModel: SetupViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            switch viewModel.step {
            case .opener:
                OpenerScreenView(viewModel: viewModel)
            case .holdToTest:
                HoldToTestScreenView(viewModel: viewModel)
            case .camera:
                CameraScreenView(viewModel: viewModel)
            case .cameraBlocked:
                CameraBlockedScreenView(viewModel: viewModel)
            case .typing:
                TypingScreenView(viewModel: viewModel)
            case .getInFrame:
                GetInFrameScreenView(viewModel: viewModel)
            case .firstTry:
                FirstTryScreenView(viewModel: viewModel)
            case .pickASpot:
                PickASpotScreenView(viewModel: viewModel)
            case .teach:
                TeachScreenView(viewModel: viewModel)
            case .done:
                DoneScreenView(viewModel: viewModel)
            }
        }
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .environment(\.colorScheme, .light)
    }
}

// MARK: - 01 Opener

struct OpenerScreenView: View {
    @ObservedObject var viewModel: SetupViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let tagline = Array("Type without speaking.")
    @State private var startDate = Date()

    var body: some View {
        if viewModel.isSnapshot || reduceMotion {
            content(topOpacity: 1.0, visibleChars: Self.tagline.count)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let elapsed = timeline.date.timeIntervalSince(startDate)
                let phase = (elapsed.truncatingRemainder(dividingBy: 9.0)) / 9.0
                content(
                    topOpacity: openerTopOpacity(phase: phase),
                    visibleChars: openerVisibleCharCount(phase: phase)
                )
            }
        }
    }

    private func content(topOpacity: Double, visibleChars: Int) -> some View {
        ZStack(alignment: .topLeading) {
            Sayless.color(Sayless.Hex.pink)

            // Huge berry logo on the left: 641.19 x 640
            ZStack {
                SaylessTop()
                    .fill(Sayless.color(Sayless.Hex.berry))
                    .opacity(topOpacity)
                SaylessLine(filled: 1.0)
                    .fill(Sayless.color(Sayless.Hex.berry))
            }
            .frame(width: 641.19, height: 640.0)
            .accessibilityLabel("The sayless logo")

            // "Type without speaking." inside the bottom bar
            HStack(spacing: 0) {
                ForEach(Array(Self.tagline.enumerated()), id: \.offset) { idx, ch in
                    Text(String(ch))
                        .font(Archivo.font(size: 56, weight: 500, width: 100))
                        .tracking(-1.68)
                        .foregroundColor(Sayless.color(Sayless.Hex.pink))
                        .opacity(idx < visibleChars ? 1.0 : 0.0)
                }
            }
            .frame(height: 150.8, alignment: .center)
            .offset(x: 38, y: 489.2)
            .accessibilityLabel("Type without speaking.")

            // Wordmark on top right
            SaylessWordmark()
                .fill(Sayless.color(Sayless.Hex.berry))
                .frame(width: 223, height: 50.3)
                .offset(x: 689, y: 56)
                .accessibilityLabel("sayless")

            // "Set it up" button on bottom right
            Button(action: { viewModel.beginSetup() }) {
                Text("Set it up")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 223, height: 60)
                    .background(Sayless.color(Sayless.Hex.berry))
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            }
            .buttonStyle(.plain)
            .offset(x: 689, y: 535)
        }
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .clipped()
    }

    private func openerTopOpacity(phase: Double) -> Double {
        let keys: [(Double, Double)] = [
            (0.00, 1.0), (0.05, 1.0), (0.09, 0.55), (0.13, 0.95),
            (0.17, 0.50), (0.21, 1.0), (0.25, 0.60), (0.29, 1.0), (1.00, 1.0),
        ]
        for i in 0..<(keys.count - 1) {
            let (t0, v0) = keys[i]
            let (t1, v1) = keys[i + 1]
            if phase >= t0 && phase <= t1 {
                let frac = t1 > t0 ? (phase - t0) / (t1 - t0) : 0
                return v0 + (v1 - v0) * frac
            }
        }
        return 1.0
    }

    private func openerVisibleCharCount(phase: Double) -> Int {
        guard phase >= 0.28 else { return 0 }
        let step = 0.00842
        let count = Int(floor((phase - 0.28) / step)) + 1
        return min(Self.tagline.count, max(0, count))
    }
}

// MARK: - 02 Hold to Test

struct HoldToTestScreenView: View {
    @ObservedObject var viewModel: SetupViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedKey: DictationKey { viewModel.settings.key }

    private var heroFontSize: CGFloat {
        switch selectedKey {
        case .rightShift: return 81
        case .rightOption: return 74
        case .rightCommand: return 63
        }
    }

    private var statusMessage: String {
        if viewModel.testKeyDone { return "That works." }
        if viewModel.testKeyHeld { return "Keep holding" }
        if viewModel.testKeyShort { return "A little longer" }
        return "Try it. Hold right \(selectedKey.shortName)."
    }

    private var otherSymbolsText: String {
        DictationKey.allCases
            .filter { $0 != selectedKey }
            .map(\.symbol)
            .joined(separator: " or ")
    }

    private var topOpacity: Double {
        if viewModel.testKeyHeld && !viewModel.testKeyDone && !reduceMotion && !viewModel.isSnapshot {
            let p = viewModel.testKeyProgress
            return 0.7 + 0.3 * sin(p * 60.0) * sin(p * 23.0 + 1.0)
        }
        return (viewModel.testKeyDone || viewModel.testKeyHeld) ? 1.0 : 0.35
    }

    var body: some View {
        let fs = heroFontSize
        ZStack(alignment: .topLeading) {
            Sayless.color(Sayless.Hex.hud)

            // Eyebrow: x=64, y=56
            Text("Silent dictation via lip reading")
                .font(Archivo.font(size: 26, weight: 700, width: 100))
                .tracking(-0.39)
                .foregroundColor(Sayless.color(Sayless.Hex.pink))
                .frame(height: 32, alignment: .center)
                .offset(x: 64, y: 56)

            // Hero headline: x=62, y=112, height=112
            HStack(alignment: .center, spacing: 0) {
                Text("Hold \(selectedKey.shortName) to")
                    .font(Archivo.font(size: fs, weight: 800, width: 100))
                    .tracking(-0.03 * fs)
                    .foregroundColor(Sayless.color(Sayless.Hex.pink))
                SaylessWordmark()
                    .fill(Color.white)
                    .frame(width: fs * 4.148, height: fs * 0.935)
                    .padding(.leading, fs * 0.24)
                    .offset(y: fs * 0.085)
                Text(".")
                    .font(Archivo.font(size: fs, weight: 800, width: 100))
                    .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    .padding(.leading, fs * 0.02)
            }
            .frame(height: 112, alignment: .center)
            .offset(x: 62, y: 112)

            // Status row: x=64, y=246, w=832, h=60
            HStack(alignment: .center) {
                HStack(spacing: 18) {
                    SaylessMark(
                        top: topOpacity,
                        line: CGFloat(viewModel.testKeyProgress),
                        trackOpacity: 0.28,
                        color: Sayless.color(Sayless.Hex.pink)
                    )
                    .frame(width: 44, height: 44)

                    Text(statusMessage)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundColor(.white)
                }

                Spacer()

                if viewModel.testKeyDone {
                    Button(action: { viewModel.continueFromKeyTest() }) {
                        Text("Continue")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.ink))
                            .padding(.horizontal, 30)
                            .frame(height: 56)
                            .background(Sayless.color(Sayless.Hex.pink))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("Rather use your right \(otherSymbolsText)? Hold that one.")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
                }
            }
            .frame(width: 832, height: 60)
            .offset(x: 64, y: 246)

            // Passive keyboard keys (exact coordinates from FinalKey.dc.html)
            keyboardPassiveKey(label: "", x: -34, y: 348, w: 84)
            keyboardPassiveKey(label: "G", x: 60, y: 348, w: 84)
            keyboardPassiveKey(label: "H", x: 154, y: 348, w: 84)
            keyboardPassiveKey(label: "J", x: 248, y: 348, w: 84)
            keyboardPassiveKey(label: "K", x: 342, y: 348, w: 84)
            keyboardPassiveKey(label: "L", x: 436, y: 348, w: 84)
            keyboardPassiveKey(label: ";", x: 530, y: 348, w: 84)
            keyboardPassiveKey(label: "'", x: 624, y: 348, w: 84)
            keyboardReturnKey(x: 718, y: 348, w: 178)

            keyboardPassiveKey(label: "", x: -66, y: 442, w: 84)
            keyboardPassiveKey(label: "V", x: 28, y: 442, w: 84)
            keyboardPassiveKey(label: "B", x: 122, y: 442, w: 84)
            keyboardPassiveKey(label: "N", x: 216, y: 442, w: 84)
            keyboardPassiveKey(label: "M", x: 310, y: 442, w: 84)
            keyboardPassiveKey(label: ",", x: 404, y: 442, w: 84)
            keyboardPassiveKey(label: ".", x: 498, y: 442, w: 84)
            keyboardPassiveKey(label: "/", x: 592, y: 442, w: 84)

            keyboardPassiveKey(label: "", x: -40, y: 536, w: 440)
            keyboardPassiveKey(label: "", x: 624, y: 536, w: 84)
            keyboardPassiveKey(label: "", x: 718, y: 536, w: 84)
            keyboardPassiveKey(label: "", x: 812, y: 536, w: 84)

            // Interactive keys: shift, command, option
            keyboardInteractiveKey(key: .rightShift, x: 686, y: 442, w: 210)
            keyboardInteractiveKey(key: .rightCommand, x: 410, y: 536, w: 110)
            keyboardInteractiveKey(key: .rightOption, x: 530, y: 536, w: 84)
        }
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .clipped()
    }

    private func keyboardPassiveKey(label: String, x: CGFloat, y: CGFloat, w: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Sayless.color(Sayless.Hex.keyDarkShadow))
                .offset(y: 6)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Sayless.color(Sayless.Hex.keyDarkBg))
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 21, weight: .medium))
                    .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
            }
        }
        .frame(width: w, height: 84)
        .offset(x: x, y: y)
        .accessibilityHidden(true)
    }

    private func keyboardReturnKey(x: CGFloat, y: CGFloat, w: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Sayless.color(Sayless.Hex.keyDarkShadow))
                .offset(y: 6)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Sayless.color(Sayless.Hex.keyDarkBg))
            Text("return")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
                .padding(.trailing, 12)
                .padding(.bottom, 10)
        }
        .frame(width: w, height: 84)
        .offset(x: x, y: y)
        .accessibilityHidden(true)
    }

    private func keyboardInteractiveKey(key: DictationKey, x: CGFloat, y: CGFloat, w: CGFloat) -> some View {
        let isSelected = (selectedKey == key)
        let isDown = isSelected && viewModel.testKeyHeld
        let bg = isSelected ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.keyDarkBg)
        let fg = isSelected ? Sayless.color(Sayless.Hex.ink) : Sayless.color(Sayless.Hex.pink)
        let border = isSelected ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.keyDarkBorder)
        let shadowColor = isSelected ? Sayless.color(Sayless.Hex.keyPinkShadow) : Sayless.color(Sayless.Hex.keyDarkShadow)
        let shadowY: CGFloat = isDown ? 1 : (isSelected ? 7 : 6)
        let offsetY: CGFloat = isDown ? 6 : 0

        return VStack(alignment: .trailing, spacing: 0) {
            Text(key.symbol)
                .font(.system(size: 20, weight: .regular))
                .foregroundColor(fg)
            Spacer()
            Text(key.shortName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(fg)
        }
        .padding(.top, 8)
        .padding(.trailing, 10)
        .padding(.bottom, 9)
        .padding(.leading, 10)
        .frame(width: w, height: 84, alignment: .trailing)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(shadowColor)
                    .offset(y: shadowY)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(bg)
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(border, lineWidth: 2)
        )
        .offset(x: x, y: y + offsetY)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !viewModel.testKeyHeld {
                        viewModel.beginKeyTestHold(key: key)
                    }
                }
                .onEnded { _ in
                    viewModel.endKeyTestHold()
                }
        )
        .accessibilityLabel("Hold \(key.shortName)")
    }
}

// MARK: - 03 Camera

struct CameraScreenView: View {
    @ObservedObject var viewModel: SetupViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate = Date()

    var body: some View {
        SetupSplitPane(step: 3) {
            VStack(alignment: .leading, spacing: 20) {
                SetupHeading(text: "It needs to\nsee your face")
                SetupBodyText(text: "sayless reads your lips through the camera while you hold the key. The video never leaves this Mac.")
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton("Allow camera", horizontalPad: 24) {
                    viewModel.allowCamera()
                }
            }
        } right: {
            if viewModel.isSnapshot || reduceMotion {
                SaylessMark(top: 1.0, line: 0.0, trackOpacity: 0.22, color: Sayless.color(Sayless.Hex.pink))
                    .frame(width: 210, height: 210)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let t = timeline.date.timeIntervalSince(startDate)
                    let top = 0.8 + 0.2 * sin(t * 2.7)
                    SaylessMark(top: top, line: 0.0, trackOpacity: 0.22, color: Sayless.color(Sayless.Hex.pink))
                        .frame(width: 210, height: 210)
                }
            }
        }
    }
}

// MARK: - 03b Camera Blocked

struct CameraBlockedScreenView: View {
    @ObservedObject var viewModel: SetupViewModel

    var body: some View {
        SetupSplitPane(step: 3) {
            VStack(alignment: .leading, spacing: 20) {
                SetupHeading(text: "The camera\nis still off")
                SetupBodyText(text: "macOS only asks once. Turn sayless on under Privacy & Security, then Camera, and this screen moves on by itself.")
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton("Open Settings", horizontalPad: 24) {
                    viewModel.openCameraSettings()
                }
                SaylessSecondaryButton("Not now", horizontalPad: 24) {
                    viewModel.skipBlockedCamera()
                }
            }
        } right: {
            SaylessMark(top: 1.0, line: 1.0, trackOpacity: 1.0, color: Sayless.color(Sayless.Hex.needsYouOnDark))
                .frame(width: 210, height: 209.6)
        }
    }
}

// MARK: - 04 Typing

struct TypingScreenView: View {
    @ObservedObject var viewModel: SetupViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate = Date()

    var body: some View {
        SetupSplitPane(step: 4) {
            VStack(alignment: .leading, spacing: 20) {
                SetupHeading(text: "Now let it type")
                SetupBodyText(text: "Two switches in System Settings. Flip them and come back.")

                VStack(spacing: 0) {
                    permissionRow(
                        title: "Input Monitoring",
                        subtitle: "So it knows you’re holding \(viewModel.settings.key.lowerDisplayName)",
                        granted: viewModel.permissions.inputMonitoring,
                        action: { viewModel.openInputMonitoringSettings() }
                    )
                    permissionRow(
                        title: "Accessibility",
                        subtitle: "So it can type into your other apps",
                        granted: viewModel.permissions.accessibility,
                        action: { viewModel.openAccessibilitySettings() }
                    )
                }
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton("Continue", horizontalPad: 24) {
                    viewModel.continueFromTyping()
                }
            }
        } right: {
            if viewModel.isSnapshot || reduceMotion {
                SaylessMark(top: 1.0, line: 1.0, trackOpacity: 0.3, color: Sayless.color(Sayless.Hex.pink))
                    .frame(width: 210, height: 210)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let phase = timeline.date.timeIntervalSince(startDate).truncatingRemainder(dividingBy: 1.7) / 1.7
                    let fill = min(1.0, phase / 0.55)
                    SaylessMark(top: 1.0, line: CGFloat(fill), trackOpacity: 0.3, color: Sayless.color(Sayless.Hex.pink))
                        .frame(width: 210, height: 210)
                }
            }
        }
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Sayless.color(Sayless.Hex.stepOff))
                .frame(height: 1)

            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Sayless.color(Sayless.Hex.ink))
                    Text(subtitle)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                }
                Spacer(minLength: 0)
                if granted {
                    HStack(spacing: 8) {
                        SetupCheckCircle(checked: true)
                        Text("On")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.berry))
                    }
                } else {
                    Button(action: action) {
                        Text("Open Settings")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 40)
                            .background(Sayless.color(Sayless.Hex.berry))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 16)
        }
    }
}

// MARK: - 05 Get in Frame

struct GetInFrameScreenView: View {
    @ObservedObject var viewModel: SetupViewModel

    var body: some View {
        SetupSplitPane(step: 5) {
            VStack(alignment: .leading, spacing: 20) {
                SetupHeading(text: "Get in frame")
                SetupBodyText(text: "Sit about an arm’s length away, with the light in front of you.")

                VStack(alignment: .leading, spacing: 14) {
                    checkRow(label: "Face found", checked: viewModel.isFaceFound)
                    checkRow(label: "Enough light", checked: viewModel.isDistanceAndLightOK)
                    checkRow(label: "Nothing in the way", checked: viewModel.isNothingInTheWay)
                }
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton("Looks good", horizontalPad: 24) {
                    viewModel.continueFromFrame()
                }
            }
        } right: {
            SetupCameraFrameView(
                previewImage: viewModel.isSnapshot ? nil : viewModel.previewImage,
                faceOpen: viewModel.isSnapshot ? 1.0 : max(0.36, viewModel.faceSignal.open)
            )
        }
    }

    private func checkRow(label: String, checked: Bool) -> some View {
        HStack(spacing: 12) {
            SetupCheckCircle(checked: checked)
            Text(label)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(Sayless.color(Sayless.Hex.ink))
        }
        .frame(height: 24)
    }
}

// MARK: - 06 First Try

struct FirstTryScreenView: View {
    @ObservedObject var viewModel: SetupViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var returnFlash: Bool = false

    private var promptText: String {
        switch viewModel.firstTryPhase {
        case .done:
            return "You just typed that without a sound."
        case .confirmReturn:
            return "Looks right? Press return to type it."
        case .hold:
            if viewModel.firstTryHeld {
                return viewModel.firstTryLitWords >= SetupViewModel.firstTryWords.count
                    ? "Now let go."
                    : "Keep going."
            }
            return "Hold \(viewModel.settings.key.lowerDisplayName) and say this without a sound."
        }
    }

    private var ctaText: String {
        viewModel.firstTryPhase == .done ? "Continue" : "Skip"
    }

    var body: some View {
        let isReturn = viewModel.firstTryPhase == .confirmReturn
        let isHeld = viewModel.firstTryHeld

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SaylessWordmark()
                    .fill(Sayless.color(Sayless.Hex.berry))
                    .frame(width: 104, height: 23.4)
                Spacer()
                SaylessStepBar(current: 6)
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 26) {
                Text(promptText)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))

                // Sentence: "Nobody can hear me type this."
                sentenceText
                    .font(Archivo.font(size: 60, weight: 800, width: 100))
                    .tracking(-1.5)
                    .lineSpacing(4)

                // Side-by-side keys: Shift on left, Return on right (slowly flashing when ready to press Return).
                HStack(alignment: .center, spacing: 14) {
                    firstTryKeyCap(
                        label: viewModel.settings.key.lowerDisplayName,
                        symbol: viewModel.settings.key.symbol,
                        isHot: false,
                        isDown: isHeld,
                        isFlashing: false
                    )
                    .opacity(isReturn ? 0.5 : 1.0)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !isReturn && !viewModel.firstTryHeld {
                                    viewModel.beginFirstTryHold()
                                }
                            }
                            .onEnded { _ in
                                if viewModel.firstTryHeld {
                                    viewModel.endFirstTryHold()
                                }
                            }
                    )

                    Button(action: { viewModel.confirmFirstTryReturn() }) {
                        firstTryKeyCap(
                            label: "return",
                            symbol: "↩",
                            isHot: isReturn,
                            isDown: false,
                            isFlashing: isReturn && returnFlash && !reduceMotion && !viewModel.isSnapshot
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!isReturn)
                    .opacity(isReturn ? 1.0 : 0.4)
                }
                .onChange(of: isReturn) { _, active in
                    if active && !reduceMotion && !viewModel.isSnapshot {
                        returnFlash = false
                        withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                            returnFlash = true
                        }
                    } else {
                        withAnimation(.default) {
                            returnFlash = false
                        }
                    }
                }
                .onAppear {
                    if isReturn && !reduceMotion && !viewModel.isSnapshot {
                        withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                            returnFlash = true
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            HStack {
                SaylessPrimaryButton(ctaText, horizontalPad: 24) {
                    viewModel.continueFromFirstTry()
                }
            }
        }
        .padding(.top, 44)
        .padding(.horizontal, 52)
        .padding(.bottom, 40)
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .background(Color.white)
    }

    private var sentenceText: Text {
        SetupViewModel.firstTryWords.enumerated().reduce(Text("")) { acc, pair in
            let (index, word) = pair
            let sep = index == 0 ? "" : " "
            let color = index < viewModel.firstTryLitWords
                ? Sayless.color(Sayless.Hex.berry)
                : Sayless.color(0xAB7288)
            return acc + Text(sep + word).foregroundColor(color)
        }
    }

    private func firstTryKeyCap(label: String, symbol: String, isHot: Bool, isDown: Bool, isFlashing: Bool) -> some View {
        let bg: Color = {
            if isDown { return Sayless.color(Sayless.Hex.berry) }
            if isHot { return isFlashing ? Sayless.color(0x9E1448) : Sayless.color(Sayless.Hex.berry) }
            return Sayless.color(Sayless.Hex.pinkPale)
        }()
        let fg = (isDown || isHot) ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.ink)
        let shadowColor = isDown
            ? Sayless.color(0x2B0312)
            : (isHot ? Sayless.color(Sayless.Hex.keyBerryShadow) : Sayless.color(Sayless.Hex.keyLightShadow))
        let shadowY: CGFloat = isDown ? 1 : 5
        let offsetY: CGFloat = isDown ? 4 : 0

        return HStack(alignment: .bottom) {
            Text(label)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(fg)
            Spacer()
            Text(symbol)
                .font(.system(size: 22, weight: .medium))
                .foregroundColor(fg)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(width: 212, height: 76, alignment: .bottom)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(shadowColor)
                    .offset(y: shadowY)
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(bg)
            }
        )
        .offset(y: offsetY)
    }
}

private func liveMenuBarClock() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US")
    f.dateFormat = "EEE h:mm a"
    return f.string(from: Date())
}

// MARK: - 07 Pick a Spot

struct PickASpotScreenView: View {
    @ObservedObject var viewModel: SetupViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var demoTimeMs: Int = 4300 // LETGO default matching 07-pick-a-spot@2x.png

    private static let openMs = 1100
    private static let talkMs = 1500
    private static let pauseMs = 3700
    private static let letGoMs = 4300
    private static let typeMs = 6900
    private static let goneMs = 8300
    private static let endMs = 9600
    private static let rawWords = "can we move the sink to thursday".split(separator: " ").map(String.init)
    private static let finalSentence = "Can we move the sync to Thursday?"

    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        let t = (viewModel.isSnapshot || reduceMotion) ? Self.letGoMs : demoTimeMs
        let placement = viewModel.settings.placement
        let isWide = (placement == .bottom)
        let isLeft = (placement == .left)

        let down = t >= (Self.openMs - 300) && t < Self.letGoMs
        let wordCount = min(Self.rawWords.count, max(1, (t - Self.talkMs) / 290 + 1))
        let said = t >= Self.pauseMs
        let showTile = t >= Self.openMs && t < Self.talkMs
        let showTalk = t >= Self.talkMs && t < Self.letGoMs
        let showReview = t >= Self.letGoMs && t < Self.typeMs
        let showToast = t >= Self.typeMs && t < Self.goneMs
        let showCard = showTalk || showReview
        let showRetKey = t >= Self.letGoMs && t < (Self.typeMs + 300)

        let wordsText = (showTalk && !said)
            ? Self.rawWords.prefix(wordCount).joined(separator: " ")
            : Self.finalSentence
        let wordColor = (showTalk && !said) ? Sayless.color(Sayless.Hex.hudDim) : Color.white
        let topO = (down && t >= Self.openMs)
            ? (said ? 0.3 : 0.75 + 0.25 * sin(Double(t) / 160.0))
            : 1.0
        let lineO = (down && t >= Self.openMs && !said) ? 0.3 : 1.0
        let typedNote = t >= Self.typeMs ? Self.finalSentence : ""

        let kName = showRetKey ? "return" : viewModel.settings.key.lowerDisplayName
        let kSym = showRetKey ? "↩" : viewModel.settings.key.symbol
        let kPressed = down || (showRetKey && t >= Self.typeMs)
        let kBg = (down || showRetKey) ? Sayless.color(Sayless.Hex.berry) : Sayless.color(Sayless.Hex.pinkPale)
        let kFg = (down || showRetKey) ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.ink)
        let kShadow = kPressed
            ? Sayless.color(0x2B0312)
            : (showRetKey ? Sayless.color(Sayless.Hex.keyBerryShadow) : Sayless.color(Sayless.Hex.keyLightShadow))
        let kShadowY: CGFloat = kPressed ? 1 : 4
        let kOffsetY: CGFloat = kPressed ? 3 : 0
        let caption: String = down
            ? "Hold and talk silently"
            : (showReview ? "Let go, then press return" : (t >= Self.typeMs ? "It types it for you" : "Hold to start"))

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                SaylessWordmark()
                    .fill(Sayless.color(Sayless.Hex.berry))
                    .frame(width: 104, height: 23.4)
                Spacer()
                SaylessStepBar(current: 7)
            }

            Spacer(minLength: 0)

            // Title + segmented control row
            HStack(alignment: .bottom, spacing: 32) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Where should it show up?")
                        .font(Archivo.font(size: 38, weight: 800, width: 108))
                        .tracking(-0.76)
                        .foregroundColor(Sayless.color(Sayless.Hex.ink))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text("You can move it later in Settings.")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                }
                Spacer(minLength: 0)

                // Segmented picker: 300 x 44, radius 12, padding 4, bg #f7dde5
                HStack(spacing: 0) {
                    ForEach(HudPlacement.allCases, id: \.self) { option in
                        let selected = (option == placement)
                        Button(action: {
                            viewModel.selectPlacement(option)
                            if demoTimeMs < Self.openMs || demoTimeMs >= Self.goneMs {
                                demoTimeMs = Self.openMs
                            }
                        }) {
                            Text(option.label)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(selected ? .white : Sayless.color(Sayless.Hex.ink))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(selected ? Sayless.color(Sayless.Hex.berry) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .frame(width: 300, height: 44)
                .background(Sayless.color(Sayless.Hex.menuPanel))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Spacer(minLength: 0)

            // Demo canvas: 856 x 336, radius 16, bg #ffb3cb
            ZStack(alignment: .topLeading) {
                Sayless.color(Sayless.Hex.pink)

                // Mock menu bar: height 28, bg #fff5f8
                HStack(spacing: 12) {
                    Spacer()
                    SaylessMark(
                        top: topO,
                        line: lineO >= 0.99 ? 1 : 0,
                        trackOpacity: lineO,
                        color: Sayless.color(Sayless.Hex.ink)
                    )
                    .frame(width: 15, height: 15)
                    Text(viewModel.isSnapshot ? "Wed 3:30 PM" : liveMenuBarClock())
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Sayless.color(Sayless.Hex.ink))
                }
                .padding(.horizontal, 16)
                .frame(width: 856, height: 28)
                .background(Sayless.color(0xFFF5F8))

                // Mock app window: x=178, y=48, w=500, h=248
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { _ in
                            Circle()
                                .fill(Sayless.color(0xE4D8DD))
                                .frame(width: 9, height: 9)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Sayless.color(0xEFE6EA)).frame(height: 1)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(viewModel.isSnapshot ? "Before I post" : "Notes")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.ink))
                        Text("Record the demo")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundColor(Sayless.color(Sayless.Hex.ink))
                        HStack(spacing: 2) {
                            if !typedNote.isEmpty {
                                Text(typedNote)
                                    .font(.system(size: 15, weight: .regular))
                                    .foregroundColor(Sayless.color(Sayless.Hex.ink))
                            }
                            Rectangle()
                                .fill(Sayless.color(Sayless.Hex.berry))
                                .frame(width: 2, height: 18)
                        }
                        .frame(height: 22)
                    }
                    .padding(.vertical, 18)
                    .padding(.horizontal, 84)
                    Spacer()
                }
                .frame(width: 500, height: 248, alignment: .topLeading)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: Sayless.color(Sayless.Hex.berry, alpha: 0.18), radius: 20, x: 0, y: 16)
                .offset(x: 178, y: 48)

                // Demo HUD overlay scaled 0.8x
                demoHUDOverlay(
                    isWide: isWide,
                    isLeft: isLeft,
                    showTile: showTile,
                    showToast: showToast,
                    showCard: showCard,
                    showReview: showReview,
                    wordsText: wordsText,
                    wordColor: wordColor,
                    topO: topO,
                    lineO: lineO
                )
            }
            .frame(width: 856, height: 336)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer(minLength: 0)

            // Bottom row: Continue + mini key legend
            HStack(alignment: .center) {
                SaylessPrimaryButton("Continue", horizontalPad: 24) {
                    viewModel.continueFromPickASpot()
                }
                Spacer()
                HStack(spacing: 14) {
                    HStack {
                        Text(kName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(kFg)
                        Spacer()
                        Text(kSym)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(kFg)
                    }
                    .padding(.horizontal, 12)
                    .frame(width: 128, height: 38)
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(kShadow)
                                .offset(y: kShadowY)
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(kBg)
                        }
                    )
                    .offset(y: kOffsetY)

                    Text(caption)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                    Spacer(minLength: 0)
                }
                .frame(width: 356, alignment: .leading)
            }
        }
        .padding(.top, 44)
        .padding(.horizontal, 52)
        .padding(.bottom, 40)
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .background(Color.white)
        .onReceive(timer) { _ in
            guard !viewModel.isSnapshot, !reduceMotion else { return }
            demoTimeMs = (demoTimeMs + 100) % Self.endMs
        }
    }

    @ViewBuilder
    private func demoHUDOverlay(
        isWide: Bool,
        isLeft: Bool,
        showTile: Bool,
        showToast: Bool,
        showCard: Bool,
        showReview: Bool,
        wordsText: String,
        wordColor: Color,
        topO: Double,
        lineO: Double
    ) -> some View {
        let alignment: Alignment = isWide ? .bottom : (isLeft ? .topLeading : .topTrailing)
        let anchor: UnitPoint = isWide ? .bottom : (isLeft ? .topLeading : .topTrailing)

        ZStack(alignment: alignment) {
            Color.clear
            Group {
                if showTile {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Sayless.color(Sayless.Hex.hud))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
                            )
                            .shadow(color: Sayless.color(Sayless.Hex.berry, alpha: 0.38), radius: 22, x: 0, y: 18)
                        SaylessMark(top: topO, line: lineO >= 0.99 ? 1 : 0, trackOpacity: lineO, color: Sayless.color(Sayless.Hex.pink))
                            .frame(width: 18, height: 18)
                    }
                    .frame(width: 62, height: 56)
                } else if showToast {
                    HStack(spacing: 12) {
                        if !isLeft && !isWide {
                            Text("Inserted")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                            SaylessMark(top: topO, line: 1, color: Sayless.color(Sayless.Hex.pink))
                                .frame(width: 18, height: 18)
                        } else {
                            SaylessMark(top: topO, line: 1, color: Sayless.color(Sayless.Hex.pink))
                                .frame(width: 18, height: 18)
                            Text("Inserted")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                        }
                    }
                    .padding(.horizontal, 22)
                    .frame(height: 56)
                    .background(Sayless.color(Sayless.Hex.hud))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Color.white.opacity(0.1), lineWidth: 1)
                    )
                    .shadow(color: Sayless.color(Sayless.Hex.berry, alpha: 0.38), radius: 22, x: 0, y: 18)
                } else if showCard && !isWide {
                    SetupMockHUDCard(
                        text: wordsText,
                        wordColor: wordColor,
                        logoOnRight: !isLeft,
                        showReviewActions: showReview,
                        topOpacity: topO,
                        lineOpacity: lineO,
                        key: viewModel.settings.key
                    )
                } else if showCard && isWide {
                    SetupMockHUDBar(
                        text: wordsText,
                        wordColor: wordColor,
                        showReviewActions: showReview,
                        topOpacity: topO,
                        lineOpacity: lineO,
                        key: viewModel.settings.key
                    )
                }
            }
            .scaleEffect(0.8, anchor: anchor)
            .padding(.top, isWide ? 0 : 42)
            .padding(.leading, isLeft ? 16 : 0)
            .padding(.trailing, (!isWide && !isLeft) ? 16 : 0)
            .padding(.bottom, isWide ? 14 : 0)
        }
        .frame(width: 856, height: 336)
    }
}

// MARK: - 08 Teach

struct TeachScreenView: View {
    @ObservedObject var viewModel: SetupViewModel

    var body: some View {
        SetupSplitPane(step: 8) {
            VStack(alignment: .leading, spacing: 20) {
                SetupHeading(text: "Teach it your style")
                SetupBodyText(text: "Everyone talks differently. Read 50 short sentences and it gets a lot better at how you do. You can do this later in Settings.")
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton("Read 50 sentences", horizontalPad: 24) {
                    viewModel.startReadingFromTeach(count: 50)
                }
                if !viewModel.isSnapshot {
                    SaylessSecondaryButton("Try 5", horizontalPad: 18) {
                        viewModel.startReadingFromTeach(count: 5)
                    }
                }
                SaylessSecondaryButton("Later", horizontalPad: 24) {
                    viewModel.skipTeachForLater()
                }
            }
        } right: {
            VStack(alignment: .leading, spacing: 40) {
                Text("Words wrong in one test of 278")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundColor(Sayless.color(Sayless.Hex.hudMute))

                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("113")
                            .font(Archivo.metric60)
                            .tracking(-2.4)
                            .foregroundColor(.white)
                        Text("before")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundColor(.white)
                    }
                    Rectangle()
                        .fill(Sayless.color(Sayless.Hex.barOld))
                        .frame(width: 340, height: 18)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("70")
                            .font(Archivo.metric60)
                            .tracking(-2.4)
                            .foregroundColor(.white)
                        Text("after 50 sentences")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundColor(.white)
                    }
                    Rectangle()
                        .fill(Sayless.color(Sayless.Hex.barNew))
                        .frame(width: 211, height: 18)
                }
            }
            .frame(width: 340, alignment: .leading)
        }
    }
}

// MARK: - 09 Done

struct DoneScreenView: View {
    @ObservedObject var viewModel: SetupViewModel

    private var keyCapitalized: String {
        "Right \(viewModel.settings.key.shortName)"
    }

    var body: some View {
        SetupSplitPane(step: 9) {
            VStack(alignment: .leading, spacing: 20) {
                SetupHeading(text: "You’re set")
                SetupBodyText(text: "sayless lives in your menu bar.")

                VStack(spacing: 0) {
                    cheatRow(label: "Hold", detail: "\(keyCapitalized), and talk silently as long as you like")
                    cheatRow(label: "Let go", detail: "Check it, then press return to type it")
                    cheatRow(label: "Edit", detail: "Double-tap \(viewModel.settings.key.lowerDisplayName) and type the change")
                }
            }
        } footer: {
            HStack(spacing: 4) {
                SaylessPrimaryButton("Start", horizontalPad: 24) {
                    viewModel.finishOnboarding()
                }
            }
        } right: {
            VStack(alignment: .trailing, spacing: 0) {
                // Mock menu bar: 40 tall, #fff5f8
                HStack(spacing: 14) {
                    Spacer()
                    SaylessMark(top: 1, line: 1, color: Sayless.color(Sayless.Hex.ink))
                        .frame(width: 18, height: 18)
                    ZStack {
                        SetupMockWifiIcon()
                            .stroke(
                                Sayless.color(Sayless.Hex.ink),
                                style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
                            )
                        Circle()
                            .fill(Sayless.color(Sayless.Hex.ink))
                            .frame(width: 2.4, height: 2.4)
                            .offset(y: 4.5)
                    }
                    .frame(width: 19, height: 19)
                    Text(viewModel.isSnapshot ? "Wed 3:30 PM" : liveMenuBarClock())
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(Sayless.color(Sayless.Hex.ink))
                }
                .padding(.horizontal, 18)
                .frame(height: 40)
                .background(Sayless.color(0xFFF5F8))

                // Pink desktop area with HUD card
                HStack {
                    Spacer()
                    SetupMockHUDCard(
                        text: "Nobody can hear\nme type this.",
                        wordColor: .white,
                        logoOnRight: true,
                        showReviewActions: true,
                        topOpacity: 1.0,
                        lineOpacity: 1.0,
                        key: viewModel.settings.key
                    )
                }
                .padding(.top, 36)
                .padding(.horizontal, 18)
                .padding(.bottom, 48)
            }
            .frame(width: 400)
            .background(Sayless.color(Sayless.Hex.pink))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func cheatRow(label: String, detail: String) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Sayless.color(Sayless.Hex.stepOff))
                .frame(height: 1)

            HStack(alignment: .top, spacing: 16) {
                Text(label)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(Sayless.color(Sayless.Hex.ink))
                    .frame(width: 96, alignment: .leading)
                Text(detail)
                    .font(.system(size: 17, weight: .regular))
                    .lineSpacing(3)
                    .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 14)
        }
    }
}
