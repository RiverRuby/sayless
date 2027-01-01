import AppKit
import Contract
import Look
import SwiftUI

// MARK: - Split & Full Layout Shells

struct SetupSplitPane<LeftMiddle: View, LeftFooter: View, RightContent: View>: View {
    let step: Int
    @ViewBuilder let middle: () -> LeftMiddle
    @ViewBuilder let footer: () -> LeftFooter
    @ViewBuilder let right: () -> RightContent

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    SaylessWordmark()
                        .fill(Sayless.color(Sayless.Hex.berry))
                        .frame(width: 104, height: 23.4)
                    Spacer()
                    SaylessStepBar(current: step)
                }

                Spacer(minLength: 0)

                middle()

                Spacer(minLength: 0)

                footer()
            }
            .padding(.top, 44)
            .padding(.trailing, 44)
            .padding(.bottom, 40)
            .padding(.leading, 52)
            .frame(width: Sayless.Window.onboardingLeftPane, height: Sayless.Window.height)
            .background(Color.white)

            ZStack {
                Sayless.color(Sayless.Hex.hud)
                right()
            }
            .frame(width: Sayless.Window.width - Sayless.Window.onboardingLeftPane, height: Sayless.Window.height)
        }
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .clipped()
    }
}

struct SetupHeading: View {
    let text: String
    var size: CGFloat = 42

    var body: some View {
        Text(text)
            .font(Archivo.font(size: size, weight: 800, width: 108))
            .tracking(-0.02 * size)
            .lineSpacing(size * 0.08 - 4)
            .foregroundColor(Sayless.color(Sayless.Hex.ink))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SetupBodyText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 18, weight: .regular))
            .lineSpacing(5)
            .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Check Indicator

struct SetupCheckCircle: View {
    let checked: Bool

    var body: some View {
        if checked {
            ZStack {
                Circle()
                    .fill(Sayless.color(Sayless.Hex.berry))
                    .frame(width: 20, height: 20)
                Path { p in
                    p.move(to: CGPoint(x: 5.5, y: 10.5))
                    p.addLine(to: CGPoint(x: 8.7, y: 13.5))
                    p.addLine(to: CGPoint(x: 14.5, y: 7.0))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                .frame(width: 20, height: 20)
            }
        } else {
            Circle()
                .stroke(Sayless.color(0xDCB9C5), lineWidth: 2)
                .frame(width: 18, height: 18)
                .frame(width: 20, height: 20)
        }
    }
}

// MARK: - Camera Preview & Silhouette (`05-get-in-frame`)

struct SetupCameraFrameView: View {
    let previewImage: NSImage?
    let faceOpen: Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let image = previewImage, image.size.width > 2, image.size.height > 2 {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 380, height: 440)
            } else {
                // Exact silhouette from FinalFrame.dc.html
                Canvas { context, _ in
                    // Background fill
                    context.fill(
                        Path(CGRect(x: 0, y: 0, width: 380, height: 440)),
                        with: .color(Sayless.color(0x2F1420))
                    )
                    // Shoulders: M30 440 C34 356 104 334 190 334 S346 356 350 440 Z
                    var shoulders = Path()
                    shoulders.move(to: CGPoint(x: 30, y: 440))
                    shoulders.addCurve(
                        to: CGPoint(x: 190, y: 334),
                        control1: CGPoint(x: 34, y: 356),
                        control2: CGPoint(x: 104, y: 334)
                    )
                    shoulders.addCurve(
                        to: CGPoint(x: 350, y: 440),
                        control1: CGPoint(x: 276, y: 334),
                        control2: CGPoint(x: 346, y: 356)
                    )
                    shoulders.closeSubpath()
                    context.fill(shoulders, with: .color(Sayless.color(0x5D3344)))

                    // Neck: x=152 y=280 w=76 h=80 rx=30
                    let neck = Path(
                        roundedRect: CGRect(x: 152, y: 280, width: 76, height: 80),
                        cornerRadius: 30
                    )
                    context.fill(neck, with: .color(Sayless.color(0x6F4153)))

                    // Head: ellipse cx=190 cy=186 rx=98 ry=124
                    let head = Path(ellipseIn: CGRect(x: 92, y: 62, width: 196, height: 248))
                    context.fill(head, with: .color(Sayless.color(0x865266)))
                }
                .frame(width: 380, height: 440)
            }

            // Corner brackets
            Path { p in
                // Top-left
                p.move(to: CGPoint(x: 72, y: 74))
                p.addLine(to: CGPoint(x: 72, y: 46))
                p.addLine(to: CGPoint(x: 100, y: 46))
                // Top-right
                p.move(to: CGPoint(x: 308, y: 74))
                p.addLine(to: CGPoint(x: 308, y: 46))
                p.addLine(to: CGPoint(x: 280, y: 46))
                // Bottom-left
                p.move(to: CGPoint(x: 72, y: 298))
                p.addLine(to: CGPoint(x: 72, y: 326))
                p.addLine(to: CGPoint(x: 100, y: 326))
                // Bottom-right
                p.move(to: CGPoint(x: 308, y: 298))
                p.addLine(to: CGPoint(x: 308, y: 326))
                p.addLine(to: CGPoint(x: 280, y: 326))
            }
            .stroke(
                Sayless.color(Sayless.Hex.pink),
                style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .miter)
            )
            .frame(width: 380, height: 440)

            // Pink logo centered on lower face: translate(164 229) scale(0.0965)
            SaylessMark(
                top: max(0.36, min(1.0, faceOpen > 0 ? faceOpen : 1.0)),
                line: 1.0,
                color: Sayless.color(Sayless.Hex.pink)
            )
            .frame(width: 540 * 0.0965, height: 539 * 0.0965)
            .offset(x: 164, y: 229)
        }
        .frame(width: 380, height: 440)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityLabel("Camera view, with your face in frame")
    }
}

