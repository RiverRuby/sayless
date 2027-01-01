"""Paired evaluation harness for Sayless checkpoints on held-out dev/test splits."""
from __future__ import annotations

import gc
import json
import statistics
from pathlib import Path
from typing import Iterable

from .config import SaylessPaths, ensure_kit_path, get_paths, load_all_reserved_hashes, load_config
from .data import Sample, is_sealed_sentence, load_all_sources, validate_dataset
from .engine import DecodeProfile, PROFILES, SaylessEngine, sha256_file


def _profile_for_mode(profile_name: str | None, *, use_lora: bool, fallback: str) -> DecodeProfile:
    base_name = profile_name or fallback
    if base_name not in PROFILES:
        raise ValueError(f"Unknown decode profile: {base_name!r}")
    base = PROFILES[base_name]
    if base.use_lora == use_lora:
        return base
    return DecodeProfile(**{**base.__dict__, "use_lora": use_lora})


def _find_parent_visual(payload: dict, paths: SaylessPaths, preferred_visual: Path | None = None) -> Path:
    expected_sha = payload.get("parent_sha256") or payload.get("base")
    candidates: list[Path] = []
    if preferred_visual is not None:
        candidates.append(Path(preferred_visual).expanduser().resolve())
    cfg = load_config(paths)
    candidates.append(cfg.resolved_visual(paths))
    candidates.append(paths.default_visual_ckpt)
    if paths.runs_dir.exists():
        for ckpt in sorted(paths.runs_dir.glob("*/checkpoint.pt")):
            candidates.append(ckpt.resolve())

    seen: set[Path] = set()
    existing: list[Path] = []
    for c in candidates:
        if c not in seen and c.exists():
            seen.add(c)
            existing.append(c)

    if expected_sha:
        for c in existing:
            if sha256_file(c) == expected_sha:
                return c
        if preferred_visual is not None:
            raise ValueError(
                f"Adapter parent SHA mismatch: expected {str(expected_sha)[:12]}, "
                f"does not match {preferred_visual.name}"
            )
    return existing[0] if existing else paths.default_visual_ckpt


def _resolve_candidate(
    spec: str | tuple[str, Path | None, Path | None],
    paths: SaylessPaths,
    *,
    profile_name: str | None = None,
    visual_ckpt: Path | None = None,
) -> tuple[str, Path | None, Path | None, DecodeProfile]:
    """Resolve candidate labels or explicit `(name, visual_ckpt, adapter_ckpt)` tuples."""
    if isinstance(spec, tuple):
        name, vis, adp = spec
        prof = _profile_for_mode(
            profile_name,
            use_lora=(adp is not None),
            fallback="lora_accurate" if adp is not None else "standard",
        )
        return name, vis, adp, prof

    if spec == "base":
        base_prof = PROFILES[profile_name] if profile_name in PROFILES else PROFILES["lora_accurate"]
        return spec, None, None, DecodeProfile(**{**base_prof.__dict__, "name": "base", "use_lora": False})
    if spec in ("visual-95", "standard"):
        vis = Path(visual_ckpt).expanduser().resolve() if visual_ckpt else paths.default_visual_ckpt
        return spec, vis, None, _profile_for_mode(profile_name, use_lora=False, fallback="standard")
    if spec in ("lora", "lora_accurate"):
        vis = Path(visual_ckpt).expanduser().resolve() if visual_ckpt else paths.default_visual_ckpt
        return spec, vis, paths.default_lora_ckpt, _profile_for_mode(profile_name, use_lora=True, fallback="lora_accurate")
    if spec == "lora_fast":
        vis = Path(visual_ckpt).expanduser().resolve() if visual_ckpt else paths.default_visual_ckpt
        return spec, vis, paths.default_lora_ckpt, _profile_for_mode(profile_name, use_lora=True, fallback="lora_fast")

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
        parent = _find_parent_visual(payload, paths, preferred_visual=visual_ckpt)
        return spec, parent, cand_path, _profile_for_mode(profile_name, use_lora=True, fallback="lora_accurate")
    return spec, cand_path, None, _profile_for_mode(profile_name, use_lora=False, fallback="standard")


def _p90(values: list[float]) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    idx = min(len(s) - 1, int(round(0.9 * (len(s) - 1))))
    return round(s[idx], 1)


def run_eval(
    *,
    split: str = "dev",
    candidates: Iterable[str | tuple[str, Path | None, Path | None]] = ("visual-95", "lora_accurate", "lora_fast"),
    sheets: Iterable[Path] = (),
    zips: Iterable[Path] = (),
    reader_manifest: Path | None = None,
    eval_samples: list[Sample] | None = None,
    profile_name: str | None = None,
    visual_ckpt: Path | None = None,
    allow_reserved_in_eval: bool = False,
    out_path: Path | None = None,
    paths: SaylessPaths | None = None,
    log=print,
) -> dict:
    p = ensure_kit_path(paths or get_paths())
    from silentdict.text import wer

    reserved = load_all_reserved_hashes(p)
    if eval_samples is not None:
        filtered = (
            [s for s in eval_samples if not is_sealed_sentence(s.text, reserved)]
            if not allow_reserved_in_eval
            else list(eval_samples)
        )
        validate_dataset(filtered, reserved_hashes=reserved, allow_reserved_in_eval=allow_reserved_in_eval, paths=p)
        selected_samples = filtered
    else:
        all_samples = load_all_sources(
            sheets=sheets,
            zips=zips,
            reader_manifest=reader_manifest,
            paths=p,
        )
        if not allow_reserved_in_eval:
            all_samples = [s for s in all_samples if not is_sealed_sentence(s.text, reserved)]
        validate_dataset(all_samples, reserved_hashes=reserved, allow_reserved_in_eval=allow_reserved_in_eval, paths=p)
        selected_samples = [s for s in all_samples if s.split == split]

    if not selected_samples:
        raise ValueError(f"No approved samples found for split {split!r}")

    held_out = tuple(sorted(set().union(*(s.keys for s in selected_samples))))
    cand_list = list(candidates)
    results: dict[str, dict] = {}
    ref_edits: list[int] | None = None
    ref_name: str | None = None

    for spec in cand_list:
        name, cand_visual, adapter_ckpt, prof = _resolve_candidate(
            spec,
            p,
            profile_name=profile_name,
            visual_ckpt=visual_ckpt,
        )
        if ref_name is None:
            ref_name = name
        engine = SaylessEngine(
            prof,
            paths=p,
            visual_ckpt=cand_visual if cand_visual is not None else Path("/__no_visual__"),
            adapter_ckpt=adapter_ckpt,
            held_out_keys=held_out,
        )
        # Ensure `base` truly skips visual-95 if path sentinel was used.
        if cand_visual is None:
            engine.visual_ckpt = None

        clips_out = []
        latencies = []
        enc_ms_all, dec_ms_all, rank_ms_all = [], [], []
        edits_seq = []
        failed = 0
        for s in selected_samples:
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
        gc.collect()
        try:
            import torch

            if torch.backends.mps.is_available():
                torch.mps.empty_cache()
        except Exception:
            pass

        total_edits = sum(c["edits"] for c in clips_out)
        total_words = sum(c["words"] for c in clips_out)
        exact = sum(1 for c in clips_out if c["edits"] == 0)
        summary = {
            "candidate": name,
            "profile": prof.name,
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
