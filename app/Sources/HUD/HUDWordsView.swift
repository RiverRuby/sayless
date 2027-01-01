import AppKit
import Look
import SwiftUI

// MARK: - Custom TextKit Attribute & Attachment

private extension NSAttributedString.Key {
    static let saylessHighlightOpacity = NSAttributedString.Key("saylessHighlightOpacity")
}

/// Custom attachment cell that reserves exact horizontal padding (5 pt) and draws nothing.
private final class HighlightPadCell: NSTextAttachmentCell {
    private let padWidth: CGFloat

    init(width: CGFloat) {
        self.padWidth = width
        super.init(imageCell: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func cellSize() -> NSSize {
        NSSize(width: padWidth, height: 1)
    }

    override func cellBaselineOffset() -> NSPoint {
        .zero
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        // Transparent spacer — draws nothing.
    }
}

/// Zero-height horizontal spacer attachment inserted on both sides of a highlighted span
/// so the rounded `#ffb3cb` pill has exact 5 pt horizontal padding without overlapping neighbors.
private final class HighlightPadAttachment: NSTextAttachment {
    init(width: CGFloat) {
        super.init(data: nil, ofType: nil)
        self.attachmentCell = HighlightPadCell(width: width)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Layout manager that renders rounded `#ffb3cb` highlight pills (`radius: 5`, `hPad: 5`, `vPad: 1`)
/// behind `.changed` runs, fading smoothly via `saylessHighlightOpacity`.
private final class HUDHighlightLayoutManager: NSLayoutManager {
    private let pillHorizontalPad: CGFloat = 5.0
    private let pillVerticalPad: CGFloat = 1.0
    private let pillCornerRadius: CGFloat = 5.0

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateAttribute(.saylessHighlightOpacity, in: charRange, options: []) { value, subRange, _ in
            guard let opacity = value as? Double, opacity > 0.001 else { return }

            let glyphRange = self.glyphRange(forCharacterRange: subRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }

            var rects: [CGRect] = []
            self.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                rects.append(rect)
            }

            let fillColor = Sayless.nsColor(Sayless.Hex.changedFill, alpha: CGFloat(opacity))
            fillColor.setFill()

            // Determine actual glyph box height from font metrics so the pill wraps tightly
            // like CSS `padding: 1px 5px` (height ~23pt on 26pt line, ~24pt on 27pt line).
            let font = (storage.attribute(.font, at: subRange.location, effectiveRange: nil) as? NSFont)
                ?? Archivo.nsFont(size: 19, weight: 500, width: 100)
            let glyphHeight = ceil(font.ascender - font.descender)

            for rawRect in rects {
                let pillHeight = glyphHeight + pillVerticalPad * 2
                let yOffset = (rawRect.height - pillHeight) / 2.0
                let pillRect = CGRect(
                    x: origin.x + rawRect.minX - pillHorizontalPad,
                    y: origin.y + rawRect.minY + yOffset,
                    width: rawRect.width + pillHorizontalPad * 2,
                    height: pillHeight
                )
                NSBezierPath(roundedRect: pillRect, xRadius: pillCornerRadius, yRadius: pillCornerRadius).fill()
            }
        }
    }
}

// MARK: - Core NSView

private final class HUDWordsNSView: NSView {
    private let textStorage = NSTextStorage()
    private let layoutManager = HUDHighlightLayoutManager()
    private let textContainer = NSTextContainer(size: CGSize(width: 244, height: CGFloat.greatestFiniteMagnitude))

    private var currentWidth: CGFloat = 244
    private var fontSize: CGFloat = 19
    private var lineHeight: CGFloat = 26
    private var paragraphGap: CGFloat = 10
    private var singleFlowingParagraph: Bool = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        paragraphs: [HUDTextParagraph],
        highlightOpacity: Double,
        width: CGFloat,
        fontSize: CGFloat,
        lineHeight: CGFloat,
        paragraphGap: CGFloat,
        singleFlowingParagraph: Bool
    ) {
        self.currentWidth = width
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.paragraphGap = paragraphGap
        self.singleFlowingParagraph = singleFlowingParagraph

        textContainer.containerSize = CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude)
        let built = Self.buildAttributedString(
            paragraphs: paragraphs,
            highlightOpacity: highlightOpacity,
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphGap: paragraphGap,
            singleFlowingParagraph: singleFlowingParagraph
        )
        textStorage.setAttributedString(built)
        layoutManager.ensureLayout(for: textContainer)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat {
        let w = max(1, width)
        if abs(textContainer.containerSize.width - w) > 0.25 {
            textContainer.containerSize = CGSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return max(lineHeight, ceil(used.height))
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: currentWidth, height: measuredHeight(forWidth: currentWidth))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        guard glyphRange.length > 0 else { return }
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.setShouldSmoothFonts(false)
            layoutManager.drawBackground(forGlyphRange: glyphRange, at: .zero)
            layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
            ctx.restoreGState()
        } else {
            layoutManager.drawBackground(forGlyphRange: glyphRange, at: .zero)
            layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
        }
    }

