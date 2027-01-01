"""Standalone training & evaluation worker speaking the Sayless JSON-lines protocol.

CLI:
  python -m sayless.train_worker \\
    --run <id> \\
    --mode <lora_fast|lora_accurate> \\
    --visual <path> \\
    --adapter <path> \\
    --do <new|continue|score>

All protocol messages are compact JSON lines written exclusively to the original stdout.
All other logs and library output are redirected to stderr.
"""
from __future__ import annotations

import argparse
import errno
import gc
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, TextIO

from . import protocol
from .config import SaylessPaths, ensure_kit_path, get_paths, load_config, resolve_checkpoint_path
from .data import TRAIN_SPLITS, collect_training_sources
from .eval import run_eval
from .train import TrainingStopped, run_training
from .verdict import DEFAULT_MIN_SENTENCES, VerdictResult, compute_verdict


def _ensure_homebrew_path() -> None:
    """Ensure Homebrew binaries (notably `ffmpeg`) are reachable when launched from Finder."""
    current = os.environ.get("PATH", "")
    parts = [p for p in current.split(os.pathsep) if p]
    prepend = [p for p in ("/opt/homebrew/bin", "/usr/local/bin") if p not in parts]
    if prepend:
        os.environ["PATH"] = os.pathsep.join(prepend + parts)


