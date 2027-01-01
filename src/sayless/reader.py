"""Sentence reader, take storage, model switching, and training status bridge."""
from __future__ import annotations

import csv
import io
import json
import shutil
import time
import uuid
import zipfile
from pathlib import Path
from typing import Any

import numpy as np
import torch

from .config import (
    SaylessPaths,
    ensure_kit_path,
    get_paths,
    load_all_reserved_hashes,
    load_config,
    save_config,
)
from .data import (
    ALL_SPLITS,
    TRAIN_SPLITS,
    is_sealed_sentence,
    normalize_text,
    prompt_hash,
)
from .engine import MAX_SECONDS, MIN_FRAMES, crop_frames_to_clip, sha256_file

DEFAULT_TEST_NEEDED = 20
MAX_READER_WORDS = 12
MIN_TAKE_SECONDS = 0.4
MAX_TAKE_FRAMES = 300
MIN_FACE_VISIBLE = 0.85

_VIDEO_SHEET_COLUMNS = frozenset({"approved", "split", "session", "path", "start", "end", "text"})
_CKPT_PROMPT_CACHE: dict[tuple[str, int, int], frozenset[str]] = {}


def reader_dir(paths: SaylessPaths | None = None) -> Path:
    p = paths or get_paths()
    return p.reader_dir


