"""Dataset loading, provenance fingerprinting, and split-leak validation for Sayless."""
from __future__ import annotations

import csv
import hashlib
import io
import json
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Iterable

import numpy as np

from .config import SaylessPaths, ensure_kit_path, get_paths, load_reserved_hashes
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
                        metadata={"archive": zp.name, "member": member},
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
                    "raw_draft": rec.get("raw_draft", ""),
                    "edited": bool(rec.get("edited", False)),
                    "app_bundle": rec.get("app_bundle", ""),
                },
            )
        )
    return samples


def validate_dataset(
    samples: list[Sample],
    reserved_hashes: frozenset[str] | None = None,
    *,
    allow_reserved_in_eval: bool = True,
) -> DatasetReport:
    """Validate duplicate IDs, reserved 55-sentence guards, and cross-split leakage."""
    reserved = load_reserved_hashes() if reserved_hashes is None else reserved_hashes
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
        if p_hash in reserved:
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


def load_all_sources(
    *,
    sheets: Iterable[Path] = (),
    zips: Iterable[Path] = (),
    corrections_manifest: Path | None = None,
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
    return out
