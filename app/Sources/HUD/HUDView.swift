import AppKit
import Contract
import Look
import SwiftUI

/// Native SwiftUI view rendering all sayless HUD shapes: Tile, Side Card (left/right), Bar (bottom), and Toast.
public struct HUDView: View {
    @ObservedObject public var viewModel: HUDViewModel
    public var allowAutoFocus: Bool

    public init(viewModel: HUDViewModel, allowAutoFocus: Bool = true) {
        self.viewModel = viewModel
        self.allowAutoFocus = allowAutoFocus
    }

    public var body: some View {
        Group {
            switch viewModel.mode {
            case .idle:
                EmptyView()

            case .listening:
                HUDTileView(
                    topOpacity: viewModel.logoTopOpacity,
                    lineFill: viewModel.logoLineFill,
                    label: viewModel.logoAccessibilityLabel
                )
                .hudSurface()

            case .toast:
                HUDToastView(
                    message: viewModel.toastMessage,
                    placement: viewModel.placement,
                    isBad: viewModel.toastIsBad,
                    isNeedsYou: viewModel.toastIsNeedsYou
                )
                .hudSurface()

            case .talking, .finishing:
                if !viewModel.isShowingCardOrBar {
                    HUDTileView(
                        topOpacity: viewModel.logoTopOpacity,
                        lineFill: viewModel.logoLineFill,
                        label: viewModel.logoAccessibilityLabel
                    )
                    .hudSurface()
                } else {
                    cardOrBarBody
                }

            case .draft, .editing:
                cardOrBarBody
            }
        }
        .animation(
            viewModel.effectiveReduceMotion ? nil : .easeOut(duration: Sayless.Time.hudResize),
            value: viewModel.mode
        )
    }

    @ViewBuilder
    private var cardOrBarBody: some View {
        if viewModel.placement == .bottom {
            HUDBarView(viewModel: viewModel, allowAutoFocus: allowAutoFocus)
                .hudSurface()
        } else {
            HUDSideCardView(viewModel: viewModel, allowAutoFocus: allowAutoFocus)
                .hudSurface()
        }
    }
}

// MARK: - Surface Modifier

private struct HUDSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sayless.Hud.radius, style: .circular)
        content
            .background(shape.fill(Sayless.color(Sayless.Hex.hud)))
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
            )
    }
}

private extension View {
    func hudSurface() -> some View {
        modifier(HUDSurfaceModifier())
    }
}

// MARK: - Tile (62 x 56)

private struct HUDTileView: View {
    let topOpacity: Double
    let lineFill: CGFloat
    let label: String