def _atomic_write_json(data: dict[str, Any], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def _load_state(paths: SaylessPaths) -> dict[str, Any]:
    default_state: dict[str, Any] = {
        "place": 0,
        "assignments": {},
        "skipped": {"train": [], "test": []},
    }
    if not paths.reader_state_path.exists():
        return default_state
    try:
        raw = json.loads(paths.reader_state_path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return default_state
    except (OSError, json.JSONDecodeError):
        return default_state
    place = int(raw.get("place") or 0)
    assignments = raw.get("assignments") if isinstance(raw.get("assignments"), dict) else {}
    skipped_raw = raw.get("skipped") if isinstance(raw.get("skipped"), dict) else {}
    skipped = {
        "train": [str(x) for x in skipped_raw.get("train", []) if isinstance(x, str)],
        "test": [str(x) for x in skipped_raw.get("test", []) if isinstance(x, str)],
    }
    return {
        "place": max(0, place),
        "assignments": {str(k): str(v) for k, v in assignments.items()},
        "skipped": skipped,
    }


def _save_state(state: dict[str, Any], paths: SaylessPaths) -> None:
    _atomic_write_json(state, paths.reader_state_path)


def _prompt_lines(paths: SaylessPaths, filename: str) -> list[str]:
    target = paths.kit_sd / "prompts" / filename
    if not target.exists():
        return []
    return [
        line.strip()
        for line in target.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def _interleaved_prompts(paths: SaylessPaths) -> list[str]:
    """Mix everyday sentences (`calibration_en.txt`) and Harvard (`harvard.txt`) 3:2."""
    everyday = _prompt_lines(paths, "calibration_en.txt")
    harvard = _prompt_lines(paths, "harvard.txt")
    mixed: list[str] = []
    i = j = 0
    while i < len(everyday) or j < len(harvard):
        for _ in range(3):
            if i < len(everyday):
                mixed.append(everyday[i])
                i += 1
        for _ in range(2):
            if j < len(harvard):
                mixed.append(harvard[j])
                j += 1
    return mixed


def _sentence_id_for_hash(p_hash: str) -> str:
    return f"p-{p_hash[:12]}"


def _is_under(path: Path, parent: Path) -> bool:
    try:
        path.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def _load_reader_records(manifest_path: Path) -> tuple[list[str], dict[str, dict[str, Any]]]:
    """Return `(ordered_ids, merged_records_by_id)` for `data/reader/manifest.jsonl`."""
    if not manifest_path.exists():
        return [], {}
    order: list[str] = []
    records: dict[str, dict[str, Any]] = {}
    for line_no, raw in enumerate(manifest_path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(rec, dict):
            continue
        rec_id = str(rec.get("id") or f"line-{line_no}")
        if rec_id not in records:
            order.append(rec_id)
            records[rec_id] = dict(rec)
        else:
            records[rec_id].update(rec)
    return order, records


def _scan_recorded_metadata(paths: SaylessPaths) -> tuple[set[str], int, int]:
    """Fast metadata scan returning `(recorded_prompt_hashes, train_count, test_count)`.

    Scans video CSV sheets, deduplicated compact ZIPs, and `data/reader/manifest.jsonl`.
    NEVER loads `data/corrections/`. Skips sealed sentences in all splits.
    """
    ensure_kit_path(paths)
    reserved = load_all_reserved_hashes(paths)
    recorded_hashes: set[str] = set()
    train_count = 0
    test_count = 0

    if paths.data_dir.exists():
        csv_files = sorted(
            f
            for f in paths.data_dir.rglob("*.csv")
            if f.is_file() and not _is_under(f, paths.corrections_dir) and not _is_under(f, paths.reader_dir)
        )
        zip_files = sorted(
            (
                f
                for f in paths.data_dir.rglob("*.zip")
                if f.is_file() and not _is_under(f, paths.corrections_dir) and not _is_under(f, paths.reader_dir)
            ),
            key=lambda f: (f.stat().st_mtime, f.name),
            reverse=True,
        )
    else:
        csv_files = []
        zip_files = []

    # 1. Video sheets
    for sheet in csv_files:
        try:
            with sheet.open(encoding="utf-8-sig", newline="") as f:
                reader = csv.DictReader(f)
                if not _VIDEO_SHEET_COLUMNS.issubset(set(reader.fieldnames or ())):
                    continue
                for row in reader:
                    if (row.get("approved") or "").strip().lower() != "yes":
                        continue
                    raw_text = str(row.get("text") or "")
                    if is_sealed_sentence(raw_text, reserved):
                        continue
                    norm = normalize_text(raw_text)
                    if not norm or any(ch.isdigit() for ch in norm):
                        continue
                    split = (row.get("split") or "").strip().lower()
                    if split not in ALL_SPLITS:
                        continue
                    recorded_hashes.add(prompt_hash(norm))
                    if split in TRAIN_SPLITS:
                        train_count += 1
                    elif split == "dev":
                        test_count += 1
        except (OSError, UnicodeDecodeError, csv.Error):
            continue

    # 2. Compact zips (newest first; deduplicate repeated exports by (split, session, prompt_hash))
    seen_zip_lines: set[tuple[str, str, str]] = set()
    for zp in zip_files:
        this_zip_lines: set[tuple[str, str, str]] = set()
        try:
            with zipfile.ZipFile(zp, "r") as bundle:
                meta = json.loads(bundle.read("manifest.json").decode("utf-8"))
                if meta.get("format") != "v2-face-lip-uint8-25fps":
                    continue
                rows = list(csv.DictReader(io.StringIO(bundle.read("crops.csv").decode("utf-8"))))
                for row in rows:
                    if (row.get("approved") or "").strip().lower() != "yes":
                        continue
                    raw_text = str(row.get("text") or "")
                    if is_sealed_sentence(raw_text, reserved):
                        continue
                    norm = normalize_text(raw_text)
                    if not norm or any(ch.isdigit() for ch in norm):
                        continue
                    split = (row.get("split") or "silent").strip().lower()
                    if split not in ALL_SPLITS:
                        continue
                    p_hash = prompt_hash(norm)
                    session = (row.get("session") or "").strip().casefold()
                    line_key = (split, session, p_hash)
                    if line_key in seen_zip_lines:
                        continue
                    this_zip_lines.add(line_key)
                    recorded_hashes.add(p_hash)
                    if split in TRAIN_SPLITS:
                        train_count += 1
                    elif split == "dev":
                        test_count += 1
        except (OSError, ValueError, KeyError, zipfile.BadZipFile, json.JSONDecodeError):
            continue
        seen_zip_lines.update(this_zip_lines)

    # 3. Reader manifest
    order, records = _load_reader_records(paths.reader_manifest)
    for rec_id in order:
        rec = records[rec_id]
        if not rec.get("approved", False):
            continue
        raw_text = str(rec.get("final_text") or rec.get("text") or "").strip()
        if not raw_text or is_sealed_sentence(raw_text, reserved):
            continue
        norm = normalize_text(raw_text)
        if not norm or any(ch.isdigit() for ch in norm):
            continue
        split = str(rec.get("split") or "train").strip().lower()
        if split not in ALL_SPLITS:
            continue
        recorded_hashes.add(prompt_hash(norm))
        if split in TRAIN_SPLITS:
            train_count += 1
        elif split == "dev":
            test_count += 1

    return recorded_hashes, train_count, test_count


def _extract_ckpt_prompt_hashes(ckpt_path: Path) -> frozenset[str]:
    if not ckpt_path.exists():
        return frozenset()
    st = ckpt_path.stat()
    cache_key = (str(ckpt_path.resolve()), st.st_mtime_ns, st.st_size)
    cached = _CKPT_PROMPT_CACHE.get(cache_key)
    if cached is not None:
        return cached
    try:
        payload = torch.load(ckpt_path, map_location="cpu", weights_only=True)
    except Exception:
        return frozenset()
    out: set[str] = set()
    if isinstance(payload, dict):
        for field_name in ("keys", "training_keys"):
            raw_keys = payload.get(field_name)
            if isinstance(raw_keys, (list, tuple, set, frozenset)):
                for k in raw_keys:
                    if isinstance(k, str) and k.startswith("prompt/"):
                        out.add(k.split("/", 1)[1])
    frozen = frozenset(out)
    _CKPT_PROMPT_CACHE[cache_key] = frozen
    return frozen


def _active_checkpoint_prompt_hashes(paths: SaylessPaths) -> set[str]:
    cfg = load_config(paths)
    candidates: list[Path] = []
    vis = cfg.resolved_visual(paths)
    adp = cfg.resolved_adapter(paths)
    extras = [
        Path(x).expanduser()
        for x in (cfg.active_adapter, cfg.previous_visual, cfg.previous_adapter)
        if x
    ]
    for p in (vis, adp, *extras, paths.default_visual_ckpt, paths.default_lora_ckpt):
        if p is not None and p.exists():
            resolved = p.resolve()
            if resolved not in candidates:
                candidates.append(resolved)
    excluded: set[str] = set()
    for ckpt in candidates:
        excluded.update(_extract_ckpt_prompt_hashes(ckpt))
    return excluded


def get_sentences(
    for_split: str,
    count: int,
    *,
    paths: SaylessPaths | None = None,
) -> dict[str, Any]:
    """Return upcoming training or test sentences.

    Response shape matches the `sentences` protocol message payload (minus `type`):
        {"for": "train" | "test", "items": [{"id": str, "text": str}], "have": int, "need": int}
    """
    p = ensure_kit_path(paths or get_paths())
    if for_split not in ("train", "test"):
        raise ValueError(f"Unknown sentence split: {for_split!r}")

    reserved = load_all_reserved_hashes(p)
    recorded_hashes, train_count, test_count = _scan_recorded_metadata(p)
    state = _load_state(p)
    assignments: dict[str, str] = state["assignments"]
    skipped_order: list[str] = state["skipped"][for_split]
    skipped_set = set(skipped_order)
    other_split = "test" if for_split == "train" else "train"

    ckpt_excluded = _active_checkpoint_prompt_hashes(p) if for_split == "test" else set()

    seen_pool: set[str] = set()
    primary: list[tuple[str, str, str]] = []  # (sentence_id, text, p_hash)
    deferred_by_id: dict[str, tuple[str, str, str]] = {}

    for line in _interleaved_prompts(p):
        if any(ch.isdigit() for ch in line):
            continue
        norm = normalize_text(line)
        if not norm or any(ch.isdigit() for ch in norm):
            continue
        if len(norm.split()) > MAX_READER_WORDS:
            continue
        if is_sealed_sentence(line, reserved):
            continue
        p_hash = prompt_hash(norm)
        if p_hash in seen_pool:
            continue
        seen_pool.add(p_hash)
        if p_hash in recorded_hashes:
            continue
        if assignments.get(p_hash) == other_split:
            continue
        if for_split == "test" and p_hash in ckpt_excluded:
            continue

        sid = _sentence_id_for_hash(p_hash)
        entry = (sid, line, p_hash)
        if sid in skipped_set:
            deferred_by_id[sid] = entry
        else:
            primary.append(entry)

    # Deferred/skipped sentences go to the back of the queue in skip order.
    ordered = primary + [deferred_by_id[sid] for sid in skipped_order if sid in deferred_by_id]
    selected = ordered[: max(0, int(count))]

    # Decide side BEFORE showing; never changes sides once assigned.
    changed = False
    for _, _, p_hash in selected:
        if p_hash not in assignments:
            assignments[p_hash] = for_split
            changed = True
    if changed:
        _save_state(state, p)

    items = [{"id": sid, "text": text} for sid, text, _ in selected]
    if for_split == "test":
        have = test_count
        need = max(0, DEFAULT_TEST_NEEDED - test_count)
    else:
        have = train_count
        need = max(0, int(count))

    return {
        "for": for_split,
        "items": items,
        "have": have,
        "need": need,
    }


def save_take(
    frames: list,
    *,
    sentence_id: str,
    sentence_text: str,
    for_split: str,
    session_id: str,
    paths: SaylessPaths | None = None,
) -> dict[str, Any]:
    """Validate and persist a reader take as crops-only `.npz` + `manifest.jsonl`.

    Response shape matches the `take` protocol message payload (minus `type`):
        {"ok": bool, "take": str | None, "sentence": str, "why": str | None}
    """
    p = ensure_kit_path(paths or get_paths())
    if for_split not in ("train", "test"):
        raise ValueError(f"Unknown sentence split: {for_split!r}")

    reserved = load_all_reserved_hashes(p)
    if is_sealed_sentence(sentence_text, reserved):
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "sealed"}

    norm = normalize_text(sentence_text)
    if not norm or any(ch.isdigit() for ch in norm):
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "invalid_text"}

    if not frames or len(frames) < MIN_FRAMES:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "short"}
    if len(frames) > MAX_TAKE_FRAMES:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "long"}

    ts_first = getattr(frames[0], "ts", None)
    ts_last = getattr(frames[-1], "ts", None)
    if ts_first is not None and ts_last is not None:
        duration = float(ts_last - ts_first)
    else:
        duration = len(frames) / 25.0

    if duration < MIN_TAKE_SECONDS:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "short"}
    if duration > MAX_SECONDS:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "long"}

    tracked = [f for f in frames if getattr(f, "tracked", True)]
    visible = sum(getattr(f, "obs", None) is not None for f in tracked) / max(1, len(tracked))
    if not tracked or visible < MIN_FACE_VISIBLE:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "no_face"}

    try:
        clip, motion, visible = crop_frames_to_clip(frames, p)
    except ValueError as exc:
        msg = str(exc).lower()
        if "movement" in msg or "motion" in msg or "still" in msg:
            why = "still"
        elif "face" in msg or "visible" in msg:
            why = "no_face"
        else:
            why = "short"
        return {"ok": False, "take": None, "sentence": sentence_text, "why": why}

    n_frames = int(len(clip.lip))
    if n_frames < MIN_FRAMES:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "short"}
    if n_frames > MAX_TAKE_FRAMES:
        return {"ok": False, "take": None, "sentence": sentence_text, "why": "long"}

    p.reader_clips_dir.mkdir(parents=True, exist_ok=True)
    take_id = f"{time.strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"
    clip_rel = f"clips/{take_id}.npz"
    clip_path = p.reader_dir / clip_rel

    lip_u8 = np.asarray(clip.lip, dtype=np.uint8)
    arrays: dict[str, np.ndarray] = {"lip": lip_u8}
    if clip.face is not None:
        arrays["face"] = np.asarray(clip.face, dtype=np.uint8)
    np.savez_compressed(clip_path, **arrays)

    manifest_split = "dev" if for_split == "test" else "train"
    base_session = (session_id or time.strftime("reader-%Y%m%d")).strip()
    split_suffix = f"-{manifest_split}"
    scoped_session = base_session if base_session.endswith(split_suffix) else f"{base_session}{split_suffix}"

    record = {
        "id": take_id,
        "sentence_id": sentence_id,
        "session": scoped_session,
        "split": manifest_split,
        "approved": True,
        "clip_path": clip_rel,
        "final_text": sentence_text,
        "text": norm,
        "frames": n_frames,
        "duration_sec": round(duration, 3),
        "motion": round(float(motion), 4),
        "face_fraction": round(float(visible), 4),
        "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    p.reader_manifest.parent.mkdir(parents=True, exist_ok=True)
    with p.reader_manifest.open("a", encoding="utf-8") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")

    state = _load_state(p)
    p_hash = prompt_hash(norm)
    state["assignments"][p_hash] = for_split
    if sentence_id in state["skipped"][for_split]:
        state["skipped"][for_split] = [s for s in state["skipped"][for_split] if s != sentence_id]
    if for_split == "train":
        state["place"] = int(state.get("place", 0)) + 1
    _save_state(state, p)

    return {
        "ok": True,
        "take": take_id,
        "sentence": sentence_text,
        "why": None,
    }


def redo_take(take_id: str, *, paths: SaylessPaths | None = None) -> bool:
    """Mark a previously saved take `approved: false`."""
    p = paths or get_paths()
    _, records = _load_reader_records(p.reader_manifest)
    rec = records.get(take_id)
    if rec is None or not rec.get("approved", False):
        return False

    update = {
        "id": take_id,
        "approved": False,
        "redone_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    with p.reader_manifest.open("a", encoding="utf-8") as f:
        f.write(json.dumps(update, ensure_ascii=False) + "\n")

    if str(rec.get("split") or "train").strip().lower() in TRAIN_SPLITS:
        state = _load_state(p)
        state["place"] = max(0, int(state.get("place", 0)) - 1)
        _save_state(state, p)
    return True


def skip_sentence(sentence_id: str, *, for_split: str = "train", paths: SaylessPaths | None = None) -> None:
    """Defer a sentence so it is offered again later (moved to the back of the queue)."""
    if for_split not in ("train", "test"):
        raise ValueError(f"Unknown sentence split: {for_split!r}")
    p = paths or get_paths()
    state = _load_state(p)
    queue = [s for s in state["skipped"][for_split] if s != sentence_id]
    queue.append(sentence_id)
    state["skipped"][for_split] = queue
    _save_state(state, p)


def _read_json_safe(path: Path) -> dict[str, Any] | None:
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def _detect_unfinished_and_unseen(paths: SaylessPaths, last_seen_run: str | None) -> dict[str, Any]:
    unfinished: str | None = None
    unfinished_rounds_done = 0
    unfinished_rounds = 3
    unfinished_why: str | None = None
    unseen: str | None = None
    unseen_result: dict[str, Any] | None = None

    if not paths.runs_dir.exists():
        return {
            "unfinished": unfinished,
            "unfinished_rounds_done": unfinished_rounds_done,
            "unfinished_rounds": unfinished_rounds,
            "unfinished_why": unfinished_why,
            "unseen": unseen,
            "unseen_result": unseen_result,
        }

    unfinished_candidates: list[tuple[float, Path]] = []
    unseen_candidates: list[tuple[float, Path]] = []
    newest_finished_mtime: float = 0.0

    for run_dir in paths.runs_dir.iterdir():
        if not run_dir.is_dir():
            continue
        result_path = run_dir / "result.json"
        recovery_path = run_dir / "recovery.pt"
        status_path = run_dir / "status.json"
        seen_path = run_dir / "seen"

        if result_path.exists():
            rmtime = result_path.stat().st_mtime
            if rmtime > newest_finished_mtime:
                newest_finished_mtime = rmtime
            is_seen = (
                seen_path.exists() and seen_path.stat().st_mtime_ns >= result_path.stat().st_mtime_ns
            ) or (not seen_path.exists() and last_seen_run == run_dir.name)
            if not is_seen:
                unseen_candidates.append((rmtime, run_dir))
        else:
            status_doc = _read_json_safe(status_path)
            if recovery_path.exists() or (status_doc is not None and status_doc.get("state") in ("stopped", "failed", "running")):
                mtimes = [
                    fp.stat().st_mtime
                    for fp in (recovery_path, status_path, run_dir / "config.json")
                    if fp.exists()
                ]
                unfinished_candidates.append((max(mtimes) if mtimes else run_dir.stat().st_mtime, run_dir))

    # Ignore abandoned stopped runs that are older than a newer completed run.
    unfinished_candidates = [c for c in unfinished_candidates if c[0] >= newest_finished_mtime]

    if unfinished_candidates:
        unfinished_candidates.sort(key=lambda item: (item[0], item[1].name), reverse=True)
        run_dir = unfinished_candidates[0][1]
        unfinished = run_dir.name
        status_doc = _read_json_safe(run_dir / "status.json") or {}
        cfg_doc = _read_json_safe(run_dir / "config.json") or {}
        unfinished_rounds = int(status_doc.get("rounds") or cfg_doc.get("epochs") or 3)
        unfinished_why = status_doc.get("why")
        rec_path = run_dir / "recovery.pt"
        if rec_path.exists():
            try:
                rec = torch.load(rec_path, map_location="cpu", weights_only=False)
                unfinished_rounds_done = len(rec.get("history") or [])
            except Exception:
                unfinished_rounds_done = int(status_doc.get("rounds_done") or 0)
        else:
            unfinished_rounds_done = int(status_doc.get("rounds_done") or 0)

    if unseen_candidates:
        unseen_candidates.sort(key=lambda item: (item[0], item[1].name), reverse=True)
        run_dir = unseen_candidates[0][1]
        res_doc = _read_json_safe(run_dir / "result.json")
        if res_doc is not None and isinstance(res_doc.get("verdict"), str):
            unseen = run_dir.name
            unseen_result = {
                "run": str(res_doc.get("run") or run_dir.name),
                "verdict": str(res_doc["verdict"]),
                "sentences": int(res_doc.get("sentences", 0)),
                "words": int(res_doc.get("words", 0)),
                "wrong_now": int(res_doc.get("wrong_now", 0)),
                "wrong_new": int(res_doc.get("wrong_new", 0)),
                "perfect_now": int(res_doc.get("perfect_now", 0)),
                "perfect_new": int(res_doc.get("perfect_new", 0)),
            }

    return {
        "unfinished": unfinished,
        "unfinished_rounds_done": unfinished_rounds_done,
        "unfinished_rounds": unfinished_rounds,
        "unfinished_why": unfinished_why,
        "unseen": unseen,
        "unseen_result": unseen_result,
    }


def get_training_status(*, paths: SaylessPaths | None = None) -> dict[str, Any]:
    """Return current counts, reader place, unfinished run, unseen result, and go-back state.

    Response shape matches the `training_status` protocol message payload (minus `type`).
    """
    p = ensure_kit_path(paths or get_paths())
    _, train_count, test_count = _scan_recorded_metadata(p)
    state = _load_state(p)
    cfg = load_config(p)
    run_info = _detect_unfinished_and_unseen(p, cfg.last_seen_run)
    can_go_back = bool(cfg.can_go_back or cfg.previous_visual is not None or cfg.previous_adapter is not None)

    return {
        "train_count": train_count,
        "test_count": test_count,
        "test_needed": DEFAULT_TEST_NEEDED,
        "place": int(state.get("place", 0)),
        "unfinished": run_info["unfinished"],
        "unfinished_rounds_done": run_info["unfinished_rounds_done"],
        "unfinished_rounds": run_info["unfinished_rounds"],
        "unfinished_why": run_info["unfinished_why"],
        "unseen": run_info["unseen"],
        "unseen_result": run_info["unseen_result"],
        "trained_on": cfg.switched_on,
        "can_go_back": can_go_back,
    }


def cleanup_run_artifacts(run_id: str, *, paths: SaylessPaths | None = None) -> None:
    """Mark result seen and clear temporary `feature-cache/` and `recovery.pt` (NEVER deletes checkpoints)."""
    p = paths or get_paths()
    run_dir = p.runs_dir / run_id
    if not run_dir.exists():
        return
    (run_dir / "seen").write_text(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()) + "\n", encoding="utf-8")
    shutil.rmtree(run_dir / "feature-cache", ignore_errors=True)
    (run_dir / "recovery.pt").unlink(missing_ok=True)


def mark_result_seen(run_id: str, *, paths: SaylessPaths | None = None) -> None:
    """Mark a finished run's result as viewed so the menu clears 'Training finished'."""
    p = paths or get_paths()
    run_dir = p.runs_dir / run_id
    if run_dir.exists():
        (run_dir / "seen").write_text(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()) + "\n", encoding="utf-8")
    cfg = load_config(p)
    cfg.last_seen_run = run_id
    save_config(cfg, p)


