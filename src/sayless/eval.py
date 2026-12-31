"""Paired evaluation harness for Sayless checkpoints on held-out dev/test splits."""
from __future__ import annotations

import json
import statistics
from pathlib import Path
from typing import Iterable

from .config import SaylessPaths, ensure_kit_path, get_paths
from .data import load_all_sources, validate_dataset
from .engine import DecodeProfile, PROFILES, SaylessEngine


def _resolve_candidate(spec: str, paths: SaylessPaths) -> tuple[str, Path | None, Path | None, DecodeProfile]:
    """Resolve candidate labels: `base`, `visual-95`, `lora`, `lora_fast`, run-id, or checkpoint path."""
    base_prof = PROFILES["lora_accurate"]
    if spec == "base":
        return spec, None, None, DecodeProfile(**{**base_prof.__dict__, "name": "base", "use_lora": False})
    if spec in ("visual-95", "standard"):
        return spec, paths.default_visual_ckpt, None, PROFILES["standard"]
    if spec in ("lora", "lora_accurate"):
        return spec, paths.default_visual_ckpt, paths.default_lora_ckpt, PROFILES["lora_accurate"]
    if spec == "lora_fast":
        return spec, paths.default_visual_ckpt, paths.default_lora_ckpt, PROFILES["lora_fast"]

    cand_path = Path(spec).expanduser()
    if not cand_path.exists():
        run_ckpt = paths.runs_dir / spec / "checkpoint.pt"
        if run_ckpt.exists():
            cand_path = run_ckpt
    if not cand_path.exists():
        raise FileNotFoundError(f"Unknown candidate or missing checkpoint: {spec}")

    import torch

    payload = torch.load(cand_path, map_location="cpu", weights_only=True)
    method = payload.get("method", "visual")
    if method == "lora":
        parent = paths.default_visual_ckpt
        return spec, parent, cand_path, PROFILES["lora_accurate"]
    return spec, cand_path, None, PROFILES["standard"]


def _p90(values: list[float]) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    idx = min(len(s) - 1, int(round(0.9 * (len(s) - 1))))
    return round(s[idx], 1)


def run_eval(
    *,
    split: str = "dev",
    candidates: Iterable[str] = ("visual-95", "lora_accurate", "lora_fast"),
    sheets: Iterable[Path] = (),
    zips: Iterable[Path] = (),
    out_path: Path | None = None,
    paths: SaylessPaths | None = None,
    log=print,
) -> dict:
    p = ensure_kit_path(paths or get_paths())
    from silentdict.text import wer

    all_samples = load_all_sources(sheets=sheets, zips=zips, paths=p)
    validate_dataset(all_samples)
    eval_samples = [s for s in all_samples if s.split == split]
    if not eval_samples:
        raise ValueError(f"No approved samples found for split {split!r}")

    held_out = tuple(sorted(set().union(*(s.keys for s in eval_samples))))
    cand_list = list(candidates)
    results: dict[str, dict] = {}
    ref_edits: list[int] | None = None
    ref_name = cand_list[0]

    for spec in cand_list:
        name, visual_ckpt, adapter_ckpt, prof = _resolve_candidate(spec, p)
        engine = SaylessEngine(
            prof,
            paths=p,
            visual_ckpt=visual_ckpt if visual_ckpt is not None else Path("/__no_visual__"),
            adapter_ckpt=adapter_ckpt,
            held_out_keys=held_out,
        )
        # Ensure `base` truly skips visual-95 if path sentinel was used.
        if spec == "base":
            engine.visual_ckpt = None

        clips_out = []
        latencies = []
        enc_ms_all, dec_ms_all, rank_ms_all = [], [], []
        edits_seq = []
        failed = 0
        for s in eval_samples:
            failure = None
            try:
                clip = s.clip()
                res = engine.transcribe_clip(clip)
                hyp = res.text
                latencies.append(res.total_ms)
                enc_ms_all.append(res.encode_ms)
                dec_ms_all.append(res.decode_ms)
                rank_ms_all.append(res.rank_ms)
            except ValueError as exc:
                hyp = ""
                failure = str(exc)
                failed += 1
            edits, words = wer(s.text, hyp)
            edits_seq.append(edits)
            clips_out.append(
                {
                    "id": s.sample_id,
                    "label": s.label,
                    "ref": s.text,
                    "hyp": hyp,
                    "edits": edits,
                    "words": words,
                    "failure": failure,
                }
            )
        del engine

        total_edits = sum(c["edits"] for c in clips_out)
        total_words = sum(c["words"] for c in clips_out)
        exact = sum(1 for c in clips_out if c["edits"] == 0)
        summary = {
            "candidate": name,
            "clips": len(clips_out),
            "edits": total_edits,
            "words": total_words,
            "wer_pct": round(100.0 * total_edits / max(1, total_words), 2),
            "exact": exact,
            "exact_pct": round(100.0 * exact / max(1, len(clips_out)), 1),
            "failed": failed,
            "median_ms": round(statistics.median(latencies), 1) if latencies else 0.0,
            "p90_ms": _p90(latencies),
            "median_encode_ms": round(statistics.median(enc_ms_all), 1) if enc_ms_all else 0.0,
            "median_decode_ms": round(statistics.median(dec_ms_all), 1) if dec_ms_all else 0.0,
            "median_rank_ms": round(statistics.median(rank_ms_all), 1) if rank_ms_all else 0.0,
            "items": clips_out,
        }
        if ref_edits is None:
            ref_edits = edits_seq
            summary["vs_ref"] = {"ref": ref_name, "wins": 0, "losses": 0, "ties": len(edits_seq)}
        else:
            wins = sum(1 for a, b in zip(edits_seq, ref_edits) if a < b)
            losses = sum(1 for a, b in zip(edits_seq, ref_edits) if a > b)
            ties = sum(1 for a, b in zip(edits_seq, ref_edits) if a == b)
            summary["vs_ref"] = {"ref": ref_name, "wins": wins, "losses": losses, "ties": ties}
        results[name] = summary
        log(
            f"  {name:18s}  edits={total_edits:3d}/{total_words} ({summary['wer_pct']:5.2f}%)  "
            f"exact={exact}/{len(clips_out)}  fail={failed}  med={summary['median_ms']:5.0f}ms  "
            f"W/L/T={summary['vs_ref']['wins']}/{summary['vs_ref']['losses']}/{summary['vs_ref']['ties']}"
        )

    report = {"split": split, "reference": ref_name, "results": results}
    if out_path is not None:
        out = Path(out_path).expanduser().resolve()
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        log(f"Saved evaluation report to {out}")
    return report
