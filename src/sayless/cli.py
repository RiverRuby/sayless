"""Command-line entry point for Sayless (`sayless`)."""
from __future__ import annotations

import argparse
import json
import queue
import sys
import time
from pathlib import Path

from .config import (
    VALID_HOTKEYS,
    VALID_PROFILES,
    ensure_kit_path,
    get_paths,
    load_config,
    save_config,
)


def _cmd_bench(args) -> int:
    from .bench import run_benchmark

    run_benchmark(quick=args.quick)
    return 0


def _cmd_validate(args) -> int:
    from .data import load_all_sources, validate_dataset

    paths = get_paths()
    corr = paths.corrections_manifest if args.corrections else None
    samples = load_all_sources(sheets=args.sheets, zips=args.zips, corrections_manifest=corr, paths=paths)
    report = validate_dataset(samples)
    summary = {k: v for k, v in report.to_dict().items() if k != "samples"}
    print(json.dumps(summary, indent=2))
    return 0


def _cmd_train(args) -> int:
    from .train import run_training

    ckpt = run_training(
        args.run_id,
        method=args.method,
        scope=args.scope,
        init_ckpt=Path(args.init) if args.init else None,
        epochs=args.epochs,
        lr=args.lr,
        batch_size=args.batch_size,
        max_frames=args.max_frames,
        seed=args.seed,
        device=args.device,
        resume=args.resume,
        rank=args.rank,
        alpha=args.alpha,
        sheets=args.sheets,
        zips=args.zips,
        use_corrections=args.corrections,
    )
    print(f"Saved checkpoint: {ckpt}")
    return 0


def _cmd_eval(args) -> int:
    from .eval import run_eval

    run_eval(
        split=args.split,
        candidates=args.candidates,
        sheets=args.sheets,
        zips=args.zips,
        out_path=Path(args.out) if args.out else None,
    )
    return 0


def _cmd_promote(args) -> int:
    import torch

    paths = get_paths()
    target = Path(args.target).expanduser()
    if not target.exists():
        candidate = paths.runs_dir / args.target / "checkpoint.pt"
        if candidate.exists():
            target = candidate
    if not target.exists():
        raise FileNotFoundError(f"Checkpoint or run not found: {args.target}")
    target = target.resolve()
    payload = torch.load(target, map_location="cpu", weights_only=True)
    method = payload.get("method", "visual")

    cfg = load_config(paths)
    if method == "lora":
        cfg.active_adapter = str(target)
    else:
        cfg.active_visual = str(target)
    saved = save_config(cfg, paths)
    print(f"Promoted {method} checkpoint {target} in {saved}")
    return 0


def _cmd_preview(args) -> int:
    paths = ensure_kit_path(get_paths())
    cfg = load_config(paths)
    profile = args.profile or cfg.profile
    hotkey = args.key or cfg.hotkey

    from .engine import SaylessEngine

    print(f"Loading Sayless engine ({profile})...", flush=True)
    engine = SaylessEngine(
        profile,
        paths=paths,
        visual_ckpt=cfg.resolved_visual(paths),
        adapter_ckpt=cfg.resolved_adapter(paths, profile),
    )

    if args.replay:
        res = engine.transcribe_video(Path(args.replay), args.start, args.end)
        print(res.text)
        print(
            f"Timing: total={res.total_ms:.0f}ms (crop={res.crop_ms:.0f} + "
            f"enc={res.encode_ms:.0f} + dec={res.decode_ms:.0f} + rank={res.rank_ms:.0f})",
            flush=True,
        )
        return 0

    if sys.platform != "darwin":
        raise RuntimeError("Live camera preview requires macOS")

    import objc
    from Foundation import NSDate, NSRunLoop
    from silentdict.capture import CameraEngine
    from silentdict.hotkey import PushToTalk, input_monitoring_allowed
    from silentdict.permissions import ensure_camera_access

    if not ensure_camera_access():
        raise SystemExit("Allow Camera access, then restart.")
    if not input_monitoring_allowed(True):
        raise SystemExit("Allow Input Monitoring, then restart.")

    events: queue.Queue = queue.Queue()
    camera = CameraEngine(
        lambda frames: events.put(("complete", frames)),
        camera_index=cfg.camera_index,
        preroll=cfg.preroll_sec,
        postroll=cfg.postroll_sec,
        max_seconds=12.0,
    )
    camera.full_rate = False
    key = PushToTalk(
        hotkey,
        lambda: events.put(("press", time.monotonic())),
        lambda cancel: events.put(("release", cancel)),
    )
    state = "idle"
    released_at: float | None = None

    camera.start()
    try:
        if not camera.ready.wait(15) or camera.error:
            raise SystemExit(camera.error or "Camera timeout")
        key.start()
        if not key.started.wait(5) or key.error:
            raise SystemExit(key.error or "Keyboard unavailable")
        label = hotkey.replace("_", " ").title()
        print(f"Ready ({profile}). Hold {label}, mouth a phrase, release. Ctrl-C stops.", flush=True)
        while camera.is_alive() and key.is_alive():
            with objc.autorelease_pool():
                NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(0.01))
                try:
                    action, data = events.get(timeout=0.04)
                except queue.Empty:
                    continue
                if action == "press" and state == "idle" and (time.monotonic() - data) < 0.25:
                    camera.start_segment()
                    state = "recording"
                    print("Recording...", flush=True)
                elif action == "release" and state == "recording":
                    if data:
                        camera.cancel_segment()
                        state = "idle"
                        released_at = None
                    else:
                        released_at = time.perf_counter()
                        camera.stop_segment()
                        state = "processing"
                elif action == "complete":
                    if state == "processing":
                        try:
                            res = engine.transcribe(data)
                            e2e_ms = (time.perf_counter() - released_at) * 1000.0 if released_at else res.total_ms
                            print(res.text, flush=True)
                            print(
                                f"  e2e={e2e_ms:.0f}ms | decode={res.total_ms:.0f}ms "
                                f"(crop={res.crop_ms:.0f} enc={res.encode_ms:.0f} "
                                f"dec={res.decode_ms:.0f} rank={res.rank_ms:.0f})",
                                flush=True,
                            )
                        except ValueError as exc:
                            print(exc, flush=True)
                    state = "idle"
                    released_at = None
    finally:
        key.stop()
        camera.shutdown()
    return 0