def use_run(run_id: str, *, cleanup: bool = True, paths: SaylessPaths | None = None) -> dict[str, Any]:
    """Switch active model in `config.json` to `run_id`, preserving previous model for go-back.

    Verifies checkpoint exists and adapter `base`/`parent_sha256` matches active visual SHA-256.
    When `cleanup=True`, clears that run's `feature-cache/` and `recovery.pt` (NEVER deletes any checkpoint).
    Returns payload matching `in_use` message (minus `type`).
    """
    p = paths or get_paths()
    run_dir = p.runs_dir / run_id
    ckpt_path = run_dir / "checkpoint.pt"
    if not ckpt_path.exists():
        raise FileNotFoundError(f"Checkpoint not found for run {run_id!r}: {ckpt_path}")

    payload = torch.load(ckpt_path, map_location="cpu", weights_only=True)
    method = str(payload.get("method", "visual"))

    cfg = load_config(p)
    cur_visual = cfg.resolved_visual(p)
    cur_adapter = cfg.resolved_adapter(p)

    if method == "lora":
        if not cur_visual.exists():
            raise FileNotFoundError(f"Active visual checkpoint not found: {cur_visual}")
        expected_parent = payload.get("parent_sha256") or payload.get("base")
        actual_visual_sha = sha256_file(cur_visual)
        if expected_parent is not None and expected_parent != actual_visual_sha:
            raise ValueError(
                f"Adapter {run_id!r} was trained on visual checkpoint {str(expected_parent)[:12]}, "
                f"which does not match active visual checkpoint {actual_visual_sha[:12]}"
            )
        cfg.previous_visual = str(cur_visual)
        cfg.previous_adapter = str(cur_adapter) if cur_adapter is not None else None
        cfg.active_visual = str(cur_visual)
        cfg.active_adapter = str(ckpt_path.resolve())
    elif method == "visual":
        cfg.previous_visual = str(cur_visual)
        cfg.previous_adapter = str(cur_adapter) if cur_adapter is not None else None
        cfg.active_visual = str(ckpt_path.resolve())
        cfg.active_adapter = None
    else:
        raise ValueError(f"Unsupported checkpoint method {method!r} in run {run_id!r}")

    switched_date = time.strftime("%Y-%m-%d")
    cfg.switched_on = switched_date
    cfg.can_go_back = True
    cfg.last_seen_run = run_id
    save_config(cfg, p)

    # Mark result seen and clean up temporary training artifacts (NEVER delete checkpoints!).
    if cleanup:
        cleanup_run_artifacts(run_id, paths=p)

    return {
        "visual": str(cfg.resolved_visual(p)),
        "adapter": str(cfg.active_adapter) if cfg.active_adapter is not None else None,
        "since": switched_date,
        "can_go_back": True,
    }


