"""Native AppKit floating pill HUD for Sayless (non-activating except during inline Edit)."""
from __future__ import annotations

import math
import time
from typing import Callable

BAR_W, BAR_GAP, BARS = 4, 4, 7
SPOKES = 8
PILL_H = 46


class SaylessHUD:
    """Dark floating capsule at bottom-center that never steals focus until Edit is clicked."""

    def __init__(self):
        import objc
        from AppKit import (
            NSAppearance,
            NSBackingStoreBuffered,
            NSButton,
            NSColor,
            NSFont,
            NSMakeRect,
            NSPanel,
            NSScreen,
            NSStatusWindowLevel,
            NSTextField,
            NSView,
            NSWindowCollectionBehaviorCanJoinAllSpaces,
            NSWindowCollectionBehaviorFullScreenAuxiliary,
            NSWindowCollectionBehaviorStationary,
            NSWindowStyleMaskBorderless,
            NSWindowStyleMaskNonactivatingPanel,
        )
        from Foundation import NSObject

        self._AppKit = {
            "NSColor": NSColor,
            "NSFont": NSFont,
            "NSMakeRect": NSMakeRect,
            "NSScreen": NSScreen,
        }
        self._callbacks: dict[str, Callable | None] = {
            "insert": None,
            "edit_commit": None,
            "copy": None,
            "dismiss": None,
        }
        self._current_text = ""
        self._editing = False
        self._mode: str | None = None
        self.visible = False
        self.width = 200
        self.height = PILL_H
        self.t0 = time.monotonic()
        self.heights = [0.15] * BARS

        hud = self

        class _ActionTarget(NSObject):
            def init(self):
                return objc.super(_ActionTarget, self).init()

            def onInsert_(self, _sender):
                hud._trigger_insert()

            def onEdit_(self, _sender):
                hud.enter_edit_mode()

            def onCopy_(self, _sender):
                cb = hud._callbacks.get("copy")
                if cb:
                    cb(hud._current_text)

            def onDismiss_(self, _sender):
                cb = hud._callbacks.get("dismiss")
                if cb:
                    cb()
                hud.hide()

        class _KeyPanel(NSPanel):
            def canBecomeKeyWindow(self):
                return hud._editing

            def canBecomeMainWindow(self):
                return False

            def cancelOperation_(self, _sender):
                cb = hud._callbacks.get("dismiss")
                if cb:
                    cb()
                hud.hide()

        class _TextDelegate(NSObject):
            def control_textView_doCommandBySelector_(self, _control, _text_view, command):
                sel = str(command)
                if sel == "insertNewline:":
                    hud._commit_edit()
                    return True
                if sel == "cancelOperation:":
                    cb = hud._callbacks.get("dismiss")
                    if cb:
                        cb()
                    hud.hide()
                    return True
                return False

        self._target = _ActionTarget.alloc().init()
        self._text_delegate = _TextDelegate.alloc().init()

        style = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        panel = _KeyPanel.alloc().initWithContentRect_styleMask_backing_defer_(
            NSMakeRect(0, 0, self.width, self.height),
            style,
            NSBackingStoreBuffered,
            False,
        )
        panel.setLevel_(NSStatusWindowLevel)
        panel.setOpaque_(False)
        panel.setBackgroundColor_(NSColor.clearColor())
        panel.setHasShadow_(True)
        panel.setHidesOnDeactivate_(False)
        panel.setAppearance_(NSAppearance.appearanceNamed_("NSAppearanceNameDarkAqua"))
        panel.setCollectionBehavior_(
            NSWindowCollectionBehaviorCanJoinAllSpaces
            | NSWindowCollectionBehaviorFullScreenAuxiliary
            | NSWindowCollectionBehaviorStationary
        )
        self.panel = panel

        bg = NSView.alloc().initWithFrame_(NSMakeRect(0, 0, self.width, self.height))
        bg.setWantsLayer_(True)
        layer = bg.layer()
        layer.setBackgroundColor_(NSColor.colorWithSRGBRed_green_blue_alpha_(0.08, 0.08, 0.095, 0.94).CGColor())
        layer.setCornerRadius_(PILL_H / 2)
        layer.setBorderWidth_(1.0)
        layer.setBorderColor_(NSColor.colorWithWhite_alpha_(1.0, 0.14).CGColor())
        panel.setContentView_(bg)
        self.bg = bg

        def _dot_view(x, y, w, h, color, radius):
            v = NSView.alloc().initWithFrame_(NSMakeRect(x, y, w, h))
            v.setWantsLayer_(True)
            v.layer().setBackgroundColor_(color.CGColor())
            v.layer().setCornerRadius_(radius)
            bg.addSubview_(v)
            return v

        self.dot = _dot_view(16, (PILL_H - 9) / 2, 9, 9, NSColor.systemRedColor(), 4.5)
        self.bars = [_dot_view(0, 0, BAR_W, 6, NSColor.whiteColor(), BAR_W / 2) for _ in range(BARS)]

        self.spokes = []
        for i in range(SPOKES):
            ang = math.pi / 2 - 2 * math.pi * i / SPOKES
            cx, cy = 22 + 7 * math.cos(ang), PILL_H / 2 + 7 * math.sin(ang)
            self.spokes.append(_dot_view(cx - 1.75, cy - 1.75, 3.5, 3.5, NSColor.whiteColor(), 1.75))

        self.label = NSTextField.labelWithString_("")
        self.label.setTextColor_(NSColor.whiteColor())
        self.label.setFont_(NSFont.systemFontOfSize_weight_(13.5, 0.25))
        self.label.setMaximumNumberOfLines_(3)
        self.label.cell().setWraps_(True)
        self.label.cell().setTruncatesLastVisibleLine_(True)
        bg.addSubview_(self.label)

        self.sub = NSTextField.labelWithString_("")
        self.sub.setTextColor_(NSColor.colorWithWhite_alpha_(1.0, 0.55))
        self.sub.setFont_(NSFont.systemFontOfSize_(11.0))
        bg.addSubview_(self.sub)

        self.edit_field = NSTextField.alloc().initWithFrame_(NSMakeRect(16, 12, 360, 26))
        self.edit_field.setFont_(NSFont.systemFontOfSize_(13.5))
        self.edit_field.setTextColor_(NSColor.whiteColor())
        self.edit_field.setBackgroundColor_(NSColor.colorWithWhite_alpha_(1.0, 0.10))
        self.edit_field.setBezeled_(True)
        self.edit_field.setFocusRingType_(1)  # NSFocusRingTypeNone
        self.edit_field.setDelegate_(self._text_delegate)
        bg.addSubview_(self.edit_field)

        def _make_btn(title: str, action: str, primary: bool = False):
            btn = NSButton.alloc().initWithFrame_(NSMakeRect(0, 0, 56, 26))
            btn.setTitle_(title)
            btn.setTarget_(self._target)
            btn.setAction_(action)
            btn.setBordered_(False)
            btn.setWantsLayer_(True)
            btn.layer().setCornerRadius_(13.0)
            if primary:
                btn.layer().setBackgroundColor_(NSColor.colorWithSRGBRed_green_blue_alpha_(0.18, 0.52, 0.98, 0.95).CGColor())
            else:
                btn.layer().setBackgroundColor_(NSColor.colorWithWhite_alpha_(1.0, 0.13).CGColor())
            btn.setFont_(NSFont.systemFontOfSize_weight_(12.0, 0.25))
            btn.setContentTintColor_(NSColor.whiteColor())
            bg.addSubview_(btn)
            return btn

        self.btn_insert = _make_btn("Insert", "onInsert:", primary=True)
        self.btn_edit = _make_btn("Edit", "onEdit:")
        self.btn_copy = _make_btn("Copy", "onCopy:")
        self.btn_close = _make_btn("✕", "onDismiss:")

        self._hide_all()

    def _hide_all(self):
        views = [
            self.dot,
            self.label,
            self.sub,
            self.edit_field,
            self.btn_insert,
            self.btn_edit,
            self.btn_copy,
            self.btn_close,
            *self.bars,
            *self.spokes,
        ]
        for v in views:
            v.setHidden_(True)

    def _place(self, width: float, height: float = PILL_H):
        NSMakeRect = self._AppKit["NSMakeRect"]
        NSScreen = self._AppKit["NSScreen"]
        w, h = int(round(width)), int(round(height))
        screen_obj = NSScreen.mainScreen()
        if screen_obj is not None:
            screen = screen_obj.visibleFrame()
            x = screen.origin.x + (screen.size.width - w) / 2
            y = screen.origin.y + 28
        else:
            x, y = 200, 100
        self.panel.setFrame_display_(NSMakeRect(x, y, w, h), True)
        self.bg.setFrame_(NSMakeRect(0, 0, w, h))
        self.bg.layer().setCornerRadius_(PILL_H / 2 if h <= PILL_H + 2 else 18.0)
        self.width, self.height = w, h

    def _show(self):
        self.panel.setAlphaValue_(1.0)
        self.panel.orderFrontRegardless()
        self.visible = True

    def hide(self):
        self._editing = False
        self.panel.orderOut_(None)
        self.visible = False
        self._mode = None

    def listening(self, levels: list[float], key_label: str = "Right Shift"):
        NSMakeRect = self._AppKit["NSMakeRect"]
        self._editing = False
        self.panel.setIgnoresMouseEvents_(True)
        if self._mode != ("listening", key_label):
            self._hide_all()
            self._mode = ("listening", key_label)
            self.dot.setHidden_(False)
            for b in self.bars:
                b.setHidden_(False)
            self.label.setStringValue_(key_label)
            self.label.setHidden_(False)
        pulse = 0.55 + 0.45 * (0.5 + 0.5 * math.sin((time.monotonic() - self.t0) * 6.0))
        self.dot.setAlphaValue_(pulse)
        x = 34
        for i, b in enumerate(self.bars):
            target = float(levels[i]) if i < len(levels) else 0.12
            self.heights[i] = 0.55 * self.heights[i] + 0.45 * max(0.08, min(1.0, target))
            bh = max(4.0, self.heights[i] * 26.0)
            b.setFrame_(NSMakeRect(x + i * (BAR_W + BAR_GAP), (PILL_H - bh) / 2, BAR_W, bh))
        x += BARS * (BAR_W + BAR_GAP) + 10
        lw = math.ceil(self.label.cell().cellSize().width) + 4
        self.label.setFrame_(NSMakeRect(x, (PILL_H - 18) / 2, lw, 18))
        self._place(x + lw + 18, PILL_H)
        self._show()

    def decoding(self, title: str = "Reading…"):
        NSMakeRect = self._AppKit["NSMakeRect"]
        self._editing = False
        self.panel.setIgnoresMouseEvents_(True)
        if self._mode != ("decoding", title):
            self._hide_all()
            self._mode = ("decoding", title)
            for s in self.spokes:
                s.setHidden_(False)
            self.label.setStringValue_(title)
            self.label.setHidden_(False)
            lw = math.ceil(self.label.cell().cellSize().width) + 4
            self.label.setFrame_(NSMakeRect(42, (PILL_H - 18) / 2, lw, 18))
            self._place(42 + lw + 20, PILL_H)
        head = (time.monotonic() - self.t0) * 12.0
        for i, s in enumerate(self.spokes):
            s.setAlphaValue_(0.2 + 0.8 * ((i - head) % SPOKES) / SPOKES)
        self._show()

    def review(
        self,
        text: str,
        latency_ms: float,
        *,
        on_insert: Callable[[str], None],
        on_edit_commit: Callable[[str], None],
        on_copy: Callable[[str], None],
        on_dismiss: Callable[[], None],
    ):
        NSMakeRect = self._AppKit["NSMakeRect"]
        self._editing = False
        self._current_text = text
        self._callbacks = {
            "insert": on_insert,
            "edit_commit": on_edit_commit,
            "copy": on_copy,
            "dismiss": on_dismiss,
        }
        self.panel.setIgnoresMouseEvents_(False)
        self._hide_all()
        self._mode = ("review", text)

        max_w = 460
        self.label.setStringValue_(text)
        self.label.setPreferredMaxLayoutWidth_(max_w)
        size = self.label.cell().cellSizeForBounds_(NSMakeRect(0, 0, max_w, 160))
        tw = max(210, min(max_w, math.ceil(size.width) + 6))
        th = max(20, math.ceil(size.height))

        subtitle = f"{int(round(latency_ms))} ms  ·  Review before inserting"
        self.sub.setStringValue_(subtitle)
        sw = math.ceil(self.sub.cell().cellSize().width) + 6

        btn_row_h = 26
        pad_x = 16
        pad_y = 12
        total_h = pad_y + btn_row_h + 8 + 16 + 4 + th + pad_y
        total_w = max(tw, sw, 260) + pad_x * 2

        self.label.setFrame_(NSMakeRect(pad_x, total_h - pad_y - th, total_w - pad_x * 2, th))
        self.label.setHidden_(False)
        self.sub.setFrame_(NSMakeRect(pad_x, total_h - pad_y - th - 19, total_w - pad_x * 2, 16))
        self.sub.setHidden_(False)

        self.btn_insert.setTitle_("Insert")
        self.btn_insert.setFrame_(NSMakeRect(pad_x, pad_y, 64, btn_row_h))
        self.btn_edit.setFrame_(NSMakeRect(pad_x + 72, pad_y, 50, btn_row_h))
        self.btn_copy.setFrame_(NSMakeRect(pad_x + 130, pad_y, 54, btn_row_h))
        self.btn_close.setFrame_(NSMakeRect(total_w - pad_x - 32, pad_y, 32, btn_row_h))
        for b in (self.btn_insert, self.btn_edit, self.btn_copy, self.btn_close):
            b.setHidden_(False)

        self._place(total_w, total_h)
        self._show()

    def enter_edit_mode(self):
        from AppKit import NSApplication

        NSMakeRect = self._AppKit["NSMakeRect"]
        self._editing = True
        self.label.setHidden_(True)
        w = max(self.width, 380)
        h = max(self.height, 98)
        pad_x = 16
        self.edit_field.setStringValue_(self._current_text)
        self.edit_field.setFrame_(NSMakeRect(pad_x, h - 42, w - pad_x * 2, 28))
        self.edit_field.setHidden_(False)
        self.sub.setStringValue_("Press Return to insert edited draft · Esc to cancel")
        self.sub.setFrame_(NSMakeRect(pad_x, h - 62, w - pad_x * 2, 16))
        self.sub.setHidden_(False)
        self.btn_insert.setTitle_("Save & Insert")
        self.btn_insert.setFrame_(NSMakeRect(pad_x, 12, 98, 26))
        self.btn_edit.setHidden_(True)
        self.btn_copy.setFrame_(NSMakeRect(pad_x + 106, 12, 54, 26))
        self.btn_close.setFrame_(NSMakeRect(w - pad_x - 32, 12, 32, 26))
        self._place(w, h)
        NSApplication.sharedApplication().activateIgnoringOtherApps_(True)
        self.panel.makeKeyAndOrderFront_(None)
        self.panel.makeFirstResponder_(self.edit_field)

    def _trigger_insert(self):
        if self._editing:
            self._commit_edit()
            return
        cb = self._callbacks.get("insert")
        if cb:
            cb(self._current_text)
        self.hide()

    def _commit_edit(self):
        edited = str(self.edit_field.stringValue()).strip()
        self._editing = False
        cb = self._callbacks.get("edit_commit")
        if cb and edited:
            cb(edited)
        self.hide()

    def toast(self, title: str, subtitle: str = "", kind: str = "ok"):
        NSColor = self._AppKit["NSColor"]
        NSMakeRect = self._AppKit["NSMakeRect"]
        self._editing = False
        self.panel.setIgnoresMouseEvents_(True)
        self._hide_all()
        self._mode = ("toast", title, subtitle, kind)
        color = NSColor.systemGreenColor() if kind == "ok" else NSColor.systemOrangeColor()
        self.dot.layer().setBackgroundColor_(color.CGColor())
        self.dot.setAlphaValue_(1.0)
        self.dot.setFrame_(NSMakeRect(16, (PILL_H - 9) / 2, 9, 9))
        self.dot.setHidden_(False)
        self.label.setStringValue_(title)
        lw = math.ceil(self.label.cell().cellSize().width) + 6
        if subtitle:
            self.sub.setStringValue_(subtitle)
            sw = math.ceil(self.sub.cell().cellSize().width) + 6
            tw = max(lw, sw)
            self.label.setFrame_(NSMakeRect(34, 24, tw, 18))
            self.sub.setFrame_(NSMakeRect(34, 7, tw, 15))
            self.sub.setHidden_(False)
            self._place(34 + tw + 18, 50)
        else:
            self.label.setFrame_(NSMakeRect(34, (PILL_H - 18) / 2, lw, 18))
            self._place(34 + lw + 18, PILL_H)
        self.label.setHidden_(False)
        self._show()
