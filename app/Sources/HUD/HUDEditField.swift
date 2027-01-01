import AppKit
import Look
import SwiftUI

/// Vertically centered single-line cell so `NSTextField` sits at the exact vertical center
/// of the 44 pt edit field without AppKit's top-aligned baseline offset.
private final class CenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let base = super.drawingRect(forBounds: rect)
        let textHeight = cellSize(forBounds: rect).height
        let dy = max(0, floor((base.height - textHeight) / 2.0))
        return NSRect(x: base.origin.x, y: base.origin.y + dy, width: base.width, height: textHeight)
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        super.edit(withFrame: drawingRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(withFrame: drawingRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
    }
}

/// Native `NSTextField` subclass with `#ffb3cb` insertion caret.
private final class SaylessEditNSTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { CenteredTextFieldCell.self }
        set {}
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = Sayless.nsColor(Sayless.Hex.pink)
        }
        return ok
    }
}

/// Native AppKit `NSTextField` wrapper for the HUD edit field.
struct HUDEditTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String = "What should change?"
    var autoFocus: Bool = true
    var selectAllRevision: Int = 0
    var onSubmit: (String) -> Void
    var onEscape: () -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HUDEditTextField
        var lastSelectAllRevision: Int = 0
        var hasAutoFocused: Bool = false

        init(_ parent: HUDEditTextField) {
            self.parent = parent
            self.lastSelectAllRevision = parent.selectAllRevision
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit(textView.string)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = SaylessEditNSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 16, weight: .medium)
        field.textColor = Sayless.nsColor(Sayless.Hex.hudText)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingHead
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .medium),
                .foregroundColor: Sayless.nsColor(Sayless.Hex.hudMute),
            ]
        )
        field.setAccessibilityLabel("What to change")
        field.stringValue = text
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }

        if autoFocus, !context.coordinator.hasAutoFocused, let win = nsView.window, win.canBecomeKey {
            context.coordinator.hasAutoFocused = true
            DispatchQueue.main.async {
                guard nsView.window != nil else { return }
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() as? NSTextView {
                    editor.insertionPointColor = Sayless.nsColor(Sayless.Hex.pink)
                    let end = (editor.string as NSString).length
                    editor.selectedRange = NSRange(location: end, length: 0)
                }
            }
        }

        if selectAllRevision != context.coordinator.lastSelectAllRevision {
            context.coordinator.lastSelectAllRevision = selectAllRevision
            DispatchQueue.main.async {
                guard nsView.window != nil else { return }
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() as? NSTextView {
                    editor.insertionPointColor = Sayless.nsColor(Sayless.Hex.pink)
                    editor.selectAll(nil)
                }
            }
        }
    }
}

/// Complete styled edit field box (`44 pt` tall, radius `12`, `#3b1d29` fill, `2 pt` `#ffb3cb` inner border, `↩` right).
struct HUDEditFieldBox: View {
    @Binding var text: String
    var autoFocus: Bool
    var selectAllRevision: Int
    var onSubmit: (String) -> Void
    var onEscape: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HUDEditTextField(
                text: $text,
                autoFocus: autoFocus,
                selectAllRevision: selectAllRevision,
                onSubmit: onSubmit,
                onEscape: onEscape
            )
            .frame(height: 40)

            Button(action: { onSubmit(text) }) {
                Text("↩\u{FE0E}")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Sayless.color(Sayless.Hex.pink))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Apply change")
        }
        .padding(.horizontal, 12) // 2pt border + 10pt inner pad
        .frame(height: Sayless.Hud.fieldHeight)
        .background(
            RoundedRectangle(cornerRadius: Sayless.Hud.fieldRadius, style: .circular)
                .fill(Sayless.color(Sayless.Hex.hudRaised))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Sayless.Hud.fieldRadius, style: .circular)
                .strokeBorder(Sayless.color(Sayless.Hex.pink), lineWidth: Sayless.Hud.fieldBorder)
        )
    }
}
