"""Dataset loading, provenance fingerprinting, and split-leak validation for Sayless."""
from __future__ import annotations

import csv
import hashlib
import io
import json
import re
import shutil
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Iterable

import numpy as np

from .config import (
    SaylessPaths,
    ensure_kit_path,
    get_paths,
    load_all_reserved_hashes,
    load_reserved_hashes,
)
from .engine import crop_frames_to_clip, read_video_frames, sha256_file

TRAIN_SPLITS = frozenset({"train", "silent", "archive"})
EVAL_SPLITS = frozenset({"dev", "test"})
ALL_SPLITS = TRAIN_SPLITS | EVAL_SPLITS


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def normalize_text(text: str) -> str:
    ensure_kit_path()
    from silentdict.text import normalize

    return normalize(text)


def prompt_hash(normalized_text: str) -> str:
    return sha256_text(normalized_text.replace("'", ""))


def reading_hash(text: str) -> str:
    """Hash matching Reading-Recorder (`reading.py`): lowercase alphanumeric characters only."""
    return sha256_text(re.sub(r"[^a-z0-9]", "", text.lower()))


def is_sealed_sentence(text: str, reserved: frozenset[str]) -> bool:
    """Check whether `text` matches a sealed test sentence under EITHER hash convention."""
    if not reserved or not text:
        return False
    if reading_hash(text) in reserved:
        return True
    norm = normalize_text(text)
    if norm and (prompt_hash(norm) in reserved or reading_hash(norm) in reserved):
        return True
    return False


def make_keys(file_digest: str, session: str, normalized_text: str) -> frozenset[str]:
    return frozenset(
        {
            f"file/{file_digest}",
            f"session/{sha256_text(session.strip().casefold())}",
            f"prompt/{prompt_hash(normalized_text)}",
        }
    )


@dataclass
class Sample:
    sample_id: str
    split: str
    session: str
    text: str
    source_kind: str  # video | compact | correction
    label: str
    keys: frozenset[str]
    load_clip: Callable[[], object]
    frames: int | None = None
    duration_sec: float | None = None
    metadata: dict = field(default_factory=dict)

    @property
    def id(self) -> str:
        return self.sample_id

    def clip(self):
        return self.load_clip()


@dataclass
class DatasetReport:
    total: int
    by_split: dict[str, int]
    by_source: dict[str, int]
    known_frames: int
    manifest_sha256: str
    samples: list[dict]

    def to_dict(self) -> dict:
        return {
            "total": self.total,
            "by_split": self.by_split,
            "by_source": self.by_source,
            "known_frames": self.known_frames,
            "manifest_sha256": self.manifest_sha256,
            "samples": self.samples,
        }


def _check_text_and_bounds(label: str, session: str, text: str, duration: float | None, frames: int | None) -> str:
    norm = normalize_text(text)
    if not session.strip():
        raise ValueError(f"{label}: missing session identifier")
    if not norm:
        raise ValueError(f"{label}: empty normalized transcript")
    if any(ch.isdigit() for ch in norm):
        raise ValueError(f"{label}: spell out digits as spoken words ({norm!r})")
    if duration is not None and not (0.4 <= duration <= 12.0):
        raise ValueError(f"{label}: duration {duration:.2f}s outside [0.4, 12.0]")
    if frames is not None and not (10 <= frames <= 300):
        raise ValueError(f"{label}: frame count {frames} outside [10, 300]")
    return norm