    var body: some View {
        SaylessMark(
            top: topOpacity,
            line: lineFill,
            trackOpacity: 0.3,
            color: Sayless.color(Sayless.Hex.pink)
        )
        .frame(width: Sayless.Hud.mark, height: Sayless.Hud.mark)
        .frame(width: Sayless.Hud.tile.width, height: Sayless.Hud.tile.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

// MARK: - Toast (height 56)

private struct HUDToastView: View {
    let message: String
    let placement: HudPlacement
    let isBad: Bool
    let isNeedsYou: Bool

    var body: some View {
        let markColor = Sayless.color(isNeedsYou ? Sayless.Hex.needsYouOnDark : Sayless.Hex.pink)
        let markOpacity = (isBad && !isNeedsYou) ? 0.35 : 1.0
        let minWidth = HUDGeometry.toastMinWidth(for: message)

        // Logo sits on the side the HUD is anchored to: right placement -> text left, logo right;
        // left or bottom placement -> logo left, text right (matching AppLive.dc.html `dir`).
        HStack(spacing: Sayless.Hud.toastGap) {
            if placement == .right {
                toastText
                toastMark(color: markColor, opacity: markOpacity)
            } else {
                toastMark(color: markColor, opacity: markOpacity)
                toastText
            }
        }
        .padding(.horizontal, Sayless.Hud.sidePad)
        .frame(minWidth: minWidth, minHeight: Sayless.Hud.toastHeight, maxHeight: Sayless.Hud.toastHeight)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var toastText: some View {
        Text(message)
            .font(.system(size: 16, weight: .semibold))
            .foregroundColor(Sayless.color(Sayless.Hex.hudText))
            .lineLimit(1)
    }

    private func toastMark(color: Color, opacity: Double) -> some View {
        SaylessMark(top: 1.0, line: 1.0, trackOpacity: 0.0, color: color)
            .opacity(opacity)
            .frame(width: Sayless.Hud.mark, height: Sayless.Hud.mark)
    }
}

// MARK: - Side Card (288 wide, left or right)

private struct HUDSideCardView: View {
    @ObservedObject var viewModel: HUDViewModel
    let allowAutoFocus: Bool

    private var isLeft: Bool { viewModel.placement == .left }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow

            Spacer().frame(height: 2)

            HUDWordsBlock(
                paragraphs: viewModel.buildParagraphs(),
                highlightOpacity: viewModel.highlightOpacity,
                width: Sayless.Hud.cardTextWidth,
                fontSize: 19,
                lineHeight: 26,
                paragraphGap: Sayless.Hud.cardSentenceGap,
                maxHeight: Sayless.Hud.cardTextMaxHeight,
                singleFlowingParagraph: false,
                isRecording: viewModel.isRecording
            )
            .padding(.horizontal, Sayless.Hud.sidePad)

            Spacer().frame(height: Sayless.Hud.cardTextBottomPad)

            if viewModel.mode == .draft {
                divider
                VStack(spacing: 0) {
                    HUDCardActionRow(title: "Insert", action: { viewModel.onInsert?() }) {
                        Text("↩\u{FE0E}")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    }
                    HUDCardActionRow(title: "Edit", action: { viewModel.onEdit?() }) {
                        HUDEditShortcutLabel(key: viewModel.dictationKey)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 10)
                .padding(.horizontal, Sayless.Hud.sidePad)
            } else if viewModel.mode == .editing {
                divider
                VStack(spacing: 0) {
                    HUDEditFieldBox(
                        text: $viewModel.editText,
                        autoFocus: allowAutoFocus,
                        selectAllRevision: viewModel.editFailedRevision,
                        onSubmit: { value in viewModel.onSubmitEdit?(value) },
                        onEscape: { viewModel.onBack?() }
                    )
                    .padding(.top, 12) // 8px container pad + 4px top margin
                    .padding(.horizontal, 12) // 22px - 10px negative margin
                    .padding(.bottom, 6)

                    HUDCardActionRow(title: "Back", action: { viewModel.onBack?() }) {
                        Text("esc")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    }
                    .padding(.horizontal, Sayless.Hud.sidePad)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(width: Sayless.Hud.cardWidth, alignment: .topLeading)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var headerRow: some View {
        HStack(spacing: 0) {
            if isLeft {
                markView
                Spacer(minLength: 0)
                oppositeHeaderControl
            } else {
                oppositeHeaderControl
                Spacer(minLength: 0)
                markView
            }
        }
        .padding(.leading, isLeft ? Sayless.Hud.sidePad : 12)
        .padding(.trailing, isLeft ? 12 : Sayless.Hud.sidePad)
        .frame(height: Sayless.Hud.header)
    }

    private var markView: some View {
        SaylessMark(
            top: viewModel.logoTopOpacity,
            line: viewModel.logoLineFill,
            trackOpacity: 0.3,
            color: Sayless.color(Sayless.Hex.pink)
        )
        .frame(width: Sayless.Hud.mark, height: Sayless.Hud.mark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(viewModel.logoAccessibilityLabel)
    }

    @ViewBuilder
    private var oppositeHeaderControl: some View {
        if viewModel.mode == .talking {
            Text(viewModel.formattedTimer)
                .font(.system(size: 14, weight: .regular))
                .monospacedDigit()
                .foregroundColor(Sayless.color(Sayless.Hex.hudDim))
                .padding(.horizontal, 10)
        } else if viewModel.mode == .draft || viewModel.mode == .editing {
            HUDCopyButton(action: { viewModel.onCopy?() })
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Sayless.color(Sayless.Hex.hudRaised))
            .frame(height: 1)
    }
}

// MARK: - Bottom Bar (640 wide)

private struct HUDBarView: View {
    @ObservedObject var viewModel: HUDViewModel
    let allowAutoFocus: Bool

    private var textColumnWidth: CGFloat {
        // 640 - 22(left) - 18(mark) - 16(gap) - 22(right) = 562
        // When recording timer is visible, reserve 46pt (gap 16 + ~30pt timer).
        let base = Sayless.Hud.barWidth - (Sayless.Hud.sidePad * 2) - Sayless.Hud.mark - 16
        return viewModel.mode == .talking ? (base - 48) : base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                SaylessMark(
                    top: viewModel.logoTopOpacity,
                    line: viewModel.logoLineFill,
                    trackOpacity: 0.3,
                    color: Sayless.color(Sayless.Hex.pink)
                )
                .frame(width: Sayless.Hud.mark, height: Sayless.Hud.mark)
                .padding(.top, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(viewModel.logoAccessibilityLabel)

                HUDWordsBlock(
                    paragraphs: viewModel.buildParagraphs(),
                    highlightOpacity: viewModel.highlightOpacity,
                    width: textColumnWidth,
                    fontSize: 20,
                    lineHeight: 27,
                    paragraphGap: 0,
                    maxHeight: Sayless.Hud.barTextMaxHeight,
                    singleFlowingParagraph: true,
                    isRecording: viewModel.isRecording
                )

                if viewModel.mode == .talking {
                    Spacer(minLength: 0)
                    Text(viewModel.formattedTimer)
                        .font(.system(size: 14, weight: .regular))
                        .monospacedDigit()
                        .foregroundColor(Sayless.color(Sayless.Hex.hudDim))
                        .frame(height: 27, alignment: .center)
                }
            }
            .padding(.vertical, 18)
            .padding(.horizontal, Sayless.Hud.sidePad)

            if viewModel.mode == .draft {
                divider
                HStack(spacing: Sayless.Hud.barActionGap) {
                    HUDBarActionButton(title: "Insert", action: { viewModel.onInsert?() }) {
                        Text("↩\u{FE0E}")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    }
                    HUDBarActionButton(title: "Edit", action: { viewModel.onEdit?() }) {
                        HUDEditShortcutLabel(key: viewModel.dictationKey)
                    }
                    Spacer(minLength: 0)
                    HUDCopyButton(action: { viewModel.onCopy?() })
                }
                .padding(.leading, Sayless.Hud.barActionsLeftPad)
                .padding(.trailing, 12)
                .frame(height: Sayless.Hud.barActionsHeight)
            } else if viewModel.mode == .editing {
                divider
                HStack(spacing: 20) {
                    HUDEditFieldBox(
                        text: $viewModel.editText,
                        autoFocus: allowAutoFocus,
                        selectAllRevision: viewModel.editFailedRevision,
                        onSubmit: { value in viewModel.onSubmitEdit?(value) },
                        onEscape: { viewModel.onBack?() }
                    )

                    HUDBarActionButton(title: "Back", action: { viewModel.onBack?() }) {
                        Text("esc")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Sayless.color(Sayless.Hex.pink))
                    }
                }
                .padding(.leading, 46)
                .padding(.trailing, Sayless.Hud.sidePad)
                .frame(height: Sayless.Hud.barEditHeight)
            }
        }
        .frame(width: Sayless.Hud.barWidth, alignment: .topLeading)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var divider: some View {
        Rectangle()
            .fill(Sayless.color(Sayless.Hex.hudRaised))
            .frame(height: 1)
    }
}

// MARK: - Shared Action Subviews

private struct HUDCardActionRow<KeyView: View>: View {
    let title: String
    let action: () -> Void
    @ViewBuilder let keyView: () -> KeyView

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(Sayless.color(Sayless.Hex.hudText))
                Spacer(minLength: 0)
                keyView()
            }
            .frame(height: Sayless.Hud.cardRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct HUDBarActionButton<KeyView: View>: View {
    let title: String
    let action: () -> Void
    @ViewBuilder let keyView: () -> KeyView

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(Sayless.color(Sayless.Hex.hudText))
                keyView()
            }
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct HUDEditShortcutLabel: View {
    let key: DictationKey

    var body: some View {
        (
            Text("\(key.badgeText) ")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Sayless.color(Sayless.Hex.pink))
            + Text("×2")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(Sayless.color(Sayless.Hex.hudMute))
        )
    }
}

private struct HUDCopyButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            CopyIconShape()
                .stroke(
                    Sayless.color(Sayless.Hex.hudIcon),
                    style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round)
                )
                .frame(width: Sayless.Hud.copyIcon, height: Sayless.Hud.copyIcon)
                .frame(width: Sayless.Hud.copyHit, height: Sayless.Hud.copyHit)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .circular)
                        .fill(isHovered ? Sayless.color(Sayless.Hex.hudRaised) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel("Copy")
    }
}
