import AppKit
import Contract
import HUD
import Look
import Menu
import Setup
import SwiftUI
import Training

public enum SnapshotTarget {
    case hud(HUDSnapshotState)
    case menu(MenuSnapshotState)
    case setup(SetupSnapshotState)
    case training(TrainingSnapshotState)

    public static func parse(_ name: String) -> SnapshotTarget? {
        if let s = HUDSnapshotState(rawValue: name) { return .hud(s) }
        if let s = MenuSnapshotState(rawValue: name) { return .menu(s) }
        if let s = SetupSnapshotState(rawValue: name) { return .setup(s) }
        if let s = TrainingSnapshotState(rawValue: name) { return .training(s) }
        return nil
    }

    public static var allNames: [String] {
        HUDSnapshotState.allCases.map(\.rawValue)
            + MenuSnapshotState.allCases.map(\.rawValue)
            + SetupSnapshotState.allCases.map(\.rawValue)
            + TrainingSnapshotState.allCases.map(\.rawValue)
    }

    @MainActor
    public func makeView() -> AnyView {
        switch self {
        case .hud(let s):
            return AnyView(HUDPreviewView(state: s))
        case .menu(let s):
            return AnyView(MenuPreviewView(state: s))
        case .setup(let s):
            return AnyView(SetupPreviewView(state: s))
        case .training(let s):
            return AnyView(TrainingPreviewView(state: s))
        }
    }

    public var isTransparentPiece: Bool {
        switch self {
        case .hud, .menu: return true
        case .setup, .training: return false
        }
    }
}

@MainActor
public enum SnapshotRunner {
    public static func renderPNG(target: SnapshotTarget, outputPath: String) throws {
        Archivo.registerIfNeeded()
        let content = target.makeView()
            .environment(\.colorScheme, .light)

        let hosting = NSHostingView(rootView: content)
        let fitting = hosting.fittingSize
        let size = NSSize(
            width: max(1, ceil(fitting.width)),
            height: max(1, ceil(fitting.height))
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        // Attach to an offscreen borderless window so AppKit/SwiftUI layout,
        // fonts, and NSViewRepresentables (like NSTextField) fully materialize.
        let win = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = !target.isTransparentPiece
        win.backgroundColor = target.isTransparentPiece ? .clear : .white
        win.hasShadow = false
        win.contentView = hosting
        win.displayIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        // Force a 2x bitmap representation (exact Retina pixels, RGBA).
        let pxW = Int(size.width * 2)
        let pxH = Int(size.height * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "SaylessSnapshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate 2x bitmap"])
        }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "SaylessSnapshot", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
        }
        let url = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pngData.write(to: url)
        win.orderOut(nil)
    }

    public static func showWindow(target: SnapshotTarget) {
        Archivo.registerIfNeeded()
        let content = target.makeView()
            .environment(\.colorScheme, .light)
        let hosting = NSHostingView(rootView: content)
        let size = hosting.fittingSize

        let style: NSWindow.StyleMask = target.isTransparentPiece ? [.borderless] : [.titled, .closable]
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        win.title = "sayless"
        win.isOpaque = !target.isTransparentPiece
        win.backgroundColor = target.isTransparentPiece ? .clear : .white
        win.contentView = hosting
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