def load_video_sheets(
    sources: Iterable[Path],
    *,
    paths: SaylessPaths | None = None,
) -> list[Sample]:
    """Load approved rows from video CSV sheets (`approved,split,session,path,start,end,text`)."""
    p = ensure_kit_path(paths or get_paths())
    file_hashes: dict[Path, str] = {}
    samples: list[Sample] = []

    sheet_files: list[Path] = []
    for src in sources:
        src = Path(src).expanduser().resolve()
        if src.is_dir():
            sheet_files.extend(sorted(src.glob("*.csv")))
        elif src.is_file():
            sheet_files.append(src)
        else:
            raise FileNotFoundError(f"Video sheet source not found: {src}")

    for sheet in sheet_files:
        with sheet.open(encoding="utf-8-sig", newline="") as f:
            reader = csv.DictReader(f)
            for line_no, row in enumerate(reader, start=2):
                if (row.get("approved") or "").strip().lower() != "yes":
                    continue
                label = f"{sheet.name}:{line_no}"
                split = (row.get("split") or "").strip().lower()
                if split not in ALL_SPLITS:
                    raise ValueError(f"{label}: unknown split {split!r}")
                raw_path = Path(row["path"]).expanduser()
                if not raw_path.is_absolute():
                    raw_path = (sheet.parent.parent / raw_path).resolve()
                    if not raw_path.exists():
                        raw_path = (sheet.parent / row["path"]).resolve()
                video_path = raw_path.resolve(strict=True)
                if video_path not in file_hashes:
                    file_hashes[video_path] = sha256_file(video_path)
                file_digest = file_hashes[video_path]
                start = float(row["start"])
                end = float(row["end"])
                if start < 0 or end <= start:
                    raise ValueError(f"{label}: invalid time range [{start}, {end}]")
                duration = end - start
                session = row["session"].strip()
                norm = _check_text_and_bounds(label, session, row["text"], duration, None)
                sample_id = sha256_text(f"video:{file_digest}:{start}:{end}")
                keys = make_keys(file_digest, session, norm)

                def _make_loader(vp: Path = video_path, st: float = start, en: float = end):
                    def _load():
                        frames = read_video_frames(vp, st, en, p)
                        clip, _, _ = crop_frames_to_clip(frames, p)
                        return clip

                    return _load

                samples.append(
                    Sample(
                        sample_id=sample_id,
                        split=split,
                        session=session,
                        text=norm,
                        source_kind="video",
                        label=label,
                        keys=keys,
                        load_clip=_make_loader(),
                        frames=None,
                        duration_sec=duration,
                        metadata={"path": str(video_path), "start": start, "end": end},
                    )
                )
    return samples


def _load_npz_clip(raw_bytes: bytes, label: str):
    ensure_kit_path()
    from silentdict.roi import Clip

    with np.load(io.BytesIO(raw_bytes), allow_pickle=False) as values:
        lip = values["lip"]
        face = values["face"] if "face" in values else None
    if lip.dtype != np.uint8 or lip.ndim != 3 or lip.shape[1:] != (96, 96):
        raise ValueError(f"{label}: invalid lip tensor {lip.dtype} {lip.shape}")
    if face is not None and (face.dtype != np.uint8 or face.shape != lip.shape):
        raise ValueError(f"{label}: invalid face tensor {face.dtype} {face.shape}")
    if not (10 <= len(lip) <= 300):
        raise ValueError(f"{label}: crop frame count {len(lip)} outside [10, 300]")
    return Clip(lip, face), int(len(lip)), sha256_bytes(lip.tobytes() + (face.tobytes() if face is not None else b""))