def _atomic_write_json(data: dict[str, Any], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def _read_json_safe(path: Path) -> dict[str, Any] | None:
    if not path.exists():
        return None
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
        return obj if isinstance(obj, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def _resolve_optional_path(raw: str | None, paths: SaylessPaths) -> Path | None:
    return resolve_checkpoint_path(raw, paths)


def _format_error(exc: Exception) -> str:
    if isinstance(exc, OSError) and exc.errno == errno.ENOSPC:
        return "Your Mac is out of disk space. Free up space and try again."
    return str(exc) or exc.__class__.__name__


def _start_stdin_listener(
    pause_event: threading.Event,
    stop_event: threading.Event,
    stream: TextIO,
) -> threading.Thread:
    def _loop() -> None:
        try:
            for raw in stream:
                line = raw.strip()
                if not line:
                    continue
                try:
                    msg = protocol.decode_message(line)
                except (ValueError, json.JSONDecodeError):
                    continue
                msg_type = msg.get("type")
                if msg_type == "pause":
                    pause_event.set()
                elif msg_type == "resume":
                    pause_event.clear()
                elif msg_type == "stop":
                    stop_event.set()
                    pause_event.clear()
                    return
        except Exception:
            return

    t = threading.Thread(target=_loop, name="trainer-stdin", daemon=True)
    t.start()
    return t


def _start_caffeinate() -> subprocess.Popen | None:
    if sys.platform != "darwin":
        return None
    try:
        return subprocess.Popen(
            ["caffeinate", "-i", "-w", str(os.getpid())],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except OSError:
        return None


def _stop_caffeinate(proc: subprocess.Popen | None) -> None:
    if proc is None:
        return
    try:
        proc.terminate()
        proc.wait(timeout=2.0)
    except subprocess.TimeoutExpired:
        proc.kill()
    except OSError:
        pass


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Sayless background training & scoring worker.")
    parser.add_argument("--run", required=True, help="Run ID under SAYLESS_HOME/runs/<id>.")
    parser.add_argument("--mode", choices=["lora_fast", "lora_accurate"], default="lora_fast")
    parser.add_argument("--visual", default=None, help="Path to active visual checkpoint.")
    parser.add_argument("--adapter", default=None, help="Path to active adapter checkpoint (or 'none').")
    parser.add_argument("--do", dest="action", choices=["new", "continue", "score"], default="new")
    parser.add_argument("--epochs", type=int, default=3)
    parser.add_argument("--batch-size", type=int, default=4)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--device", choices=["auto", "mps", "cpu"], default="auto")
    return parser


def run_worker(
    args: argparse.Namespace,
    *,
    paths: SaylessPaths | None = None,
    protocol_out: TextIO | None = None,
    stdin_stream: TextIO | None = None,
) -> int:
    _ensure_homebrew_path()
    p = ensure_kit_path(paths or get_paths())
    cfg = load_config(p)

    out_stream = protocol_out or sys.stdout
    in_stream = stdin_stream or sys.stdin
    emit_lock = threading.Lock()

    def emit(msg_type: str, **fields: Any) -> None:
        with emit_lock:
            protocol.send_message(msg_type, stream=out_stream, **fields)

    def log_err(msg: str) -> None:
        print(msg, file=sys.stderr, flush=True)

    pause_event = threading.Event()
    stop_event = threading.Event()
    _start_stdin_listener(pause_event, stop_event, in_stream)

    visual_path = _resolve_optional_path(args.visual, p) or cfg.resolved_visual(p)
    if args.adapter is None:
        adapter_path = cfg.resolved_adapter(p, args.mode)
    else:
        adapter_path = _resolve_optional_path(args.adapter, p)

    run_dir = p.runs_dir / args.run
    epochs = int(args.epochs)
    batch_size = int(args.batch_size)
    seed = int(args.seed)
    device = str(args.device)
    lr: float | None = None
    rounds_done = 0

    def _write_status(state: str, *, r_done: int, r_total: int, why: str | None = None) -> None:
        if not run_dir.exists():
            return
        _atomic_write_json(
            {
                "run": args.run,
                "state": state,
                "rounds_done": r_done,
                "rounds": r_total,
                "why": why,
                "mode": args.mode,
                "visual": str(visual_path),
                "adapter": str(adapter_path) if adapter_path is not None else None,
                "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            },
            run_dir / "status.json",
        )

    caff = _start_caffeinate()
    try:
        collected_for_test = None

        if args.action == "new":
            if run_dir.exists():
                raise FileExistsError(f"Run directory already exists: {run_dir}")
            try:
                collected = collect_training_sources(p, skip_invalid=True, stop_check=stop_event.is_set)
            except InterruptedError:
                raise TrainingStopped(rounds_done=0, rounds=epochs)
            emit("stage", stage="check", recordings=len(collected.samples))
            if collected.skipped_count > 0:
                emit("skipped", count=collected.skipped_count, reasons=collected.skipped_reasons)

            if stop_event.is_set():
                raise TrainingStopped(rounds_done=0, rounds=epochs)

            train_samples = [s for s in collected.samples if s.split in TRAIN_SPLITS]
            if not train_samples:
                raise ValueError("No eligible training recordings found.")
            collected_for_test = collected

            emit("stage", stage="train", recordings=len(train_samples))
            step_times: list[float] = []

            def _progress(rnd: int, total_rounds: int, done: int, of: int, elapsed_step_sec: float) -> None:
                nonlocal rounds_done
                step_times.append(elapsed_step_sec)
                remaining_steps = (total_rounds - rnd) * of + (of - done)
                if len(step_times) < 2:
                    seconds_left = None
                else:
                    avg = sum(step_times) / len(step_times)
                    seconds_left = round(remaining_steps * avg, 1)
                emit(
                    "progress",
                    round=rnd,
                    rounds=total_rounds,
                    done=done,
                    of=of,
                    seconds_left=seconds_left,
                )
                if done == of:
                    rounds_done = rnd

            run_training(
                args.run,
                method="lora",
                init_ckpt=visual_path,
                epochs=epochs,
                batch_size=batch_size,
                seed=seed,
                device=device,
                resume=False,
                prepared_samples=collected.samples,
                report=collected.report,
                run_dir=run_dir,
                progress_cb=_progress,
                pause_event=pause_event,
                stop_event=stop_event,
                paths=p,
                log=log_err,
            )
            rounds_done = epochs

        elif args.action == "continue":
            if not run_dir.exists():
                raise FileNotFoundError(f"Run folder not found for continue: {run_dir}")
            saved_cfg = _read_json_safe(run_dir / "config.json") or {}
            if saved_cfg:
                epochs = int(saved_cfg.get("epochs", epochs))
                batch_size = int(saved_cfg.get("batch_size", batch_size))
                seed = int(saved_cfg.get("seed", seed))
                if saved_cfg.get("device"):
                    device = str(saved_cfg["device"])
                if saved_cfg.get("lr") is not None:
                    lr = float(saved_cfg["lr"])

            frozen_doc = _read_json_safe(run_dir / "frozen_samples.json")
            frozen_count = len(frozen_doc.get("samples", [])) if frozen_doc else 0
            rec_path = run_dir / "recovery.pt"
            if rec_path.exists():
                import torch

                rec = torch.load(rec_path, map_location="cpu", weights_only=False)
                rounds_done = len(rec.get("history") or [])
            emit("stage", stage="check", recordings=frozen_count)

            if stop_event.is_set():
                raise TrainingStopped(rounds_done=rounds_done, rounds=epochs)

            emit("stage", stage="train", recordings=frozen_count)
            step_times = []

            def _progress_cont(rnd: int, total_rounds: int, done: int, of: int, elapsed_step_sec: float) -> None:
                nonlocal rounds_done
                step_times.append(elapsed_step_sec)
                remaining_steps = (total_rounds - rnd) * of + (of - done)
                if len(step_times) < 2:
                    seconds_left = None
                else:
                    avg = sum(step_times) / len(step_times)
                    seconds_left = round(remaining_steps * avg, 1)
                emit(
                    "progress",
                    round=rnd,
                    rounds=total_rounds,
                    done=done,
                    of=of,
                    seconds_left=seconds_left,
                )
                if done == of:
                    rounds_done = rnd

            run_training(
                args.run,
                method="lora",
                init_ckpt=visual_path,
                epochs=epochs,
                lr=lr,
                batch_size=batch_size,
                seed=seed,
                device=device,
                resume=True,
                run_dir=run_dir,
                progress_cb=_progress_cont,
                pause_event=pause_event,
                stop_event=stop_event,
                paths=p,
                log=log_err,
            )
            rounds_done = epochs

        # Stage `test`: runs for `new`, `continue`, AND `score`
        gc.collect()
        try:
            import torch

            if torch.backends.mps.is_available():
                torch.mps.empty_cache()
        except Exception:
            pass
        new_ckpt = run_dir / "checkpoint.pt"
        if not new_ckpt.exists():
            raise FileNotFoundError(f"Trained checkpoint not found for run {args.run!r}: {new_ckpt}")

        if collected_for_test is None:
            collected_for_test = collect_training_sources(p, skip_invalid=True)

        dev_samples = [s for s in collected_for_test.samples if s.split == "dev"]
        emit("stage", stage="test", recordings=len(dev_samples))

        if stop_event.is_set():
            raise TrainingStopped(rounds_done=epochs, rounds=epochs)

        if len(dev_samples) < DEFAULT_MIN_SENTENCES:
            verdict_res = VerdictResult(
                verdict="untested",
                sentences=len(dev_samples),
                words=0,
                wrong_now=0,
                wrong_new=0,
                perfect_now=0,
                perfect_new=0,
                total_gain=0,
                luck=1.0,
            )
        else:
            eval_report = run_eval(
                split="dev",
                candidates=[
                    ("now", visual_path, adapter_path),
                    ("new", visual_path, new_ckpt),
                ],
                eval_samples=dev_samples,
                profile_name=args.mode,
                visual_ckpt=visual_path,
                allow_reserved_in_eval=False,
                paths=p,
                log=log_err,
            )
            now_items = eval_report["results"]["now"]["items"]
            new_items = eval_report["results"]["new"]["items"]
            wrong_now_seq = [int(it["edits"]) for it in now_items]
            wrong_new_seq = [int(it["edits"]) for it in new_items]
            words_seq = [int(it["words"]) for it in now_items]
            verdict_res = compute_verdict(wrong_now_seq, wrong_new_seq, words_seq)

        result_payload = {
            **verdict_res.to_protocol_fields(args.run),
            "total_gain": verdict_res.total_gain,
            "luck": verdict_res.luck,
            "mode": args.mode,
            "visual": str(visual_path),
            "adapter_now": str(adapter_path) if adapter_path is not None else None,
            "adapter_new": str(new_ckpt),
            "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        _atomic_write_json(result_payload, run_dir / "result.json")
        _write_status("finished", r_done=epochs, r_total=epochs, why=None)
        emit("result", **verdict_res.to_protocol_fields(args.run))
        return 0

    except TrainingStopped as exc:
        _write_status("stopped", r_done=exc.rounds_done, r_total=exc.rounds, why=exc.why)
        emit("stopped", run=args.run, rounds_done=exc.rounds_done, rounds=exc.rounds, why=exc.why)
        return 0
    except Exception as exc:
        why = _format_error(exc)
        log_err(f"train_worker failed: {why}")
        _write_status("failed", r_done=rounds_done, r_total=epochs, why=why)
        emit("failed", run=args.run, rounds_done=rounds_done, rounds=epochs, why=why)
        return 1
    finally:
        _stop_caffeinate(caff)


def _isolate_stdout() -> TextIO:
    """Redirect OS fd 1 and sys.stdout to stderr; return a private handle to original stdout."""
    orig_fd = os.dup(1)
    os.dup2(2, 1)
    json_out = os.fdopen(orig_fd, "w", encoding="utf-8", buffering=1)
    sys.stdout = sys.stderr
    return json_out


def main(argv: list[str] | None = None) -> int:
    os.environ.setdefault("GLOG_minloglevel", "2")
    os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")
    protocol_out = _isolate_stdout()
    parser = build_parser()
    args = parser.parse_args(argv)
    return run_worker(args, protocol_out=protocol_out, stdin_stream=sys.stdin)


if __name__ == "__main__":
    raise SystemExit(main())
