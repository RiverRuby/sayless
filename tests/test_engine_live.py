"""Unit and integration tests for Phase 2 Python engine: engine fixes, finish, live, and helper."""
from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from dataclasses import dataclass
from pathlib import Path
from unittest import mock

import numpy as np

from sayless.config import SaylessConfig, ensure_kit_path, get_paths, save_config
from sayless.engine import SaylessEngine, TranscribeResult, crop_frames_to_clip, read_video_frames
from sayless.finish import finish_sentence, finish_sentences, finish_with_guard
from sayless.helper import HelperServer
from sayless.live import (
    HARD_CAP_SEC,
    LiveCamera,
    PauseSegmenter,
    compute_face_signal,
    resolve_camera_index,
)
from sayless.protocol import ENGINE_TO_APP_TYPES, decode_message, encode_message


def _make_obs(mouth_open: float, iod: float = 80.0):
    ensure_kit_path()
    from silentdict.face import FaceObs

    pts = np.array([[280.0, 150.0], [280.0 + iod, 150.0], [320.0, 185.0], [320.0, 220.0]], dtype=np.float32)
    return FaceObs(points=pts, bbox=(220, 90, 420, 290), mouth_open=float(mouth_open), yaw=0.0, iod=float(iod))


def _make_frame(ts: float, obs, *, tracked: bool = True, gray_val: int = 120, alloc_gray: bool = False):
    ensure_kit_path()
    from silentdict.capture import Frame

    if alloc_gray:
        gray = np.full((360, 640), gray_val, dtype=np.uint8)
    else:
        gray = np.full((8, 8), gray_val, dtype=np.uint8)
    f = Frame(ts=ts, bgr=None, gray=gray, obs=obs)
    f.tracked = tracked  # type: ignore[attr-defined]
    return f


class TestFinish(unittest.TestCase):
    def test_question_openers_and_statements(self):
        self.assertEqual(finish_sentence("Can we move the sync to thursday."), "Can we move the sync to Thursday?")
        self.assertEqual(finish_sentence("Could you send the file by friday."), "Could you send the file by Friday?")
        self.assertEqual(finish_sentence("Don't you think it works."), "Don't you think it works?")
        self.assertEqual(finish_sentence("What is the plan."), "What is the plan?")
        self.assertEqual(finish_sentence("Isn't it ready yet."), "Isn't it ready yet?")
        self.assertEqual(finish_sentence("I wonder what this is about."), "I wonder what this is about.")
        self.assertEqual(finish_sentence("We should ship on monday."), "We should ship on Monday.")

    def test_pronoun_days_and_months(self):
        self.assertEqual(
            finish_sentence("i think i'm sure i've said i'll go if i'd known."),
            "I think I'm sure I've said I'll go if I'd known.",
        )
        self.assertEqual(
            finish_sentence("monday tuesday wednesday thursday friday saturday sunday."),
            "Monday Tuesday Wednesday Thursday Friday Saturday Sunday.",
        )
        self.assertEqual(
            finish_sentence("january february march april may june july august september october november december."),
            "January February March April May June July August September October November December.",
        )
        self.assertEqual(finish_sentence("See you in may and before march."), "See you in May and before March.")
        # Modal "may" should remain lowercase outside date context.
        self.assertEqual(finish_sentence("It may rain tomorrow."), "It may rain tomorrow.")

    def test_strict_word_invariance_guard(self):
        plain = "I wonder what this is about."
        # Dropped word -> reverted
        self.assertEqual(finish_with_guard(plain, lambda _: "I wonder what is about."), plain)
        # Added word -> reverted
        self.assertEqual(finish_with_guard(plain, lambda _: "I wonder what this really is about."), plain)
        # Mutated word -> reverted
        self.assertEqual(finish_with_guard(plain, lambda _: "I wonder what that is about."), plain)
        # Capitalization/punctuation only -> accepted
        self.assertEqual(finish_with_guard("can we meet friday.", lambda _: "Can we meet Friday?"), "Can we meet Friday?")
        self.assertEqual(finish_sentences(["can we go.", "", "i'm ready."]), ["Can we go?", "I'm ready."])


class TestEngineFixesAndParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.paths = ensure_kit_path(get_paths())
        cls.frames = read_video_frames(cls.paths.sample_video, 0.0, 2.73, cls.paths)

    def test_crop_parity_and_sample_transcription(self):
        from silentdict.roi import MouthCropper, frames_to_clip

        clip_new, motion, visible = crop_frames_to_clip(self.frames, self.paths)
        clip_kit = frames_to_clip(self.frames, MouthCropper(), min_face_ratio=0.85)
        self.assertTrue(np.array_equal(clip_new.lip, clip_kit.lip))
        self.assertTrue(np.array_equal(clip_new.face, clip_kit.face))
        self.assertGreaterEqual(visible, 0.85)

        eng_fast = SaylessEngine("lora_fast", paths=self.paths)
        # Warm up MPS kernels once before timing.
        _ = eng_fast.transcribe_clip(clip_new, motion=motion, face_fraction=visible)
        res_fast = eng_fast.transcribe_clip(clip_new, motion=motion, face_fraction=visible)
        self.assertEqual(res_fast.text, "I wonder what this is about.")
        self.assertEqual(finish_sentence(res_fast.text), "I wonder what this is about.")

        eng_acc = SaylessEngine("lora_accurate", paths=self.paths)
        _ = eng_acc.transcribe_clip(clip_new, motion=motion, face_fraction=visible)
        res_acc = eng_acc.transcribe_clip(clip_new, motion=motion, face_fraction=visible)
        self.assertEqual(res_acc.text, "I wonder what this is about.")

    def test_short_take_with_untracked_preroll_succeeds_bug3(self):
        """A ~0.5 s take with 1-in-3 tracked preroll frames MUST succeed (bug #3), while no-face fails."""
        from silentdict.capture import Frame

        # Build 9 preroll frames (0.36 s at 25 fps) where only 1 in 3 is tracked (6 untracked with obs=None),
        # followed by 13 tracked speaking frames (~0.52 s) -> 16/22 = 72.7% raw ratio (< 85%),
        # but 16/16 = 100% tracked ratio (>= 85%)!
        sample_slice = self.frames[:22]
        mixed = []
        for idx, src in enumerate(sample_slice):
            is_preroll = idx < 9
            tracked = (not is_preroll) or (idx % 3 == 0)
            f = Frame(ts=src.ts, bgr=None, gray=src.gray, obs=src.obs if tracked else None)
            f.tracked = tracked  # type: ignore[attr-defined]
            mixed.append(f)

        raw_visible = sum(1 for f in mixed if f.obs is not None) / len(mixed)
        self.assertLess(raw_visible, 0.85)  # would have failed before fix #3!

        clip, motion, visible = crop_frames_to_clip(mixed, self.paths)
        self.assertGreaterEqual(visible, 0.99)
        self.assertGreater(len(clip.lip), 0)

        # True no-face clip (tracked=True, obs=None) MUST fail with face visibility error.
        no_face = []
        for src in sample_slice:
            f = Frame(ts=src.ts, bgr=None, gray=src.gray, obs=None)
            f.tracked = True  # type: ignore[attr-defined]
            no_face.append(f)
        with self.assertRaisesRegex(ValueError, "face visible"):
            crop_frames_to_clip(no_face, self.paths)

        # Zero tracked frames MUST also fail.
        untracked_all = []
        for src in sample_slice:
            f = Frame(ts=src.ts, bgr=None, gray=src.gray, obs=None)
            f.tracked = False  # type: ignore[attr-defined]
            untracked_all.append(f)
        with self.assertRaisesRegex(ValueError, "tracked frames"):
            crop_frames_to_clip(untracked_all, self.paths)

    def test_missing_checkpoints_and_base_mismatch_raise_bug12(self):
        with self.assertRaises(FileNotFoundError):
            SaylessEngine(
                "standard",
                paths=self.paths,
                visual_ckpt=Path("/nonexistent/visual-missing.pt"),
                load_ranker=False,
            )

        with self.assertRaises(FileNotFoundError):
            SaylessEngine(
                "lora_fast",
                paths=self.paths,
                adapter_ckpt=Path("/nonexistent/adapter-missing.pt"),
                load_ranker=False,
            )

        with self.assertRaisesRegex(ValueError, "Adapter base mismatch"):
            SaylessEngine(
                "lora_fast",
                paths=self.paths,
                expected_base_sha="0" * 64,
                load_ranker=False,
            )

        # Explicit use_visual=False loads base model without raising.
        eng_base = SaylessEngine("standard", paths=self.paths, use_visual=False, load_ranker=False)
        self.assertIsNone(eng_base.visual_ckpt)


