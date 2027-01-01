"""Unit tests for `sayless.edit` and `HelperServer` typed-edit integration."""
from __future__ import annotations

import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT / "src") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "src"))

from sayless.config import SaylessPaths  # noqa: E402
from sayless.edit import (  # noqa: E402
    EditOutcome,
    LocalMLXEditor,
    clean_candidate,
    compute_changed_ranges,
    is_acceptable,
    resolve_local_llm_dir,
)
from sayless.helper import HelperServer  # noqa: E402


class TestEditHelpers(unittest.TestCase):
    def test_clean_candidate_strips_quotes_and_think(self) -> None:
        self.assertEqual(clean_candidate('"Can we move the sync to Friday?"'), "Can we move the sync to Friday?")
        self.assertEqual(clean_candidate("\u201cHello world.\u201d"), "Hello world.")
        self.assertEqual(clean_candidate("<think>reasoning</think>\nFinal line."), "Final line.")

    def test_is_acceptable_rejects_empty_chatty_multiline_and_runaway(self) -> None:
        orig = "Can we move the sync to Thursday?"
        self.assertTrue(is_acceptable("Can we move the sync to Friday?", orig))
        self.assertFalse(is_acceptable(orig, orig))
        self.assertFalse(is_acceptable("", orig))
        self.assertFalse(is_acceptable("   ", orig))
        self.assertFalse(is_acceptable("Sure! Here is the revised text: Friday.", orig))
        self.assertFalse(is_acceptable("Draft: Can we move the sync to Friday?", orig))
        self.assertFalse(is_acceptable("Line one.\n\nLine two.", orig))
        self.assertFalse(is_acceptable("word " * 80, orig))
        # Reject bare echo of the edit instruction (e.g. "accuracy, not that quiz")
        long_orig = "that quiz is actually pretty good it's probably not even doing that much training"
        self.assertFalse(is_acceptable("accuracy, not that quiz.", long_orig, "accuracy, not that quiz"))
        self.assertTrue(
            is_acceptable(
                "Accuracy is actually pretty good. It's probably not even doing that much training.",
                long_orig,
                "accuracy, not that quiz",
            )
        )
        # If the original itself started with "Sure", allow preserving it.
        self.assertTrue(is_acceptable("Sure, let's meet at 4pm.", "Sure, let's meet at 3pm."))

    def test_compute_changed_ranges(self) -> None:
        old = "Can we move the sync to Thursday?"
        new = "Can we move the sync to Friday?"
        ranges = compute_changed_ranges(old, new)
        self.assertEqual(ranges, [{"start": 24, "end": 30}])
        self.assertEqual(new[ranges[0]["start"] : ranges[0]["end"]], "Friday")

        # Identical strings produce empty ranges
        self.assertEqual(compute_changed_ranges(old, old), [])

        # Multi-word contiguous change
        old2 = "Send it before noon."
        new2 = "Send it by 5pm."
        ranges2 = compute_changed_ranges(old2, new2)
        self.assertEqual(ranges2, [{"start": 8, "end": 14}])
        self.assertEqual(new2[ranges2[0]["start"] : ranges2[0]["end"]], "by 5pm")

    def test_resolve_local_llm_dir_returns_none_when_missing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            paths = SaylessPaths(Path(td))
            self.assertIsNone(resolve_local_llm_dir(paths))
            editor = LocalMLXEditor(paths=paths)
            self.assertFalse(editor.is_available())
            with self.assertRaises(FileNotFoundError):
                editor.edit("Hello.", "add thanks")

    def test_explicit_replacement_handles_not_and_replace_patterns(self) -> None:
        from sayless.edit import _try_explicit_replacement

        self.assertEqual(
            _try_explicit_replacement(
                "that quiz is actually pretty good it's probably not even doing that much training",
                "accuracy, not that quiz",
            ),
            "accuracy is actually pretty good it's probably not even doing that much training",
        )
        self.assertEqual(
            _try_explicit_replacement(
                "but it does a good enough job, then it makes spring a dimmer.",
                "that it makes a pretty good demo, not then it makes spring a dimmer",
            ),
            "but it does a good enough job, that it makes a pretty good demo.",
        )
        self.assertEqual(
            _try_explicit_replacement("I want to finish the evil first.", "evil -> eval"),
            "I want to finish the eval first.",
        )
        self.assertEqual(
            _try_explicit_replacement("Send it to the design team before noon.", "change before noon to by 5pm"),
            "Send it to the design team by 5pm.",
        )


class _StubEditor:
    def __init__(self, result: EditOutcome | Exception):
        self.result = result
        self.calls: list[tuple[str, str]] = []

    def edit(self, draft: str, instruction: str) -> EditOutcome:
        self.calls.append((draft, instruction))
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


