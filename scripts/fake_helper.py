#!/usr/bin/env python3
"""Scripted fake engine & trainer speaking the exact sayless JSON-lines contract.

No camera, models, or macOS permissions required. Used by all UI subagents,
automated tests, and `--fake-helper` interactive previews.

Usage:
  python3 scripts/fake_helper.py                  # engine mode
  python3 scripts/fake_helper.py --trainer --run run-1 --do new --verdict better
"""
from __future__ import annotations

import argparse
import base64
import json
import math
import re
import sys
import threading
import time
from typing import Any

# Tiny valid 1x1 dark-berry JPEG placeholder for `picture` preview frames.
_PLACEHOLDER_JPEG_B64 = (
    "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////"
    "////////////////////////////////////////////wgALCAABAAEBAREA/8QAFAABAAAAAAAA"
    "AAAAAAAAAAAACf/aAAgBAQAAAQAn/9k="
)

SCRIPTED_SENTENCES = [
    ("Can we move the sync to Thursday?", "can we move the sink to thursday"),
    ("I want to finish the eval first.", "i want to finish the evil first"),
    ("Then we can post the numbers together.", "then we can post the numbers to gather"),
    ("The demo works offline now.", "the demo works off line now"),
    ("I will record a clean take tonight.", "i will record a clean tape tonight"),
    ("Nobody in the office will hear a thing.", "nobody in the office will here a thing"),
]

READER_PROMPTS_TRAIN = [
    {"id": f"train-{i+1}", "text": text}
    for i, text in enumerate([
        "The last train leaves a little after nine.",
        "Could you send me the file again?",
        "We ran out of coffee this morning.",
        "Please leave the package by the front door.",
        "The meeting starts ten minutes past three.",
        "I will send the updated notes tonight.",
    ])
]

READER_PROMPTS_TEST = [
    {"id": f"test-{i+1}", "text": text}
    for i, text in enumerate([
        "The harbor light flashed twice before dawn.",
        "She folded the map back into her coat.",
        "Green apples taste sharp in early autumn.",
        "He checked the lock twice before leaving.",
        "Warm rain fell softly across the courtyard.",
    ])
]

_DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]


def _emit(lock: threading.Lock, msg_type: str, **fields: Any) -> None:
    payload = {"type": msg_type, **fields}
    line = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    with lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def _fake_edit(text: str, instruction: str) -> tuple[str, list[dict[str, int]]] | None:
    q = instruction.strip().rstrip(".!")
    if not q:
        return None
    # Replace day
    target_day = next((d for d in _DAYS if re.search(rf"\b{d}\b", q, re.I)), None)
    existing_day = next((d for d in _DAYS if re.search(rf"\b{d}\b", text)), None)
    if target_day and existing_day and target_day != existing_day:
        m = re.search(rf"\b{existing_day}\b", text)
        if m:
            updated = text[: m.start()] + target_day + text[m.end() :]
            return updated, [{"start": m.start(), "end": m.start() + len(target_day)}]
    # "change X to Y" / "replace X with Y"
    m = re.match(r"^(?:change|replace|swap|make)\s+(?:the\s+)?(.+?)\s+(?:to|with|for)\s+(.+)$", q, re.I)
    if m:
        src, dst = m.group(1).strip(), m.group(2).strip()
        hit = re.search(re.escape(src), text, re.I)
        if hit:
            updated = text[: hit.start()] + dst + text[hit.end() :]
            return updated, [{"start": hit.start(), "end": hit.start() + len(dst)}]
    # "add X"
    m = re.match(r"^(?:add|end with|append)\s+(.+)$", q, re.I)
    if m:
        extra = m.group(1).strip()
        if extra:
            extra = extra[0].upper() + extra[1:]
            if extra[-1] not in ".?!":
                extra += "."
            sep = " " if text else ""
            start = len(text) + len(sep)
            updated = text + sep + extra
            return updated, [{"start": start, "end": len(updated)}]
    return None