def load_compact_zips(zip_paths: Iterable[Path]) -> list[Sample]:
    """Load pre-cropped Reading-Recorder compact `.zip` exports without double-trimming."""
    samples: list[Sample] = []
    for zp in sorted(Path(x).expanduser().resolve() for x in zip_paths):
        if not zp.is_file():
            raise FileNotFoundError(f"Compact archive not found: {zp}")
        with zipfile.ZipFile(zp, "r") as bundle:
            meta = json.loads(bundle.read("manifest.json").decode("utf-8"))
            if meta.get("format") != "v2-face-lip-uint8-25fps":
                raise ValueError(f"{zp.name}: unexpected compact format {meta.get('format')!r}")
            rows = list(csv.DictReader(io.StringIO(bundle.read("crops.csv").decode("utf-8"))))
            if len(rows) != meta.get("items"):
                raise ValueError(f"{zp.name}: manifest items ({meta.get('items')}) != crops.csv rows ({len(rows)})")
            for idx, row in enumerate(rows, start=1):
                label = f"{zp.name}:{idx}"
                if (row.get("approved") or "").strip().lower() != "yes":
                    raise ValueError(f"{label}: unapproved row inside compact archive")
                split = (row.get("split") or "silent").strip().lower()
                if split not in ALL_SPLITS:
                    raise ValueError(f"{label}: unknown split {split!r}")
                start = float(row.get("start", 0.0))
                end = float(row.get("end", 0.0))
                if start != 0.0 or not (0.4 <= end <= 12.0):
                    raise ValueError(f"{label}: bad compact bounds [{start}, {end}]")
                member = row["path"]
                raw = bundle.read(member)
                clip, n_frames, digest = _load_npz_clip(raw, label)
                session = row["session"].strip()
                norm = _check_text_and_bounds(label, session, row["text"], end, n_frames)
                keys = make_keys(digest, session, norm)

                def _make_loader(c=clip):
                    return lambda: c

                samples.append(
                    Sample(
                        sample_id=digest,
                        split=split,
                        session=session,
                        text=norm,
                        source_kind="compact",
                        label=label,
                        keys=keys,
                        load_clip=_make_loader(),
                        frames=n_frames,
                        duration_sec=end,
                        metadata={"archive": zp.name, "archive_path": str(zp), "member": member},
                    )
                )
    return samples


def load_corrections(manifest_path: Path) -> list[Sample]:
    """Load opt-in approved Sayless.app HUD correction records (`.npz` + `manifest.jsonl`)."""
    manifest = Path(manifest_path).expanduser().resolve()
    if not manifest.exists():
        return []
    base_dir = manifest.parent
    samples: list[Sample] = []
    for line_no, line in enumerate(manifest.read_text(encoding="utf-8").splitlines(), start=1):
        line = line.strip()
        if not line:
            continue
        rec = json.loads(line)
        if not rec.get("approved", False):
            continue
        final_text = (rec.get("final_text") or "").strip()
        if not final_text:
            continue
        label = f"{manifest.name}:{line_no}"
        split = str(rec.get("split") or "train").strip().lower()
        if split not in ALL_SPLITS:
            raise ValueError(f"{label}: unknown split {split!r}")
        clip_path = Path(rec["clip_path"])
        if not clip_path.is_absolute():
            clip_path = (base_dir / clip_path).resolve()
        raw = clip_path.read_bytes()
        clip, n_frames, digest = _load_npz_clip(raw, label)
        session = str(rec.get("session") or "hud-daily").strip()
        norm = _check_text_and_bounds(label, session, final_text, None, n_frames)
        keys = make_keys(digest, session, norm)

        def _make_loader(c=clip):
            return lambda: c

        samples.append(
            Sample(
                sample_id=digest,
                split=split,
                session=session,
                text=norm,
                source_kind="correction",
                label=label,
                keys=keys,
                load_clip=_make_loader(),
                frames=n_frames,
                duration_sec=round(n_frames / 25.0, 2),
                metadata={
                    "clip_path": str(clip_path),
                    "raw_draft": rec.get("raw_draft", ""),
                    "edited": bool(rec.get("edited", False)),
                    "app_bundle": rec.get("app_bundle", ""),
                },
            )
        )
    return samples


