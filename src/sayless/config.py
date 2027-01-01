"""Filesystem layout, kit path wiring, and persistent local settings for Sayless."""
from __future__ import annotations

import json
import os
import sys
import tempfile
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]

DEFAULT_PROFILE = "lora_fast"
DEFAULT_HOTKEY = "right_shift"
DEFAULT_OUTPUT_MODE = "review"  # review | insert | copy
DEFAULT_POSTROLL_SEC = 0.15

VALID_PROFILES = ("lora_fast", "lora_accurate", "standard")
VALID_HOTKEYS = (
    "right_shift",
    "right_option",
    "left_option",
    "right_command",
    "right_control",
    "fn",
)
VALID_OUTPUT_MODES = ("review", "insert", "copy")


def get_sayless_home() -> Path:
    return Path(os.environ.get("SAYLESS_HOME", Path.home() / "local-models" / "sayless-local")).expanduser().resolve()


@dataclass(frozen=True)
class SaylessPaths:
    home: Path

    @property
    def trial_dir(self) -> Path:
        return self.home / "Mac-Trial"

    @property
    def venv_python(self) -> Path:
        return self.trial_dir / ".venv" / "bin" / "python"

    @property
    def kit_cache(self) -> Path:
        return self.trial_dir / ".cache"

    @property
    def kit_sd(self) -> Path:
        return self.kit_cache / "sd"

    @property
    def kit_language(self) -> Path:
        return self.kit_cache / "language"

    @property
    def default_visual_ckpt(self) -> Path:
        return self.trial_dir / "visual-95.pt"

    @property
    def default_lora_ckpt(self) -> Path:
        return self.trial_dir / "lora.pt"

    @property
    def default_motion_ckpt(self) -> Path:
        return self.trial_dir / "motion.pt"

    @property
    def sample_video(self) -> Path:
        return self.trial_dir / "sample.mp4"

    @property
    def runs_dir(self) -> Path:
        return self.home / "runs"

    @property
    def data_dir(self) -> Path:
        return self.home / "data"

    @property
    def corrections_dir(self) -> Path:
        return self.data_dir / "corrections"

    @property
    def corrections_manifest(self) -> Path:
        return self.corrections_dir / "manifest.jsonl"

    @property
    def reader_dir(self) -> Path:
        return self.data_dir / "reader"

    @property
    def reader_clips_dir(self) -> Path:
        return self.reader_dir / "clips"

    @property
    def reader_manifest(self) -> Path:
        return self.reader_dir / "manifest.jsonl"

    @property
    def reader_state_path(self) -> Path:
        return self.reader_dir / "state.json"

    @property
    def benchmarks_dir(self) -> Path:
        return self.home / "benchmarks"

    @property
    def logs_dir(self) -> Path:
        return self.home / "logs"

    @property
    def config_path(self) -> Path:
        return self.home / "config.json"

    @property
    def lock_path(self) -> Path:
        return self.home / "app.lock"

    @property
    def reserved_hashes_path(self) -> Path:
        return self.home / "reserved_hashes.json"

    @property
    def flare_weights(self) -> Path:
        return self.kit_sd / "models" / "flare_large" / "model.pt"

    @property
    def face_model(self) -> Path:
        return self.kit_sd / "models" / "mediapipe" / "face_landmarker.task"

    def ensure_dirs(self) -> None:
        for d in (
            self.runs_dir,
            self.data_dir,
            self.corrections_dir,
            self.reader_dir,
            self.reader_clips_dir,
            self.benchmarks_dir,
            self.logs_dir,
        ):
            d.mkdir(parents=True, exist_ok=True)


def get_paths(home: Path | str | None = None) -> SaylessPaths:
    root = Path(home).expanduser().resolve() if home is not None else get_sayless_home()
    return SaylessPaths(home=root)


def ensure_kit_path(paths: SaylessPaths | None = None) -> SaylessPaths:
    """Expose the copied local kit `silentdict` package and cache paths offline."""
    p = paths or get_paths()
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    os.environ.setdefault("KIT_CACHE", str(p.kit_cache))
    if p.kit_sd.exists() and str(p.kit_sd) not in sys.path:
        sys.path.insert(0, str(p.kit_sd))
    return p


