"""M4 Max decode latency & parity autoresearch benchmark on public clips only."""
from __future__ import annotations

import copy
import json
import os
import statistics
import time
from pathlib import Path

import numpy as np
import torch

from .config import REPO_ROOT, SaylessPaths, ensure_kit_path, get_paths
from .engine import (
    DecodeProfile,
    FastRanker,
    PROFILES,
    SaylessEngine,
    choose_candidate,
    crop_frames_to_clip,
    read_video_frames,
    sync_device,
)
from .lora import apply_adapter, load_visual_checkpoint

SAMPLE_REF = "I wonder what this is about."


def _stats(values: list[float]) -> dict[str, float]:
    s = sorted(values)
    p90_idx = min(len(s) - 1, int(round(0.9 * (len(s) - 1))))
    return {
        "median": round(statistics.median(s), 2),
        "p90": round(s[p90_idx], 2),
        "min": round(s[0], 2),
        "max": round(s[-1], 2),
    }


def _build_tiled_clip(clip, factor: int):
    from silentdict.roi import Clip

    if factor == 1:
        return clip
    lip = np.concatenate([clip.lip] * factor, axis=0)
    face = np.concatenate([clip.face] * factor, axis=0) if clip.face is not None else None
    return Clip(lip, face)


def _extract_blind_segments(paths: SaylessPaths) -> list[tuple[str, str, object]]:
    """Extract the 10 active face-tracked segments from public review-kit/blind.mp4."""
    blind_mp4 = REPO_ROOT / "Silent-Dictation" / "review-kit" / "blind.mp4"
    answers_path = REPO_ROOT / "Silent-Dictation" / "review-kit" / "answers.json"
    if not blind_mp4.exists() or not answers_path.exists():
        return []
    answers = json.loads(answers_path.read_text(encoding="utf-8"))["video"]
    import cv2
    from silentdict.capture import make_frame
    from silentdict.face import FaceTracker
    from silentdict.roi import MouthCropper, frames_to_clip

    cap = cv2.VideoCapture(str(blind_mp4))
    fps = cap.get(cv2.CAP_PROP_FPS) or 25.0
    tracker = FaceTracker(video_mode=True)
    spans: list[list] = []
    cur: list = []
    miss = 0
    idx = 0
    try:
        while True:
            ok, bgr = cap.read()
            if not ok:
                break
            ts = idx / fps
            idx += 1
            frame = make_frame(bgr, ts, tracker)
            frame.bgr = None
            if frame.obs is not None:
                miss = 0
                cur.append(frame)
            else:
                miss += 1
                if cur and miss >= 3:
                    if len(cur) >= 18:
                        spans.append(cur)
                    cur = []
        if cur and len(cur) >= 18:
            spans.append(cur)
    finally:
        cap.release()
        tracker.close()

    segments = []
    if len(spans) == len(answers):
        for ans, frs in zip(answers, spans):
            try:
                clip = frames_to_clip(frs, MouthCropper(), min_face_ratio=0.85)
                segments.append((ans["tag"], ans["reference"], clip))
            except Exception:
                continue
    return segments


def _time_encoder_config(paths: SaylessPaths, clips: dict[str, object], cfg: dict, warmup: int, repeats: int):
    ensure_kit_path(paths)
    from silentdict.flare.reader import FlareReader

    torch.set_num_threads(cfg["threads"])
    dev = cfg["device"]
    dtype = getattr(torch, cfg["dtype"])
    reader = FlareReader(device=dev, search_device="cpu", personal=False)
    reader.model.eval().requires_grad_(False)
    load_visual_checkpoint(reader, paths.default_visual_ckpt)
    apply_adapter(reader.model.encoder, paths.default_lora_ckpt, merge=cfg["merge_lora"])
    reader.model.encoder.to(device=dev, dtype=dtype)

    from silentdict.flare.reader import to_tensor

    out = {}
    ref_tensor = None
    for name, clip in clips.items():
        lip_t = to_tensor(clip.lip).to(device=dev, dtype=dtype)
        face_t = to_tensor(clip.face).to(device=dev, dtype=dtype) if clip.face is not None else None
        with torch.inference_mode():
            for _ in range(warmup):
                enc = reader.model.encoder(face_t, lip_t)
                sync_device(dev)
            times = []
            for _ in range(repeats):
                t0 = time.perf_counter()
                enc = reader.model.encoder(face_t, lip_t)
                sync_device(dev)
                times.append((time.perf_counter() - t0) * 1000.0)
        enc_cpu = enc.detach().float().cpu()
        finite = bool(torch.isfinite(enc_cpu).all())
        out[name] = {
            "label": cfg["label"],
            "ms": _stats(times),
            "finite": finite,
            "_tensor": enc_cpu if name == "short_2.7s" else None,
        }
        if name == "short_2.7s":
            ref_tensor = enc_cpu
    return out, ref_tensor


