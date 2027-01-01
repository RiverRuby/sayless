// Colors, sizes, timings and the logo from the final sayless design.
// Derived directly from design/SaylessDesign.swift and design/tokens.json.
import AppKit
import SwiftUI

public enum Sayless {
    public enum Hex {
        public static let pink: UInt32 = 0xFFB3CB
        public static let pinkPale: UInt32 = 0xFFE3EC
        public static let berry: UInt32 = 0x4A0620
        public static let ink: UInt32 = 0x17060C
        public static let hud: UInt32 = 0x1F0A13
        public static let hudRaised: UInt32 = 0x3B1D29
        public static let hudText: UInt32 = 0xFFFFFF
        public static let hudDim: UInt32 = 0xB5909E
        public static let hudMute: UInt32 = 0xCBA8B5
        public static let hudIcon: UInt32 = 0xFFD9E5
        public static let needsYouOnLight: UInt32 = 0xD1004E
        public static let needsYouOnDark: UInt32 = 0xFF2E6E
        public static let menuPanel: UInt32 = 0xF7DDE5
        public static let menuCard: UInt32 = 0xFFFFFF
        public static let menuLine: UInt32 = 0xF0DBE2
        public static let menuSecondary: UInt32 = 0x59303F
        public static let menuTime: UInt32 = 0x6D4A57
        public static let changedText: UInt32 = 0x3A0418
        public static let changedFill: UInt32 = 0xFFB3CB
        public static let stepOff: UInt32 = 0xECD3DC
        public static let barOld: UInt32 = 0x7D5063
        public static let barNew: UInt32 = 0xFFB3CB
        public static let keyDarkBg: UInt32 = 0x2E1320
        public static let keyDarkShadow: UInt32 = 0x150509
        public static let keyDarkBorder: UInt32 = 0x8C5067
        public static let keyPinkShadow: UInt32 = 0xCC7F9A
        public static let keyLightShadow: UInt32 = 0xDFA3B7
        public static let keyBerryShadow: UInt32 = 0x240210
    }

    public enum Time {
        public static let holdBeforeHudShows: Double = 0.17
        public static let tooShortToRead: Double = 0.40
        public static let doubleTapWindow: Double = 0.42
        public static let pauseThatLocksASentence: Double = 0.75
        public static let previewRefresh: Double = 0.65
        public static let hudResize: Double = 0.16
        public static let toast: Double = 1.5
        public static let changeHighlight: Double = 2.6
        public static let changeHighlightFade: Double = 0.3
        public static let copiedTick: Double = 1.4
        public static let keyTestHold: Double = 1.4
    }

    public enum Hud {
        public static let tile = CGSize(width: 62, height: 56)
        public static let cardWidth: CGFloat = 288
        public static let barWidth: CGFloat = 640
        public static let radius: CGFloat = 20
        public static let header: CGFloat = 56
        public static let sidePad: CGFloat = 22
        public static let cardTextWidth: CGFloat = 244
        public static let cardTextTop: CGFloat = 58
        public static let cardSentenceGap: CGFloat = 10
        public static let cardTextBottomPad: CGFloat = 20
        public static let cardRowHeight: CGFloat = 32
        public static let mark: CGFloat = 18
        public static let cardTextMaxHeight: CGFloat = 330
        public static let barTextMaxHeight: CGFloat = 216
        public static let barActionsHeight: CGFloat = 52
        public static let barEditHeight: CGFloat = 64
        public static let barActionsLeftPad: CGFloat = 56
        public static let barActionGap: CGFloat = 28
        public static let toastHeight: CGFloat = 56
        public static let toastGap: CGFloat = 12
        public static let fieldHeight: CGFloat = 44
        public static let fieldRadius: CGFloat = 12
        public static let fieldBorder: CGFloat = 2
        public static let copyHit: CGFloat = 40
        public static let copyIcon: CGFloat = 19
        public static let fromScreenSide: CGFloat = 24
        public static let belowMenuBar: CGFloat = 88
        public static let aboveScreenBottom: CGFloat = 48
    }

    public enum Menu {
        public static let width: CGFloat = 364
        public static let radius: CGFloat = 14
        public static let pad: CGFloat = 12
        public static let header: CGFloat = 48
        public static let belowMenuBar: CGFloat = 6
        public static let tabsHeight: CGFloat = 40
        public static let cardRadius: CGFloat = 12
        public static let cardGap: CGFloat = 8
        public static let settingRowHeight: CGFloat = 46
        public static let controlWidth: CGFloat = 200
        public static let controlHeight: CGFloat = 32
        public static let controlRadius: CGFloat = 9
        public static let draftCopySize: CGFloat = 36
    }

    public enum Window {
        public static let width: CGFloat = 960
        public static let height: CGFloat = 640
        public static let onboardingLeftPane: CGFloat = 500
        public static let trainingLeftPane: CGFloat = 540
        public static let buttonHeight: CGFloat = 48
        public static let buttonRadius: CGFloat = 12
        public static let trainingBarMaxWidth: CGFloat = 340
        public static let trainingBarHeight: CGFloat = 18
        public static let trainingLogoSize: CGFloat = 210
        public static let minTestSentences: Int = 20
    }

    public enum Key {
        public static let rightShift: CGKeyCode = 0x3C
        public static let rightOption: CGKeyCode = 0x3D
        public static let rightCommand: CGKeyCode = 0x36
        public static let returnKey: CGKeyCode = 0x24
        public static let escape: CGKeyCode = 0x35
    }