class FakeEngine:
    def __init__(self, *, fast: bool = False, camera_state: str = "on"):
        self.lock = threading.Lock()
        self.fast = fast
        self.camera_state = camera_state
        self.profile = "lora_fast"
        self.visual = "visual-95.pt"
        self.adapter: str | None = "lora.pt"
        self.prev_visual: str | None = None
        self.prev_adapter: str | None = None
        self.trained_on: str | None = None
        self.can_go_back = False
        self.preview_on = False
        self.preview_stop = threading.Event()
        self.hold_id: str | None = None
        self.hold_for: str = "dictate"
        self.hold_sentence: str | None = None
        self.hold_start_ts: float = 0.0
        self.hold_stop = threading.Event()
        self.script_cursor = 0
        self.train_count = 47
        self.test_count = 0
        self.test_needed = 20
        self.place = 47
        self.unfinished: str | None = None
        self.unseen: str | None = None
        self.take_seq = 0
        self.running = True

    def emit(self, msg_type: str, **fields: Any) -> None:
        _emit(self.lock, msg_type, **fields)

    def send_status(self) -> None:
        self.emit(
            "training_status",
            train_count=self.train_count,
            test_count=self.test_count,
            test_needed=self.test_needed,
            place=self.place,
            unfinished=self.unfinished,
            unfinished_rounds_done=2 if self.unfinished else 0,
            unfinished_rounds=3,
            unfinished_why=None,
            unseen=self.unseen,
            unseen_result=None,
            trained_on=self.trained_on,
            can_go_back=self.can_go_back,
        )

    def _start_preview_loop(self) -> None:
        self.preview_stop.clear()

        def _loop() -> None:
            t0 = time.monotonic()
            while self.running and not self.preview_stop.is_set():
                elapsed = time.monotonic() - t0
                open_val = round(0.18 + 0.14 * abs(math.sin(elapsed * 4.0)), 3)
                self.emit("face", seen=True, open=open_val, steady=(elapsed >= 0.8), distance="ok", light="ok")
                self.emit("picture", jpeg=_PLACEHOLDER_JPEG_B64)
                time.sleep(0.08 if not self.fast else 0.04)

        threading.Thread(target=_loop, daemon=True).start()

    def _start_hold_loop(self, hold_id: str, hold_for: str) -> None:
        self.hold_stop.clear()

        def _loop() -> None:
            t0 = time.monotonic()
            sent_guess_0 = False
            sent_lock_0 = False
            sent_guess_1 = False
            idx0 = self.script_cursor % len(SCRIPTED_SENTENCES)
            idx1 = (self.script_cursor + 1) % len(SCRIPTED_SENTENCES)
            scale = 0.25 if self.fast else 1.0
            while self.running and not self.hold_stop.is_set():
                elapsed = time.monotonic() - t0
                open_val = round(0.25 + 0.65 * abs(math.sin(elapsed * 8.0)), 3)
                self.emit("face", seen=True, open=open_val, steady=True, distance="ok", light="ok")
                if hold_for == "dictate":
                    if not sent_guess_0 and elapsed >= 0.7 * scale:
                        sent_guess_0 = True
                        self.emit("guess", hold=hold_id, index=0, text=SCRIPTED_SENTENCES[idx0][1])
                    if not sent_lock_0 and elapsed >= 2.2 * scale:
                        sent_lock_0 = True
                        self.emit("sentence", hold=hold_id, index=0, text=SCRIPTED_SENTENCES[idx0][0])
                    if not sent_guess_1 and elapsed >= 3.0 * scale:
                        sent_guess_1 = True
                        self.emit("guess", hold=hold_id, index=1, text=SCRIPTED_SENTENCES[idx1][1])
                time.sleep(0.08)

        threading.Thread(target=_loop, daemon=True).start()

    def handle(self, msg: dict[str, Any]) -> None:
        t = msg.get("type")
        if t == "hello":
            self.emit("loading", profile=self.profile, visual=self.visual, adapter=self.adapter)
            time.sleep(0.05 if self.fast else 0.15)
            self.emit("ready", profile=self.profile, visual=self.visual, adapter=self.adapter)
            self.emit("camera", state=self.camera_state, devices=[{"id": "builtin", "name": "Built-in camera", "index": 0}])
            self.send_status()
        elif t == "load":
            self.profile = str(msg.get("profile") or self.profile)
            if msg.get("visual") is not None:
                self.visual = str(msg["visual"])
            if "adapter" in msg:
                self.adapter = msg["adapter"]
            self.emit("loading", profile=self.profile, visual=self.visual, adapter=self.adapter)
            time.sleep(0.05 if self.fast else 0.15)
            self.emit("ready", profile=self.profile, visual=self.visual, adapter=self.adapter)
        elif t == "camera":
            self.camera_state = "on" if msg.get("on", True) else "off"
            self.emit("camera", state=self.camera_state)
        elif t == "preview":
            want = bool(msg.get("on", False))
            if want and not self.preview_on:
                self.preview_on = True
                self._start_preview_loop()
            elif not want and self.preview_on:
                self.preview_on = False
                self.preview_stop.set()
        elif t == "hold_start":
            self.hold_id = str(msg.get("hold") or "h1")
            self.hold_for = str(msg.get("for") or "dictate")
            self.hold_sentence = msg.get("sentence")
            self.hold_start_ts = time.monotonic()
            self._start_hold_loop(self.hold_id, self.hold_for)
        elif t == "hold_cancel":
            self.hold_stop.set()
            self.hold_id = None
        elif t == "hold_end":
            hid = str(msg.get("hold") or self.hold_id or "h1")
            elapsed = time.monotonic() - self.hold_start_ts
            self.hold_stop.set()
            self.hold_id = None
            min_sec = 0.05 if self.fast else 0.40
            if self.hold_for == "read":
                if elapsed < min_sec:
                    self.emit("take", ok=False, take=None, sentence=self.hold_sentence or "", why="short")
                else:
                    self.take_seq += 1
                    tid = f"take-{self.take_seq:03d}"
                    self.train_count += 1
                    self.place += 1
                    self.emit("take", ok=True, take=tid, sentence=self.hold_sentence or "", why=None)
                    self.send_status()
            else:
                if elapsed < min_sec:
                    self.emit("nothing", hold=hid, why="short")
                else:
                    idx0 = self.script_cursor % len(SCRIPTED_SENTENCES)
                    idx1 = (self.script_cursor + 1) % len(SCRIPTED_SENTENCES)
                    scale = 0.25 if self.fast else 1.0
                    if elapsed >= 2.8 * scale:
                        sents = [SCRIPTED_SENTENCES[idx0][0], SCRIPTED_SENTENCES[idx1][0]]
                        self.script_cursor += 2
                    else:
                        sents = [SCRIPTED_SENTENCES[idx0][0]]
                        self.script_cursor += 1
                    self.emit("draft", hold=hid, sentences=sents, ms=132.0)
        elif t == "edit":
            draft_id = str(msg.get("draft") or "")
            text = str(msg.get("text") or "")
            instr = str(msg.get("instruction") or "")
            res = _fake_edit(text, instr)
            if res is None:
                self.emit("edit_failed", draft=draft_id, why="could_not_apply")
            else:
                new_text, changed = res
                self.emit("edited", draft=draft_id, text=new_text, changed=changed)
        elif t == "sentences":
            want_for = str(msg.get("for") or "train")
            count = int(msg.get("count") or 50)
            pool = READER_PROMPTS_TEST if want_for == "test" else READER_PROMPTS_TRAIN
            have = self.test_count if want_for == "test" else self.train_count
            need = max(0, self.test_needed - self.test_count) if want_for == "test" else count
            self.emit("sentences", **{"for": want_for, "items": pool[:count], "have": have, "need": need})
        elif t == "take_redo":
            self.train_count = max(0, self.train_count - 1)
            self.place = max(0, self.place - 1)
            self.send_status()
        elif t == "take_skip":
            self.send_status()
        elif t == "training_status":
            self.send_status()
        elif t == "use":
            run_id = str(msg.get("run") or "run-fake")
            self.prev_visual, self.prev_adapter = self.visual, self.adapter
            self.adapter = f"runs/{run_id}/checkpoint.pt"
            self.trained_on = time.strftime("%Y-%m-%d")
            self.can_go_back = True
            self.unseen = None
            self.emit("in_use", visual=self.visual, adapter=self.adapter, since=self.trained_on, can_go_back=True)
            self.send_status()
        elif t == "go_back":
            if self.can_go_back:
                self.visual = self.prev_visual or "visual-95.pt"
                self.adapter = self.prev_adapter
                self.can_go_back = False
                self.trained_on = None
                self.emit("in_use", visual=self.visual, adapter=self.adapter, since=None, can_go_back=False)
                self.send_status()
            else:
                self.emit("error", code="no_previous_model", message="No previous model to go back to.", fatal=False)
        elif t == "result_seen":
            self.unseen = None
            self.send_status()
        elif t == "quit":
            self.running = False
            self.preview_stop.set()
            self.hold_stop.set()
        else:
            self.emit("error", code="unknown_message", message=f"Unknown type: {t}", fatal=False)

    def serve(self) -> int:
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError as exc:
                self.emit("error", code="bad_json", message=str(exc), fatal=False)
                continue
            self.handle(msg)
            if not self.running:
                break
        return 0