class TestLiveAndPauseSegmenter(unittest.TestCase):
    def test_face_signal_metrics(self):
        dark_gray = np.full((32, 32), 20, dtype=np.uint8)
        bright_gray = np.full((32, 32), 140, dtype=np.uint8)

        # Steady requires >= 0.80 s span and >= 90% seen
        short_hist = [(i * 0.05, True) for i in range(6)]  # 0.25 s
        sig_short = compute_face_signal(_make_obs(0.225, iod=80.0), bright_gray, short_hist)
        self.assertTrue(sig_short.seen)
        self.assertAlmostEqual(sig_short.open, 0.5, places=2)
        self.assertFalse(sig_short.steady)
        self.assertEqual(sig_short.distance, "ok")
        self.assertEqual(sig_short.light, "ok")

        good_hist = [(i * 0.05, True) for i in range(22)]  # 1.05 s, 100%
        sig_far_dark = compute_face_signal(_make_obs(0.0, iod=25.0), dark_gray, good_hist)
        self.assertTrue(sig_far_dark.steady)
        self.assertEqual(sig_far_dark.distance, "far")
        self.assertEqual(sig_far_dark.light, "dark")

        sig_near = compute_face_signal(_make_obs(0.9, iod=180.0), bright_gray, good_hist)
        self.assertEqual(sig_near.distance, "near")
        self.assertEqual(sig_near.open, 1.0)

        unsteady_hist = [(i * 0.05, i % 2 == 0) for i in range(22)]  # 50% seen
        sig_unsteady = compute_face_signal(_make_obs(0.1, iod=80.0), bright_gray, unsteady_hist)
        self.assertFalse(sig_unsteady.steady)

    def test_camera_device_selection_prefers_builtin(self):
        devices = [
            {"id": "iphone-cont-1", "name": "Vivek's iPhone Camera", "index": 0},
            {"id": "macbook-cam-1", "name": "FaceTime HD Camera", "index": 1},
        ]
        # Default (None) prefers built-in Mac camera over Continuity iPhone!
        self.assertEqual(resolve_camera_index(None, devices), 1)
        # Explicit uniqueID or name selects requested camera
        self.assertEqual(resolve_camera_index("iphone-cont-1", devices), 0)
        self.assertEqual(resolve_camera_index("FaceTime HD Camera", devices), 1)
        self.assertIsNone(resolve_camera_index(None, []))

    def test_live_camera_refused_never_opens_webcam(self):
        cam = LiveCamera(camera_index=0, permission_checker=lambda: "refused")
        with mock.patch("sayless.live.cv2.VideoCapture") as cap_mock:
            cam.start()
            cam.ready.wait(timeout=3.0)
            cam.shutdown()
            cap_mock.assert_not_called()
        self.assertEqual(cam.camera_state, "refused")

    def test_live_camera_replay_drops_bgr_and_sets_tracked(self):
        paths = ensure_kit_path(get_paths())
        cam = LiveCamera(camera_index=str(paths.sample_video), replay_fast=True, preview_fps=30.0)
        cam.set_preview(True)
        cam.start()
        self.assertTrue(cam.ready.wait(timeout=5.0))
        self.assertEqual(cam.camera_state, "on")
        try:
            gen = cam.start_hold(mode="dictate")
            deadline = time.monotonic() + 5.0
            while len(cam.snapshot_segment(gen)) < 15 and time.monotonic() < deadline:
                time.sleep(0.02)
            frames = cam.finish_hold(gen, postroll=0.0)
            sig, jpeg = cam.get_latest_preview()
        finally:
            cam.shutdown()

        self.assertGreaterEqual(len(frames), 15)
        self.assertIsNotNone(jpeg)
        for f in frames:
            self.assertIsNone(f.bgr)
            self.assertTrue(hasattr(f, "tracked"))
            self.assertEqual(f.gray.ndim, 2)

    def test_60_second_hold_with_pauses_memory_and_zero_overlap(self):
        """Simulate a 60 s hold (1800 frames at 30 fps) with 15 spoken sentences + pauses."""
        fps = 30.0
        total_frames = 1800  # 60.0 s
        seg = PauseSegmenter(resting_movement=0.002)

        # Build 15 cycles of 4.0 s each: 2.8 s active speech + 1.2 s stillness pause.
        # Allocate real 640x360 uint8 grayscale frames (bgr=None) to measure exact retained memory!
        active_buf = []
        locked_chunks = []
        peak_retained_bytes = 0
        shared_gray = np.full((360, 640), 110, dtype=np.uint8)

        for i in range(total_frames):
            ts = i / fps
            phase = ts % 4.0
            if phase < 2.8:
                # Active oscillating mouth movement
                mouth = 0.08 + 0.07 * abs(np.sin(2.0 * np.pi * 2.5 * phase))
            else:
                # Resting stillness
                mouth = 0.02
            # Give each frame its own unique gray view/copy up to realistic size check
            f = _make_frame(ts, _make_obs(mouth), tracked=True, alloc_gray=False)
            f.gray = shared_gray.copy() if i % 6 == 0 else shared_gray
            active_buf.append(f)

            # Check segmenter every ~2 frames (15 Hz monitor cadence)
            if i % 2 == 0:
                dec = seg.check(active_buf)
                if dec.action == "cut":
                    chunk = active_buf[: dec.cut_end]
                    active_buf = active_buf[dec.next_start :]
                    locked_chunks.append(chunk)
                elif dec.action == "trim_leading":
                    active_buf = active_buf[dec.next_start :]

            # Compute exact byte footprint if every retained frame had its own 640x360 uint8 gray buffer
            retained_bytes = sum(f.gray.nbytes for f in active_buf)
            peak_retained_bytes = max(peak_retained_bytes, retained_bytes)

        # Flush remainder on hold_end
        for rem in seg.split_remaining(active_buf):
            if rem:
                locked_chunks.append(rem)

        # Verify multiple sentences locked across 60 s
        self.assertGreaterEqual(len(locked_chunks), 12)
        # Peak retained frame bytes in active buffer must stay well under 500 MB (in fact < 50 MB!)
        self.assertLess(peak_retained_bytes, 500 * 1024 * 1024)
        self.assertLess(peak_retained_bytes, 100 * 1024 * 1024)

        # Verify every chunk <= 12 s and <= 300 frames at 25 fps, and ZERO overlapping frames across cuts!
        prev_last_ts = -1.0
        for chunk in locked_chunks:
            self.assertGreater(len(chunk), 0)
            dur = chunk[-1].ts - chunk[0].ts
            self.assertLessEqual(dur, 12.0)
            resampled_n = int(round(dur * 25.0)) + 1
            self.assertLessEqual(resampled_n, 300)
            self.assertGreater(chunk[0].ts, prev_last_ts, "Adjacent chunks overlapped!")
            prev_last_ts = chunk[-1].ts

    def test_60_second_continuous_speech_hard_and_soft_cap(self):
        """Continuous speech for 60 s with NO >=0.75 s pauses must still cut <= 11-12 s with zero overlap."""
        fps = 30.0
        seg = PauseSegmenter(resting_movement=0.002)
        active_buf = []
        locked_chunks = []

        for i in range(1800):
            ts = i / fps
            # Continuous speech with brief 0.30 s breath pause at 9.3 s every 10 s on even cycles,
            # and NO pauses at all on odd cycles (tests both soft_cap and hard_cap!).
            cycle = int(ts // 12.0)
            local = ts % 12.0
            if cycle % 2 == 0 and 9.3 <= local <= 9.65:
                mouth = 0.02
            else:
                mouth = 0.09 + 0.07 * abs(np.sin(2.0 * np.pi * 3.0 * ts))
            active_buf.append(_make_frame(ts, _make_obs(mouth), tracked=True))
            if i % 2 == 0:
                dec = seg.check(active_buf)
                if dec.action == "cut":
                    locked_chunks.append(active_buf[: dec.cut_end])
                    active_buf = active_buf[dec.next_start :]

        for rem in seg.split_remaining(active_buf):
            if rem:
                locked_chunks.append(rem)

        self.assertGreaterEqual(len(locked_chunks), 5)
        prev_last_ts = -1.0
        for chunk in locked_chunks:
            dur = chunk[-1].ts - chunk[0].ts
            self.assertLessEqual(dur, HARD_CAP_SEC + 0.25)
            self.assertLessEqual(int(round(dur * 25.0)) + 1, 300)
            self.assertGreater(chunk[0].ts, prev_last_ts, "Hard/soft cap cut duplicated frames!")
            prev_last_ts = chunk[-1].ts

    def test_pause_segmenter_cut_crops_identically_on_sample_frames(self):
        """A real sample.mp4 segment cut by PauseSegmenter crops identically to crop_frames_to_clip."""
        paths = ensure_kit_path(get_paths())
        real_frames = read_video_frames(paths.sample_video, 0.0, 2.73, paths)
        # Pad 1.0 s of resting stillness after the clip so PauseSegmenter locks it at >= 0.75 s.
        last_f = real_frames[-1]
        rest_obs = _make_obs(0.018, iod=last_f.obs.iod if last_f.obs else 80.0)
        rest_obs.points[:] = last_f.obs.points
        rest_obs = type(last_f.obs)(
            points=last_f.obs.points.copy(),
            bbox=last_f.obs.bbox,
            mouth_open=0.018,
            yaw=last_f.obs.yaw,
            iod=last_f.obs.iod,
        )
        padded = list(real_frames)
        for k in range(1, 26):
            padded.append(_make_frame(last_f.ts + k / 25.0, rest_obs, tracked=True))
            padded[-1].gray = last_f.gray

        seg = PauseSegmenter(resting_movement=0.002)
        dec = seg.check(padded)
        self.assertEqual(dec.action, "cut")
        self.assertEqual(dec.reason, "pause")
        self.assertLessEqual(dec.cut_end, dec.next_start)

        from silentdict.roi import MouthCropper, frames_to_clip

        sliced = padded[: dec.cut_end]
        clip_ours, _, _ = crop_frames_to_clip(sliced, paths)
        clip_kit = frames_to_clip(sliced, MouthCropper(), min_face_ratio=0.85)
        self.assertTrue(np.array_equal(clip_ours.lip, clip_kit.lip))
        self.assertTrue(np.array_equal(clip_ours.face, clip_kit.face))


class _MockCamera:
    """In-memory deterministic camera for fast protocol tests (never touches real webcam)."""

    def __init__(self, frames_to_return: list):
        self.frames_to_return = frames_to_return
        self.camera_state = "on"
        self.running = True
        self.resting_movement = 0.002
        self.preview_enabled = False
        self._gen = 0
        self._segment: list | None = None

    def set_preview(self, on: bool) -> None:
        self.preview_enabled = on

    def get_latest_preview(self):
        from sayless.live import FaceSignal

        return FaceSignal(seen=True, open=0.2, steady=True, distance="ok", light="ok"), None

    def start_hold(self, mode: str = "dictate") -> int:
        self._gen += 1
        self._segment = list(self.frames_to_return)
        return self._gen

    def snapshot_segment(self, hold_gen: int | None = None) -> list:
        return list(self._segment or []) if (hold_gen is None or hold_gen == self._gen) else []

    def pop_segment_prefix(self, cut_end: int, next_start: int, hold_gen: int | None = None) -> list:
        if self._segment is None or (hold_gen is not None and hold_gen != self._gen):
            return []
        chunk = self._segment[:cut_end]
        self._segment = self._segment[next_start:]
        return chunk

    def trim_segment_prefix(self, next_start: int, hold_gen: int | None = None) -> None:
        if self._segment is not None and (hold_gen is None or hold_gen == self._gen):
            self._segment = self._segment[next_start:]

    def finish_hold(self, hold_gen: int | None = None, postroll: float | None = None) -> list:
        if self._segment is None or (hold_gen is not None and hold_gen != self._gen):
            return []
        out = self._segment
        self._segment = None
        self._gen += 1
        return out

    def cancel_hold(self, hold_gen: int | None = None) -> None:
        self._segment = None
        self._gen += 1

    def shutdown(self) -> None:
        self.running = False
        self.camera_state = "off"


class _MockEngine:
    def __init__(self, label: str = "v1", response_text: str = "can we move the sync to thursday"):
        self.label = label
        self.response_text = response_text
        self.visual_ckpt = Path(f"/mock/{label}-visual.pt")
        self.adapter_ckpt = Path(f"/mock/{label}-lora.pt")

    def transcribe(self, frames):
        if len(frames) < 10 or (frames[-1].ts - frames[0].ts) < 0.4:
            raise ValueError("Use a short take between 0.4 and 12 seconds")
        return TranscribeResult(text=self.response_text, raw_top1=self.response_text, frames=len(frames))


class TestHelperProtocol(unittest.TestCase):
    def _synthetic_speech_frames(self, count: int = 30):
        return [
            _make_frame(i / 25.0, _make_obs(0.08 + 0.06 * abs(np.sin(i * 0.5))), tracked=True)
            for i in range(count)
        ]

    def _collect_messages(self, buf: io.StringIO) -> list[dict]:
        return [decode_message(line) for line in buf.getvalue().splitlines() if line.strip()]

    def _wait_for_type(self, buf: io.StringIO, msg_type: str, timeout: float = 3.0) -> dict:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for m in self._collect_messages(buf):
                if m["type"] == msg_type:
                    return m
            time.sleep(0.02)
        self.fail(f"Timed out waiting for message type {msg_type!r}; got {self._collect_messages(buf)}")

    def test_protocol_roundtrip_and_atomic_load_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            paths = get_paths(Path(tmp))
            out = io.StringIO()
            speech = self._synthetic_speech_frames(30)
            mock_cam = _MockCamera(speech)
            engine_v1 = _MockEngine("v1", "can we move the sync to thursday")

            def fake_engine_factory(*, profile, paths, visual_ckpt, adapter_ckpt, verify_adapter_base=True):
                if adapter_ckpt is not None and "missing" in str(adapter_ckpt):
                    raise FileNotFoundError(f"Adapter checkpoint not found: {adapter_ckpt}")
                return engine_v1

            srv = HelperServer(
                paths=paths,
                out_stream=out,
                camera_factory=lambda **_: mock_cam,
                engine_factory=fake_engine_factory,
                device_lister=lambda: [{"id": "builtin", "name": "FaceTime HD Camera", "index": 0}],
                permission_checker=lambda: "authorized",
                postroll_sec=0.0,
            )
            try:
                # 1. hello
                srv.handle({"type": "hello", "protocol": 1})
                self._wait_for_type(out, "ready")
                msgs = self._collect_messages(out)
                types = [m["type"] for m in msgs]
                self.assertIn("loading", types)
                self.assertIn("ready", types)
                self.assertIn("camera", types)
                self.assertIn("training_status", types)
                for m in msgs:
                    self.assertIn(m["type"], ENGINE_TO_APP_TYPES)

                # 2. Failed load MUST emit non-fatal error AND keep engine_v1 intact!
                srv.handle({"type": "load", "profile": "lora_fast", "visual": None, "adapter": "/tmp/missing-lora.pt"})
                err = self._wait_for_type(out, "error")
                self.assertFalse(err["fatal"])
                self.assertIs(srv._get_engine(), engine_v1)

                # 3. hold_start -> hold_end still works on kept engine_v1 and applies finish.py!
                srv.handle({"type": "hold_start", "hold": "h1", "for": "dictate"})
                srv.handle({"type": "hold_end", "hold": "h1"})
                draft = self._wait_for_type(out, "draft")
                self.assertEqual(draft["hold"], "h1")
                self.assertEqual(draft["sentences"], ["Can we move the sync to Thursday?"])
                self.assertIsInstance(draft["ms"], (int, float))

                # 4. hold_cancel discards cleanly
                srv.handle({"type": "hold_start", "hold": "h2", "for": "dictate"})
                srv.handle({"type": "hold_cancel", "hold": "h2"})
                srv.handle({"type": "hold_end", "hold": "h2"})
                time.sleep(0.1)
                self.assertFalse(
                    any(m.get("hold") == "h2" and m["type"] in ("draft", "nothing") for m in self._collect_messages(out))
                )

                # 5. edit returns placeholder edit_failed
                srv.handle({"type": "edit", "draft": "d1", "text": "Hello.", "instruction": "make it hi"})
                ef = self._wait_for_type(out, "edit_failed")
                self.assertEqual(ef["draft"], "d1")
                self.assertEqual(ef["why"], "no_editor_configured")

                # 6. reader hold delegates to reader.save_take (never pause-cut)
                srv.handle({
                    "type": "hold_start",
                    "hold": "h3",
                    "for": "read",
                    "sentence": "Test sentence.",
                    "sentence_id": "s1",
                    "split": "train",
                })
                srv.handle({"type": "hold_end", "hold": "h3"})
                take = self._wait_for_type(out, "take")
                self.assertEqual(take["sentence"], "Test sentence.")

                # 7. nothing reasons: short, no_face, still
                mock_cam.frames_to_return = self._synthetic_speech_frames(5)
                srv.handle({"type": "hold_start", "hold": "h-short", "for": "dictate"})
                srv.handle({"type": "hold_end", "hold": "h-short"})
                n_short = self._wait_for_type(out, "nothing")
                self.assertEqual(n_short["hold"], "h-short")
                self.assertEqual(n_short["why"], "short")

                # 8. use rollback on engine reload failure restores config.json!
                orig_cfg = SaylessConfig(profile="lora_fast", active_adapter="/old/lora.pt")
                save_config(orig_cfg, paths)
                orig_bytes = paths.config_path.read_bytes()

                def fake_use_run(run_id, *, paths):
                    new_cfg = SaylessConfig(profile="lora_fast", active_adapter="/tmp/missing-new.pt")
                    save_config(new_cfg, paths)
                    return {"visual": "visual-95.pt", "adapter": "/tmp/missing-new.pt", "since": "2026-12-31", "can_go_back": True}

                with mock.patch("sayless.helper.reader_mod.use_run", side_effect=fake_use_run):
                    srv.handle({"type": "use", "run": "run-broken"})
                    deadline = time.monotonic() + 3.0
                    while time.monotonic() < deadline:
                        if any(m.get("type") == "error" and m.get("code") == "use_failed" for m in self._collect_messages(out)):
                            break
                        time.sleep(0.02)

                self.assertEqual(paths.config_path.read_bytes(), orig_bytes)
                self.assertIs(srv._get_engine(), engine_v1)

                # 8. quit shuts down cleanly
                srv.handle({"type": "quit"})
                self.assertFalse(srv._running)
            finally:
                srv.shutdown()

    def test_subprocess_helper_stdout_strictly_json_lines(self):
        """Spawn `python -m sayless.helper --replay sample.mp4` and verify pure JSON-lines stdout + clean exit."""
        paths = ensure_kit_path(get_paths())
        env = dict(os.environ)
        env["PYTHONPATH"] = str(Path(__file__).resolve().parents[1] / "src")
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"

        proc = subprocess.Popen(
            [sys.executable, "-m", "sayless.helper", "--replay", str(paths.sample_video)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        assert proc.stdin is not None and proc.stdout is not None
        messages: list[dict] = []
        parse_errors: list[str] = []

        def _reader():
            assert proc.stdout is not None
            for line in proc.stdout:
                stripped = line.strip()
                if not stripped:
                    continue
                try:
                    messages.append(decode_message(stripped))
                except Exception as exc:
                    parse_errors.append(f"{exc}: {stripped!r}")

        t = threading.Thread(target=_reader, daemon=True)
        t.start()
        try:
            proc.stdin.write(encode_message("hello", protocol=1) + "\n")
            proc.stdin.flush()

            # Wait for ready + camera + training_status
            deadline = time.monotonic() + 45.0
            while time.monotonic() < deadline:
                types = {m["type"] for m in messages}
                if {"ready", "camera", "training_status"}.issubset(types):
                    break
                time.sleep(0.05)

            types = {m["type"] for m in messages}
            self.assertIn("ready", types, f"Missing ready; stderr={proc.stderr.read() if proc.poll() is not None else ''}")
            self.assertIn("camera", types)
            self.assertIn("training_status", types)

            # Cancel a quick hold and exit cleanly
            proc.stdin.write(encode_message("hold_start", hold="sub-1", **{"for": "dictate"}) + "\n")
            proc.stdin.flush()
            time.sleep(0.15)
            proc.stdin.write(encode_message("hold_cancel", hold="sub-1") + "\n")
            proc.stdin.write(encode_message("quit") + "\n")
            proc.stdin.flush()

            rc = proc.wait(timeout=10.0)
            t.join(timeout=3.0)
            self.assertEqual(rc, 0)
            self.assertEqual(parse_errors, [], f"Non-JSON leaked to stdout: {parse_errors}")
            for m in messages:
                self.assertIn(m["type"], ENGINE_TO_APP_TYPES)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5.0)
            for pipe in (proc.stdin, proc.stdout, proc.stderr):
                if pipe is not None:
                    pipe.close()


if __name__ == "__main__":
    unittest.main()
