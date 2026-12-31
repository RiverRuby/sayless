"""Native macOS menu-bar app for Sayless with floating Review HUD and opt-in correction logging."""
from __future__ import annotations

import argparse
import fcntl
import json
import queue
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from .config import (
    SaylessConfig,
    SaylessPaths,
    VALID_HOTKEYS,
    VALID_OUTPUT_MODES,
    VALID_PROFILES,
    ensure_kit_path,
    get_paths,
    load_config,
    save_config,
)

PROFILE_LABELS = {
    "lora_fast": "LoRA Fast (recommended)",
    "lora_accurate": "LoRA Accurate",
    "standard": "Standard (visual-95)",
}
HOTKEY_LABELS = {
    "right_shift": "Right Shift",
    "right_option": "Right Option",
    "left_option": "Left Option",
    "right_command": "Right Command",
    "right_control": "Right Control",
    "fn": "Fn",
}
OUTPUT_LABELS = {
    "review": "Review HUD (explicit insert)",
    "insert": "Direct Insert",
    "copy": "Copy Only",
}
TEXT_ROLES = {"AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"}


@dataclass(frozen=True)
class CapturedTarget:
    pid: int
    bundle: str
    role: str
    field: object
    secure: bool
    app: object


def capture_target() -> CapturedTarget | None:
    import ApplicationServices as ax
    from AppKit import NSWorkspace

    app = NSWorkspace.sharedWorkspace().frontmostApplication()
    if app is None:
        return None
    sys_el = ax.AXUIElementCreateSystemWide()
    code, field = ax.AXUIElementCopyAttributeValue(sys_el, "AXFocusedUIElement", None)
    if code != 0 or field is None:
        return CapturedTarget(
            pid=int(app.processIdentifier()),
            bundle=str(app.bundleIdentifier() or ""),
            role="",
            field=None,
            secure=False,
            app=app,
        )
    err, pid = ax.AXUIElementGetPid(field, None)
    role_code, role = ax.AXUIElementCopyAttributeValue(field, "AXRole", None)
    sub_code, subrole = ax.AXUIElementCopyAttributeValue(field, "AXSubrole", None)
    return CapturedTarget(
        pid=int(pid if not err else app.processIdentifier()),
        bundle=str(app.bundleIdentifier() or ""),
        role=str(role if role_code == 0 and role else ""),
        field=field,
        secure=bool(sub_code == 0 and subrole == "AXSecureTextField"),
        app=app,
    )


def insert_text(target: CapturedTarget | None, text: str, *, reactivate: bool = False) -> str:
    """Insert text safely into the target app without pressing Return. Returns method used."""
    from silentdict.output import copy_text, paste_text

    if target is None or target.secure:
        copy_text(text)
        return "copied"

    if reactivate and target.app is not None:
        try:
            target.app.activateWithOptions_(1 << 1)  # NSApplicationActivateIgnoringOtherApps
            time.sleep(0.12)
        except Exception:
            pass

    if target.field is not None and target.role in TEXT_ROLES and not reactivate:
        import ApplicationServices as ax

        code = ax.AXUIElementSetAttributeValue(target.field, "AXSelectedText", text + " ")
        if code == 0:
            return "ax"

    paste_text(text + " ", restore_after=0.6)
    return "paste"


def log_correction(
    paths: SaylessPaths,
    *,
    session_id: str,
    clip,
    raw_draft: str,
    final_text: str,
    profile: str,
    app_bundle: str,
    latency_ms: float,
) -> Path:
    """Opt-in local logger saving paired uint8 crops + user-reviewed final text."""
    paths.corrections_dir.mkdir(parents=True, exist_ok=True)
    clips_dir = paths.corrections_dir / "clips"
    clips_dir.mkdir(parents=True, exist_ok=True)
    rec_id = f"{time.strftime('%Y%m%d-%H%M%S')}-{int((time.time() % 1) * 1000):03d}"
    clip_rel = Path("clips") / f"{rec_id}.npz"
    np.savez_compressed(
        paths.corrections_dir / clip_rel,
        lip=clip.lip.astype(np.uint8),
        face=clip.face.astype(np.uint8) if clip.face is not None else clip.lip.astype(np.uint8),
    )
    record = {
        "id": rec_id,
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "session": session_id,
        "split": "train",
        "approved": True,
        "clip_path": str(clip_rel),
        "frames": int(len(clip.lip)),
        "app_bundle": app_bundle,
        "profile": profile,
        "raw_draft": raw_draft,
        "final_text": final_text,
        "edited": raw_draft.strip() != final_text.strip(),
        "latency_ms": round(latency_ms, 1),
    }
    with paths.corrections_manifest.open("a", encoding="utf-8") as f:
        f.write(json.dumps(record) + "\n")
    return paths.corrections_dir / clip_rel


