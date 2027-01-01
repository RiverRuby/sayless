"""Portable macOS / M4 Max trainer for Sayless (visual light/full and encoder LoRA)."""
from __future__ import annotations

import json
import math
import os
import resource
import sys
import tempfile
import threading
import time
import zipfile
from pathlib import Path
from typing import Callable, Iterable

import numpy as np
import torch
from torch import nn
from torch.nn import functional as F

from .config import SaylessPaths, ensure_kit_path, get_paths
from .data import DatasetReport, Sample, TRAIN_SPLITS, _load_npz_clip, load_all_sources, validate_dataset
from .engine import crop_frames_to_clip, read_video_frames, resolve_device, sha256_file, sync_device
from .lora import DEFAULT_LORA_ALPHA, DEFAULT_LORA_RANK, install_lora_trainable, load_visual_checkpoint

TRAINER_VERSION = "sayless-m4-v1"


class TrainingStopped(Exception):
    """Raised cleanly between batches/rounds when a training run is stopped."""

    def __init__(self, rounds_done: int, rounds: int, why: str = "user_stopped"):
        super().__init__(why)
        self.rounds_done = rounds_done
        self.rounds = rounds
        self.why = why


def _check_pause_stop(
    pause_event: threading.Event | None,
    stop_event: threading.Event | None,
    rounds_done: int,
    rounds: int,
) -> None:
    while pause_event is not None and pause_event.is_set():
        if stop_event is not None and stop_event.is_set():
            raise TrainingStopped(rounds_done=rounds_done, rounds=rounds)
        time.sleep(0.05)
    if stop_event is not None and stop_event.is_set():
        raise TrainingStopped(rounds_done=rounds_done, rounds=rounds)


def _save_frozen_samples(samples: list[Sample], manifest_sha256: str, path: Path) -> None:
    payload = {
        "manifest_sha256": manifest_sha256,
        "samples": [
            {
                "sample_id": s.sample_id,
                "split": s.split,
                "session": s.session,
                "text": s.text,
                "source_kind": s.source_kind,
                "label": s.label,
                "keys": sorted(s.keys),
                "frames": s.frames,
                "duration_sec": s.duration_sec,
                "metadata": dict(s.metadata),
            }
            for s in samples
        ],
    }
    _write_json(payload, path)


def _load_frozen_samples(path: Path, paths: SaylessPaths) -> tuple[list[Sample], str]:
    data = json.loads(path.read_text(encoding="utf-8"))
    manifest_sha = str(data["manifest_sha256"])
    out: list[Sample] = []
    for item in data["samples"]:
        source_kind = item["source_kind"]
        label = item["label"]
        meta = dict(item.get("metadata") or {})

        if source_kind == "video":
            vp = Path(meta["path"])
            st = float(meta["start"])
            en = float(meta["end"])

            def _make_vid_loader(p_vid: Path = vp, s_t: float = st, e_t: float = en):
                def _load():
                    frames = read_video_frames(p_vid, s_t, e_t, paths)
                    clip, _, _ = crop_frames_to_clip(frames, paths)
                    return clip

                return _load

            loader = _make_vid_loader()
        elif source_kind == "compact" and meta.get("archive_path") and meta.get("member"):
            arch = Path(meta["archive_path"])
            member = str(meta["member"])

            def _make_zip_loader(zp: Path = arch, mem: str = member, lbl: str = label):
                def _load():
                    with zipfile.ZipFile(zp, "r") as bundle:
                        raw = bundle.read(mem)
                    clip, _, _ = _load_npz_clip(raw, lbl)
                    return clip

                return _load

            loader = _make_zip_loader()
        elif meta.get("clip_path"):
            cp = Path(meta["clip_path"])

            def _make_npz_loader(cpath: Path = cp, lbl: str = label):
                def _load():
                    clip, _, _ = _load_npz_clip(cpath.read_bytes(), lbl)
                    return clip

                return _load

            loader = _make_npz_loader()
        else:
            def _make_missing(lbl: str = label):
                def _load():
                    raise FileNotFoundError(f"Frozen clip source unavailable for {lbl}")

                return _load

            loader = _make_missing()

        out.append(
            Sample(
                sample_id=item["sample_id"],
                split=item["split"],
                session=item["session"],
                text=item["text"],
                source_kind=source_kind,
                label=label,
                keys=frozenset(item["keys"]),
                load_clip=loader,
                frames=item.get("frames"),
                duration_sec=item.get("duration_sec"),
                metadata=meta,
            )
        )
    return out, manifest_sha