def load_reader_manifest(
    manifest_path: Path,
    *,
    skip_invalid: bool = False,
    skipped_reasons: list[str] | None = None,
) -> list[Sample]:
    """Load approved in-app sentence reader takes (`data/reader/manifest.jsonl`).

    Honors append-only status updates per take `id` so redone takes (`approved: false`)
    are excluded even when an earlier line had `approved: true`.
    """
    manifest = Path(manifest_path).expanduser().resolve()
    if not manifest.exists():
        return []
    base_dir = manifest.parent
    records_by_id: dict[str, dict] = {}
    order: list[str] = []

    for line_no, raw_line in enumerate(manifest.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw_line.strip()
        if not line:
            continue
        label = f"{manifest.name}:{line_no}"
        try:
            rec = json.loads(line)
            if not isinstance(rec, dict):
                raise ValueError("manifest line is not a JSON object")
        except (ValueError, json.JSONDecodeError) as exc:
            if skip_invalid:
                if skipped_reasons is not None:
                    skipped_reasons.append(f"{label}: {exc}")
                continue
            raise ValueError(f"{label}: invalid JSON ({exc})") from exc

        rec_id = str(rec.get("id") or f"line-{line_no}")
        if rec_id not in records_by_id:
            order.append(rec_id)
            merged = dict(rec)
            merged["_line_no"] = line_no
            records_by_id[rec_id] = merged
        else:
            records_by_id[rec_id].update(rec)

    samples: list[Sample] = []
    for rec_id in order:
        rec = records_by_id[rec_id]
        if not rec.get("approved", False):
            continue
        line_no = rec.get("_line_no", 0)
        label = f"{manifest.name}:{line_no}"
        try:
            raw_text = str(rec.get("final_text") or rec.get("text") or "").strip()
            if not raw_text:
                raise ValueError(f"{label}: empty transcript")
            split = str(rec.get("split") or "train").strip().lower()
            if split not in ALL_SPLITS:
                raise ValueError(f"{label}: unknown split {split!r}")
            clip_rel = rec.get("clip_path")
            if not clip_rel:
                raise ValueError(f"{label}: missing clip_path")
            clip_path = Path(clip_rel)
            if not clip_path.is_absolute():
                clip_path = (base_dir / clip_path).resolve()
            raw = clip_path.read_bytes()
            clip, n_frames, digest = _load_npz_clip(raw, label)
            session = str(rec.get("session") or f"reader-{split}").strip()
            duration = rec.get("duration_sec")
            duration_val = float(duration) if duration is not None else round(n_frames / 25.0, 2)
            norm = _check_text_and_bounds(label, session, raw_text, duration_val, n_frames)
            keys = make_keys(digest, session, norm)
        except (ValueError, OSError, KeyError) as exc:
            if skip_invalid:
                if skipped_reasons is not None:
                    skipped_reasons.append(str(exc) if str(exc).startswith(label) else f"{label}: {exc}")
                continue
            raise

        def _make_loader(c=clip):
            return lambda: c

        samples.append(
            Sample(
                sample_id=digest,
                split=split,
                session=session,
                text=norm,
                source_kind="reader",
                label=label,
                keys=keys,
                load_clip=_make_loader(),
                frames=n_frames,
                duration_sec=duration_val,
                metadata={
                    "clip_path": str(clip_path),
                    "take_id": rec_id,
                    "sentence_id": str(rec.get("sentence_id") or ""),
                },
            )
        )
    return samples


def validate_dataset(
    samples: list[Sample],
    reserved_hashes: frozenset[str] | None = None,
    *,
    allow_reserved_in_eval: bool = True,
    paths: SaylessPaths | None = None,
) -> DatasetReport:
    """Validate duplicate IDs, reserved dual-hash guards, and cross-split leakage."""
    reserved = load_all_reserved_hashes(paths) if reserved_hashes is None else reserved_hashes
    seen_ids: set[str] = set()
    key_splits: dict[str, str] = {}
    by_split: dict[str, int] = {}
    by_source: dict[str, int] = {}
    known_frames = 0
    manifest_rows: list[dict] = []

    for s in samples:
        if s.split not in ALL_SPLITS:
            raise ValueError(f"{s.label}: invalid split {s.split!r}")
        if s.sample_id in seen_ids:
            raise ValueError(f"{s.label}: duplicate clip digest {s.sample_id[:12]}")
        seen_ids.add(s.sample_id)

        p_hash = prompt_hash(s.text)
        if is_sealed_sentence(s.text, reserved):
            if s.split in TRAIN_SPLITS or not allow_reserved_in_eval:
                raise ValueError(
                    f"{s.label}: sentence matches a sealed historical dev/final prompt (hash {p_hash[:12]})"
                )

        for key in s.keys:
            prev = key_splits.get(key)
            if prev is None:
                key_splits[key] = s.split
            elif prev != s.split:
                if prev in EVAL_SPLITS or s.split in EVAL_SPLITS:
                    kind = key.split("/", 1)[0]
                    raise ValueError(f"{s.label}: {kind} overlaps between split {s.split!r} and {prev!r}")

        by_split[s.split] = by_split.get(s.split, 0) + 1
        by_source[s.source_kind] = by_source.get(s.source_kind, 0) + 1
        if s.frames is not None:
            known_frames += s.frames
        manifest_rows.append(
            {
                "id": s.sample_id,
                "split": s.split,
                "source": s.source_kind,
                "session_hash": sha256_text(s.session.strip().casefold()),
                "prompt_hash": p_hash,
                "frames": s.frames,
                "label": s.label,
            }
        )

    manifest_rows.sort(key=lambda r: (r["split"], r["id"]))
    manifest_sha = sha256_text(json.dumps(manifest_rows, sort_keys=True))
    return DatasetReport(
        total=len(samples),
        by_split=by_split,
        by_source=by_source,
        known_frames=known_frames,
        manifest_sha256=manifest_sha,
        samples=manifest_rows,
    )


def _is_under(path: Path, parent: Path) -> bool:
    try:
        path.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


_VIDEO_SHEET_COLUMNS = frozenset({"approved", "split", "session", "path", "start", "end", "text"})


@dataclass
class CollectedDataset:
    samples: list[Sample]
    report: DatasetReport
    skipped_count: int
    skipped_reasons: list[str]

    @property
    def train_samples(self) -> list[Sample]:
        return [s for s in self.samples if s.split in TRAIN_SPLITS]

    @property
    def eval_samples(self) -> list[Sample]:
        return [s for s in self.samples if s.split in EVAL_SPLITS]


def collect_training_sources(
    paths: SaylessPaths | None = None,
    *,
    skip_invalid: bool = True,
    stop_check: Callable[[], bool] | None = None,
) -> CollectedDataset:
    """Discover and verify all training/eval sources under `SAYLESS_HOME/data/`.

    Includes:
      - CSV video sheets under `data/` (excluding `data/corrections/` and `data/reader/`),
      - Compact Reading-Recorder `.zip` archives under `data/` (deduplicating repeated full-copy
        exports so the newest archive by mtime wins without counting as an error),
      - `data/reader/manifest.jsonl` (in-app sentence reader takes).

    NEVER loads `data/corrections/` (HUD drafts are never training data).
    Skips sealed sentences (by either hash) in EVERY split when `skip_invalid=True`, opens and
    verifies every clip (failing loudly if `ffmpeg` is missing when video rows exist), and always
    fails loudly on cross-split leakage.
    """
    p = ensure_kit_path(paths or get_paths())
    reserved = load_all_reserved_hashes(p)
    skipped_reasons: list[str] = []
    collected: list[Sample] = []
    seen_ids: dict[str, str] = {}  # sample_id -> split

    def _is_cross_split_leak(prev_split: str, cur_split: str) -> bool:
        return (prev_split in TRAIN_SPLITS and cur_split in EVAL_SPLITS) or (
            prev_split in EVAL_SPLITS and cur_split in TRAIN_SPLITS
        )

    if p.data_dir.exists():
        csv_files = sorted(
            f
            for f in p.data_dir.rglob("*.csv")
            if f.is_file() and not _is_under(f, p.corrections_dir) and not _is_under(f, p.reader_dir)
        )
        zip_files = sorted(
            (
                f
                for f in p.data_dir.rglob("*.zip")
                if f.is_file() and not _is_under(f, p.corrections_dir) and not _is_under(f, p.reader_dir)
            ),
            key=lambda f: (f.stat().st_mtime, f.name),
            reverse=True,
        )
    else:
        csv_files = []
        zip_files = []

    # 1. Video CSV sheets
    file_hashes: dict[Path, str] = {}
    ffmpeg_checked = False
    for sheet in csv_files:
        try:
            with sheet.open(encoding="utf-8-sig", newline="") as f:
                reader = csv.DictReader(f)
                fieldnames = set(reader.fieldnames or ())
                if not _VIDEO_SHEET_COLUMNS.issubset(fieldnames):
                    continue
                rows = list(enumerate(reader, start=2))
        except (OSError, UnicodeDecodeError, csv.Error) as exc:
            if skip_invalid:
                skipped_reasons.append(f"{sheet.name}: unreadable sheet ({exc})")
                continue
            raise

        for line_no, row in rows:
            if stop_check is not None and stop_check():
                raise InterruptedError("user_stopped")
            if (row.get("approved") or "").strip().lower() != "yes":
                continue
            if not ffmpeg_checked:
                if shutil.which("ffmpeg") is None:
                    raise RuntimeError(
                        "ffmpeg is required to read video recordings but was not found on PATH."
                    )
                ffmpeg_checked = True

            label = f"{sheet.name}:{line_no}"
            raw_text = str(row.get("text") or "")
            if is_sealed_sentence(raw_text, reserved):
                if skip_invalid:
                    skipped_reasons.append(f"{label}: sealed sentence")
                    continue
                # Let validate_dataset raise on sealed sentence if strict.

            try:
                split = (row.get("split") or "").strip().lower()
                if split not in ALL_SPLITS:
                    raise ValueError(f"{label}: unknown split {split!r}")
                raw_path = Path(row["path"]).expanduser()
                if not raw_path.is_absolute():
                    raw_path = (sheet.parent.parent / raw_path).resolve()
                    if not raw_path.exists():
                        raw_path = (sheet.parent / row["path"]).resolve()
                video_path = raw_path.resolve(strict=True)
                if video_path not in file_hashes:
                    file_hashes[video_path] = sha256_file(video_path)
                file_digest = file_hashes[video_path]
                start = float(row["start"])
                end = float(row["end"])
                if start < 0 or end <= start:
                    raise ValueError(f"{label}: invalid time range [{start}, {end}]")
                duration = end - start
                session = (row.get("session") or "").strip()
                norm = _check_text_and_bounds(label, session, raw_text, duration, None)
                sample_id = sha256_text(f"video:{file_digest}:{start}:{end}")
                keys = make_keys(file_digest, session, norm)

                if skip_invalid:
                    frames = read_video_frames(video_path, start, end, p)
                    clip, _, _ = crop_frames_to_clip(frames, p)
                    n_frames = int(len(clip.lip))
                    if not (10 <= n_frames <= 300):
                        raise ValueError(f"{label}: crop frame count {n_frames} outside [10, 300]")

                    def _make_cached(c=clip):
                        return lambda: c

                    loader = _make_cached()
                else:
                    n_frames = None

                    def _make_lazy(vp: Path = video_path, st: float = start, en: float = end):
                        def _load():
                            fr = read_video_frames(vp, st, en, p)
                            cl, _, _ = crop_frames_to_clip(fr, p)
                            return cl

                        return _load

                    loader = _make_lazy()
            except FileNotFoundError as exc:
                if getattr(exc, "filename", None) == "ffmpeg":
                    raise RuntimeError(
                        "ffmpeg is required to read video recordings but was not found on PATH."
                    ) from exc
                if skip_invalid:
                    skipped_reasons.append(f"{label}: {exc}")
                    continue
                raise
            except (ValueError, OSError, KeyError) as exc:
                if skip_invalid:
                    skipped_reasons.append(str(exc) if str(exc).startswith(label) else f"{label}: {exc}")
                    continue
                raise

            if sample_id in seen_ids:
                prev_split = seen_ids[sample_id]
                if _is_cross_split_leak(prev_split, split):
                    raise ValueError(
                        f"{label}: cross-split duplicate clip digest {sample_id[:12]} "
                        f"(seen in {prev_split!r} and {split!r})"
                    )
                if skip_invalid:
                    skipped_reasons.append(f"{label}: duplicate clip digest {sample_id[:12]}")
                    continue
            seen_ids[sample_id] = split
            collected.append(
                Sample(
                    sample_id=sample_id,
                    split=split,
                    session=session,
                    text=norm,
                    source_kind="video",
                    label=label,
                    keys=keys,
                    load_clip=loader,
                    frames=n_frames,
                    duration_sec=duration,
                    metadata={"path": str(video_path), "start": start, "end": end},
                )
            )

    # 2. Compact Reading-Recorder `.zip` exports (newest mtime first; dedupe repeats silently)
    seen_zip_digests: dict[str, str] = {}
    seen_zip_line_keys: set[tuple[str, str, str]] = set()
    for zp in zip_files:
        this_zip_digests: dict[str, str] = {}
        this_zip_line_keys: set[tuple[str, str, str]] = set()
        try:
            with zipfile.ZipFile(zp, "r") as bundle:
                meta = json.loads(bundle.read("manifest.json").decode("utf-8"))
                if meta.get("format") != "v2-face-lip-uint8-25fps":
                    raise ValueError(f"{zp.name}: unexpected compact format {meta.get('format')!r}")
                rows = list(csv.DictReader(io.StringIO(bundle.read("crops.csv").decode("utf-8"))))
                if len(rows) != meta.get("items"):
                    raise ValueError(f"{zp.name}: manifest items ({meta.get('items')}) != crops.csv rows ({len(rows)})")
                for idx, row in enumerate(rows, start=1):
                    if stop_check is not None and stop_check():
                        raise InterruptedError("user_stopped")
                    label = f"{zp.name}:{idx}"
                    raw_text = str(row.get("text") or "")
                    if is_sealed_sentence(raw_text, reserved):
                        if skip_invalid:
                            skipped_reasons.append(f"{label}: sealed sentence")
                            continue
                    try:
                        if (row.get("approved") or "").strip().lower() != "yes":
                            raise ValueError(f"{label}: unapproved row inside compact archive")
                        split = (row.get("split") or "silent").strip().lower()
                        if split not in ALL_SPLITS:
                            raise ValueError(f"{label}: unknown split {split!r}")
                        start = float(row.get("start", 0.0))
                        end = float(row.get("end", 0.0))
                        if start != 0.0 or not (0.4 <= end <= 12.0):
                            raise ValueError(f"{label}: bad compact bounds [{start}, {end}]")
                        member = row["path"]
                        raw = bundle.read(member)
                        clip, n_frames, digest = _load_npz_clip(raw, label)
                        session = (row.get("session") or "").strip()
                        norm = _check_text_and_bounds(label, session, raw_text, end, n_frames)
                        p_hash = prompt_hash(norm)
                        line_key = (split, session.casefold(), p_hash)
                        keys = make_keys(digest, session, norm)
                    except (ValueError, OSError, KeyError, zipfile.BadZipFile) as exc:
                        if skip_invalid:
                            skipped_reasons.append(str(exc) if str(exc).startswith(label) else f"{label}: {exc}")
                            continue
                        raise

                    # Full-copy export dedup across zips: newest zip wins silently,
                    # UNLESS the duplicate crosses between train and eval splits (always fatal!).
                    if digest in seen_zip_digests:
                        prev_split = seen_zip_digests[digest]
                        if _is_cross_split_leak(prev_split, split):
                            raise ValueError(
                                f"{label}: cross-split duplicate clip digest {digest[:12]} "
                                f"(seen in {prev_split!r} and {split!r})"
                            )
                        continue
                    if line_key in seen_zip_line_keys:
                        continue
                    if digest in this_zip_digests:
                        prev_split = this_zip_digests[digest]
                        if _is_cross_split_leak(prev_split, split):
                            raise ValueError(
                                f"{label}: cross-split duplicate clip digest {digest[:12]} "
                                f"(seen in {prev_split!r} and {split!r})"
                            )
                        if skip_invalid:
                            skipped_reasons.append(f"{label}: duplicate clip digest {digest[:12]}")
                            continue
                    if digest in seen_ids:
                        prev_split = seen_ids[digest]
                        if _is_cross_split_leak(prev_split, split):
                            raise ValueError(
                                f"{label}: cross-split duplicate clip digest {digest[:12]} "
                                f"(seen in {prev_split!r} and {split!r})"
                            )
                        if skip_invalid:
                            skipped_reasons.append(f"{label}: duplicate clip digest {digest[:12]}")
                            continue

                    this_zip_digests[digest] = split
                    this_zip_line_keys.add(line_key)
                    seen_ids[digest] = split

                    def _make_loader(c=clip):
                        return lambda: c

                    collected.append(
                        Sample(
                            sample_id=digest,
                            split=split,
                            session=session,
                            text=norm,
                            source_kind="compact",
                            label=label,
                            keys=keys,
                            load_clip=_make_loader(),
                            frames=n_frames,
                            duration_sec=end,
                            metadata={"archive": zp.name, "archive_path": str(zp), "member": member},
                        )
                    )
        except (OSError, ValueError, KeyError, zipfile.BadZipFile, json.JSONDecodeError) as exc:
            if "cross-split" in str(exc):
                raise
            if skip_invalid:
                skipped_reasons.append(f"{zp.name}: {exc}")
                continue
            raise
        seen_zip_digests.update(this_zip_digests)
        seen_zip_line_keys.update(this_zip_line_keys)

    # 3. In-app sentence reader (`data/reader/manifest.jsonl`) — NEVER `data/corrections/`
    if p.reader_manifest.exists():
        reader_samples = load_reader_manifest(
            p.reader_manifest,
            skip_invalid=skip_invalid,
            skipped_reasons=skipped_reasons,
        )
        for s in reader_samples:
            if is_sealed_sentence(s.text, reserved):
                if skip_invalid:
                    skipped_reasons.append(f"{s.label}: sealed sentence")
                    continue
            if s.sample_id in seen_ids:
                prev_split = seen_ids[s.sample_id]
                if _is_cross_split_leak(prev_split, s.split):
                    raise ValueError(
                        f"{s.label}: cross-split duplicate clip digest {s.sample_id[:12]} "
                        f"(seen in {prev_split!r} and {s.split!r})"
                    )
                if skip_invalid:
                    skipped_reasons.append(f"{s.label}: duplicate clip digest {s.sample_id[:12]}")
                    continue
            seen_ids[s.sample_id] = s.split
            collected.append(s)

    report = validate_dataset(
        collected,
        reserved_hashes=reserved,
        allow_reserved_in_eval=False,
        paths=p,
    )
    return CollectedDataset(
        samples=collected,
        report=report,
        skipped_count=len(skipped_reasons),
        skipped_reasons=skipped_reasons,
    )


def load_all_sources(
    *,
    sheets: Iterable[Path] = (),
    zips: Iterable[Path] = (),
    corrections_manifest: Path | None = None,
    reader_manifest: Path | None = None,
    paths: SaylessPaths | None = None,
) -> list[Sample]:
    p = paths or get_paths()
    out: list[Sample] = []
    if sheets:
        out.extend(load_video_sheets(sheets, paths=p))
    if zips:
        out.extend(load_compact_zips(zips))
    if corrections_manifest is not None:
        out.extend(load_corrections(corrections_manifest))
    if reader_manifest is not None:
        out.extend(load_reader_manifest(reader_manifest))
    return out