def load_reserved_hashes(paths: SaylessPaths | None = None) -> frozenset[str]:
    p = paths or get_paths()
    candidates = (
        p.reserved_hashes_path,
        p.trial_dir / "Reading-Recorder" / "reserved.json",
    )
    for target in candidates:
        if target.exists():
            data = json.loads(target.read_text(encoding="utf-8"))
            if not isinstance(data, list) or not all(isinstance(x, str) and len(x) == 64 for x in data):
                raise ValueError(f"Invalid reserved hashes format in {target}")
            return frozenset(data)
    return frozenset()


def load_all_reserved_hashes(paths: SaylessPaths | None = None) -> frozenset[str]:
    """Return the union of all reserved hash files (`reserved_hashes.json` and Reading-Recorder `reserved.json`)."""
    p = paths or get_paths()
    candidates = (
        p.reserved_hashes_path,
        p.trial_dir / "Reading-Recorder" / "reserved.json",
    )
    combined: set[str] = set()
    for target in candidates:
        if target.exists():
            data = json.loads(target.read_text(encoding="utf-8"))
            if not isinstance(data, list) or not all(isinstance(x, str) and len(x) == 64 for x in data):
                raise ValueError(f"Invalid reserved hashes format in {target}")
            combined.update(data)
    return frozenset(combined)


@dataclass
class SaylessConfig:
    profile: str = DEFAULT_PROFILE
    hotkey: str = DEFAULT_HOTKEY
    output_mode: str = DEFAULT_OUTPUT_MODE
    save_corrections: bool = False
    active_visual: str | None = None
    active_adapter: str | None = None
    previous_visual: str | None = None
    previous_adapter: str | None = None
    switched_on: str | None = None
    last_seen_run: str | None = None
    can_go_back: bool = False
    postroll_sec: float = DEFAULT_POSTROLL_SEC
    preroll_sec: float = 0.30
    camera_index: int = 0
    history: list[dict[str, Any]] = field(default_factory=list)

    def resolved_visual(self, paths: SaylessPaths) -> Path:
        if self.active_visual:
            return Path(self.active_visual).expanduser().resolve()
        return paths.default_visual_ckpt

    def resolved_adapter(self, paths: SaylessPaths, profile_name: str | None = None) -> Path | None:
        name = profile_name or self.profile
        if name == "standard":
            return None
        if self.active_adapter:
            return Path(self.active_adapter).expanduser().resolve()
        return paths.default_lora_ckpt

    def validate(self) -> None:
        if self.profile not in VALID_PROFILES:
            raise ValueError(f"Unknown profile {self.profile!r}; choose from {VALID_PROFILES}")
        if self.hotkey not in VALID_HOTKEYS:
            raise ValueError(f"Unknown hotkey {self.hotkey!r}; choose from {VALID_HOTKEYS}")
        if self.output_mode not in VALID_OUTPUT_MODES:
            raise ValueError(f"Unknown output_mode {self.output_mode!r}; choose from {VALID_OUTPUT_MODES}")
        if not (0.0 <= self.postroll_sec <= 1.0):
            raise ValueError("postroll_sec must be between 0.0 and 1.0")
        if not (0.0 <= self.preroll_sec <= 1.0):
            raise ValueError("preroll_sec must be between 0.0 and 1.0")


def load_config(paths: SaylessPaths | None = None) -> SaylessConfig:
    p = paths or get_paths()
    if not p.config_path.exists():
        cfg = SaylessConfig()
        return cfg
    raw = json.loads(p.config_path.read_text(encoding="utf-8"))
    allowed = {f for f in SaylessConfig.__dataclass_fields__}
    filtered = {k: v for k, v in raw.items() if k in allowed}
    cfg = SaylessConfig(**filtered)
    cfg.validate()
    return cfg


def resolve_checkpoint_path(spec: str | Path | None, paths: SaylessPaths) -> Path | None:
    """Resolve an absolute or relative checkpoint spec against SaylessPaths (home, trial_dir)."""
    if spec is None:
        return None
    text = str(spec).strip()
    if not text or text.lower() == "none":
        return None
    raw = Path(text).expanduser()
    if raw.is_absolute():
        return raw
    for base in (paths.home, paths.trial_dir):
        cand = base / raw
        if cand.exists():
            return cand.resolve()
    return (paths.home / raw).resolve()


def save_config(cfg: SaylessConfig, paths: SaylessPaths | None = None) -> Path:
    cfg.validate()
    p = paths or get_paths()
    p.home.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".config-", suffix=".tmp", dir=str(p.config_path.parent))
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(json.dumps(asdict(cfg), indent=2) + "\n")
        tmp.replace(p.config_path)
    except Exception:
        tmp.unlink(missing_ok=True)
        raise
    return p.config_path
