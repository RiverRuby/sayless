import AppKit
import CoreText
import SwiftUI

/// Registers and constructs exact Archivo Variable font instances (weight + width axes).
public enum Archivo {
    private static var registered = false
    private static let lock = NSLock()

    // OpenType axis four-char codes: 'wght' = 0x77676874, 'wdth' = 0x77647468
    private static let wghtAxis = NSNumber(value: 0x77676874)
    private static let wdthAxis = NSNumber(value: 0x77647468)

    public static func registerIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !registered else { return }
        registered = true

        if let url = Bundle.module.url(forResource: "Archivo-Variable", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    public static func nsFont(size: CGFloat, weight: Double = 500, width: Double = 100) -> NSFont {
        registerIfNeeded()
        let variation: [NSNumber: NSNumber] = [
            wghtAxis: NSNumber(value: weight),
            wdthAxis: NSNumber(value: width),
        ]
        let attrs: [NSFontDescriptor.AttributeName: Any] = [
            .family: "Archivo",
            NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): variation,
        ]
        let desc = NSFontDescriptor(fontAttributes: attrs)
        if let font = NSFont(descriptor: desc, size: size) {
            return font
        }
        return NSFont.systemFont(ofSize: size, weight: weight >= 700 ? .heavy : .medium)
    }

    public static func font(size: CGFloat, weight: Double = 500, width: Double = 100) -> Font {
        Font(nsFont(size: size, weight: weight, width: width))
    }

    /// Standard 42pt Archivo 800, 108% width onboarding/training heading.
    public static var heading42: Font {
        font(size: 42, weight: 800, width: 108)
    }

    /// Standard 26pt Archivo 800 section title ("Train on more data").
    public static var section26: Font {
        font(size: 26, weight: 800, width: 100)
    }

    /// Card HUD words: Archivo 500, width 100, 19pt.
    public static var hudCard: Font {
        font(size: 19, weight: 500, width: 100)
    }

    /// Bar HUD words: Archivo 500, width 100, 20pt.
    public static var hudBar: Font {
        font(size: 20, weight: 500, width: 100)
    }

    /// Training result big number: Archivo 800, 60pt.
    public static var metric60: Font {
        font(size: 60, weight: 800, width: 100)
    }
}