    public static func color(_ hex: UInt32, alpha: Double = 1.0) -> Color {
        Color(nsColor: nsColor(hex, alpha: CGFloat(alpha)))
    }

    public static func nsColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }
}

/// The top of the logo. Lit while sayless is reading you.
public struct SaylessTop: Shape {
    public init() {}

    public func path(in r: CGRect) -> Path {
        let s = min(r.width / 540.0, r.height / 539.0)
        let points: [CGPoint] = [
            .init(x: 540, y: 0),
            .init(x: 540, y: 122),
            .init(x: 272.2, y: 182),
            .init(x: 540, y: 242),
            .init(x: 540, y: 364),
            .init(x: 0, y: 243),
            .init(x: 0, y: 121),
        ]
        var p = Path()
        p.addLines(points.map { CGPoint(x: r.minX + $0.x * s, y: r.minY + $0.y * s) })
        p.closeSubpath()
        return p
    }
}

/// The line under it. Fills from the left while sayless is writing.
public struct SaylessLine: Shape {
    public var filled: CGFloat

    public init(filled: CGFloat = 1.0) {
        self.filled = filled
    }

    public var animatableData: CGFloat {
        get { filled }
        set { filled = newValue }
    }

    public func path(in r: CGRect) -> Path {
        let s = min(r.width / 540.0, r.height / 539.0)
        let clamped = max(0, min(1, filled))
        return Path(CGRect(x: r.minX, y: r.minY + 412.0 * s, width: 540.0 * s * clamped, height: 127.0 * s))
    }
}

/// The whole logo, with each part lit on its own. Never recolor one part: opacity shows what it is doing.
public struct SaylessMark: View {
    public var top: Double
    public var line: CGFloat
    public var trackOpacity: Double
    public var color: Color

    public init(
        top: Double = 1.0,
        line: CGFloat = 1.0,
        trackOpacity: Double = 0.3,
        color: Color = Sayless.color(Sayless.Hex.pink)
    ) {
        self.top = top
        self.line = line
        self.trackOpacity = trackOpacity
        self.color = color
    }

    public var body: some View {
        ZStack {
            SaylessTop().fill(color).opacity(top)
            SaylessLine(filled: 1.0).fill(color).opacity(trackOpacity)
            SaylessLine(filled: line).fill(color)
        }
        .accessibilityHidden(true)
    }
}

/// Menu bar icon on its own 18 pt grid, so the edges stay sharp.
public enum SaylessStatusIcon {
    public enum State: Equatable {
        case loading(pulseOpacity: CGFloat = 0.35)
        case ready
        case reading(topOpacity: CGFloat = 1.0)
        case writing(progress: CGFloat = 1.0)
        case needsYou
    }

    public static func image(_ state: State, darkMenuBar: Bool) -> NSImage {
        let topAlpha: CGFloat
        let lineTrackAlpha: CGFloat
        let lineFillFraction: CGFloat
        let isNeedsYou: Bool

        switch state {
        case .loading(let pulse):
            topAlpha = max(0.2, min(1.0, pulse))
            lineTrackAlpha = topAlpha
            lineFillFraction = 0
            isNeedsYou = false
        case .ready:
            topAlpha = 1.0
            lineTrackAlpha = 1.0
            lineFillFraction = 1.0
            isNeedsYou = false
        case .reading(let open):
            topAlpha = max(0.36, min(1.0, open))
            lineTrackAlpha = 0.35
            lineFillFraction = 0
            isNeedsYou = false
        case .writing(let progress):
            topAlpha = 0.35
            lineTrackAlpha = 0.35
            lineFillFraction = max(0, min(1, progress))
            isNeedsYou = false
        case .needsYou:
            topAlpha = 1.0
            lineTrackAlpha = 1.0
            lineFillFraction = 1.0
            isNeedsYou = true
        }

        let base: NSColor = isNeedsYou
            ? Sayless.nsColor(darkMenuBar ? Sayless.Hex.needsYouOnDark : Sayless.Hex.needsYouOnLight)
            : .black

        // Render into a static 2x bitmap (instead of a lazy drawingHandler NSImage) so macOS 26
        // NSStatusItem replicant snapshots don't trigger repeated redraw loops.
        let image = NSImage(size: NSSize(width: 18, height: 18))
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 36,
            pixelsHigh: 36,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) {
            rep.size = NSSize(width: 18, height: 18)
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                let cg = ctx.cgContext
                // Flip vertically to match top-left 18x18 coordinates
                cg.translateBy(x: 0, y: 18)
                cg.scaleBy(x: 1, y: -1)

                let p = NSBezierPath()
                let points: [NSPoint] = [
                    .init(x: 17, y: 1),
                    .init(x: 17, y: 4.4),
                    .init(x: 10.17, y: 6.5),
                    .init(x: 17, y: 8.6),
                    .init(x: 17, y: 12),
                    .init(x: 1, y: 8.3),
                    .init(x: 1, y: 4.7),
                ]
                p.move(to: points[0])
                points.dropFirst().forEach { p.line(to: $0) }
                p.close()
                base.withAlphaComponent(topAlpha).setFill()
                p.fill()

                base.withAlphaComponent(lineTrackAlpha).setFill()
                NSBezierPath(rect: NSRect(x: 1, y: 14, width: 16, height: 3)).fill()

                if lineFillFraction > 0 {
                    base.withAlphaComponent(1.0).setFill()
                    NSBezierPath(rect: NSRect(x: 1, y: 14, width: 16.0 * lineFillFraction, height: 3)).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            image.addRepresentation(rep)
        }
        image.isTemplate = !isNeedsYou
        return image
    }
}
