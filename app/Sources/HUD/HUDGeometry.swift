import AppKit
import Contract
import Look

/// Pure geometry helpers for positioning the floating HUD relative to a screen's `visibleFrame`.
public enum HUDGeometry {
    /// Asymmetric shadow bleed reserved around the HUD surface inside `HUDPanel` so the
    /// `0 18 44 rgba(74,6,32,.38)` drop shadow never clips at window bounds.
    public struct ShadowInsets: Equatable, Sendable {
        public var top: CGFloat
        public var leading: CGFloat
        public var bottom: CGFloat
        public var trailing: CGFloat

        public init(top: CGFloat = 32, leading: CGFloat = 48, bottom: CGFloat = 68, trailing: CGFloat = 48) {
            self.top = top
            self.leading = leading
            self.bottom = bottom
            self.trailing = trailing
        }

        public static let zero = ShadowInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        public static let panel = ShadowInsets()
    }

    /// Computes the exact on-screen frame of the HUD surface (AppKit bottom-left coordinates)
    /// inside `visibleFrame` so the Dock and menu bar never cover it.
    ///
    /// - Side cards (`.left`, `.right`): 24 pt from the screen edge, top 88 pt below the menu bar, growing downward.
    /// - Bottom bar (`.bottom`): horizontally centered, 48 pt above the bottom of `visibleFrame`, growing upward.
    public static func hudFrame(
        size: CGSize,
        placement: HudPlacement,
        visibleFrame: CGRect
    ) -> CGRect {
        let w = ceil(size.width)
        let h = ceil(size.height)

        let x: CGFloat
        let y: CGFloat

        switch placement {
        case .right:
            x = visibleFrame.maxX - Sayless.Hud.fromScreenSide - w
            let topEdge = visibleFrame.maxY - Sayless.Hud.belowMenuBar
            y = max(visibleFrame.minY + 12, topEdge - h)

        case .left:
            x = visibleFrame.minX + Sayless.Hud.fromScreenSide
            let topEdge = visibleFrame.maxY - Sayless.Hud.belowMenuBar
            y = max(visibleFrame.minY + 12, topEdge - h)

        case .bottom:
            x = visibleFrame.minX + floor((visibleFrame.width - w) / 2.0)
            y = visibleFrame.minY + Sayless.Hud.aboveScreenBottom
        }

        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Expands a HUD surface frame by `shadowInsets` to produce the backing `NSPanel` frame.
    /// AppKit origin is bottom-left, so `bottom` expands downward (`minY - bottom`).
    public static func windowFrame(
        forHudFrame hudFrame: CGRect,
        shadowInsets: ShadowInsets = .panel
    ) -> CGRect {
        CGRect(
            x: hudFrame.minX - shadowInsets.leading,
            y: hudFrame.minY - shadowInsets.bottom,
            width: hudFrame.width + shadowInsets.leading + shadowInsets.trailing,
            height: hudFrame.height + shadowInsets.top + shadowInsets.bottom
        )
    }

    /// Estimates toast width matching `AppLive.dc.html` (`Math.round(toast.length * 9 + 72)`).
    public static func toastMinWidth(for message: String) -> CGFloat {
        CGFloat((Double(message.count) * 9.0 + 72.0).rounded())
    }

    /// Returns the screen hosting the currently active application window, falling back to the
    /// screen under the pointer or the main screen.
    @MainActor
    public static func activeScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return NSScreen.main }

        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let primaryHeight = screens.first?.frame.height,
           let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in windowList {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID == frontPID,
                      let layer = info[kCGWindowLayer as String] as? Int,
                      layer == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                      let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      cgRect.width > 1, cgRect.height > 1 else {
                    continue
                }
                // Convert Quartz top-left coordinates to AppKit bottom-left coordinates.
                let centerX = cgRect.midX
                let centerY = primaryHeight - cgRect.midY
                let appKitCenter = NSPoint(x: centerX, y: centerY)
                if let match = screens.first(where: { $0.frame.contains(appKitCenter) }) {
                    return match
                }
            }
        }

        let mouse = NSEvent.mouseLocation
        if let mouseScreen = screens.first(where: { $0.frame.contains(mouse) }) {
            return mouseScreen
        }
        return NSScreen.main ?? screens.first
    }
}