def _time_decoder_config(paths: SaylessPaths, enc_short: dict[str, torch.Tensor], cfg: dict, warmup: int, repeats: int):
    ensure_kit_path(paths)
    from silentdict.flare.model import beam_search as stock_bs
    from silentdict.flare.reader import FlareReader
    from .engine import fast_beam_search

    torch.set_num_threads(cfg["threads"])
    dev = cfg["device"]
    dtype = getattr(torch, cfg["dtype"])
    reader = FlareReader(device="cpu", search_device=dev, personal=False)
    reader.model.eval().requires_grad_(False)
    load_visual_checkpoint(reader, paths.default_visual_ckpt)
    reader.model.decoder.to(device=dev, dtype=dtype)
    reader.model.decoder.positions = reader.model.decoder.positions.to(device=dev, dtype=dtype)

    fn = fast_beam_search if cfg["fast_kv"] else stock_bs
    out = {}
    for name, enc_cpu in enc_short.items():
        enc_in = enc_cpu.to(device=dev, dtype=dtype)
        with torch.inference_mode():
            for _ in range(warmup):
                hyps = fn(reader.model.decoder, enc_in, beam=cfg["beam"])
                sync_device(dev)
            times = []
            for _ in range(repeats):
                t0 = time.perf_counter()
                hyps = fn(reader.model.decoder, enc_in, beam=cfg["beam"])
                sync_device(dev)
                times.append((time.perf_counter() - t0) * 1000.0)
        tokens = [h.tokens for h in hyps]
        top1 = reader.tok.decode(hyps[0].tokens) if hyps else ""
        cands = []
        seen = set()
        for h in hyps:
            txt = reader.tok.decode(h.tokens)
            if txt and txt not in seen:
                cands.append((txt, float(h.score)))
                seen.add(txt)
        out[name] = {
            "label": cfg["label"],
            "ms": _stats(times),
            "top1": top1,
            "tokens": tokens,
            "candidates": cands,
        }
    return out


def _time_ranker_config(paths: SaylessPaths, options: list[tuple[str, float]], cfg: dict, warmup: int, repeats: int):
    torch.set_num_threads(cfg["threads"])
    ranker = FastRanker(
        paths.kit_language,
        device=cfg["device"],
        dtype=cfg["dtype"],
        attn_implementation=cfg["attn"],
        prefix_cache=cfg["prefix_cache"],
    )
    texts = [x[0] for x in options[: cfg["max_cands"]] if cfg["max_cands"]] if cfg["max_cands"] else [x[0] for x in options]
    opts_used = options[: len(texts)]
    for _ in range(warmup):
        scores = ranker.logp(texts)
        sync_device(ranker.device)
    times = []
    for _ in range(repeats):
        t0 = time.perf_counter()
        scores = ranker.logp(texts)
        sync_device(ranker.device)
        times.append((time.perf_counter() - t0) * 1000.0)
    finite = all(np.isfinite(scores))
    chosen = choose_candidate(opts_used, scores, 0.075) if finite else "NAN"
    return {
        "label": cfg["label"],
        "ms": _stats(times),
        "scores": [round(s, 5) for s in scores] if finite else [],
        "finite": finite,
        "chosen": chosen,
    }


def _wer_sum(pairs: list[tuple[str, str]]) -> tuple[int, int, int]:
    from silentdict.text import wer

    edits = 0
    words = 0
    exact = 0
    for ref, hyp in pairs:
        e, w = wer(ref, hyp)
        edits += e
        words += w
        if e == 0:
            exact += 1
    return edits, words, exact