    // MARK: - Attributed String Builder

    static func buildAttributedString(
        paragraphs: [HUDTextParagraph],
        highlightOpacity: Double,
        fontSize: CGFloat,
        lineHeight: CGFloat,
        paragraphGap: CGFloat,
        singleFlowingParagraph: Bool
    ) -> NSAttributedString {
        let font = Archivo.nsFont(size: fontSize, weight: 500, width: 100)
        // Center the glyph box vertically within the fixed CSS line-height (half-leading).
        let naturalHeight = font.ascender - font.descender
        let baselineShift = floor(((lineHeight - naturalHeight) / 2.0) * 2.0) / 2.0

        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.paragraphSpacing = singleFlowingParagraph ? 0 : paragraphGap
        style.lineBreakMode = .byWordWrapping
        // Avoid single-word orphan lines on wide bar copy while preserving crisp wraps on narrow 244 pt cards.
        style.lineBreakStrategy = singleFlowingParagraph ? .pushOut : []

        let lockedColor = Sayless.nsColor(Sayless.Hex.hudText)
        let guessColor = Sayless.nsColor(Sayless.Hex.hudDim)
        let changedColor = blendColor(
            from: lockedColor,
            to: Sayless.nsColor(Sayless.Hex.changedText),
            t: CGFloat(max(0, min(1, highlightOpacity)))
        )

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: style,
            .baselineOffset: baselineShift,
        ]

        let output = NSMutableAttributedString()
        let wordJoiner = "\u{2060}"

        for (pIndex, para) in paragraphs.enumerated() {
            if pIndex > 0 {
                var sepAttrs = baseAttrs
                sepAttrs[.foregroundColor] = lockedColor
                output.append(NSAttributedString(string: singleFlowingParagraph ? " " : "\n", attributes: sepAttrs))
            }

            for run in para.runs where !run.text.isEmpty {
                switch run.kind {
                case .locked:
                    var attrs = baseAttrs
                    attrs[.foregroundColor] = lockedColor
                    output.append(NSAttributedString(string: run.text, attributes: attrs))

                case .guess:
                    var attrs = baseAttrs
                    attrs[.foregroundColor] = guessColor
                    output.append(NSAttributedString(string: run.text, attributes: attrs))

                case .changed:
                    if highlightOpacity > 0.001 {
                        // Leading 5 pt pad + word joiner so pill doesn't split from its word.
                        let leadPad = NSAttributedString(attachment: HighlightPadAttachment(width: 5.0))
                        let mutableLead = NSMutableAttributedString(attributedString: leadPad)
                        mutableLead.addAttributes(baseAttrs, range: NSRange(location: 0, length: mutableLead.length))
                        output.append(mutableLead)
                        output.append(NSAttributedString(string: wordJoiner, attributes: baseAttrs))

                        var attrs = baseAttrs
                        attrs[.foregroundColor] = changedColor
                        attrs[.saylessHighlightOpacity] = highlightOpacity
                        output.append(NSAttributedString(string: run.text, attributes: attrs))

                        output.append(NSAttributedString(string: wordJoiner, attributes: baseAttrs))
                        let trailPad = NSAttributedString(attachment: HighlightPadAttachment(width: 5.0))
                        let mutableTrail = NSMutableAttributedString(attributedString: trailPad)
                        mutableTrail.addAttributes(baseAttrs, range: NSRange(location: 0, length: mutableTrail.length))
                        output.append(mutableTrail)
                    } else {
                        var attrs = baseAttrs
                        attrs[.foregroundColor] = lockedColor
                        output.append(NSAttributedString(string: run.text, attributes: attrs))
                    }
                }
            }
        }

        return output
    }

    private static func blendColor(from a: NSColor, to b: NSColor, t: CGFloat) -> NSColor {
        let aRGB = a.usingColorSpace(.sRGB) ?? a
        let bRGB = b.usingColorSpace(.sRGB) ?? b
        let clamped = max(0, min(1, t))
        return NSColor(
            srgbRed: aRGB.redComponent + (bRGB.redComponent - aRGB.redComponent) * clamped,
            green: aRGB.greenComponent + (bRGB.greenComponent - aRGB.greenComponent) * clamped,
            blue: aRGB.blueComponent + (bRGB.blueComponent - aRGB.blueComponent) * clamped,
            alpha: 1.0
        )
    }
}