def _cmd_app(args) -> int:
    from .app import main as app_main

    argv = ["--self-check"] if args.self_check else []
    return app_main(argv)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="sayless", description="Local silent speech toolkit for Apple Silicon.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_bench = sub.add_parser("bench", help="Run M4 Max decode autoresearch benchmark on public clips.")
    p_bench.add_argument("--quick", action="store_true", help="Run 3 repeats instead of 5.")
    p_bench.set_defaults(func=_cmd_bench)

    p_val = sub.add_parser("validate", help="Validate sheets, compact ZIPs, and HUD correction logs.")
    p_val.add_argument("--sheets", nargs="*", default=[], help="Video CSV files or directories.")
    p_val.add_argument("--zips", nargs="*", default=[], help="Reading-Recorder compact ZIP files.")
    p_val.add_argument("--corrections", action="store_true", help="Include approved Sayless.app correction logs.")
    p_val.set_defaults(func=_cmd_validate)

    p_train = sub.add_parser("train", help="Run portable M4 Max training in an isolated run folder.")
    p_train.add_argument("--run-id", required=True)
    p_train.add_argument("--method", choices=["visual", "lora"], default="lora")
    p_train.add_argument("--scope", choices=["light", "full"], default="light")
    p_train.add_argument("--init", help="Parent or starting visual checkpoint.")
    p_train.add_argument("--epochs", type=int)
    p_train.add_argument("--lr", type=float)
    p_train.add_argument("--batch-size", type=int, default=4)
    p_train.add_argument("--max-frames", type=int, default=240)
    p_train.add_argument("--seed", type=int, default=42)
    p_train.add_argument("--device", choices=["auto", "mps", "cpu"], default="auto")
    p_train.add_argument("--resume", action="store_true")
    p_train.add_argument("--rank", type=int, default=8)
    p_train.add_argument("--alpha", type=float, default=16.0)
    p_train.add_argument("--sheets", nargs="*", default=[])
    p_train.add_argument("--zips", nargs="*", default=[])
    p_train.add_argument("--corrections", action="store_true")
    p_train.set_defaults(func=_cmd_train)

    p_eval = sub.add_parser("eval", help="Paired evaluation on a held-out dev or test split.")
    p_eval.add_argument("--split", choices=["dev", "test"], default="dev")
    p_eval.add_argument("--candidates", nargs="+", default=["visual-95", "lora_accurate", "lora_fast"])
    p_eval.add_argument("--sheets", nargs="*", default=[])
    p_eval.add_argument("--zips", nargs="*", default=[])
    p_eval.add_argument("--out", help="Output JSON report path.")
    p_eval.set_defaults(func=_cmd_eval)

    p_prom = sub.add_parser("promote", help="Promote a validated run checkpoint into config.json.")
    p_prom.add_argument("target", help="Run ID or path to checkpoint.pt.")
    p_prom.set_defaults(func=_cmd_promote)

    p_prev = sub.add_parser("preview", help="Run fast live or replay dictation preview in Terminal.")
    p_prev.add_argument("--profile", choices=VALID_PROFILES)
    p_prev.add_argument("--key", choices=VALID_HOTKEYS)
    p_prev.add_argument("--replay", help="Replay a local video file instead of opening the camera.")
    p_prev.add_argument("--start", type=float, default=0.0)
    p_prev.add_argument("--end", type=float, default=2.73)
    p_prev.set_defaults(func=_cmd_preview)

    p_app = sub.add_parser("app", help="Launch the macOS menu-bar + floating HUD app.")
    p_app.add_argument("--self-check", action="store_true")
    p_app.set_defaults(func=_cmd_app)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