def go_back(*, paths: SaylessPaths | None = None) -> dict[str, Any]:
    """Revert active model in `config.json` to the previous model.

    Returns payload matching `in_use` message (minus `type`).
    """
    p = paths or get_paths()
    cfg = load_config(p)
    if not (cfg.can_go_back or cfg.previous_visual is not None or cfg.previous_adapter is not None):
        raise ValueError("No previous model to go back to.")

    prev_visual = Path(cfg.previous_visual).expanduser().resolve() if cfg.previous_visual else p.default_visual_ckpt
    if not prev_visual.exists():
        raise FileNotFoundError(f"Previous visual checkpoint is missing: {prev_visual}")
    prev_adapter: Path | None = None
    if cfg.previous_adapter is not None:
        prev_adapter = Path(cfg.previous_adapter).expanduser().resolve()
        if not prev_adapter.exists():
            raise FileNotFoundError(f"Previous adapter checkpoint is missing: {prev_adapter}")

    cfg.active_visual = str(prev_visual)
    cfg.active_adapter = str(prev_adapter) if prev_adapter is not None else None
    cfg.previous_visual = None
    cfg.previous_adapter = None
    cfg.switched_on = None
    cfg.can_go_back = False
    save_config(cfg, p)

    return {
        "visual": str(cfg.resolved_visual(p)),
        "adapter": str(cfg.active_adapter) if cfg.active_adapter is not None else None,
        "since": None,
        "can_go_back": False,
    }