// MARK: - SwiftUI Bridge

private struct HUDWordsRepresentable: NSViewRepresentable {
    var paragraphs: [HUDTextParagraph]
    var highlightOpacity: Double
    var width: CGFloat
    var fontSize: CGFloat
    var lineHeight: CGFloat
    var paragraphGap: CGFloat
    var singleFlowingParagraph: Bool

    func makeNSView(context: Context) -> HUDWordsNSView {
        let view = HUDWordsNSView()
        view.update(
            paragraphs: paragraphs,
            highlightOpacity: highlightOpacity,
            width: width,
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphGap: paragraphGap,
            singleFlowingParagraph: singleFlowingParagraph
        )
        return view
    }

    func updateNSView(_ nsView: HUDWordsNSView, context: Context) {
        nsView.update(
            paragraphs: paragraphs,
            highlightOpacity: highlightOpacity,
            width: width,
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphGap: paragraphGap,
            singleFlowingParagraph: singleFlowingParagraph
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HUDWordsNSView, context: Context) -> CGSize? {
        let w = proposal.width ?? width
        nsView.update(
            paragraphs: paragraphs,
            highlightOpacity: highlightOpacity,
            width: w,
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphGap: paragraphGap,
            singleFlowingParagraph: singleFlowingParagraph
        )
        return CGSize(width: w, height: nsView.measuredHeight(forWidth: w))
    }
}

/// Renders HUD transcript text with exact Archivo line height, inline rounded highlight pills,
/// scroll clamping at `maxHeight`, and top-52 (recording) / bottom-40 (draft) edge fade masks.
struct HUDWordsBlock: View {
    let paragraphs: [HUDTextParagraph]
    let highlightOpacity: Double
    let width: CGFloat
    let fontSize: CGFloat
    let lineHeight: CGFloat
    let paragraphGap: CGFloat
    let maxHeight: CGFloat
    let singleFlowingParagraph: Bool
    let isRecording: Bool

    private var measuredContentHeight: CGFloat {
        let probe = HUDWordsNSView()
        probe.update(
            paragraphs: paragraphs,
            highlightOpacity: highlightOpacity,
            width: width,
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphGap: paragraphGap,
            singleFlowingParagraph: singleFlowingParagraph
        )
        return probe.measuredHeight(forWidth: width)
    }

    var body: some View {
        let contentH = measuredContentHeight
        let overflows = contentH > maxHeight
        let boxH = min(maxHeight, max(lineHeight, contentH))

        Group {
            if overflows {
                if isRecording {
                    // While recording, pin the newest line to the bottom and fade the top 52 pt.
                    HUDWordsRepresentable(
                        paragraphs: paragraphs,
                        highlightOpacity: highlightOpacity,
                        width: width,
                        fontSize: fontSize,
                        lineHeight: lineHeight,
                        paragraphGap: paragraphGap,
                        singleFlowingParagraph: singleFlowingParagraph
                    )
                    .frame(width: width, height: contentH, alignment: .topLeading)
                    .frame(width: width, height: boxH, alignment: .bottomLeading)
                    .clipped()
                    .mask(topFadeMask(totalHeight: boxH, fadeHeight: 52))
                } else {
                    // In draft/editing, allow vertical scrolling and fade the bottom 40 pt.
                    ScrollView(.vertical, showsIndicators: false) {
                        HUDWordsRepresentable(
                            paragraphs: paragraphs,
                            highlightOpacity: highlightOpacity,
                            width: width,
                            fontSize: fontSize,
                            lineHeight: lineHeight,
                            paragraphGap: paragraphGap,
                            singleFlowingParagraph: singleFlowingParagraph
                        )
                        .frame(width: width, height: contentH, alignment: .topLeading)
                    }
                    .frame(width: width, height: boxH)
                    .mask(bottomFadeMask(totalHeight: boxH, fadeHeight: 40))
                }
            } else {
                HUDWordsRepresentable(
                    paragraphs: paragraphs,
                    highlightOpacity: highlightOpacity,
                    width: width,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    paragraphGap: paragraphGap,
                    singleFlowingParagraph: singleFlowingParagraph
                )
                .frame(width: width, height: boxH, alignment: .topLeading)
            }
        }
    }

    private func topFadeMask(totalHeight: CGFloat, fadeHeight: CGFloat) -> some View {
        let stop = min(1.0, fadeHeight / max(1, totalHeight))
        return LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: stop),
                .init(color: .black, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func bottomFadeMask(totalHeight: CGFloat, fadeHeight: CGFloat) -> some View {
        let stop = max(0.0, 1.0 - (fadeHeight / max(1, totalHeight)))
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: stop),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}