def run_fake_trainer(args: argparse.Namespace) -> int:
    lock = threading.Lock()
    paused = threading.Event()
    stopped = threading.Event()

    def _listen_stdin() -> None:
        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            t = msg.get("type")
            if t == "pause":
                paused.set()
            elif t == "resume":
                paused.clear()
            elif t == "stop":
                stopped.set()
                return

    threading.Thread(target=_listen_stdin, daemon=True).start()
    step_delay = 0.04 if args.fast else 0.18
    rounds = 3
    steps_per_round = 8
    start_round = 2 if args.do == "continue" else 1

    if args.do != "score":
        _emit(lock, "stage", stage="check", recordings=145)
        time.sleep(step_delay)
        _emit(lock, "stage", stage="train", recordings=145)
        for rnd in range(start_round, rounds + 1):
            for step in range(1, steps_per_round + 1):
                while paused.is_set() and not stopped.is_set():
                    time.sleep(0.05)
                if stopped.is_set():
                    _emit(lock, "stopped", run=args.run, rounds_done=rnd - 1, rounds=rounds, why="user_stopped")
                    return 0
                remaining_steps = (rounds - rnd) * steps_per_round + (steps_per_round - step)
                secs_left = None if (rnd == start_round and step <= 2) else round(remaining_steps * 8.0, 1)
                _emit(lock, "progress", round=rnd, rounds=rounds, done=step, of=steps_per_round, seconds_left=secs_left)
                time.sleep(step_delay)

    if args.verdict == "stopped":
        _emit(lock, "stopped", run=args.run, rounds_done=2, rounds=rounds, why="user_stopped")
        return 0

    _emit(lock, "stage", stage="test", recordings=40)
    time.sleep(step_delay * 2)

    presets = {
        "better": {"sentences": 40, "words": 278, "wrong_now": 113, "wrong_new": 70, "perfect_now": 10, "perfect_new": 16},
        "too_close": {"sentences": 40, "words": 278, "wrong_now": 63, "wrong_new": 52, "perfect_now": 19, "perfect_new": 20},
        "not_better": {"sentences": 40, "words": 278, "wrong_now": 63, "wrong_new": 64, "perfect_now": 19, "perfect_new": 19},
        "untested": {"sentences": 0, "words": 0, "wrong_now": 0, "wrong_new": 0, "perfect_now": 0, "perfect_new": 0},
    }
    stats = presets[args.verdict]
    _emit(lock, "result", run=args.run, verdict=args.verdict, **stats)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fake sayless helper/trainer for UI development & tests.")
    parser.add_argument("--trainer", action="store_true", help="Run in fake trainer mode.")
    parser.add_argument("--run", default="run-fake")
    parser.add_argument("--mode", default="lora_fast")
    parser.add_argument("--visual", default="visual-95.pt")
    parser.add_argument("--adapter", default="lora.pt")
    parser.add_argument("--do", choices=["new", "continue", "score"], default="new")
    parser.add_argument("--verdict", choices=["better", "too_close", "not_better", "untested", "stopped"], default="better")
    parser.add_argument("--camera", choices=["on", "off", "refused", "missing", "busy"], default="on")
    parser.add_argument("--fast", action="store_true", help="Shorten scripted delays for tests.")
    args = parser.parse_args(argv)
    if args.trainer:
        return run_fake_trainer(args)
    return FakeEngine(fast=args.fast, camera_state=args.camera).serve()


if __name__ == "__main__":
    raise SystemExit(main())