def peak_rss_mib() -> float:
    """Return process peak RSS in MiB (macOS reports bytes; Linux reports KiB)."""
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        return round(rss / (1024.0 * 1024.0), 1)
    return round(rss / 1024.0, 1)


def _atomic_torch_save(payload: dict, path: Path, *, replace: bool = True) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        torch.save(payload, tmp_path)
        if replace:
            tmp_path.replace(path)
        else:
            os.link(tmp_path, path)
    finally:
        tmp_path.unlink(missing_ok=True)


def _write_json(data: dict, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def _make_batches(items: list[Sample], order: Iterable[int], max_frames: int, max_items: int) -> list[list[Sample]]:
    batches: list[list[Sample]] = []
    cur: list[Sample] = []
    for idx in order:
        it = items[idx]
        n = max(1, it.frames or 60)
        cur_lens = [max(1, x.frames or 60) for x in cur] + [n]
        if cur and (len(cur_lens) > max_items or sum(cur_lens) > max_frames or max(cur_lens) * len(cur_lens) > max_frames):
            batches.append(cur)
            cur = []
        cur.append(it)
    if cur:
        batches.append(cur)
    return batches


def _restore_rng(torch_state: torch.Tensor, np_state: dict) -> np.random.Generator:
    torch.set_rng_state(torch_state.cpu())
    rng = np.random.default_rng()
    rng.bit_generator.state = np_state
    return rng


def _materialize_clips(samples: list[Sample]) -> list[Sample]:
    """Ensure each sample knows its exact frame count and caches clip in memory for small/medium runs."""
    out = []
    for s in samples:
        clip = s.clip()
        if s.frames is None:
            s.frames = int(len(clip.lip))
        out.append(
            Sample(
                sample_id=s.sample_id,
                split=s.split,
                session=s.session,
                text=s.text,
                source_kind=s.source_kind,
                label=s.label,
                keys=s.keys,
                load_clip=lambda c=clip: c,
                frames=int(len(clip.lip)),
                duration_sec=s.duration_sec,
                metadata=s.metadata,
            )
        )
    return out


def _train_visual(
    samples: list[Sample],
    run_dir: Path,
    *,
    paths: SaylessPaths,
    scope: str,
    init_ckpt: Path | None,
    epochs: int,
    lr: float,
    batch_size: int,
    max_frames: int,
    seed: int,
    device: str,
    resume: bool,
    identity: dict,
    training_keys: list[str],
    manifest_sha: str,
    base_sha: str,
    parent_sha: str | None,
    progress_cb: Callable[[int, int, int, int, float], None] | None = None,
    pause_event: threading.Event | None = None,
    stop_event: threading.Event | None = None,
    log=print,
) -> Path:
    ensure_kit_path(paths)
    from silentdict.train import FlareBackend, freeze_batchnorm

    dev = torch.device(resolve_device(device))
    backend = FlareBackend()
    model = backend.model(dev)
    if init_ckpt is not None:
        state = torch.load(init_ckpt, map_location="cpu", weights_only=True)
        weights = state["weights"] if "weights" in state else state
        model.load_state_dict({k: v.float() if v.is_floating_point() else v for k, v in weights.items()}, strict=False)
    labels = backend.labels(samples)

    names: list[str] = []
    params: list[nn.Parameter] = []
    for n, p in model.named_parameters():
        use = backend.trainable(n, scope)
        p.requires_grad_(use)
        if use:
            names.append(n)
            params.append(p)
    trained_set = set(names)

    opt = torch.optim.AdamW(params, lr=lr, weight_decay=0.01)
    steps_per_epoch = max(1, len(_make_batches(samples, range(len(samples)), max_frames, batch_size)))
    total_steps = epochs * steps_per_epoch
    warm_steps = max(1, int(0.1 * total_steps))
    sched = torch.optim.lr_scheduler.LambdaLR(
        opt,
        lambda s: min(1.0, (s + 1) / warm_steps) * 0.5 * (1.0 + math.cos(math.pi * min(1.0, s / max(1, total_steps)))),
    )

    torch.manual_seed(seed)
    rng = np.random.default_rng(seed)
    history: list[dict] = []
    best_state: dict | None = None
    best_loss = float("inf")
    recovery_path = run_dir / "recovery.pt"

    if resume:
        if not recovery_path.exists():
            raise FileNotFoundError(f"Cannot resume: {recovery_path} not found")
        rec = torch.load(recovery_path, map_location="cpu", weights_only=False)
        if rec.get("identity") != identity:
            raise ValueError("Recovery identity mismatch: config or dataset changed since the interrupted run")
        model.load_state_dict(rec["state"], strict=False)
        opt.load_state_dict(rec["opt"])
        sched.load_state_dict(rec["sched"])
        rng = _restore_rng(rec["torch_rng"], rec["np_rng"])
        history = rec["history"]
        best_state = rec["best_state"]
        best_loss = rec["best_loss"]
        log(f"Resumed visual ({scope}) run at epoch {len(history) + 1}/{epochs}")

    t_run = time.perf_counter()
    for epoch in range(len(history) + 1, epochs + 1):
        t0 = time.perf_counter()
        model.train()
        freeze_batchnorm(model)
        order = rng.permutation(len(samples))
        batches = _make_batches(samples, order, max_frames, batch_size)
        total_batches = max(1, len(batches))
        losses: list[float] = []
        for batch_idx, batch in enumerate(batches, start=1):
            _check_pause_stop(pause_event, stop_event, len(history), epochs)
            t_step = time.perf_counter()
            loss = backend.loss(model, batch, labels, dev, rng)
            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params, 5.0)
            opt.step()
            sched.step()
            losses.append(float(loss.detach().item()))
            del loss
            if progress_cb is not None:
                sync_device(dev)
                progress_cb(epoch, epochs, batch_idx, total_batches, time.perf_counter() - t_step)
        sync_device(dev)
        if dev.type == "mps":
            torch.mps.empty_cache()

        mean_loss = float(np.mean(losses))
        if not math.isfinite(mean_loss):
            raise ValueError(f"Non-finite training loss at epoch {epoch}")
        state = {
            k: v.detach().to("cpu", copy=True)
            for k, v in model.state_dict().items()
            if k in trained_set or scope == "full"
        }
        entry = {
            "epoch": epoch,
            "loss": round(mean_loss, 6),
            "steps": len(losses),
            "seconds": round(time.perf_counter() - t0, 2),
            "peak_rss_mib": peak_rss_mib(),
        }
        history.append(entry)
        if mean_loss < best_loss:
            best_loss = mean_loss
            best_state = state
        _atomic_torch_save(
            {
                "identity": identity,
                "state": state,
                "opt": opt.state_dict(),
                "sched": sched.state_dict(),
                "np_rng": rng.bit_generator.state,
                "torch_rng": torch.get_rng_state(),
                "history": history,
                "best_state": best_state,
                "best_loss": best_loss,
            },
            recovery_path,
            replace=True,
        )
        log(f"  epoch {epoch:2d}/{epochs}  loss={mean_loss:.4f}  steps={len(losses)}  {entry['seconds']}s  rss={entry['peak_rss_mib']} MiB")
        if stop_event is not None and stop_event.is_set():
            raise TrainingStopped(rounds_done=len(history), rounds=epochs)

    assert best_state is not None
    ckpt_path = run_dir / "checkpoint.pt"
    ckpt_payload = {
        "version": TRAINER_VERSION,
        "method": "visual",
        "scope": scope,
        "base_sha256": base_sha,
        "parent_sha256": parent_sha,
        "manifest_sha256": manifest_sha,
        "training_keys": training_keys,
        "weights": best_state,
        "history": history,
    }
    _atomic_torch_save(ckpt_payload, ckpt_path, replace=True)
    ckpt_sha = sha256_file(ckpt_path)
    (run_dir / "checkpoint.pt.sha256").write_text(f"{ckpt_sha}  checkpoint.pt\n", encoding="utf-8")
    _write_json(
        {
            "method": "visual",
            "scope": scope,
            "device": str(dev),
            "elapsed_sec": round(time.perf_counter() - t_run, 2),
            "peak_rss_mib": peak_rss_mib(),
            "best_loss": round(best_loss, 6),
            "checkpoint_sha256": ckpt_sha,
            "parameters_trained": sum(p.numel() for p in params),
            "history": history,
        },
        run_dir / "metrics.json",
    )
    return ckpt_path


