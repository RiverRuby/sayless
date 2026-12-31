"""Automated unit & integration tests for Sayless engine, data guards, training recovery, and eval."""
from __future__ import annotations

import csv
import io
import json
import tempfile
import unittest
import zipfile
from pathlib import Path

import numpy as np
import torch

from sayless.config import ensure_kit_path, get_paths, load_reserved_hashes
from sayless.data import (
    load_compact_zips,
    load_corrections,
    load_video_sheets,
    prompt_hash,
    validate_dataset,
)
from sayless.engine import (
    FastRanker,
    SaylessEngine,
    crop_frames_to_clip,
    fast_beam_search,
    read_video_frames,
)
from sayless.eval import run_eval
from sayless.lora import apply_adapter, load_visual_checkpoint
from sayless.train import run_training


def _make_synthetic_npz_bytes(frames: int = 20, seed: int = 0) -> bytes:
    rng = np.random.default_rng(seed)
    lip = rng.integers(30, 220, size=(frames, 96, 96), dtype=np.uint8)
    face = rng.integers(30, 220, size=(frames, 96, 96), dtype=np.uint8)
    buf = io.BytesIO()
    np.savez_compressed(buf, lip=lip, face=face)
    return buf.getvalue()


def _write_compact_zip(path: Path, rows: list[tuple[str, str, str, bytes]]) -> None:
    """rows: list of (split, session, text, npz_bytes)."""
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


class TestEngineParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.paths = ensure_kit_path(get_paths())
        cls.frames = read_video_frames(cls.paths.sample_video, 0.0, 2.73, cls.paths)
        cls.clip, cls.motion, cls.visible = crop_frames_to_clip(cls.frames, cls.paths)

    def test_merged_lora_matches_hook_lora_fp32(self):
        from silentdict.flare.reader import FlareReader, to_tensor

        def _encode_with(merge: bool):
            r = FlareReader(device="cpu", search_device="cpu", personal=False)
            r.model.eval().requires_grad_(False)
            load_visual_checkpoint(r, self.paths.default_visual_ckpt)
            apply_adapter(r.model.encoder, self.paths.default_lora_ckpt, merge=merge)
            with torch.inference_mode():
                return r.model.encoder(to_tensor(self.clip.face), to_tensor(self.clip.lip)).clone()

        enc_hook = _encode_with(False)
        enc_merged = _encode_with(True)
        diff = float((enc_hook - enc_merged).abs().max())
        self.assertLess(diff, 1e-5, f"Merged LoRA diverged from hook LoRA: max_abs_diff={diff}")

    def test_fast_beam_search_matches_stock_fp32(self):
        from silentdict.flare.model import beam_search as stock_bs
        from silentdict.flare.reader import FlareReader, to_tensor

        r = FlareReader(device="cpu", search_device="cpu", personal=False)
        r.model.eval().requires_grad_(False)
        load_visual_checkpoint(r, self.paths.default_visual_ckpt)
        apply_adapter(r.model.encoder, self.paths.default_lora_ckpt, merge=True)
        with torch.inference_mode():
            enc = r.model.encoder(to_tensor(self.clip.face), to_tensor(self.clip.lip))
            stock_hyps = stock_bs(r.model.decoder, enc, beam=10)
            fast_hyps = fast_beam_search(r.model.decoder, enc, beam=10)
        self.assertEqual([h.tokens for h in stock_hyps], [h.tokens for h in fast_hyps])
        for s, f in zip(stock_hyps, fast_hyps):
            self.assertAlmostEqual(s.score, f.score, places=4)
        self.assertEqual(r.tok.decode(fast_hyps[0].tokens), "I WONDER WHAT THIS IS ABOUT")

    def test_ranker_prefix_cache_matches_uncached_fp32(self):
        opts = [
            "I wonder what this is about",
            "I wonder what that is about",
            "I wanted what this is about",
        ]
        uncached = FastRanker(
            self.paths.kit_language,
            device="cpu",
            dtype="float32",
            attn_implementation="eager",
            prefix_cache=False,
        )
        cached = FastRanker(
            self.paths.kit_language,
            device="cpu",
            dtype="float32",
            attn_implementation="eager",
            prefix_cache=True,
        )
        s_unc = uncached.logp(opts)
        s_cac = cached.logp(opts)
        for a, b in zip(s_unc, s_cac):
            self.assertLess(abs(a - b), 1e-3, f"Cached prefix logp mismatch: {a} vs {b}")

    def test_engine_sample_transcription(self):
        eng = SaylessEngine("lora_accurate", paths=self.paths)
        res = eng.transcribe_clip(self.clip, motion=self.motion, face_fraction=self.visible)
        self.assertEqual(res.text, "I wonder what this is about.")


