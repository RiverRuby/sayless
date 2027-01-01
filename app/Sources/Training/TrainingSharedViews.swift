import AppKit
import Contract
import Look
import SwiftUI

// MARK: - 540 / 420 Training Split Shell (No Step Bar)

struct TrainingSplitPane<Header: View, Middle: View, Footer: View, Right: View>: View {
    @ViewBuilder let header: () -> Header
    @ViewBuilder let middle: () -> Middle
    @ViewBuilder let footer: () -> Footer
    @ViewBuilder let right: () -> Right

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header()
                Spacer(minLength: 0)
                middle()
                Spacer(minLength: 0)
                footer()
            }
            .padding(.top, 44)
            .padding(.trailing, 44)
            .padding(.bottom, 40)
            .padding(.leading, 52)
            .frame(width: Sayless.Window.trainingLeftPane, height: Sayless.Window.height)
            .background(Color.white)

            ZStack {
                Sayless.color(Sayless.Hex.hud)
                right()
            }
            .frame(width: Sayless.Window.width - Sayless.Window.trainingLeftPane, height: Sayless.Window.height)
        }
        .frame(width: Sayless.Window.width, height: Sayless.Window.height)
        .clipped()
    }
}

struct TrainingHeaderTitle: View {
    var body: some View {
        Text("Train on more data")
            .font(Archivo.section26)
            .tracking(-0.78)
            .foregroundColor(Sayless.color(Sayless.Hex.berry))
            .frame(height: 32, alignment: .leading)
    }
}

struct TrainingHeading: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Archivo.heading42)
            .tracking(-0.84)
            .lineSpacing(0)
            .foregroundColor(Sayless.color(Sayless.Hex.ink))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct TrainingBodyText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 18, weight: .regular))
            .lineSpacing(5)
            .foregroundColor(Sayless.color(Sayless.Hex.menuSecondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Camera Preview / Silhouette (Scaled 0.94 inside 420pt Right Pane)

struct TrainingCameraView: View {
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
                Canvas { context, _ in
                    context.fill(
                        Path(CGRect(x: 0, y: 0, width: 380, height: 440)),
                        with: .color(Sayless.color(0x2F1420))
                    )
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

                    let neck = Path(
                        roundedRect: CGRect(x: 152, y: 280, width: 76, height: 80),
                        cornerRadius: 30
                    )
                    context.fill(neck, with: .color(Sayless.color(0x6F4153)))

                    let head = Path(ellipseIn: CGRect(x: 92, y: 62, width: 196, height: 248))
                    context.fill(head, with: .color(Sayless.color(0x865266)))
                }
                .frame(width: 380, height: 440)
            }

            Path { p in
                p.move(to: CGPoint(x: 72, y: 74))
                p.addLine(to: CGPoint(x: 72, y: 46))
                p.addLine(to: CGPoint(x: 100, y: 46))
                p.move(to: CGPoint(x: 308, y: 74))
                p.addLine(to: CGPoint(x: 308, y: 46))
                p.addLine(to: CGPoint(x: 280, y: 46))
                p.move(to: CGPoint(x: 72, y: 298))
                p.addLine(to: CGPoint(x: 72, y: 326))
                p.addLine(to: CGPoint(x: 100, y: 326))
                p.move(to: CGPoint(x: 308, y: 298))
                p.addLine(to: CGPoint(x: 308, y: 326))
                p.addLine(to: CGPoint(x: 280, y: 326))
            }
            .stroke(
                Sayless.color(Sayless.Hex.pink),
                style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .miter)
            )
            .frame(width: 380, height: 440)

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
        .scaleEffect(0.94)
        .accessibilityLabel("Camera view, with your face in frame")
    }
}

// MARK: - 10-Column Sentence Square Grid (`40`, `45`)

struct TrainingSquareGrid: View {
    let total: Int
    let filledCount: Int
    let fillColor: Color
    let outlineColor: Color

    private let columns = Array(repeating: GridItem(.fixed(22), spacing: 6), count: 10)

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(0..<total, id: \.self) { idx in
                if idx < filledCount {
                    Rectangle()
                        .fill(fillColor)
                        .frame(width: 22, height: 22)
                } else {
                    Rectangle()
                        .strokeBorder(outlineColor, lineWidth: 2)
                        .frame(width: 22, height: 22)
                }
            }
        }
        .frame(width: 274, alignment: .leading) // 10*22 + 9*6 = 274
    }
}

// MARK: - Step Status Circle (`41`)

enum TrainingStepVisualState {
    case done
    case active
    case pending
}

struct TrainingStepCircle: View {
    let state: TrainingStepVisualState