def run_self_check(paths: SaylessPaths | None = None) -> int:
    """Verify macOS frameworks, paths, config, and offscreen HUD without starting run loop."""
    p = ensure_kit_path(paths or get_paths())
    p.ensure_dirs()
    cfg = load_config(p)

    import AppKit  # noqa: F401
    import AVFoundation  # noqa: F401
    import Quartz  # noqa: F401
    import torch
    from silentdict.hotkey import input_monitoring_allowed
    from silentdict.output import accessibility_allowed
    from silentdict.permissions import camera_status

    from .hud import SaylessHUD

    hud = SaylessHUD()
    hud.hide()

    summary = {
        "ok": True,
        "sayless_home": str(p.home),
        "flare_weights_present": p.flare_weights.exists(),
        "language_dir_present": p.kit_language.exists(),
        "visual_ckpt_present": cfg.resolved_visual(p).exists(),
        "adapter_ckpt_present": bool(cfg.resolved_adapter(p) and cfg.resolved_adapter(p).exists()),
        "profile": cfg.profile,
        "hotkey": cfg.hotkey,
        "output_mode": cfg.output_mode,
        "mps_available": torch.backends.mps.is_available(),
        "camera_status": str(camera_status()),
        "input_monitoring": bool(input_monitoring_allowed(False)),
        "accessibility": bool(accessibility_allowed(False)),
        "hud_initialized": True,
    }
    print(json.dumps(summary, indent=2))
    return 0


