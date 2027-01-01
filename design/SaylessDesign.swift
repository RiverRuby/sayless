// Colors, sizes, timings and the logo from the final sayless design.
// Written from the design files. Not compiled yet, so expect to fix small things on first build.
import AppKit
import SwiftUI

enum Sayless {
    enum Hex {
        static let pink: UInt32 = 0xFFB3CB, pinkPale: UInt32 = 0xFFE3EC, berry: UInt32 = 0x4A0620, ink: UInt32 = 0x17060C
        static let hud: UInt32 = 0x1F0A13, hudRaised: UInt32 = 0x3B1D29, hudDim: UInt32 = 0xB5909E, hudMute: UInt32 = 0xCBA8B5, hudIcon: UInt32 = 0xFFD9E5
        static let needsYouOnLight: UInt32 = 0xD1004E, needsYouOnDark: UInt32 = 0xFF2E6E
        static let menuPanel: UInt32 = 0xF7DDE5, menuLine: UInt32 = 0xF0DBE2, menuSecondary: UInt32 = 0x59303F, menuTime: UInt32 = 0x6D4A57
        static let changedText: UInt32 = 0x3A0418
    }

    enum Time {
        static let holdBeforeHudShows = 0.17, tooShortToRead = 0.40, doubleTapWindow = 0.42
        static let hudResize = 0.16, toast = 1.5, changeHighlight = 2.6, changeHighlightFade = 0.3
    }

    enum Hud {
        static let tile = CGSize(width: 62, height: 56)
        static let cardWidth: CGFloat = 288, barWidth: CGFloat = 640, radius: CGFloat = 20
        static let header: CGFloat = 56, sidePad: CGFloat = 22, mark: CGFloat = 18
        static let cardTextMaxHeight: CGFloat = 330, barTextMaxHeight: CGFloat = 216
        static let fromScreenSide: CGFloat = 24, belowMenuBar: CGFloat = 88, aboveScreenBottom: CGFloat = 48
    }

    enum Key {  // kVK codes for the right-hand modifier keys
        static let rightShift: CGKeyCode = 0x3C, rightOption: CGKeyCode = 0x3D, rightCommand: CGKeyCode = 0x36
        static let returnKey: CGKeyCode = 0x24, escape: CGKeyCode = 0x35
    }

    static func color(_ hex: UInt32) -> Color { Color(nsColor: nsColor(hex)) }
    static func nsColor(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The top of the logo. Lit while sayless is reading you.
struct SaylessTop: Shape {
    func path(in r: CGRect) -> Path {
        let s = min(r.width / 540, r.height / 539)
        let points: [CGPoint] = [.init(x: 540, y: 0), .init(x: 540, y: 122), .init(x: 272.2, y: 182), .init(x: 540, y: 242), .init(x: 540, y: 364), .init(x: 0, y: 243), .init(x: 0, y: 121)]
        var p = Path()
        p.addLines(points.map { CGPoint(x: r.minX + $0.x * s, y: r.minY + $0.y * s) })
        p.closeSubpath()
        return p
    }
}

/// The line under it. Fills from the left while sayless is writing.
struct SaylessLine: Shape {
    var filled: CGFloat = 1
    var animatableData: CGFloat { get { filled } set { filled = newValue } }
    func path(in r: CGRect) -> Path {
        let s = min(r.width / 540, r.height / 539)
        return Path(CGRect(x: r.minX, y: r.minY + 412 * s, width: 540 * s * filled, height: 127 * s))
    }
}

/// The whole logo, with each part lit on its own. Never recolor one part: opacity shows what it is doing.
struct SaylessMark: View {
    var top: Double = 1        // reading: follow the lips, 0.36...1
    var line: CGFloat = 1      // writing: 0...1, over a 0.3 track
    var color: Color = Sayless.color(Sayless.Hex.pink)
    var body: some View {
        ZStack {
            SaylessTop().fill(color).opacity(top)
            SaylessLine().fill(color).opacity(0.3)
            SaylessLine(filled: line).fill(color)
        }
        .accessibilityHidden(true)
    }
}

/// Menu bar icon on its own 18 pt grid, so the edges stay sharp.
enum SaylessStatusIcon {
    enum State { case loading, ready, reading, writing, needsYou }

    static func image(_ state: State, darkMenuBar: Bool) -> NSImage {
        let top: CGFloat, line: CGFloat
        switch state {
        case .loading: top = 0.35; line = 0.35
        case .reading: top = 1; line = 0.35
        case .writing: top = 0.35; line = 1
        case .ready, .needsYou: top = 1; line = 1
        }
        let base = state == .needsYou ? Sayless.nsColor(darkMenuBar ? Sayless.Hex.needsYouOnDark : Sayless.Hex.needsYouOnLight) : .black
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let p = NSBezierPath()
            let points: [NSPoint] = [.init(x: 17, y: 1), .init(x: 17, y: 4.4), .init(x: 10.17, y: 6.5), .init(x: 17, y: 8.6), .init(x: 17, y: 12), .init(x: 1, y: 8.3), .init(x: 1, y: 4.7)]
            p.move(to: points[0])
            points.dropFirst().forEach { p.line(to: $0) }
            p.close()
            base.withAlphaComponent(top).setFill()
            p.fill()
            base.withAlphaComponent(line).setFill()
            NSBezierPath(rect: NSRect(x: 1, y: 14, width: 16, height: 3)).fill()
            return true
        }
        image.isTemplate = state != .needsYou  // macOS recolors templates, which would erase the pink
        return image
    }
}