    var body: some View {
        switch state {
        case .done:
            ZStack {
                Circle()
                    .fill(Sayless.color(Sayless.Hex.berry))
                    .frame(width: 24, height: 24)
                Path { p in
                    p.move(to: CGPoint(x: 7, y: 12.5))
                    p.addLine(to: CGPoint(x: 10.5, y: 16))
                    p.addLine(to: CGPoint(x: 17, y: 8.5))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                .frame(width: 24, height: 24)
            }
        case .active:
            ZStack {
                Circle()
                    .strokeBorder(Sayless.color(Sayless.Hex.berry), lineWidth: 3)
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(Sayless.color(Sayless.Hex.berry))
                    .frame(width: 9, height: 9)
            }
        case .pending:
            Circle()
                .strokeBorder(Sayless.color(0xDCB9C5), lineWidth: 2)
                .frame(width: 24, height: 24)
        }
    }
}

// MARK: - Score Comparison Chart (`42`, `43`, `44`)

struct TrainingScoreComparisonChart: View {
    let result: TrainingResult

    var body: some View {
        let maxWrong = max(1, max(result.wrongNow, result.wrongNew))
        let oldWidth = round(Sayless.Window.trainingBarMaxWidth * CGFloat(result.wrongNow) / CGFloat(maxWrong))
        let newWidth = round(Sayless.Window.trainingBarMaxWidth * CGFloat(result.wrongNew) / CGFloat(maxWrong))

        VStack(alignment: .leading, spacing: 40) {
            Text("Words wrong, of \(result.words)")
                .font(.system(size: 17, weight: .regular))
                .foregroundColor(Sayless.color(Sayless.Hex.hudMute))

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(result.wrongNow)")
                        .font(Archivo.metric60)
                        .tracking(-2.4)
                        .foregroundColor(.white)
                    Text("the one you use now")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(.white)
                }
                Rectangle()
                    .fill(Sayless.color(Sayless.Hex.barOld))
                    .frame(width: max(0, oldWidth), height: Sayless.Window.trainingBarHeight)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(result.wrongNew)")
                        .font(Archivo.metric60)
                        .tracking(-2.4)
                        .foregroundColor(.white)
                    Text("the new one")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(.white)
                }
                Rectangle()
                    .fill(Sayless.color(Sayless.Hex.barNew))
                    .frame(width: max(0, newWidth), height: Sayless.Window.trainingBarHeight)
            }

            (
                Text("Perfect sentences: ")
                    .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
                + Text("\(result.perfectNow) → \(result.perfectNew)")
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                + Text(" of \(result.sentences)")
                    .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
            )
            .font(.system(size: 17, weight: .regular))
        }
        .frame(width: Sayless.Window.trainingBarMaxWidth, alignment: .leading)
    }
}

// MARK: - Tactile Reader Key (explicit bottom lip, unaffected by AppKit flipped shadow)

struct TrainingTactileKey: View {
    let label: String
    let symbol: String
    let width: CGFloat
    let height: CGFloat
    let style: SaylessTactileKey.Style
    let pressed: Bool

    var body: some View {
        let bg: Color
        let fg: Color
        let symColor: Color
        let shadowColor: Color

        switch style {
        case .palePink:
            bg = pressed ? Sayless.color(Sayless.Hex.berry) : Sayless.color(Sayless.Hex.pinkPale)
            fg = pressed ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.ink)
            symColor = fg
            shadowColor = pressed ? Sayless.color(0x2B0312) : Sayless.color(Sayless.Hex.keyLightShadow)
        case .berry:
            bg = Sayless.color(Sayless.Hex.berry)
            fg = .white
            symColor = Sayless.color(Sayless.Hex.pink)
            shadowColor = Sayless.color(Sayless.Hex.keyBerryShadow)
        case .white:
            bg = pressed ? Sayless.color(Sayless.Hex.berry) : .white
            fg = pressed ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.ink)
            symColor = fg
            shadowColor = pressed ? Sayless.color(Sayless.Hex.keyBerryShadow) : Sayless.color(0xE2A3B8)
        }

        let depth: CGFloat = pressed ? 1 : 5
        let offsetY: CGFloat = pressed ? 4 : 0

        return HStack(alignment: .bottom) {
            Text(label)
                .font(.system(size: 17, weight: style == .berry ? .semibold : .medium))
                .foregroundColor(fg)
            Spacer()
            Text(symbol)
                .font(.system(size: 21, weight: style == .berry ? .semibold : .medium))
                .foregroundColor(symColor)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(width: width, height: height, alignment: .bottom)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(shadowColor)
                    .offset(y: depth)
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(bg)
            }
        )
        .offset(y: offsetY)
    }
}