def run_benchmark(*, quick: bool = False, paths: SaylessPaths | None = None) -> dict:
    p = ensure_kit_path(paths or get_paths())
    p.ensure_dirs()
    warmup = 1
    repeats = 3 if quick else 5

    print("Preparing public benchmark clips...", flush=True)
    sample_frames = read_video_frames(p.sample_video, 0.0, 2.73, p)
    clip_short, motion, visible = crop_frames_to_clip(sample_frames, p)
    clips = {
        "short_2.7s": clip_short,
        "med_5.5s": _build_tiled_clip(clip_short, 2),
        "long_8.2s": _build_tiled_clip(clip_short, 3),
    }

    # --- A. Encoder sweep ---
    print("\n=== Encoder sweep ===", flush=True)
    enc_configs = [
        {"label": "mps_fp32_hook", "device": "mps", "dtype": "float32", "merge_lora": False, "threads": 4},
        {"label": "mps_fp32_merged", "device": "mps", "dtype": "float32", "merge_lora": True, "threads": 4},
        {"label": "mps_fp16_merged", "device": "mps", "dtype": "float16", "merge_lora": True, "threads": 4},
        {"label": "mps_bf16_merged", "device": "mps", "dtype": "bfloat16", "merge_lora": True, "threads": 4},
        {"label": "cpu_fp32_merged_8t", "device": "cpu", "dtype": "float32", "merge_lora": True, "threads": 8},
    ]
    enc_results = []
    enc_ref = None
    enc_short_map: dict[str, torch.Tensor] = {}
    for cfg in enc_configs:
        try:
            res, ref_t = _time_encoder_config(p, clips, cfg, warmup, repeats)
            if enc_ref is None:
                enc_ref = ref_t
                enc_short_map = {}
            diff = float((ref_t - enc_ref).abs().max()) if ref_t is not None and enc_ref is not None else -1.0
            row = {
                "label": cfg["label"],
                "finite": all(v["finite"] for v in res.values()),
                "max_abs_diff_vs_fp32_hook": round(diff, 6),
                "timings": {k: v["ms"] for k, v in res.items()},
            }
            enc_results.append(row)
            print(
                f"  {cfg['label']:20s}  2.7s={row['timings']['short_2.7s']['median']:6.1f}ms  "
                f"5.5s={row['timings']['med_5.5s']['median']:6.1f}ms  "
                f"8.2s={row['timings']['long_8.2s']['median']:6.1f}ms  diff={diff:.5f}  finite={row['finite']}",
                flush=True,
            )
        except Exception as exc:
            enc_results.append({"label": cfg["label"], "error": str(exc)})
            print(f"  {cfg['label']:20s}  ERROR: {exc}", flush=True)

    # Encode all 3 clip lengths once with baseline fp32 merged encoder for clean decoder sweep.
    from silentdict.flare.reader import FlareReader, to_tensor
    reader_enc = FlareReader(device="mps", search_device="cpu", personal=False)
    reader_enc.model.eval().requires_grad_(False)
    load_visual_checkpoint(reader_enc, p.default_visual_ckpt)
    apply_adapter(reader_enc.model.encoder, p.default_lora_ckpt, merge=True)
    with torch.inference_mode():
        for name, c in clips.items():
            enc_short_map[name] = reader_enc.model.encoder(
                to_tensor(c.face).to("mps"), to_tensor(c.lip).to("mps")
            ).detach().float().cpu()
    del reader_enc

    # --- B. Decoder sweep (CPU vs MPS, stock vs static KV, threads, dtype, beam) ---
    print("\n=== Decoder sweep (CPU vs MPS) ===", flush=True)
    dec_configs = [
        {"label": "cpu_fp32_stock_4t_b10", "device": "cpu", "dtype": "float32", "fast_kv": False, "threads": 4, "beam": 10},
        {"label": "cpu_fp32_static_4t_b10", "device": "cpu", "dtype": "float32", "fast_kv": True, "threads": 4, "beam": 10},
        {"label": "cpu_fp32_static_8t_b10", "device": "cpu", "dtype": "float32", "fast_kv": True, "threads": 8, "beam": 10},
        {"label": "cpu_fp32_static_10t_b10", "device": "cpu", "dtype": "float32", "fast_kv": True, "threads": 10, "beam": 10},
        {"label": "cpu_fp32_static_14t_b10", "device": "cpu", "dtype": "float32", "fast_kv": True, "threads": 14, "beam": 10},
        {"label": "cpu_bf16_static_8t_b10", "device": "cpu", "dtype": "bfloat16", "fast_kv": True, "threads": 8, "beam": 10},
        {"label": "mps_fp32_static_b10", "device": "mps", "dtype": "float32", "fast_kv": True, "threads": 4, "beam": 10},
        {"label": "mps_fp16_static_b10", "device": "mps", "dtype": "float16", "fast_kv": True, "threads": 4, "beam": 10},
        {"label": "mps_bf16_static_b10", "device": "mps", "dtype": "bfloat16", "fast_kv": True, "threads": 4, "beam": 10},
        {"label": "cpu_fp32_static_8t_b6", "device": "cpu", "dtype": "float32", "fast_kv": True, "threads": 8, "beam": 6},
        {"label": "cpu_fp32_static_8t_b4", "device": "cpu", "dtype": "float32", "fast_kv": True, "threads": 8, "beam": 4},
        {"label": "mps_fp16_static_b4", "device": "mps", "dtype": "float16", "fast_kv": True, "threads": 4, "beam": 4},
    ]
    dec_results = []
    ref_tokens_short = None
    ref_cands_short = None
    for cfg in dec_configs:
        try:
            res = _time_decoder_config(p, enc_short_map, cfg, warmup, repeats)
            if ref_tokens_short is None:
                ref_tokens_short = res["short_2.7s"]["tokens"]
                ref_cands_short = res["short_2.7s"]["candidates"]
            exact_match = res["short_2.7s"]["tokens"] == ref_tokens_short
            top1_match = res["short_2.7s"]["top1"] == (ref_cands_short[0][0] if ref_cands_short else "")
            row = {
                "label": cfg["label"],
                "exact_tokens_short": exact_match,
                "top1_match_short": top1_match,
                "top1_short": res["short_2.7s"]["top1"],
                "timings": {k: v["ms"] for k, v in res.items()},
            }
            dec_results.append(row)
            print(
                f"  {cfg['label']:24s}  2.7s={row['timings']['short_2.7s']['median']:6.1f}ms  "
                f"5.5s={row['timings']['med_5.5s']['median']:6.1f}ms  "
                f"8.2s={row['timings']['long_8.2s']['median']:6.1f}ms  "
                f"exact={str(exact_match):5s}  top1={res['short_2.7s']['top1']}",
                flush=True,
            )
        except Exception as exc:
            dec_results.append({"label": cfg["label"], "error": str(exc)})
            print(f"  {cfg['label']:24s}  ERROR: {exc}", flush=True)

    # --- C. Ranker sweep ---
    print("\n=== Qwen Ranker sweep ===", flush=True)
    assert ref_cands_short is not None
    # Ensure we test realistic 10-candidate ranking (sample.mp4 may have <10 distinct strings; pad check with variants).
    rank_opts = list(ref_cands_short)
    if len(rank_opts) < 10:
        for extra in [
            "I WONDER WHAT THIS IS ABOUT",
            "I WONDER WHAT THAT IS ABOUT",
            "I WONDER WHAT IT IS ABOUT",
            "I WONDER WHAT THIS WAS ABOUT",
            "I WANTED WHAT THIS IS ABOUT",
            "I WONDER WHERE THIS IS ABOUT",
            "I WONDER WHAT THIS IS ABOVE",
            "I WONDER WHAT HE IS ABOUT",
            "I WONDER WHAT SHE IS ABOUT",
            "I WONDER WHAT THIS IS ALL ABOUT",
        ]:
            if extra not in {x[0] for x in rank_opts}:
                rank_opts.append((extra, rank_opts[-1][1] - 0.1))
            if len(rank_opts) == 10:
                break

    rank_configs = [
        {"label": "mps_fp32_eager_nocache_10", "device": "mps", "dtype": "float32", "attn": "eager", "prefix_cache": False, "max_cands": None, "threads": 4},
        {"label": "mps_fp16_sdpa_nocache_10", "device": "mps", "dtype": "float16", "attn": "sdpa", "prefix_cache": False, "max_cands": None, "threads": 4},
        {"label": "mps_fp16_sdpa_cache_10", "device": "mps", "dtype": "float16", "attn": "sdpa", "prefix_cache": True, "max_cands": None, "threads": 4},
        {"label": "mps_bf16_sdpa_cache_10", "device": "mps", "dtype": "bfloat16", "attn": "sdpa", "prefix_cache": True, "max_cands": None, "threads": 4},
        {"label": "mps_fp16_sdpa_cache_4", "device": "mps", "dtype": "float16", "attn": "sdpa", "prefix_cache": True, "max_cands": 4, "threads": 4},
        {"label": "cpu_fp32_sdpa_cache_8t_10", "device": "cpu", "dtype": "float32", "attn": "sdpa", "prefix_cache": True, "max_cands": None, "threads": 8},
        {"label": "cpu_bf16_sdpa_cache_8t_10", "device": "cpu", "dtype": "bfloat16", "attn": "sdpa", "prefix_cache": True, "max_cands": None, "threads": 8},
    ]
    rank_results = []
    ref_scores = None
    for cfg in rank_configs:
        try:
            row = _time_ranker_config(p, rank_opts, cfg, warmup, repeats)
            if ref_scores is None:
                ref_scores = row["scores"]
            if row["finite"] and ref_scores:
                max_diff = max(abs(a - b) for a, b in zip(row["scores"], ref_scores[: len(row["scores"])]))
            else:
                max_diff = -1.0
            row["max_score_diff_vs_baseline"] = round(max_diff, 5)
            rank_results.append(row)
            print(
                f"  {cfg['label']:27s}  med={row['ms']['median']:6.1f}ms  p90={row['ms']['p90']:6.1f}ms  "
                f"diff={max_diff:.4f}  finite={row['finite']}  pick={row['chosen']}",
                flush=True,
            )
        except Exception as exc:
            rank_results.append({"label": cfg["label"], "error": str(exc)})
            print(f"  {cfg['label']:27s}  ERROR: {exc}", flush=True)

    # --- D. End-to-end presets + blind.mp4 multi-clip parity ---
    print("\n=== End-to-end presets & blind.mp4 parity ===", flush=True)
    blind_segments = _extract_blind_segments(p)
    print(f"Extracted {len(blind_segments)}/10 public segments from blind.mp4", flush=True)

    preset_results = []
    for preset_name in ("stock_mac_trial", "lora_accurate", "lora_fast", "standard"):
        prof = PROFILES[preset_name]
        eng = SaylessEngine(prof, paths=p)
        # Time short/med/long clips
        per_clip = {}
        for clip_name, clip in clips.items():
            eng.transcribe_clip(clip)  # warmup
            totals, encs, decs, ranks = [], [], [], []
            last_res = None
            for _ in range(repeats):
                last_res = eng.transcribe_clip(clip)
                totals.append(last_res.total_ms)
                encs.append(last_res.encode_ms)
                decs.append(last_res.decode_ms)
                ranks.append(last_res.rank_ms)
            per_clip[clip_name] = {
                "total_ms": _stats(totals),
                "encode_ms": _stats(encs),
                "decode_ms": _stats(decs),
                "rank_ms": _stats(ranks),
                "text": last_res.text if last_res else "",
            }
        blind_summary = None
        if blind_segments:
            pairs = []
            b_times = []
            for tag, ref, seg_clip in blind_segments:
                try:
                    r = eng.transcribe_clip(seg_clip)
                    pairs.append((ref, r.text))
                    b_times.append(r.total_ms)
                except ValueError:
                    pairs.append((ref, ""))
            edits, words, exact = _wer_sum(pairs)
            blind_summary = {
                "clips": len(pairs),
                "edits": edits,
                "words": words,
                "wer_pct": round(100.0 * edits / max(1, words), 2),
                "exact": exact,
                "median_ms": round(statistics.median(b_times), 1) if b_times else 0.0,
                "outputs": [{"tag": t, "ref": ref, "hyp": h} for (t, ref, _), (_, h) in zip(blind_segments, pairs)],
            }
        preset_results.append({
            "profile": preset_name,
            "config": prof.__dict__,
            "clips": per_clip,
            "blind_mp4": blind_summary,
        })
        s = per_clip["short_2.7s"]
        b_str = f"  blind={blind_summary['edits']}/{blind_summary['words']} ({blind_summary['exact']}/{blind_summary['clips']} exact, med {blind_summary['median_ms']}ms)" if blind_summary else ""
        print(
            f"  {preset_name:16s}  2.7s={s['total_ms']['median']:6.1f}ms (enc {s['encode_ms']['median']:.0f} + "
            f"dec {s['decode_ms']['median']:.0f} + rnk {s['rank_ms']['median']:.0f})  "
            f"5.5s={per_clip['med_5.5s']['total_ms']['median']:6.1f}ms  "
            f"8.2s={per_clip['long_8.2s']['total_ms']['median']:6.1f}ms  txt={s['text']!r}{b_str}",
            flush=True,
        )
        del eng

    payload = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "machine": {
            "cpu_count": os.cpu_count(),
            "torch": torch.__version__,
            "mps_available": torch.backends.mps.is_available(),
        },
        "sample_ref": SAMPLE_REF,
        "sample_motion": round(motion, 5),
        "sample_face_fraction": round(visible, 4),
        "warmup": warmup,
        "repeats": repeats,
        "encoder_sweep": enc_results,
        "decoder_sweep": dec_results,
        "ranker_sweep": rank_results,
        "presets": preset_results,
    }
    out_json = p.benchmarks_dir / "decode-bench.json"
    out_json.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    print(f"\nSaved raw results to {out_json}", flush=True)
    return payload
