import Look
import SwiftUI

/// Exact 18x18-grid logo used in the menu header (16x16), matching `AppLive.dc.html`
/// and `SaylessStatusIcon`.
public struct MenuHeaderMark: View {
    public var topOpacity: Double
    public var trackOpacity: Double
    public var lineProgress: CGFloat
    public var color: Color

    public init(
        topOpacity: Double = 1.0,
        trackOpacity: Double = 1.0,
        lineProgress: CGFloat = 1.0,
        color: Color = Sayless.color(Sayless.Hex.ink)
    ) {
        self.topOpacity = topOpacity
        self.trackOpacity = trackOpacity
        self.lineProgress = lineProgress
        self.color = color
    }

    public var body: some View {
        ZStack {
            MenuMarkTopShape()
                .fill(color)
                .opacity(topOpacity)
            MenuMarkLineShape(filled: 1.0)
                .fill(color)
                .opacity(trackOpacity)
            if lineProgress > 0 {
                MenuMarkLineShape(filled: lineProgress)
                    .fill(color)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct MenuMarkTopShape: Shape {
    func path(in r: CGRect) -> Path {
        let sx = r.width / 18.0
        let sy = r.height / 18.0
        let pts: [CGPoint] = [
            .init(x: 17, y: 1),
            .init(x: 17, y: 4.4),
            .init(x: 10.17, y: 6.5),
            .init(x: 17, y: 8.6),
            .init(x: 17, y: 12),
            .init(x: 1, y: 8.3),
            .init(x: 1, y: 4.7),
        ]
        var p = Path()
        p.addLines(pts.map { CGPoint(x: r.minX + $0.x * sx, y: r.minY + $0.y * sy) })
        p.closeSubpath()
        return p
    }
}

private struct MenuMarkLineShape: Shape {
    var filled: CGFloat

    var animatableData: CGFloat {
        get { filled }
        set { filled = newValue }
    }

    func path(in r: CGRect) -> Path {
        let sx = r.width / 18.0
        let sy = r.height / 18.0
        let clamped = max(0, min(1, filled))
        return Path(
            CGRect(
                x: r.minX + 1.0 * sx,
                y: r.minY + 14.0 * sy,
                width: 16.0 * clamped * sx,
                height: 3.0 * sy
            )
        )
    }
}

/// Menu draft copy icon matching `AppLive.dc.html` (`M6.5 6.5H15V15H6.5ZM4 11.5H3V3H11.5V4`).
struct MenuCopyIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.addRect(CGRect(x: rect.minX + 6.5 * sx, y: rect.minY + 6.5 * sy, width: 8.5 * sx, height: 8.5 * sy))
        p.move(to: CGPoint(x: rect.minX + 4.0 * sx, y: rect.minY + 11.5 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 3.0 * sx, y: rect.minY + 11.5 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 3.0 * sx, y: rect.minY + 3.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 11.5 * sx, y: rect.minY + 3.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 11.5 * sx, y: rect.minY + 4.0 * sy))
        return p
    }
}

/// Checkmark icon matching `AppLive.dc.html` (`M4 9.5L7.5 13L14 5.5`).
struct MenuCheckIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 4.0 * sx, y: rect.minY + 9.5 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 7.5 * sx, y: rect.minY + 13.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 14.0 * sx, y: rect.minY + 5.5 * sy))
        return p
    }
}

/// Right chevron matching `AppLive.dc.html` (`M7 4L12 9L7 14`).
struct MenuChevronRightShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 7.0 * sx, y: rect.minY + 4.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 12.0 * sx, y: rect.minY + 9.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 7.0 * sx, y: rect.minY + 14.0 * sy))
        return p
    }
}

/// Left chevron matching `AppLive.dc.html` (`M11 4L6 9L11 14`).
struct MenuChevronLeftShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 11.0 * sx, y: rect.minY + 4.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 6.0 * sx, y: rect.minY + 9.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 11.0 * sx, y: rect.minY + 14.0 * sy))
        return p
    }
}

/// Down chevron matching `AppLive.dc.html` (`M4.5 7L9 11.5L13.5 7`).
struct MenuChevronDownShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 4.5 * sx, y: rect.minY + 7.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 9.0 * sx, y: rect.minY + 11.5 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 13.5 * sx, y: rect.minY + 7.0 * sy))
        return p
    }
}

/// Diagonal open-external arrow matching `AppLive.dc.html` (`M6 12L13 5M7.5 5H13V10.5`).
struct MenuDiagonalArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 6.0 * sx, y: rect.minY + 12.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 13.0 * sx, y: rect.minY + 5.0 * sy))
        p.move(to: CGPoint(x: rect.minX + 7.5 * sx, y: rect.minY + 5.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 13.0 * sx, y: rect.minY + 5.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 13.0 * sx, y: rect.minY + 10.5 * sy))
        return p
    }
}

/// Magnifying glass icon matching `AppLive.dc.html` (`M8 13A5 5 0 1 0 8 3A5 5 0 0 0 8 13ZM12 12L15.5 15.5`).
struct MenuSearchIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 18.0
        let sy = rect.height / 18.0
        var p = Path()
        p.addEllipse(in: CGRect(x: rect.minX + 3.0 * sx, y: rect.minY + 3.0 * sy, width: 10.0 * sx, height: 10.0 * sy))
        p.move(to: CGPoint(x: rect.minX + 12.0 * sx, y: rect.minY + 12.0 * sy))
        p.addLine(to: CGPoint(x: rect.minX + 15.5 * sx, y: rect.minY + 15.5 * sy))
        return p
    }
}