class TestDataGuards(unittest.TestCase):
    def test_reserved_hash_rejected_in_train(self):
        reserved = load_reserved_hashes()
        self.assertIsInstance(reserved, frozenset)
        if reserved:
            self.assertEqual(len(reserved), 55)
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            zp = tdir / "train.zip"
            _write_compact_zip(zp, [("silent", "s1", "hello world today", _make_synthetic_npz_bytes(20, 1))])
            samples = load_compact_zips([zp])
            # Mark this sample's prompt hash as reserved and confirm rejection.
            fake_reserved = frozenset({prompt_hash(samples[0].text)})
            with self.assertRaisesRegex(ValueError, "sealed historical"):
                validate_dataset(samples, reserved_hashes=fake_reserved)

    def test_duplicate_and_cross_split_overlap_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            raw = _make_synthetic_npz_bytes(20, 7)
            zp1 = tdir / "dup.zip"
            _write_compact_zip(
                zp1,
                [
                    ("silent", "s1", "alpha beta gamma", raw),
                    ("silent", "s2", "delta epsilon zeta", raw),
                ],
            )
            with self.assertRaisesRegex(ValueError, "duplicate clip"):
                validate_dataset(load_compact_zips([zp1]))

            zp2 = tdir / "overlap.zip"
            _write_compact_zip(
                zp2,
                [
                    ("silent", "shared-session", "alpha beta gamma", _make_synthetic_npz_bytes(20, 2)),
                    ("dev", "shared-session", "delta epsilon zeta", _make_synthetic_npz_bytes(20, 3)),
                ],
            )
            with self.assertRaisesRegex(ValueError, "overlaps between split"):
                validate_dataset(load_compact_zips([zp2]))

    def test_loads_video_compact_and_corrections(self):
        paths = get_paths()
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            # 1. Video CSV referencing public sample.mp4
            csv_path = tdir / "sheet.csv"
            with csv_path.open("w", newline="", encoding="utf-8") as f:
                w = csv.DictWriter(f, fieldnames=["approved", "split", "session", "path", "start", "end", "text"])
                w.writeheader()
                w.writerow(
                    {
                        "approved": "yes",
                        "split": "dev",
                        "session": "vid-eval",
                        "path": str(paths.sample_video),
                        "start": "0",
                        "end": "2.73",
                        "text": "i wonder what this is about",
                    }
                )
            vid_samples = load_video_sheets([csv_path], paths=paths)
            self.assertEqual(len(vid_samples), 1)
            self.assertEqual(vid_samples[0].source_kind, "video")

            # 2. Compact ZIP
            zp = tdir / "batch.zip"
            _write_compact_zip(zp, [("silent", "read-s1", "testing compact input now", _make_synthetic_npz_bytes(22, 4))])
            comp_samples = load_compact_zips([zp])
            self.assertEqual(len(comp_samples), 1)
            self.assertEqual(comp_samples[0].frames, 22)

            # 3. Corrections JSONL
            corr_dir = tdir / "corrections"
            (corr_dir / "clips").mkdir(parents=True)
            (corr_dir / "clips" / "c1.npz").write_bytes(_make_synthetic_npz_bytes(24, 5))
            (corr_dir / "clips" / "c2.npz").write_bytes(_make_synthetic_npz_bytes(24, 6))
            manifest = corr_dir / "manifest.jsonl"
            manifest.write_text(
                "\n".join(
                    [
                        json.dumps(
                            {
                                "id": "c1",
                                "session": "hud-s1",
                                "split": "train",
                                "approved": True,
                                "clip_path": "clips/c1.npz",
                                "raw_draft": "hello there",
                                "final_text": "hello world",
                            }
                        ),
                        json.dumps(
                            {
                                "id": "c2",
                                "session": "hud-s1",
                                "split": "train",
                                "approved": False,
                                "clip_path": "clips/c2.npz",
                                "raw_draft": "skip me",
                                "final_text": "skip me",
                            }
                        ),
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            corr_samples = load_corrections(manifest)
            self.assertEqual(len(corr_samples), 1)
            self.assertEqual(corr_samples[0].source_kind, "correction")

            report = validate_dataset(vid_samples + comp_samples + corr_samples)
            self.assertEqual(report.total, 3)


class TestTrainResumeAndEval(unittest.TestCase):
    def test_lora_and_visual_smoke_resume_and_eval(self):
        real_paths = ensure_kit_path(get_paths())
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            fake_home = tdir / "home"
            fake_home.mkdir()
            # Symlink Mac-Trial so we reuse the real installed runtime without writing into ~/local-models.
            (fake_home / "Mac-Trial").symlink_to(real_paths.trial_dir)
            test_paths = get_paths(fake_home)

            zp_train = tdir / "train.zip"
            _write_compact_zip(
                zp_train,
                [
                    ("silent", "tr-s1", "open the terminal window", _make_synthetic_npz_bytes(20, 11)),
                    ("silent", "tr-s2", "close the browser tab", _make_synthetic_npz_bytes(20, 12)),
                ],
            )
            # Extract real sample clip as synthetic dev zip (with non-overlapping session/text).
            frames = read_video_frames(real_paths.sample_video, 0.0, 2.73, real_paths)
            clip, _, _ = crop_frames_to_clip(frames, real_paths)
            dev_buf = io.BytesIO()
            np.savez_compressed(dev_buf, lip=clip.lip, face=clip.face)
            zp_dev = tdir / "dev.zip"
            _write_compact_zip(zp_dev, [("dev", "ev-s1", "i wonder what this is about", dev_buf.getvalue())])

            # 1. Train LoRA 1 epoch, then resume to 2 epochs with matching config -> fails on changed epochs? Wait:
            # recovery identity includes epochs, so simulate forced interruption by writing 1-epoch history into recovery.pt.
            ckpt_lora = run_training(
                "smoke-lora",
                method="lora",
                epochs=2,
                batch_size=2,
                device="cpu",
                zips=[zp_train],
                paths=test_paths,
                log=lambda _m: None,
            )
            self.assertTrue(ckpt_lora.exists())
            rec_path = test_paths.runs_dir / "smoke-lora" / "recovery.pt"
            rec = torch.load(rec_path, map_location="cpu", weights_only=False)
            rec["history"] = rec["history"][:1]
            torch.save(rec, rec_path)

            # Resume with identical config succeeds and runs epoch 2 again.
            ckpt_lora_resumed = run_training(
                "smoke-lora",
                method="lora",
                epochs=2,
                batch_size=2,
                device="cpu",
                resume=True,
                zips=[zp_train],
                paths=test_paths,
                log=lambda _m: None,
            )
            self.assertTrue(ckpt_lora_resumed.exists())
            metrics = json.loads((test_paths.runs_dir / "smoke-lora" / "metrics.json").read_text())
            self.assertEqual(len(metrics["history"]), 2)

            # Resume with mismatched LR must fail loudly.
            with self.assertRaisesRegex(ValueError, "Recovery identity mismatch"):
                run_training(
                    "smoke-lora",
                    method="lora",
                    epochs=2,
                    lr=0.009,
                    batch_size=2,
                    device="cpu",
                    resume=True,
                    zips=[zp_train],
                    paths=test_paths,
                    log=lambda _m: None,
                )

            # 2. Visual light 1-epoch smoke fit on CPU.
            ckpt_vis = run_training(
                "smoke-visual",
                method="visual",
                scope="light",
                epochs=1,
                batch_size=2,
                max_frames=120,
                device="cpu",
                zips=[zp_train],
                paths=test_paths,
                log=lambda _m: None,
            )
            self.assertTrue(ckpt_vis.exists())

            # 3. Paired evaluation on dev zip.
            rep = run_eval(
                split="dev",
                candidates=["base", "smoke-lora"],
                zips=[zp_dev],
                out_path=tdir / "eval.json",
                paths=test_paths,
                log=lambda _m: None,
            )
            self.assertIn("base", rep["results"])
            self.assertIn("smoke-lora", rep["results"])

            # 4. Eval must reject overlapping checkpoint training_keys.
            with self.assertRaisesRegex(ValueError, "overlaps held-out"):
                run_eval(
                    split="silent",
                    candidates=["smoke-lora"],
                    zips=[zp_train],
                    paths=test_paths,
                    log=lambda _m: None,
                )


if __name__ == "__main__":
    unittest.main()