def run_app(paths: SaylessPaths | None = None) -> int:
    p = ensure_kit_path(paths or get_paths())
    p.ensure_dirs()

    lock_f = p.lock_path.open("a+")
    try:
        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("Sayless is already running.", flush=True)
        return 0

    import objc
    from AppKit import (
        NSAlert,
        NSApplication,
        NSApplicationActivationPolicyAccessory,
        NSMenu,
        NSMenuItem,
        NSStatusBar,
        NSVariableStatusItemLength,
    )
    from Foundation import NSObject, NSRunLoop, NSRunLoopCommonModes, NSTimer
    from silentdict.capture import CameraEngine
    from silentdict.hotkey import PushToTalk, input_monitoring_allowed
    from silentdict.output import accessibility_allowed, copy_text
    from silentdict.permissions import ensure_camera_access

    from .engine import SaylessEngine, crop_frames_to_clip
    from .hud import SaylessHUD

    cfg = load_config(p)
    session_id = f"hud-{time.strftime('%Y%m%d-%H%M%S')}"
    events: queue.Queue = queue.Queue()

    class SaylessAppDelegate(NSObject):
        def init(self):
            self = objc.super(SaylessAppDelegate, self).init()
            if self is None:
                return None
            self.cfg: SaylessConfig = cfg
            self.engine: SaylessEngine | None = None
            self.engine_ready = False
            self.last_ms: float | None = None
            self.state = "idle"
            self.target: CapturedTarget | None = None
            self.last_clip = None
            self.last_raw_draft = ""
            self.last_latency_ms = 0.0
            self.toast_until = 0.0
            self.camera: CameraEngine | None = None
            self.hotkey: PushToTalk | None = None
            self.status_item = None
            self.hud: SaylessHUD | None = None
            return self

        def applicationDidFinishLaunching_(self, _note):
            app = NSApplication.sharedApplication()
            app.setActivationPolicy_(NSApplicationActivationPolicyAccessory)
            self.hud = SaylessHUD()
            self.status_item = NSStatusBar.systemStatusBar().statusItemWithLength_(NSVariableStatusItemLength)
            self.status_item.button().setTitle_("Sayless…")
            self._rebuild_menu()

            ensure_camera_access()
            input_monitoring_allowed(True)
            self._start_capture_and_hotkey()
            self._load_engine_async()

            timer = NSTimer.timerWithTimeInterval_target_selector_userInfo_repeats_(
                1.0 / 20.0, self, "tick:", None, True
            )
            NSRunLoop.currentRunLoop().addTimer_forMode_(timer, NSRunLoopCommonModes)

        def applicationWillTerminate_(self, _note):
            if self.hotkey is not None:
                self.hotkey.stop()
            if self.camera is not None:
                self.camera.shutdown()

        def _load_engine_async(self):
            self.engine_ready = False
            self.status_item.button().setTitle_("Sayless…")
            profile = self.cfg.profile

            def _worker():
                try:
                    eng = SaylessEngine(
                        profile,
                        paths=p,
                        visual_ckpt=self.cfg.resolved_visual(p),
                        adapter_ckpt=self.cfg.resolved_adapter(p, profile),
                    )
                    events.put(("engine_loaded", eng))
                except Exception as exc:
                    events.put(("engine_error", str(exc)))

            threading.Thread(target=_worker, daemon=True).start()

        def _start_capture_and_hotkey(self):
            if self.camera is None:
                self.camera = CameraEngine(
                    lambda frames: events.put(("complete", frames)),
                    camera_index=self.cfg.camera_index,
                    preroll=self.cfg.preroll_sec,
                    postroll=self.cfg.postroll_sec,
                    max_seconds=12.0,
                )
                self.camera.full_rate = False
                self.camera.start()
            self._restart_hotkey()

        def _restart_hotkey(self):
            if self.hotkey is not None:
                self.hotkey.stop()
            self.hotkey = PushToTalk(
                self.cfg.hotkey,
                lambda: events.put(("press", time.monotonic())),
                lambda cancel: events.put(("release", cancel)),
            )
            self.hotkey.start()

        def _show_toast(self, title: str, subtitle: str = "", kind: str = "ok", duration: float = 1.8):
            self.toast_until = time.monotonic() + duration
            self.hud.toast(title, subtitle, kind=kind)

        def _rebuild_menu(self):
            menu = NSMenu.alloc().init()
            status_txt = f"Ready · {PROFILE_LABELS[self.cfg.profile]}" if self.engine_ready else "Loading local model…"
            if self.last_ms is not None and self.engine_ready:
                status_txt += f" · {int(round(self.last_ms))} ms"
            hdr = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(status_txt, None, "")
            hdr.setEnabled_(False)
            menu.addItem_(hdr)
            menu.addItem_(NSMenuItem.separatorItem())

            # Profile submenu
            prof_item = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("Profile", None, "")
            prof_menu = NSMenu.alloc().init()
            for key in VALID_PROFILES:
                it = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
                    PROFILE_LABELS[key], "selectProfile:", ""
                )
                it.setTarget_(self)
                it.setRepresentedObject_(key)
                it.setState_(1 if self.cfg.profile == key else 0)
                prof_menu.addItem_(it)
            prof_item.setSubmenu_(prof_menu)
            menu.addItem_(prof_item)

            # Hotkey submenu
            hk_item = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("Hotkey", None, "")
            hk_menu = NSMenu.alloc().init()
            for key in VALID_HOTKEYS:
                it = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(HOTKEY_LABELS[key], "selectHotkey:", "")
                it.setTarget_(self)
                it.setRepresentedObject_(key)
                it.setState_(1 if self.cfg.hotkey == key else 0)
                hk_menu.addItem_(it)
            hk_item.setSubmenu_(hk_menu)
            menu.addItem_(hk_item)

            # Output submenu
            out_item = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("Output Mode", None, "")
            out_menu = NSMenu.alloc().init()
            for key in VALID_OUTPUT_MODES:
                it = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(OUTPUT_LABELS[key], "selectOutput:", "")
                it.setTarget_(self)
                it.setRepresentedObject_(key)
                it.setState_(1 if self.cfg.output_mode == key else 0)
                out_menu.addItem_(it)
            out_item.setSubmenu_(out_menu)
            menu.addItem_(out_item)

            save_item = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(
                "Save Corrections Locally (Opt-In)", "toggleCorrections:", ""
            )
            save_item.setTarget_(self)
            save_item.setState_(1 if self.cfg.save_corrections else 0)
            menu.addItem_(save_item)

            menu.addItem_(NSMenuItem.separatorItem())

            hist_item = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("Recent Drafts", None, "")
            hist_menu = NSMenu.alloc().init()
            if not self.cfg.history:
                empty = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("(none yet)", None, "")
                empty.setEnabled_(False)
                hist_menu.addItem_(empty)
            else:
                for entry in reversed(self.cfg.history[-10:]):
                    label = entry.get("text", "")[:48]
                    it = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(label, "copyHistory:", "")
                    it.setTarget_(self)
                    it.setRepresentedObject_(entry.get("text", ""))
                    hist_menu.addItem_(it)
            hist_item.setSubmenu_(hist_menu)
            menu.addItem_(hist_item)

            menu.addItem_(NSMenuItem.separatorItem())
            for title, sel in (
                ("Open Reading Recorder", "openRecorder:"),
                ("Open Local Data Folder", "openDataFolder:"),
                ("Permissions Status…", "showPermissions:"),
            ):
                it = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_(title, sel, "")
                it.setTarget_(self)
                menu.addItem_(it)

            menu.addItem_(NSMenuItem.separatorItem())
            quit_item = NSMenuItem.alloc().initWithTitle_action_keyEquivalent_("Quit Sayless", "terminate:", "q")
            menu.addItem_(quit_item)
            self.status_item.setMenu_(menu)

        def selectProfile_(self, sender):
            val = str(sender.representedObject())
            if val != self.cfg.profile:
                self.cfg.profile = val
                save_config(self.cfg, p)
                self._rebuild_menu()
                self._load_engine_async()

        def selectHotkey_(self, sender):
            val = str(sender.representedObject())
            if val != self.cfg.hotkey:
                self.cfg.hotkey = val
                save_config(self.cfg, p)
                self._restart_hotkey()
                self._rebuild_menu()

        def selectOutput_(self, sender):
            val = str(sender.representedObject())
            if val != self.cfg.output_mode:
                self.cfg.output_mode = val
                save_config(self.cfg, p)
                self._rebuild_menu()

        def toggleCorrections_(self, _sender):
            self.cfg.save_corrections = not self.cfg.save_corrections
            save_config(self.cfg, p)
            self._rebuild_menu()
            msg = "Opt-in correction logging ON" if self.cfg.save_corrections else "Correction logging OFF"
            self._show_toast(msg, "Stored locally only" if self.cfg.save_corrections else "")

        def copyHistory_(self, sender):
            copy_text(str(sender.representedObject()))
            self._show_toast("Copied draft")

        def openRecorder_(self, _sender):
            cmd = p.trial_dir / "Reading-Recorder" / "Reading.command"
            if cmd.exists():
                subprocess.Popen(["open", "-a", "Terminal", str(cmd)])
            else:
                self._show_toast("Reading Recorder not found", str(cmd), kind="warn")

        def openDataFolder_(self, _sender):
            subprocess.Popen(["open", str(p.home)])

        def showPermissions_(self, _sender):
            from silentdict.permissions import camera_status

            alert = NSAlert.alloc().init()
            alert.setMessageText_("Sayless Permissions")
            alert.setInformativeText_(
                f"Camera: {camera_status()}\n"
                f"Input Monitoring: {'Allowed' if input_monitoring_allowed(False) else 'Required'}\n"
                f"Accessibility (for Insert): {'Allowed' if accessibility_allowed(False) else 'Required for Insert'}\n\n"
                f"Local data: {p.home}"
            )
            alert.runModal()

        def _record_history(self, text: str, ms: float):
            self.cfg.history.append({"text": text, "ms": round(ms, 1), "ts": time.strftime("%H:%M:%S")})
            self.cfg.history = self.cfg.history[-20:]
            save_config(self.cfg, p)
            self._rebuild_menu()

        def _maybe_save_correction(self, final_text: str):
            if not self.cfg.save_corrections or self.last_clip is None:
                return
            bundle = self.target.bundle if self.target else ""
            log_correction(
                p,
                session_id=session_id,
                clip=self.last_clip,
                raw_draft=self.last_raw_draft,
                final_text=final_text,
                profile=self.cfg.profile,
                app_bundle=bundle,
                latency_ms=self.last_latency_ms,
            )

        def _finish_review_insert(self, text: str, *, edited: bool):
            method = insert_text(self.target, text, reactivate=edited)
            self._maybe_save_correction(text)
            self._show_toast("Inserted" if method != "copied" else "Copied (secure field)")
            self.state = "idle"
            self.target = None
            self.last_clip = None

        def tick_(self, _timer):
            while True:
                try:
                    action, data = events.get_nowait()
                except queue.Empty:
                    break
                if action == "engine_loaded":
                    self.engine = data
                    self.engine_ready = True
                    self.status_item.button().setTitle_("Sayless")
                    self._rebuild_menu()
                    self._show_toast("Sayless ready", f"Hold {HOTKEY_LABELS[self.cfg.hotkey]}")
                elif action == "engine_error":
                    self.status_item.button().setTitle_("Sayless !")
                    self._show_toast("Model failed to load", str(data)[:80], kind="warn", duration=4.0)
                elif action == "press" and self.state == "idle" and self.engine_ready:
                    if (time.monotonic() - data) < 0.25:
                        self.target = capture_target()
                        self.camera.start_segment()
                        self.state = "recording"
                        self.toast_until = 0.0
                elif action == "release" and self.state == "recording":
                    if data:
                        self.camera.cancel_segment()
                        self.state = "idle"
                        self.hud.hide()
                    else:
                        self.camera.stop_segment()
                        self.state = "decoding"
                        self.hud.decoding()
                elif action == "complete" and self.state == "decoding":
                    self._handle_frames(data)

            if self.state == "recording":
                levels = [0.22 + 0.15 * abs(np.sin(time.monotonic() * 8.0 + i)) for i in range(7)]
                if self.camera is not None:
                    obs = self.camera.recent_obs(7)
                    if obs:
                        levels = [0.18 if o is None else 0.55 for o in obs]
                self.hud.listening(levels, HOTKEY_LABELS[self.cfg.hotkey])
            elif self.state == "decoding":
                self.hud.decoding()
            elif self.toast_until > 0 and time.monotonic() >= self.toast_until:
                self.toast_until = 0.0
                if self.state == "idle":
                    self.hud.hide()

        def _handle_frames(self, frames):
            assert self.engine is not None
            try:
                t_crop = time.perf_counter()
                clip, motion, visible = crop_frames_to_clip(frames, p)
                crop_ms = (time.perf_counter() - t_crop) * 1000.0
                res = self.engine.transcribe_clip(
                    clip,
                    motion=motion,
                    face_fraction=visible,
                    crop_ms=crop_ms,
                    target_bundle=self.target.bundle if self.target else None,
                )
            except Exception as exc:
                self.state = "idle"
                self._show_toast("Try again", str(exc)[:64], kind="warn", duration=2.2)
                return

            self.last_ms = res.total_ms
            self.last_latency_ms = res.total_ms
            self.last_raw_draft = res.text
            self.last_clip = clip
            self._record_history(res.text, res.total_ms)

            if self.cfg.output_mode == "copy":
                copy_text(res.text)
                self._maybe_save_correction(res.text)
                self.state = "idle"
                self.last_clip = None
                self._show_toast("Copied draft", f"{int(round(res.total_ms))} ms")
            elif self.cfg.output_mode == "insert":
                self._finish_review_insert(res.text, edited=False)
            else:
                self.state = "review"
                self.hud.review(
                    res.text,
                    res.total_ms,
                    on_insert=lambda txt: self._finish_review_insert(txt, edited=False),
                    on_edit_commit=lambda txt: self._finish_review_insert(txt, edited=True),
                    on_copy=lambda txt: (copy_text(txt), self._show_toast("Copied")),
                    on_dismiss=lambda: setattr(self, "state", "idle"),
                )

    app = NSApplication.sharedApplication()
    delegate = SaylessAppDelegate.alloc().init()
    app.setDelegate_(delegate)
    app.run()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sayless macOS menu-bar app.")
    parser.add_argument("--self-check", action="store_true", help="Verify environment & HUD offscreen, then exit.")
    args = parser.parse_args(argv)
    if args.self_check:
        return run_self_check()
    return run_app()


if __name__ == "__main__":
    raise SystemExit(main())