class TestHelperEditDispatch(unittest.TestCase):
    def _run_edit_msg(self, editor: _StubEditor) -> list[dict]:
        with tempfile.TemporaryDirectory() as td:
            out = io.StringIO()
            srv = HelperServer(
                paths=SaylessPaths(Path(td)),
                out_stream=out,
                auto_start_camera=False,
                editor=editor,
            )
            try:
                srv.handle(
                    {
                        "type": "edit",
                        "draft": "d1",
                        "text": "Can we move the sync to Thursday?",
                        "instruction": "make it Friday",
                    }
                )
                for t in list(srv._bg_threads):
                    t.join(timeout=3.0)
            finally:
                srv.shutdown()
            return [json.loads(line) for line in out.getvalue().splitlines() if line.strip()]

    def test_helper_emits_edited_on_success(self) -> None:
        stub = _StubEditor(EditOutcome(text="Can we move the sync to Friday?", changed=[{"start": 24, "end": 30}]))
        msgs = self._run_edit_msg(stub)
        self.assertEqual(len(msgs), 1)
        self.assertEqual(msgs[0]["type"], "edited")
        self.assertEqual(msgs[0]["draft"], "d1")
        self.assertEqual(msgs[0]["text"], "Can we move the sync to Friday?")
        self.assertEqual(msgs[0]["changed"], [{"start": 24, "end": 30}])

    def test_helper_emits_edit_failed_when_missing_model(self) -> None:
        stub = _StubEditor(FileNotFoundError("no_editor_configured"))
        msgs = self._run_edit_msg(stub)
        self.assertEqual(len(msgs), 1)
        self.assertEqual(msgs[0]["type"], "edit_failed")
        self.assertEqual(msgs[0]["draft"], "d1")
        self.assertEqual(msgs[0]["why"], "no_editor_configured")

    def test_helper_emits_edit_failed_on_invalid_output(self) -> None:
        stub = _StubEditor(ValueError("invalid_output"))
        msgs = self._run_edit_msg(stub)
        self.assertEqual(len(msgs), 1)
        self.assertEqual(msgs[0]["type"], "edit_failed")
        self.assertEqual(msgs[0]["why"], "invalid_output")


class TestPhase4ReviewRegressions(unittest.TestCase):
    def test_train_worker_resolves_relative_checkpoint_paths(self) -> None:
        from sayless.train_worker import _resolve_optional_path

        with tempfile.TemporaryDirectory() as td:
            paths = SaylessPaths(Path(td))
            paths.trial_dir.mkdir(parents=True, exist_ok=True)
            vis = paths.trial_dir / "visual-95.pt"
            vis.write_bytes(b"v")
            run_ckpt = paths.runs_dir / "r1" / "checkpoint.pt"
            run_ckpt.parent.mkdir(parents=True, exist_ok=True)
            run_ckpt.write_bytes(b"a")

            self.assertEqual(_resolve_optional_path("visual-95.pt", paths), vis.resolve())
            self.assertEqual(_resolve_optional_path("runs/r1/checkpoint.pt", paths), run_ckpt.resolve())
            self.assertIsNone(_resolve_optional_path("none", paths))

    def test_cross_split_duplicate_clip_digest_fails_loudly(self) -> None:
        import csv
        import zipfile
        import numpy as np
        from sayless.data import collect_training_sources

        with tempfile.TemporaryDirectory() as td:
            paths = SaylessPaths(Path(td))
            paths.data_dir.mkdir(parents=True, exist_ok=True)

            npz_buf = io.BytesIO()
            np.savez_compressed(
                npz_buf,
                lip=np.zeros((25, 96, 96), dtype=np.uint8),
                face=np.zeros((25, 96, 96), dtype=np.uint8),
            )
            npz_bytes = npz_buf.getvalue()

            def _make_zip(name: str, split: str, session: str, text: str) -> None:
                zp = paths.data_dir / name
                csv_buf = io.StringIO()
                w = csv.DictWriter(
                    csv_buf,
                    fieldnames=["approved", "split", "session", "path", "start", "end", "text"],
                )
                w.writeheader()
                w.writerow(
                    {
                        "approved": "yes",
                        "split": split,
                        "session": session,
                        "path": "clips/c1.npz",
                        "start": "0.0",
                        "end": "1.0",
                        "text": text,
                    }
                )
                with zipfile.ZipFile(zp, "w") as zf:
                    zf.writestr("manifest.json", json.dumps({"format": "v2-face-lip-uint8-25fps", "items": 1}))
                    zf.writestr("crops.csv", csv_buf.getvalue())
                    zf.writestr("clips/c1.npz", npz_bytes)

            _make_zip("a_train.zip", "train", "sess-a", "the sun rises in the east")
            _make_zip("b_dev.zip", "dev", "sess-b", "a totally different sentence")

            with self.assertRaises(ValueError) as ctx:
                collect_training_sources(paths, skip_invalid=True)
            self.assertIn("cross-split", str(ctx.exception).lower())

    def test_live_guess_is_lowercase_and_unpunctuated(self) -> None:
        from types import SimpleNamespace

        class _StubEngine:
            def transcribe(self, _frames):
                return SimpleNamespace(text="Can we move the sync to thursday")

        frames = [SimpleNamespace(ts=i * 0.04) for i in range(20)]
        with tempfile.TemporaryDirectory() as td:
            srv = HelperServer(paths=SaylessPaths(Path(td)), out_stream=io.StringIO(), auto_start_camera=False)
            try:
                guess_txt, why = srv._decode_chunk(_StubEngine(), frames, finish=False)
                self.assertIsNone(why)
                self.assertEqual(guess_txt, "can we move the sync to thursday")

                locked_txt, why2 = srv._decode_chunk(_StubEngine(), frames, finish=True)
                self.assertIsNone(why2)
                self.assertEqual(locked_txt, "Can we move the sync to Thursday?")
            finally:
                srv.shutdown()


if __name__ == "__main__":
    unittest.main()
