"""Comprehensive Phase 2 unit & integration tests for verdict, data guards, training, reader, and train_worker.

All tests execute inside temporary `SAYLESS_HOME` directories with a symlink to `Mac-Trial`,
never modifying or writing to the real `~/local-models/sayless-local/`.
"""
from __future__ import annotations

import csv
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zipfile
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import torch

from sayless import protocol
from sayless.config import (
    SaylessConfig,
    ensure_kit_path,
    get_paths,
    load_all_reserved_hashes,
    load_config,
    load_reserved_hashes,
    save_config,
)
from sayless.data import (
    collect_training_sources,
    is_sealed_sentence,
    load_reader_manifest,
    normalize_text,
    prompt_hash,
    reading_hash,
    validate_dataset,
)
from sayless.engine import crop_frames_to_clip, read_video_frames
from sayless.reader import (
    get_sentences,
    get_training_status,
    go_back,
    mark_result_seen,
    redo_take,
    save_take,
    skip_sentence,
    use_run,
)
from sayless.train import TrainingStopped, run_training
from sayless.verdict import compute_verdict


def _make_synthetic_npz_bytes(frames: int = 20, seed: int = 0) -> bytes:
    rng = np.random.default_rng(seed)
    lip = rng.integers(30, 220, size=(frames, 96, 96), dtype=np.uint8)
    face = rng.integers(30, 220, size=(frames, 96, 96), dtype=np.uint8)
    buf = io.BytesIO()
    np.savez_compressed(buf, lip=lip, face=face)
    return buf.getvalue()


