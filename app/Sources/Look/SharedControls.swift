import Contract
import SwiftUI

// MARK: - Buttons

public struct SaylessPrimaryButton: View {
    public var title: String
    public var showReturn: Bool
    public var height: CGFloat
    public var horizontalPad: CGFloat
    public var action: () -> Void

    public init(
        _ title: String,
        showReturn: Bool = false,
        height: CGFloat = Sayless.Window.buttonHeight,
        horizontalPad: CGFloat = 22,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.showReturn = showReturn
        self.height = height
        self.horizontalPad = horizontalPad
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .foregroundColor(.white)
                if showReturn {
                    Text("↩")
                        .foregroundColor(Sayless.color(Sayless.Hex.pink))
                }
            }
            .font(.system(size: 17, weight: .semibold))
            .padding(.horizontal, horizontalPad)
            .frame(height: height)
            .background(Sayless.color(Sayless.Hex.berry))
            .clipShape(RoundedRectangle(cornerRadius: Sayless.Window.buttonRadius, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

public struct SaylessSecondaryButton: View {
    public var title: String
    public var horizontalPad: CGFloat
    public var action: () -> Void

    public init(_ title: String, horizontalPad: CGFloat = 16, action: @escaping () -> Void) {
        self.title = title
        self.horizontalPad = horizontalPad
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Sayless.color(Sayless.Hex.berry))
                .padding(.horizontal, horizontalPad)
                .frame(height: Sayless.Window.buttonHeight)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Key Caps & Badges

/// Small white key badge used in the menu header ("R ⇧").
public struct SaylessKeyBadge: View {
    public var key: DictationKey

    public init(key: DictationKey) {
        self.key = key
    }

    public var body: some View {
        Text(key.badgeText)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(Sayless.color(Sayless.Hex.ink))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// 3D tactile key button used in reader (`08b`–`08d`) and first try (`06`).
public struct SaylessTactileKey: View {
    public var label: String
    public var symbol: String
    public var width: CGFloat
    public var height: CGFloat
    public var style: Style
    public var pressed: Bool

    public enum Style {
        case palePink
        case berry
        case white
    }

    public init(
        label: String,
        symbol: String,
        width: CGFloat = 200,
        height: CGFloat = 68,
        style: Style = .palePink,
        pressed: Bool = false
    ) {
        self.label = label
        self.symbol = symbol
        self.width = width
        self.height = height
        self.style = style
        self.pressed = pressed
    }

    public var body: some View {
        let bg: Color
        let fg: Color
        let symColor: Color
        let shadowColor: Color

        switch style {
        case .palePink:
            bg = pressed ? Sayless.color(Sayless.Hex.berry) : Sayless.color(Sayless.Hex.pinkPale)
            fg = pressed ? Sayless.color(Sayless.Hex.pink) : Sayless.color(Sayless.Hex.ink)
            symColor = fg
            shadowColor = pressed ? Sayless.color(Sayless.Hex.keyBerryShadow) : Sayless.color(Sayless.Hex.keyLightShadow)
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

        return ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(shadowColor)
                .frame(width: width, height: height)
                .offset(y: depth)
            HStack(alignment: .bottom) {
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
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(bg)
            )
        }
        .frame(width: width, height: height + depth, alignment: .top)
        .offset(y: offsetY)
    }
}

// MARK: - Onboarding Step Bar

public struct SaylessStepBar: View {
    public var current: Int
    public var total: Int

    public init(current: Int, total: Int = 9) {
        self.current = current
        self.total = total
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(1...total, id: \.self) { idx in
                Rectangle()
                    .fill(idx <= current ? Sayless.color(Sayless.Hex.berry) : Sayless.color(Sayless.Hex.stepOff))
                    .frame(width: 20, height: 6)
            }
        }
        .accessibilityLabel("Step \(current) of \(total)")
    }
}

// MARK: - Icons

public struct CopyIconShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        // M6 6 H14 V15 H6 Z
        p.addRect(CGRect(x: rect.minX + 6 * sx, y: rect.minY + 6 * sy, width: 8 * sx, height: 9 * sy))
        // M4 12 H3 V3 H11 V4
        p.move(to: CGPoint(x: rect.minX + 4 * sx, y: rect.minY + 12 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 3 * sx, y: rect.minY + 12 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 3 * sx, y: rect.minY + 3 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 11 * sx, y: rect.minY + 3 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 11 * sx, y: rect.minY + 4 * sy))
        return p
    }
}

public struct CheckIconShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 4 * sx, y: rect.minY + 9.5 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 7.5 * sx, y: rect.minY + 13 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 14 * sx, y: rect.minY + 5.5 * sy))
        return p
    }
}