def _train_lora(
    samples: list[Sample],
    run_dir: Path,
    *,
    paths: SaylessPaths,
    parent_ckpt: Path,
    epochs: int,
    lr: float,
    grad_accum: int,
    weight_decay: float,
    clip_norm: float,
    rank: int,
    alpha: float,
    seed: int,
    device: str,
    resume: bool,
    identity: dict,
    training_keys: list[str],
    manifest_sha: str,
    base_sha: str,
    parent_sha: str,
    progress_cb: Callable[[int, int, int, int, float], None] | None = None,
    pause_event: threading.Event | None = None,
    stop_event: threading.Event | None = None,
    log=print,
) -> Path:
    ensure_kit_path(paths)
    from silentdict.flare.model import EOS, rotary
    from silentdict.flare.reader import FlareReader, to_tensor

    recovery_path = run_dir / "recovery.pt"
    rec: dict | None = None
    if resume:
        if not recovery_path.exists():
            raise FileNotFoundError(f"Cannot resume: {recovery_path} not found")
        rec = torch.load(recovery_path, map_location="cpu", weights_only=False)
        if rec.get("identity") != identity:
            raise ValueError("Recovery identity mismatch: config or dataset changed since the interrupted run")

    dev = torch.device(resolve_device(device))
    reader = FlareReader(device=str(dev), search_device=str(dev), personal=False)
    reader.model.eval().requires_grad_(False)
    load_visual_checkpoint(reader, parent_ckpt)
    reader.model.encoder.to(dev)
    reader.model.decoder.to(dev)

    # Cache pre-layer encoder inputs (`layers[0]` input) so epochs only run the 18 transformer blocks + decoder.
    cache_dir = run_dir / "feature-cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    cached_items: list[tuple[torch.Tensor, list[int]]] = []
    captured: list[torch.Tensor] = []
    hook = reader.model.encoder.layers[0].register_forward_pre_hook(lambda _m, args: captured.append(args[0].detach()))
    initial_rounds_done = len(rec["history"]) if rec is not None else 0
    try:
        with torch.inference_mode():
            for s in samples:
                _check_pause_stop(pause_event, stop_event, initial_rounds_done, epochs)
                f_path = cache_dir / f"{s.sample_id}.pt"
                if f_path.exists():
                    x_cpu = torch.load(f_path, map_location="cpu", weights_only=True)
                else:
                    clip = s.clip()
                    lip_t = to_tensor(clip.lip).to(dev)
                    face_t = to_tensor(clip.face).to(dev) if clip.face is not None else None
                    reader.model.encoder(face_t, lip_t)
                    assert len(captured) == 1
                    x_cpu = captured.pop().to("cpu", dtype=torch.float32).clone()
                    _atomic_torch_save(x_cpu, f_path, replace=True)
                labels = reader.tok.encode(s.text)
                cached_items.append((x_cpu, labels))
    finally:
        hook.remove()
    log(f"Cached pre-layer encoder features for {len(cached_items)} clips in {cache_dir}")

    torch.manual_seed(seed)
    rng = np.random.default_rng(seed)
    trainable = install_lora_trainable(reader.model.encoder, r=rank, alpha=alpha)
    params = list(trainable.values())
    optimizer = torch.optim.AdamW(params, lr=lr, weight_decay=weight_decay)

    history: list[dict] = []
    best_weights: dict[str, torch.Tensor] | None = None
    best_loss = float("inf")

    if resume:
        assert rec is not None
        with torch.no_grad():
            for name, param in trainable.items():
                param.copy_(rec["weights"][name].to(param.device))
        optimizer.load_state_dict(rec["opt"])
        rng = _restore_rng(rec["torch_rng"], rec["np_rng"])
        history = rec["history"]
        best_weights = rec["best_weights"]
        best_loss = rec["best_loss"]
        log(f"Resumed LoRA run at epoch {len(history) + 1}/{epochs}")

    def forward_tail(x_in: torch.Tensor) -> torch.Tensor:
        x = x_in
        cos, sin = rotary(x.size(1), x.device, x.dtype)
        for layer in reader.model.encoder.layers:
            x = layer(x, cos, sin)
        return x

    step_size = max(1, grad_accum)
    t_run = time.perf_counter()
    for epoch in range(len(history) + 1, epochs + 1):
        t0 = time.perf_counter()
        order = rng.permutation(len(cached_items))
        total_batches = max(1, (len(order) + step_size - 1) // step_size)
        losses: list[float] = []
        for batch_idx, offset in enumerate(range(0, len(order), step_size), start=1):
            _check_pause_stop(pause_event, stop_event, len(history), epochs)
            t_step = time.perf_counter()
            group = order[offset : offset + step_size]
            optimizer.zero_grad(set_to_none=True)
            for idx in group:
                x_cpu, tok_labels = cached_items[idx]
                x_dev = x_cpu.to(dev)
                encoded = forward_tail(x_dev)
                prefix = torch.tensor([[EOS] + tok_labels], device=dev, dtype=torch.long)
                target = torch.tensor(tok_labels + [EOS], device=dev, dtype=torch.long)
                logits = reader.model.decoder(prefix, encoded)[0]
                loss = F.cross_entropy(logits, target)
                losses.append(float(loss.detach().item()))
                (loss / len(group)).backward()
            torch.nn.utils.clip_grad_norm_(params, clip_norm, error_if_nonfinite=True)
            optimizer.step()
            if progress_cb is not None:
                sync_device(dev)
                progress_cb(epoch, epochs, batch_idx, total_batches, time.perf_counter() - t_step)
        sync_device(dev)
        if dev.type == "mps":
            torch.mps.empty_cache()

        mean_loss = float(np.mean(losses))
        if not math.isfinite(mean_loss):
            raise ValueError(f"Non-finite LoRA loss at epoch {epoch}")
        weights_cpu = {k: v.detach().to("cpu", copy=True) for k, v in trainable.items()}
        entry = {
            "epoch": epoch,
            "loss": round(mean_loss, 6),
            "steps": len(losses),
            "seconds": round(time.perf_counter() - t0, 2),
            "peak_rss_mib": peak_rss_mib(),
        }
        history.append(entry)
        if mean_loss < best_loss:
            best_loss = mean_loss
            best_weights = weights_cpu
        _atomic_torch_save(
            {
                "identity": identity,
                "weights": weights_cpu,
                "opt": optimizer.state_dict(),
                "np_rng": rng.bit_generator.state,
                "torch_rng": torch.get_rng_state(),
                "history": history,
                "best_weights": best_weights,
                "best_loss": best_loss,
            },
            recovery_path,
            replace=True,
        )
        log(f"  epoch {epoch:2d}/{epochs}  loss={mean_loss:.4f}  clips={len(losses)}  {entry['seconds']}s  rss={entry['peak_rss_mib']} MiB")
        if stop_event is not None and stop_event.is_set():
            raise TrainingStopped(rounds_done=len(history), rounds=epochs)

    assert best_weights is not None
    ckpt_path = run_dir / "checkpoint.pt"
    ckpt_payload = {
        "version": TRAINER_VERSION,
        "method": "lora",
        "base": parent_sha,
        "base_sha256": base_sha,
        "parent_sha256": parent_sha,
        "manifest_sha256": manifest_sha,
        "settings": {"r": rank, "alpha": alpha, "epochs": epochs, "lr": lr, "grad_accum": grad_accum, "seed": seed},
        "keys": training_keys,
        "training_keys": training_keys,
        "weights": best_weights,
        "history": history,
    }
    _atomic_torch_save(ckpt_payload, ckpt_path, replace=True)
    ckpt_sha = sha256_file(ckpt_path)
    (run_dir / "checkpoint.pt.sha256").write_text(f"{ckpt_sha}  checkpoint.pt\n", encoding="utf-8")
    _write_json(
        {
            "method": "lora",
            "device": str(dev),
            "elapsed_sec": round(time.perf_counter() - t_run, 2),
            "peak_rss_mib": peak_rss_mib(),
            "best_loss": round(best_loss, 6),
            "checkpoint_sha256": ckpt_sha,
            "parameters_trained": sum(p.numel() for p in params),
            "history": history,
        },
        run_dir / "metrics.json",
    )
    return ckpt_path


def run_training(
    run_id: str,
    *,
    method: str = "lora",
    scope: str = "light",
    init_ckpt: Path | None = None,
    epochs: int | None = None,
    lr: float | None = None,
    batch_size: int = 4,
    max_frames: int = 240,
    seed: int = 42,
    device: str = "auto",
    resume: bool = False,
    rank: int = DEFAULT_LORA_RANK,
    alpha: float = DEFAULT_LORA_ALPHA,
    sheets: Iterable[Path] = (),
    zips: Iterable[Path] = (),
    use_corrections: bool = False,
    prepared_samples: list[Sample] | None = None,
    report: DatasetReport | None = None,
    run_dir: Path | None = None,
    progress_cb: Callable[[int, int, int, int, float], None] | None = None,
    pause_event: threading.Event | None = None,
    stop_event: threading.Event | None = None,
    paths: SaylessPaths | None = None,
    log=print,
) -> Path:
    """Validate inputs BEFORE creating the run folder, freeze samples, and run visual or LoRA training."""
    p = ensure_kit_path(paths or get_paths())
    p.ensure_dirs()
    target_run_dir = Path(run_dir).expanduser().resolve() if run_dir is not None else (p.runs_dir / run_id)

    if method not in ("visual", "lora"):
        raise ValueError(f"Unsupported method {method!r}; choose 'visual' or 'lora'")
    if method == "visual" and scope not in ("light", "full"):
        raise ValueError(f"Unsupported visual scope {scope!r}; choose 'light' or 'full'")

    if target_run_dir.exists() and not resume:
        raise FileExistsError(f"Run directory already exists: {target_run_dir} (pass --resume or pick a new --run-id)")

    n_epochs = epochs if epochs is not None else (3 if method == "lora" else 10)
    learning_rate = lr if lr is not None else (0.0005 if method == "lora" else (1e-4 if scope == "light" else 2e-5))

    base_sha = sha256_file(p.flare_weights)
    parent_path = Path(init_ckpt).expanduser().resolve() if init_ckpt else (p.default_visual_ckpt if method == "lora" else None)
    parent_sha = sha256_file(parent_path) if parent_path is not None and parent_path.exists() else None
    if method == "lora" and (parent_path is None or not parent_path.exists()):
        raise FileNotFoundError(f"LoRA training requires a parent visual checkpoint (missing {parent_path})")

    frozen_path = target_run_dir / "frozen_samples.json"
    dataset_report = report

    if resume and prepared_samples is None and frozen_path.exists():
        # Resume strictly from the frozen training list saved at run creation time so
        # newly recorded training or test sentences cannot break recovery identity.
        train_samples, manifest_sha = _load_frozen_samples(frozen_path, p)
        if not train_samples:
            raise ValueError("Frozen training sample list is empty")
        if method == "visual":
            train_samples = _materialize_clips(train_samples)
    else:
        if prepared_samples is not None:
            all_samples = list(prepared_samples)
            if dataset_report is None:
                dataset_report = validate_dataset(all_samples, paths=p)
        else:
            corr_manifest = p.corrections_manifest if use_corrections else None
            all_samples = load_all_sources(sheets=sheets, zips=zips, corrections_manifest=corr_manifest, paths=p)
            dataset_report = validate_dataset(all_samples, paths=p)
        train_samples = [s for s in all_samples if s.split in TRAIN_SPLITS]
        if not train_samples:
            raise ValueError("No eligible training samples found (splits: train, silent, archive)")
        train_samples = _materialize_clips(train_samples)
        manifest_sha = dataset_report.manifest_sha256

    training_keys = sorted(set().union(*(s.keys for s in train_samples)))
    cfg = {
        "trainer_version": TRAINER_VERSION,
        "run_id": run_id,
        "method": method,
        "scope": scope if method == "visual" else None,
        "epochs": n_epochs,
        "lr": learning_rate,
        "batch_size": batch_size,
        "max_frames": max_frames,
        "seed": seed,
        "device": resolve_device(device),
        "rank": rank if method == "lora" else None,
        "alpha": alpha if method == "lora" else None,
        "base_sha256": base_sha,
        "parent_sha256": parent_sha,
        "manifest_sha256": manifest_sha,
    }
    identity = dict(cfg)

    # Create run directory ONLY AFTER all validation and clip checks succeed.
    target_run_dir.mkdir(parents=True, exist_ok=True)
    if not resume:
        _write_json(cfg, target_run_dir / "config.json")
        if dataset_report is not None:
            _write_json(dataset_report.to_dict(), target_run_dir / "manifest.json")
        _save_frozen_samples(train_samples, manifest_sha, frozen_path)

    log(f"Starting run {run_id!r}: method={method}, clips={len(train_samples)}, epochs={n_epochs}, device={cfg['device']}")
    if method == "visual":
        return _train_visual(
            train_samples,
            target_run_dir,
            paths=p,
            scope=scope,
            init_ckpt=parent_path,
            epochs=n_epochs,
            lr=learning_rate,
            batch_size=batch_size,
            max_frames=max_frames,
            seed=seed,
            device=device,
            resume=resume,
            identity=identity,
            training_keys=training_keys,
            manifest_sha=manifest_sha,
            base_sha=base_sha,
            parent_sha=parent_sha,
            progress_cb=progress_cb,
            pause_event=pause_event,
            stop_event=stop_event,
            log=log,
        )
    assert parent_path is not None and parent_sha is not None
    return _train_lora(
        train_samples,
        target_run_dir,
        paths=p,
        parent_ckpt=parent_path,
        epochs=n_epochs,
        lr=learning_rate,
        grad_accum=batch_size,
        weight_decay=0.03,
        clip_norm=10.0,
        rank=rank,
        alpha=alpha,
        seed=seed,
        device=device,
        resume=resume,
        identity=identity,
        training_keys=training_keys,
        manifest_sha=manifest_sha,
        base_sha=base_sha,
        parent_sha=parent_sha,
        progress_cb=progress_cb,
        pause_event=pause_event,
        stop_event=stop_event,
        log=log,
    )