def _write_compact_zip(path: Path, rows: list[tuple[str, str, str, bytes]]) -> None:
    """rows: list of (split, session, text, npz_bytes)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w") as zf:
        csv_buf = io.StringIO()
        writer = csv.DictWriter(csv_buf, fieldnames=["approved", "split", "session", "path", "start", "end", "text"])
        writer.writeheader()
        for i, (split, session, text, raw) in enumerate(rows, start=1):
            member = f"clips/take_{i:02d}.npz"
            zf.writestr(member, raw)
            writer.writerow(
                {
                    "approved": "yes",
                    "split": split,
                    "session": session,
                    "path": member,
                    "start": "0",
                    "end": "1.0",
                    "text": text,
                }
            )
        zf.writestr("crops.csv", csv_buf.getvalue().encode("utf-8"))
        zf.writestr(
            "manifest.json",
            json.dumps({"format": "v2-face-lip-uint8-25fps", "items": len(rows)}).encode("utf-8"),
        )


def _make_temp_home(tmp_root: Path, real_trial_dir: Path):
    fake_home = tmp_root / "home"
    fake_home.mkdir(parents=True, exist_ok=True)
    (fake_home / "Mac-Trial").symlink_to(real_trial_dir)
    return get_paths(fake_home)


def _append_reader_take(
    paths,
    *,
    take_id: str,
    split: str,
    session: str,
    text: str,
    npz_bytes: bytes,
    approved: bool = True,
) -> Path:
    paths.reader_clips_dir.mkdir(parents=True, exist_ok=True)
    clip_rel = f"clips/{take_id}.npz"
    clip_path = paths.reader_dir / clip_rel
    clip_path.write_bytes(npz_bytes)
    rec = {
        "id": take_id,
        "sentence_id": f"s-{take_id}",
        "session": session,
        "split": split,
        "approved": approved,
        "clip_path": clip_rel,
        "final_text": text,
        "text": normalize_text(text),
        "frames": 20,
        "duration_sec": 0.8,
    }
    paths.reader_manifest.parent.mkdir(parents=True, exist_ok=True)
    with paths.reader_manifest.open("a", encoding="utf-8") as f:
        f.write(json.dumps(rec) + "\n")
    return clip_path


class TestVerdict(unittest.TestCase):
    def test_untested_below_20_sentences(self):
        # Even huge consistent improvements must be `untested` with fewer than 20 sentences.
        now = [4] * 19
        new = [0] * 19
        words = [6] * 19
        res = compute_verdict(now, new, words)
        self.assertEqual(res.verdict, "untested")
        self.assertEqual(res.sentences, 19)
        self.assertEqual(res.words, 114)
        self.assertEqual(res.wrong_now, 76)
        self.assertEqual(res.wrong_new, 0)
        self.assertEqual(res.perfect_now, 0)
        self.assertEqual(res.perfect_new, 19)
        self.assertEqual(res.total_gain, 76)

    def test_not_better_for_ties_and_regressions(self):
        # Exact tie
        tie = compute_verdict([2] * 20, [2] * 20, [5] * 20)
        self.assertEqual(tie.verdict, "not_better")
        self.assertEqual(tie.total_gain, 0)

        # Equal mixed wins/losses summing to 0
        mixed_zero = compute_verdict([3, 1] * 10, [1, 3] * 10, [6] * 20)
        self.assertEqual(mixed_zero.verdict, "not_better")
        self.assertEqual(mixed_zero.total_gain, 0)

        # Net regression
        worse = compute_verdict([1] * 20, [2] * 20, [5] * 20)
        self.assertEqual(worse.verdict, "not_better")
        self.assertEqual(worse.total_gain, -20)

    def test_better_on_consistent_improvement(self):
        now = [3] * 15 + [1] * 5
        new = [1] * 15 + [1] * 5
        words = [7] * 20
        res1 = compute_verdict(now, new, words)
        res2 = compute_verdict(now, new, words)
        self.assertEqual(res1.verdict, "better")
        self.assertEqual(res1.total_gain, 30)
        self.assertLessEqual(res1.luck, 0.05)
        self.assertEqual(res1, res2)

    def test_too_close_on_one_lucky_outlier_sentence(self):
        # 19 sentences unchanged, 1 sentence improved by 12 words -> luck ~ 0.5 -> must be too_close!
        now = [2] * 19 + [12]
        new = [2] * 19 + [0]
        words = [8] * 19 + [14]
        res = compute_verdict(now, new, words)
        self.assertEqual(res.verdict, "too_close")
        self.assertEqual(res.total_gain, 12)
        self.assertGreater(res.luck, 0.05)

    def test_too_close_on_noisy_small_gain(self):
        now = [2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 3, 2]
        new = [1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2]
        res = compute_verdict(now, new, [6] * 20)
        self.assertEqual(res.total_gain, 2)
        self.assertEqual(res.verdict, "too_close")
        self.assertGreater(res.luck, 0.05)


class TestDataGuardsAndCollection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.real_paths = ensure_kit_path(get_paths())

    def test_dual_hash_sealed_guard_catches_both_formats_in_train_and_dev(self):
        sent_prompt_fmt = "The silver kettle whistled on the stove."
        sent_reading_fmt = "Bright autumn leaves drifted across the yard."
        h_prompt = prompt_hash(normalize_text(sent_prompt_fmt))
        h_reading = reading_hash(sent_reading_fmt)
        self.assertNotEqual(h_prompt, reading_hash(sent_prompt_fmt))

        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)
            # Write synthetic reserved_hashes.json containing both hash styles
            test_paths.reserved_hashes_path.write_text(
                json.dumps([h_prompt, h_reading]),
                encoding="utf-8",
            )
            all_res = load_all_reserved_hashes(test_paths)
            self.assertIn(h_prompt, all_res)
            self.assertIn(h_reading, all_res)
            self.assertTrue(is_sealed_sentence(sent_prompt_fmt, all_res))
            self.assertTrue(is_sealed_sentence(sent_reading_fmt, all_res))
            self.assertFalse(is_sealed_sentence("A completely normal unsealed phrase.", all_res))

            # Put both sealed sentences in BOTH train and dev splits alongside clean rows
            zp = test_paths.data_dir / "batch.zip"
            _write_compact_zip(
                zp,
                [
                    ("train", "s-tr", sent_prompt_fmt, _make_synthetic_npz_bytes(20, 1)),
                    ("train", "s-tr", sent_reading_fmt, _make_synthetic_npz_bytes(20, 2)),
                    ("train", "s-tr", "clean training phrase one", _make_synthetic_npz_bytes(20, 3)),
                    ("dev", "s-ev", sent_prompt_fmt, _make_synthetic_npz_bytes(20, 4)),
                    ("dev", "s-ev", sent_reading_fmt, _make_synthetic_npz_bytes(20, 5)),
                    ("dev", "s-ev", "clean evaluation phrase two", _make_synthetic_npz_bytes(20, 6)),
                ],
            )
            collected = collect_training_sources(test_paths, skip_invalid=True)
            self.assertEqual(len(collected.samples), 2)
            self.assertEqual(collected.skipped_count, 4)
            # Privacy check: sealed sentence text must NEVER appear in skipped reasons.
            joined_reasons = " ".join(collected.skipped_reasons).lower()
            self.assertNotIn("kettle", joined_reasons)
            self.assertNotIn("autumn", joined_reasons)

            # Strict validation rejects sealed in dev too when allow_reserved_in_eval=False
            with self.assertRaisesRegex(ValueError, "sealed historical"):
                collect_training_sources(test_paths, skip_invalid=False)

    def test_duplicate_zip_exports_dedupe_newest_wins_and_bad_rows_skip(self):
        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)
            clip_a = _make_synthetic_npz_bytes(20, 10)
            clip_b_old = _make_synthetic_npz_bytes(20, 11)
            clip_b_new = _make_synthetic_npz_bytes(20, 12)
            clip_c = _make_synthetic_npz_bytes(20, 13)
            clip_bad = _make_synthetic_npz_bytes(20, 14)

            zp_old = test_paths.data_dir / "export_1.zip"
            _write_compact_zip(
                zp_old,
                [
                    ("silent", "sess-1", "open the terminal window", clip_a),
                    ("silent", "sess-1", "close the browser tab", clip_b_old),
                ],
            )
            zp_new = test_paths.data_dir / "export_2.zip"
            _write_compact_zip(
                zp_new,
                [
                    ("silent", "sess-1", "open the terminal window", clip_a),
                    ("silent", "sess-1", "close the browser tab", clip_b_new),
                    ("silent", "sess-2", "save the fresh report", clip_c),
                    ("silent", "sess-2", "bring 5 cups of tea", clip_bad),
                ],
            )
            # Ensure export_2 has strictly newer mtime than export_1
            now = time.time()
            os.utime(zp_old, (now - 100, now - 100))
            os.utime(zp_new, (now, now))

            # Also write an approved HUD draft in data/corrections/ — must NEVER be collected!
            test_paths.corrections_dir.mkdir(parents=True, exist_ok=True)
            (test_paths.corrections_dir / "clips").mkdir(exist_ok=True)
            (test_paths.corrections_dir / "clips" / "hud1.npz").write_bytes(_make_synthetic_npz_bytes(20, 99))
            test_paths.corrections_manifest.write_text(
                json.dumps(
                    {
                        "id": "hud1",
                        "session": "hud-sess",
                        "split": "train",
                        "approved": True,
                        "clip_path": "clips/hud1.npz",
                        "final_text": "hud draft should never enter training",
                    }
                )
                + "\n",
                encoding="utf-8",
            )

            collected = collect_training_sources(test_paths, skip_invalid=True)
            # A + new B + C kept; old A & old B deduped silently (0 errors); digit row skipped (1 reason).
            self.assertEqual(len(collected.samples), 3)
            self.assertEqual(collected.skipped_count, 1)
            self.assertIn("digits", collected.skipped_reasons[0].lower())
            # Verify HUD draft never entered training
            texts = {s.text for s in collected.samples}
            self.assertNotIn("HUD DRAFT SHOULD NEVER ENTER TRAINING", texts)
            # Verify newest export won for "close the browser tab"
            b_sample = next(s for s in collected.samples if s.text == "CLOSE THE BROWSER TAB")
            self.assertEqual(b_sample.metadata["archive"], "export_2.zip")

    def test_cross_split_leakage_and_missing_ffmpeg_still_fail_loudly(self):
        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)
            zp = test_paths.data_dir / "leak.zip"
            _write_compact_zip(
                zp,
                [
                    ("train", "shared-day", "check the weather forecast", _make_synthetic_npz_bytes(20, 21)),
                    ("dev", "shared-day", "bring an umbrella today", _make_synthetic_npz_bytes(20, 22)),
                ],
            )
            with self.assertRaisesRegex(ValueError, "overlaps between split"):
                collect_training_sources(test_paths, skip_invalid=True)

            # Remove leaky zip and write a video CSV sheet; hide ffmpeg on PATH -> must fail loudly
            zp.unlink()
            sheet = test_paths.data_dir / "videos.csv"
            with sheet.open("w", newline="", encoding="utf-8") as f:
                w = csv.DictWriter(f, fieldnames=["approved", "split", "session", "path", "start", "end", "text"])
                w.writeheader()
                w.writerow(
                    {
                        "approved": "yes",
                        "split": "train",
                        "session": "vid-s1",
                        "path": str(self.real_paths.sample_video),
                        "start": "0",
                        "end": "2.73",
                        "text": "i wonder what this is about",
                    }
                )
            old_path = os.environ.get("PATH", "")
            try:
                os.environ["PATH"] = ""
                with self.assertRaisesRegex(RuntimeError, "ffmpeg"):
                    collect_training_sources(test_paths, skip_invalid=True)
            finally:
                os.environ["PATH"] = old_path


class TestDeterministicTrainingAndResume(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.real_paths = ensure_kit_path(get_paths())

    def test_validate_before_creating_run_dir_and_cpu_determinism_with_stop_add_resume(self):
        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)

            # 1. Failed validation must NOT create run dir
            with self.assertRaises(ValueError):
                run_training("never-created", method="lora", device="cpu", paths=test_paths, log=lambda _m: None)
            self.assertFalse((test_paths.runs_dir / "never-created").exists())

            # Create 2 synthetic reader training clips
            _append_reader_take(
                test_paths,
                take_id="t1",
                split="train",
                session="s-train",
                text="open the window slowly",
                npz_bytes=_make_synthetic_npz_bytes(16, 31),
            )
            _append_reader_take(
                test_paths,
                take_id="t2",
                split="train",
                session="s-train",
                text="turn off the kitchen light",
                npz_bytes=_make_synthetic_npz_bytes(16, 32),
            )
            collected = collect_training_sources(test_paths, skip_invalid=True)

            # 2. Uninterrupted baseline with progress_cb=None
            ckpt_plain = run_training(
                "det-plain",
                method="lora",
                epochs=2,
                batch_size=1,
                seed=42,
                device="cpu",
                prepared_samples=collected.samples,
                report=collected.report,
                paths=test_paths,
                log=lambda _m: None,
            )

            # 3. Same run with progress_cb + brief pause/resume
            progress_events: list[tuple[int, int, int, int, float]] = []
            pause_ev = threading.Event()

            def _cb_with_pause(rnd, rounds, done, of, step_sec):
                progress_events.append((rnd, rounds, done, of, step_sec))
                if rnd == 1 and done == 1:
                    pause_ev.set()

                    def _unpause():
                        time.sleep(0.1)
                        pause_ev.clear()

                    threading.Thread(target=_unpause, daemon=True).start()

            ckpt_cb = run_training(
                "det-cb",
                method="lora",
                epochs=2,
                batch_size=1,
                seed=42,
                device="cpu",
                prepared_samples=collected.samples,
                report=collected.report,
                progress_cb=_cb_with_pause,
                pause_event=pause_ev,
                paths=test_paths,
                log=lambda _m: None,
            )
            self.assertEqual(len(progress_events), 4)  # 2 rounds x 2 batches

            # 4. Stop cleanly after round 1 -> add NEW train + test takes -> resume -> exact same weights!
            stop_ev = threading.Event()

            def _stop_after_r1(rnd, rounds, done, of, _sec):
                if rnd == 1 and done == of:
                    stop_ev.set()

            with self.assertRaises(TrainingStopped) as ctx:
                run_training(
                    "det-resumed",
                    method="lora",
                    epochs=2,
                    batch_size=1,
                    seed=42,
                    device="cpu",
                    prepared_samples=collected.samples,
                    report=collected.report,
                    progress_cb=_stop_after_r1,
                    stop_event=stop_ev,
                    paths=test_paths,
                    log=lambda _m: None,
                )
            self.assertEqual(ctx.exception.rounds_done, 1)
            self.assertEqual(ctx.exception.rounds, 2)
            self.assertFalse((test_paths.runs_dir / "det-resumed" / "checkpoint.pt").exists())
            self.assertTrue((test_paths.runs_dir / "det-resumed" / "frozen_samples.json").exists())

            # Add brand new training & test recordings AFTER stopping!
            _append_reader_take(
                test_paths,
                take_id="t3-added",
                split="train",
                session="s-train-later",
                text="pack the blue jacket",
                npz_bytes=_make_synthetic_npz_bytes(16, 33),
            )
            _append_reader_take(
                test_paths,
                take_id="d1-added",
                split="dev",
                session="s-dev-later",
                text="walk down the quiet lane",
                npz_bytes=_make_synthetic_npz_bytes(16, 34),
            )

            ckpt_resumed = run_training(
                "det-resumed",
                method="lora",
                epochs=2,
                batch_size=1,
                seed=42,
                device="cpu",
                resume=True,
                paths=test_paths,
                log=lambda _m: None,
            )

            w_plain = torch.load(ckpt_plain, map_location="cpu", weights_only=True)["weights"]
            w_cb = torch.load(ckpt_cb, map_location="cpu", weights_only=True)["weights"]
            w_res = torch.load(ckpt_resumed, map_location="cpu", weights_only=True)["weights"]

            self.assertEqual(set(w_plain.keys()), set(w_cb.keys()))
            self.assertEqual(set(w_plain.keys()), set(w_res.keys()))
            for k in w_plain:
                self.assertTrue(torch.equal(w_plain[k], w_cb[k]), f"Callback changed weights for {k}")
                self.assertTrue(torch.equal(w_plain[k], w_res[k]), f"Stop+resume diverged weights for {k}")


class TestReaderAndTrainWorkerEndToEnd(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.real_paths = ensure_kit_path(get_paths())
        cls.sample_frames = read_video_frames(cls.real_paths.sample_video, 0.0, 2.73, cls.real_paths)
        cls.sample_clip, _, _ = crop_frames_to_clip(cls.sample_frames, cls.real_paths)
        buf = io.BytesIO()
        np.savez_compressed(buf, lip=cls.sample_clip.lip, face=cls.sample_clip.face)
        cls.sample_clip_bytes = buf.getvalue()

    def test_reader_sentences_skip_save_redo_and_side_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)

            tr_resp = get_sentences("train", 5, paths=test_paths)
            self.assertEqual(tr_resp["for"], "train")
            self.assertEqual(len(tr_resp["items"]), 5)
            tr_ids = {item["id"] for item in tr_resp["items"]}
            for item in tr_resp["items"]:
                self.assertFalse(any(ch.isdigit() for ch in item["text"]))
                self.assertLessEqual(len(normalize_text(item["text"]).split()), 12)

            # Test sentences must NEVER overlap sentences already assigned to train
            te_resp = get_sentences("test", 5, paths=test_paths)
            self.assertEqual(te_resp["for"], "test")
            self.assertEqual(len(te_resp["items"]), 5)
            te_ids = {item["id"] for item in te_resp["items"]}
            self.assertTrue(tr_ids.isdisjoint(te_ids))

            # Skip moves first train sentence to the back of the queue
            first_item = tr_resp["items"][0]
            skip_sentence(first_item["id"], for_split="train", paths=test_paths)
            tr_after_skip = get_sentences("train", 5, paths=test_paths)
            self.assertNotEqual(tr_after_skip["items"][0]["id"], first_item["id"])

            # Negative save_take checks: too short, no face
            short_res = save_take(
                self.sample_frames[:5],
                sentence_id=first_item["id"],
                sentence_text=first_item["text"],
                for_split="train",
                session_id="day-1",
                paths=test_paths,
            )
            self.assertFalse(short_res["ok"])
            self.assertEqual(short_res["why"], "short")

            no_face_frames = [SimpleNamespace(ts=i / 25.0, obs=None) for i in range(25)]
            no_face_res = save_take(
                no_face_frames,
                sentence_id=first_item["id"],
                sentence_text=first_item["text"],
                for_split="train",
                session_id="day-1",
                paths=test_paths,
            )
            self.assertFalse(no_face_res["ok"])
            self.assertEqual(no_face_res["why"], "no_face")

            # Valid save_take for train & test on same session_id -> separate scoped sessions!
            ok_train = save_take(
                self.sample_frames,
                sentence_id=tr_after_skip["items"][0]["id"],
                sentence_text=tr_after_skip["items"][0]["text"],
                for_split="train",
                session_id="same-day",
                paths=test_paths,
            )
            self.assertTrue(ok_train["ok"])
            self.assertIsNotNone(ok_train["take"])

            ok_test = save_take(
                self.sample_frames,
                sentence_id=te_resp["items"][0]["id"],
                sentence_text=te_resp["items"][0]["text"],
                for_split="test",
                session_id="same-day",
                paths=test_paths,
            )
            self.assertTrue(ok_test["ok"])

            st = get_training_status(paths=test_paths)
            self.assertEqual(st["train_count"], 1)
            self.assertEqual(st["test_count"], 1)
            self.assertEqual(st["place"], 1)

            # Redo marks take approved=False and excludes it from manifest loader
            self.assertTrue(redo_take(ok_train["take"], paths=test_paths))
            self.assertFalse(redo_take(ok_train["take"], paths=test_paths))
            st_after_redo = get_training_status(paths=test_paths)
            self.assertEqual(st_after_redo["train_count"], 0)
            self.assertEqual(st_after_redo["place"], 0)
            loaded = load_reader_manifest(test_paths.reader_manifest)
            self.assertEqual(len(loaded), 1)
            self.assertEqual(loaded[0].split, "dev")
            self.assertTrue(loaded[0].session.endswith("-dev"))

    def test_train_worker_stop_continue_score_use_and_go_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)
            cfg0 = SaylessConfig()
            save_config(cfg0, test_paths)
            cfg_before = test_paths.config_path.read_text(encoding="utf-8")

            # Seed 2 synthetic training takes
            _append_reader_take(
                test_paths,
                take_id="w-tr-1",
                split="train",
                session="sess-tr",
                text="open the front gate",
                npz_bytes=_make_synthetic_npz_bytes(16, 51),
            )
            _append_reader_take(
                test_paths,
                take_id="w-tr-2",
                split="train",
                session="sess-tr",
                text="bring the warm blanket",
                npz_bytes=_make_synthetic_npz_bytes(16, 52),
            )

            env = {
                **os.environ,
                "SAYLESS_HOME": str(test_paths.home),
                "PYTHONPATH": str(Path(__file__).resolve().parents[1] / "src"),
                "HF_HUB_OFFLINE": "1",
                "TRANSFORMERS_OFFLINE": "1",
                "PYTORCH_ENABLE_MPS_FALLBACK": "1",
            }
            py_exe = str(test_paths.venv_python)

            # A. Start `--do new`, stop via stdin right after round 1 completes
            proc = subprocess.Popen(
                [
                    py_exe,
                    "-m",
                    "sayless.train_worker",
                    "--run",
                    "e2e-run",
                    "--mode",
                    "lora_fast",
                    "--do",
                    "new",
                    "--epochs",
                    "2",
                    "--batch-size",
                    "1",
                    "--device",
                    "cpu",
                ],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
            )
            assert proc.stdin is not None and proc.stdout is not None
            msgs_a: list[dict] = []
            sent_stop = False
            for line in proc.stdout:
                msg = protocol.decode_message(line.strip())
                self.assertIn(msg["type"], protocol.TRAINER_TO_APP_TYPES)
                msgs_a.append(msg)
                if not sent_stop and msg["type"] == "progress" and msg["round"] == 1 and msg["done"] == msg["of"]:
                    proc.stdin.write(protocol.encode_message("stop") + "\n")
                    proc.stdin.flush()
                    sent_stop = True
            proc.stdin.close()
            rc = proc.wait(timeout=60)
            stderr_a = proc.stderr.read() if proc.stderr else ""
            self.assertEqual(rc, 0, f"train_worker failed: {stderr_a}")

            prog_a = [m for m in msgs_a if m["type"] == "progress"]
            self.assertGreaterEqual(len(prog_a), 2)
            self.assertIsNone(prog_a[0]["seconds_left"])
            self.assertIsNotNone(prog_a[1]["seconds_left"])
            stopped_msgs = [m for m in msgs_a if m["type"] == "stopped"]
            self.assertEqual(len(stopped_msgs), 1)
            self.assertEqual(stopped_msgs[0]["rounds_done"], 1)
            self.assertEqual(stopped_msgs[0]["rounds"], 2)

            st_unfinished = get_training_status(paths=test_paths)
            self.assertEqual(st_unfinished["unfinished"], "e2e-run")
            self.assertEqual(st_unfinished["unfinished_rounds_done"], 1)
            self.assertEqual(st_unfinished["unfinished_rounds"], 2)

            # B. Continue via `--do continue` -> finishes round 2, 0 dev sentences -> `untested`
            res_b = subprocess.run(
                [
                    py_exe,
                    "-m",
                    "sayless.train_worker",
                    "--run",
                    "e2e-run",
                    "--mode",
                    "lora_fast",
                    "--do",
                    "continue",
                ],
                input="",
                capture_output=True,
                text=True,
                env=env,
                timeout=120,
            )
            self.assertEqual(res_b.returncode, 0, f"continue failed: {res_b.stderr}")
            msgs_b = [protocol.decode_message(l) for l in res_b.stdout.splitlines() if l.strip()]
            for m in msgs_b:
                self.assertIn(m["type"], protocol.TRAINER_TO_APP_TYPES)
            res_msgs_b = [m for m in msgs_b if m["type"] == "result"]
            self.assertEqual(len(res_msgs_b), 1)
            self.assertEqual(res_msgs_b[0]["verdict"], "untested")
            self.assertEqual(res_msgs_b[0]["sentences"], 0)
            # Worker must NEVER modify config.json!
            self.assertEqual(test_paths.config_path.read_text(encoding="utf-8"), cfg_before)

            st_unseen = get_training_status(paths=test_paths)
            self.assertIsNone(st_unseen["unfinished"])
            self.assertEqual(st_unseen["unseen"], "e2e-run")
            self.assertEqual(st_unseen["unseen_result"]["verdict"], "untested")

            mark_result_seen("e2e-run", paths=test_paths)
            st_seen = get_training_status(paths=test_paths)
            self.assertIsNone(st_seen["unseen"])
            cfg_before_score = test_paths.config_path.read_text(encoding="utf-8")

            # C. Add 20 distinct dev sentences and run `--do score`
            dev_sentences = [
                "the harbor bell rang twice",
                "cold water filled the glass",
                "green apples taste very crisp",
                "soft music played all evening",
                "heavy clouds covered the hill",
                "fresh bread cooled near the stove",
                "silver coins dropped on wood",
                "quiet footsteps crossed the hall",
                "warm light glowed through glass",
                "bright stars shone above trees",
                "smooth stones lined the narrow creek",
                "dry leaves rustled under boots",
                "tall pines shaded the cabin",
                "clear streams flowed down rocks",
                "dark ink stained the paper",
                "red lanterns hung along streets",
                "sweet berries grew near fences",
                "swift birds circled the tower",
                "deep snow buried the garden",
                "pale mist drifted over fields",
            ]
            # Slightly vary one pixel per synthetic dev clip so all 20 clip digests are unique
            base_lip = self.sample_clip.lip.copy()
            base_face = self.sample_clip.face.copy() if self.sample_clip.face is not None else None
            for idx, sent in enumerate(dev_sentences):
                lip_var = base_lip.copy()
                lip_var[0, 0, 0] = np.uint8((int(lip_var[0, 0, 0]) + idx + 1) % 256)
                buf = io.BytesIO()
                if base_face is not None:
                    np.savez_compressed(buf, lip=lip_var, face=base_face)
                else:
                    np.savez_compressed(buf, lip=lip_var)
                _append_reader_take(
                    test_paths,
                    take_id=f"w-dev-{idx:02d}",
                    split="dev",
                    session=f"sess-dev-{idx:02d}",
                    text=sent,
                    npz_bytes=buf.getvalue(),
                )

            res_c = subprocess.run(
                [
                    py_exe,
                    "-m",
                    "sayless.train_worker",
                    "--run",
                    "e2e-run",
                    "--mode",
                    "lora_fast",
                    "--do",
                    "score",
                ],
                input="",
                capture_output=True,
                text=True,
                env=env,
                timeout=240,
            )
            self.assertEqual(res_c.returncode, 0, f"score failed: {res_c.stderr}")
            msgs_c = [protocol.decode_message(l) for l in res_c.stdout.splitlines() if l.strip()]
            for m in msgs_c:
                self.assertIn(m["type"], protocol.TRAINER_TO_APP_TYPES)
            stage_c = [m for m in msgs_c if m["type"] == "stage"]
            self.assertEqual(stage_c, [{"type": "stage", "stage": "test", "recordings": 20}])
            res_msgs_c = [m for m in msgs_c if m["type"] == "result"]
            self.assertEqual(len(res_msgs_c), 1)
            self.assertEqual(res_msgs_c[0]["sentences"], 20)
            self.assertGreater(res_msgs_c[0]["words"], 0)
            self.assertIn(res_msgs_c[0]["verdict"], ("better", "too_close", "not_better"))
            # Worker STILL must never touch config.json!
            self.assertEqual(test_paths.config_path.read_text(encoding="utf-8"), cfg_before_score)

            # Rescored result shows up as unseen again
            st_rescored = get_training_status(paths=test_paths)
            self.assertEqual(st_rescored["unseen"], "e2e-run")
            self.assertEqual(st_rescored["unseen_result"]["sentences"], 20)

            # D. `use_run` switches config.json, clears feature-cache & recovery.pt, preserves checkpoints
            run_dir = test_paths.runs_dir / "e2e-run"
            self.assertTrue((run_dir / "feature-cache").exists())
            self.assertTrue((run_dir / "recovery.pt").exists())

            in_use = use_run("e2e-run", paths=test_paths)
            self.assertTrue(in_use["can_go_back"])
            self.assertIsNotNone(in_use["since"])
            self.assertEqual(Path(in_use["adapter"]).resolve(), (run_dir / "checkpoint.pt").resolve())
            self.assertFalse((run_dir / "feature-cache").exists())
            self.assertFalse((run_dir / "recovery.pt").exists())
            self.assertTrue((run_dir / "checkpoint.pt").exists())
            self.assertTrue(test_paths.default_lora_ckpt.exists())

            cfg_switched = load_config(test_paths)
            self.assertTrue(cfg_switched.can_go_back)
            self.assertEqual(Path(cfg_switched.previous_adapter).resolve(), test_paths.default_lora_ckpt.resolve())
            self.assertEqual(cfg_switched.switched_on, in_use["since"])

            # E. `go_back` restores previous visual & adapter
            reverted = go_back(paths=test_paths)
            self.assertFalse(reverted["can_go_back"])
            self.assertIsNone(reverted["since"])
            self.assertEqual(Path(reverted["adapter"]).resolve(), test_paths.default_lora_ckpt.resolve())
            cfg_reverted = load_config(test_paths)
            self.assertFalse(cfg_reverted.can_go_back)
            self.assertIsNone(cfg_reverted.previous_adapter)
            self.assertIsNone(cfg_reverted.switched_on)

            # Calling go_back again raises clearly
            with self.assertRaisesRegex(ValueError, "No previous model"):
                go_back(paths=test_paths)

            # F. `use_run` rejects a LoRA adapter whose parent visual SHA mismatches active visual
            bad_run = test_paths.runs_dir / "wrong-parent-run"
            bad_run.mkdir(parents=True, exist_ok=True)
            torch.save(
                {
                    "method": "lora",
                    "base": "0" * 64,
                    "parent_sha256": "0" * 64,
                    "weights": {},
                },
                bad_run / "checkpoint.pt",
            )
            with self.assertRaisesRegex(ValueError, "does not match active visual"):
                use_run("wrong-parent-run", paths=test_paths)

    def test_get_sentences_test_excludes_checkpoint_prompt_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            test_paths = _make_temp_home(Path(tmp), self.real_paths.trial_dir)
            initial = get_sentences("test", 3, paths=test_paths)
            self.assertEqual(len(initial["items"]), 3)
            target_text = initial["items"][0]["text"]
            target_hash = prompt_hash(normalize_text(target_text))

            # Point active_adapter at a synthetic adapter trained on that prompt key
            fake_adapter = test_paths.runs_dir / "fake-seen" / "checkpoint.pt"
            fake_adapter.parent.mkdir(parents=True, exist_ok=True)
            torch.save(
                {
                    "method": "lora",
                    "keys": [f"prompt/{target_hash}"],
                    "weights": {},
                },
                fake_adapter,
            )
            cfg = SaylessConfig(active_adapter=str(fake_adapter))
            save_config(cfg, test_paths)

            after = get_sentences("test", 5, paths=test_paths)
            returned_texts = {it["text"] for it in after["items"]}
            self.assertNotIn(target_text, returned_texts)


if __name__ == "__main__":
    unittest.main()