// MARK: - Demo HUD Card & Bar (for `07-pick-a-spot` and `09-done`)

struct SetupMockHUDCard: View {
    let text: String
    let wordColor: Color
    let logoOnRight: Bool
    let showReviewActions: Bool
    let topOpacity: Double
    let lineOpacity: Double
    let key: DictationKey

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if logoOnRight {
                    if showReviewActions {
                        CopyIconShape()
                            .stroke(
                                Sayless.color(Sayless.Hex.hudIcon),
                                style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                            )
                            .frame(width: 19, height: 19)
                    }
                    Spacer()
                    SaylessMark(
                        top: topOpacity,
                        line: lineOpacity >= 0.99 ? 1 : 0,
                        trackOpacity: lineOpacity,
                        color: Sayless.color(Sayless.Hex.pink)
                    )
                    .frame(width: 18, height: 18)
                } else {
                    SaylessMark(
                        top: topOpacity,
                        line: lineOpacity >= 0.99 ? 1 : 0,
                        trackOpacity: lineOpacity,
                        color: Sayless.color(Sayless.Hex.pink)
                    )
                    .frame(width: 18, height: 18)
                    Spacer()
                    if showReviewActions {
                        CopyIconShape()
                            .stroke(
                                Sayless.color(Sayless.Hex.hudIcon),
                                style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                            )
                            .frame(width: 19, height: 19)
                    }
                }
            }
            .padding(.horizontal, 22)
            .frame(height: 56)

            Text(text)
                .font(Archivo.hudCard)
                .lineSpacing(5)
                .foregroundColor(wordColor)
                .padding(.top, 2)
                .padding(.horizontal, 22)
                .padding(.bottom, 20)
                .fixedSize(horizontal: false, vertical: true)

            if showReviewActions {
                Rectangle()
                    .fill(Sayless.color(Sayless.Hex.hudRaised))
                    .frame(height: 1)

                VStack(spacing: 0) {
                    HStack {
                        Text("Insert")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                        Spacer()
                        Text("↩")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    }
                    .frame(height: 32)

                    HStack {
                        Text("Edit")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                        Spacer()
                        HStack(spacing: 4) {
                            Text(key.badgeText)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(Sayless.color(Sayless.Hex.pink))
                            Text("×2")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
                        }
                    }
                    .frame(height: 32)
                }
                .padding(.top, 8)
                .padding(.horizontal, 22)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 288, alignment: .leading)
        .background(Sayless.color(Sayless.Hex.hud))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: Sayless.color(Sayless.Hex.berry, alpha: 0.38), radius: 22, x: 0, y: 18)
    }
}

struct SetupMockHUDBar: View {
    let text: String
    let wordColor: Color
    let showReviewActions: Bool
    let topOpacity: Double
    let lineOpacity: Double
    let key: DictationKey

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                SaylessMark(
                    top: topOpacity,
                    line: lineOpacity >= 0.99 ? 1 : 0,
                    trackOpacity: lineOpacity,
                    color: Sayless.color(Sayless.Hex.pink)
                )
                .frame(width: 18, height: 18)
                .padding(.top, 4)

                Text(text)
                    .font(Archivo.hudBar)
                    .lineSpacing(5)
                    .foregroundColor(wordColor)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 18)
            .padding(.horizontal, 22)

            if showReviewActions {
                Rectangle()
                    .fill(Sayless.color(Sayless.Hex.hudRaised))
                    .frame(height: 1)

                HStack(spacing: 28) {
                    HStack(spacing: 6) {
                        Text("Insert")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                        Text("↩")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    }
                    HStack(spacing: 6) {
                        Text("Edit")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                        Text(key.badgeText)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                        Text("×2")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
                    }
                    Spacer()
                    CopyIconShape()
                        .stroke(
                            Sayless.color(Sayless.Hex.hudIcon),
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: 19, height: 19)
                }
                .padding(.leading, 56)
                .padding(.trailing, 22)
                .frame(height: 52)
            }
        }
        .frame(width: 640, alignment: .leading)
        .background(Sayless.color(Sayless.Hex.hud))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: Sayless.color(Sayless.Hex.berry, alpha: 0.38), radius: 22, x: 0, y: 18)
    }
}

struct SetupMockWifiIcon: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        var p = Path()
        // M3 9.5 C8 4.8 16 4.8 21 9.5
        p.move(to: CGPoint(x: rect.minX + 3 * sx, y: rect.minY + 9.5 * sy))
        p.addCurve(
            to: CGPoint(x: rect.minX + 21 * sx, y: rect.minY + 9.5 * sy),
            control1: CGPoint(x: rect.minX + 8 * sx, y: rect.minY + 4.8 * sy),
            control2: CGPoint(x: rect.minX + 16 * sx, y: rect.minY + 4.8 * sy)
        )
        // M6.5 13.5 C9.6 10.7 14.4 10.7 17.5 13.5
        p.move(to: CGPoint(x: rect.minX + 6.5 * sx, y: rect.minY + 13.5 * sy))
        p.addCurve(
            to: CGPoint(x: rect.minX + 17.5 * sx, y: rect.minY + 13.5 * sy),
            control1: CGPoint(x: rect.minX + 9.6 * sx, y: rect.minY + 10.7 * sy),
            control2: CGPoint(x: rect.minX + 14.4 * sx, y: rect.minY + 10.7 * sy)
        )
        return p
    }
}
