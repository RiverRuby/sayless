"""Long-running JSON-lines engine helper for Sayless.app (`python -m sayless.helper`).

Speaks the exact protocol defined in `src/sayless/protocol.py` and
`app/Sources/Contract/ProtocolMessages.swift`.

All diagnostic logs MUST go to stderr; stdout is strictly JSON lines.
"""
from __future__ import annotations

import argparse
import gc
import itertools
import os
import queue
import re
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, TextIO

from . import reader as reader_mod
from .config import SaylessConfig, SaylessPaths, ensure_kit_path, get_paths, load_config, resolve_checkpoint_path
from .edit import LocalMLXEditor
from .finish import finish_sentence
from .protocol import PROTOCOL_VERSION, decode_message, send_message

_GUESS_STRIP_PUNCT_RE = re.compile(r"[^\w\s'\u2019-]")

GUESS_INTERVAL_SEC = 0.65
MONITOR_HZ = 15.0
MIN_HOLD_SEC = 0.40
MIN_FRAMES = 10


def _log(msg: str) -> None:
    try:
        sys.stderr.write(f"[sayless.helper] {msg}\n")
        sys.stderr.flush()
    except Exception:
        pass


def _resolve_checkpoint_path(spec: str | Path | None, paths: SaylessPaths) -> Path | None:
    """Resolve an absolute or relative checkpoint spec against SaylessPaths."""
    return resolve_checkpoint_path(spec, paths)


def _display_ckpt(path: Path | None, paths: SaylessPaths) -> str | None:
    if path is None:
        return None
    try:
        return str(path.resolve().relative_to(paths.trial_dir.resolve()))
    except ValueError:
        pass
    try:
        return str(path.resolve().relative_to(paths.home.resolve()))
    except ValueError:
        return str(path)


@dataclass
class _ActiveHold:
    hold_id: str
    hold_gen: int
    cam_gen: int
    hold_for: str  # "dictate" | "read"
    start_ts: float
    sentence: str | None = None
    sentence_id: str | None = None
    split: str = "train"
    segmenter: Any = None
    next_index: int = 0
    locked_results: dict[int, str] = field(default_factory=dict)
    last_guess_ts: float = 0.0
    ending: bool = False
    cancelled: bool = False


@dataclass
class _DecodeJob:
    kind: str  # "locked" | "guess" | "finish" | "shutdown"
    hold: _ActiveHold | None = None
    index: int = 0
    frames: list = field(default_factory=list)
    t_received: float = 0.0


class HelperServer:
    """JSON-lines RPC server driving LiveCamera, PauseSegmenter, SaylessEngine, and reader."""

    def __init__(
        self,
        *,
        paths: SaylessPaths | None = None,
        out_stream: TextIO | None = None,
        replay_video: str | None = None,
        auto_start_camera: bool = True,
        camera_factory: Callable[..., Any] | None = None,
        engine_factory: Callable[..., Any] | None = None,
        guess_interval_sec: float = GUESS_INTERVAL_SEC,
        postroll_sec: float | None = None,
        device_lister: Callable[[], list[dict[str, Any]]] | None = None,
        permission_checker: Callable[[], str] | None = None,
        editor: Any = None,
        on_demand_camera: bool | None = None,
    ):
        self.paths = ensure_kit_path(paths or get_paths())
        self.out_stream = out_stream or sys.stdout
        self._emit_lock = threading.Lock()
        self.replay_video = replay_video or os.environ.get("SILENTDICT_FAKE_CAMERA") or None
        self.auto_start_camera = auto_start_camera
        self._camera_factory = camera_factory
        self._engine_factory = engine_factory
        self.guess_interval_sec = float(guess_interval_sec)
        self._postroll_override = postroll_sec
        self._device_lister = device_lister
        self._permission_checker = permission_checker
        self._editor = editor if editor is not None else LocalMLXEditor(paths=self.paths)
        # Keep the live hardware camera OFF when idle so the green LED only turns on
        # while holding the dictation key or showing a live preview (Get in frame / Reader).
        if on_demand_camera is None:
            self.on_demand_camera = (self.replay_video is None and self._camera_factory is None)
        else:
            self.on_demand_camera = bool(on_demand_camera)

        self._running = True
        self._sitting_stamp = time.strftime("%Y%m%d-%H%M%S")

        # Model & config state
        self._engine_lock = threading.Lock()
        self._load_lock = threading.Lock()
        self._config_lock = threading.Lock()
        self._engine: Any = None
        self._engine_ready = threading.Event()
        self._profile: str = "lora_fast"
        self._visual_path: Path | None = None
        self._adapter_path: Path | None = None

        # Camera & preview state
        self._cam_lock = threading.Lock()
        self._cam: Any = None
        self._cam_device_spec: str | None = None
        self._preferred_device: str | None = None
        self._cam_state: str = "off"
        self._preview_on = False
        self._last_emitted_jpeg: str | None = None

        # Hold state
        self._hold_lock = threading.Lock()
        self._hold_gen = 0
        self._active_hold: _ActiveHold | None = None

        # Decode priority queue: (priority, seq, job)
        # priority 0 = locked sentence, 1 = hold_end finish, 2 = speculative guess
        self._decode_queue: queue.PriorityQueue[tuple[int, int, _DecodeJob]] = queue.PriorityQueue()
        self._job_seq = itertools.count(1)
        self._decode_busy = False

        self._decode_thread = threading.Thread(target=self._decode_loop, name="sayless-decode", daemon=True)
        self._monitor_thread = threading.Thread(target=self._monitor_loop, name="sayless-monitor", daemon=True)
        self._bg_threads: list[threading.Thread] = []
        self._decode_thread.start()
        self._monitor_thread.start()

    def emit(self, msg_type: str, **fields: Any) -> None:
        with self._emit_lock:
            send_message(msg_type, stream=self.out_stream, **fields)

    def _get_engine(self) -> Any:
        with self._engine_lock:
            return self._engine

    def _get_camera(self) -> Any:
        with self._cam_lock:
            return self._cam

    def _list_devices(self) -> list[dict[str, Any]]:
        if self._device_lister is not None:
            return list(self._device_lister())
        if self.replay_video:
            return [{"id": "replay", "name": Path(self.replay_video).name, "index": 0}]
        from .live import list_camera_devices

        return list_camera_devices()

    def _check_permission(self) -> str:
        if self._permission_checker is not None:
            return self._permission_checker()
        from .live import camera_permission_state

        return camera_permission_state(self.replay_video)

    def _build_engine(
        self,
        profile: str,
        visual_ckpt: Path | None,
        adapter_ckpt: Path | None,
        *,
        verify_adapter_base: bool = True,
    ) -> Any:
        if self._engine_factory is not None:
            return self._engine_factory(
                profile=profile,
                paths=self.paths,
                visual_ckpt=visual_ckpt,
                adapter_ckpt=adapter_ckpt,
                verify_adapter_base=verify_adapter_base,
            )
        from .engine import SaylessEngine

        return SaylessEngine(
            profile,
            paths=self.paths,
            visual_ckpt=visual_ckpt,
            adapter_ckpt=adapter_ckpt,
            verify_adapter_base=verify_adapter_base,
        )

    def _load_model_sync(
        self,
        profile: str,
        visual_ckpt: Path | None,
        adapter_ckpt: Path | None,
        *,
        emit_loading: bool = True,
        emit_error: bool = True,
        error_code: str = "load_failed",
    ) -> bool:
        """Load a new engine beside the old one and swap atomically on success."""
        with self._load_lock:
            vis_label = _display_ckpt(visual_ckpt, self.paths)
            adp_label = _display_ckpt(adapter_ckpt, self.paths) if profile != "standard" else None
            if emit_loading:
                self.emit("loading", profile=profile, visual=vis_label, adapter=adp_label)
            try:
                new_engine = self._build_engine(
                    profile,
                    visual_ckpt,
                    None if profile == "standard" else adapter_ckpt,
                    verify_adapter_base=True,
                )
            except Exception as exc:
                _log(f"Model load failed ({profile}): {exc}")
                if emit_error:
                    self.emit("error", code=error_code, message=str(exc), fatal=False)
                self._engine_ready.set()
                return False

            with self._engine_lock:
                old_engine = self._engine
                self._engine = new_engine
                self._profile = profile
                self._visual_path = getattr(new_engine, "visual_ckpt", visual_ckpt)
                self._adapter_path = getattr(new_engine, "adapter_ckpt", adapter_ckpt)
            if old_engine is not None:
                del old_engine
                gc.collect()
                try:
                    import torch

                    if torch.backends.mps.is_available():
                        torch.mps.empty_cache()
                except Exception:
                    pass
            self._engine_ready.set()
            self.emit(
                "ready",
                profile=profile,
                visual=_display_ckpt(self._visual_path, self.paths),
                adapter=_display_ckpt(self._adapter_path, self.paths),
            )
            return True

    def _spawn_bg(self, target: Callable[[], None], name: str) -> None:
        t = threading.Thread(target=target, name=name, daemon=True)
        self._bg_threads.append(t)
        t.start()

    def _stop_camera(self) -> None:
        with self._cam_lock:
            cam = self._cam
            self._cam = None
            self._cam_state = "off"
            self._cam_device_spec = None
        if cam is not None:
            try:
                cam.shutdown()
            except Exception as exc:
                _log(f"Camera shutdown error: {exc}")

    def _start_camera(self, device: str | None = None) -> tuple[str, list[dict[str, Any]]]:
        devices = self._list_devices()
        if not self.replay_video:
            perm = self._check_permission()
            if perm != "authorized":
                self._stop_camera()
                with self._cam_lock:
                    self._cam_state = "refused"
                return "refused", devices

        resolved_uid: str | None = None
        if not self.replay_video:
            from .live import resolve_camera_index, resolve_camera_unique_id

            idx = resolve_camera_index(device, devices)
            if idx is None:
                with self._cam_lock:
                    self._cam_state = "missing"
                return "missing", devices
            resolved_uid = resolve_camera_unique_id(device, devices)
            cam_source = idx
            spec_key = resolved_uid or str(idx)
        else:
            cam_source = self.replay_video
            spec_key = self.replay_video

        with self._cam_lock:
            if (
                self._cam is not None
                and self._cam_state == "on"
                and self._cam_device_spec == spec_key
                and getattr(self._cam, "running", False)
            ):
                return "on", devices

        self._stop_camera()

        cfg = self._safe_load_config()
        postroll = self._postroll_override if self._postroll_override is not None else cfg.postroll_sec
        if self._camera_factory is not None:
            cam = self._camera_factory(
                camera_index=cam_source,
                preroll=cfg.preroll_sec,
                postroll=postroll,
                permission_checker=self._check_permission,
                paths=self.paths,
            )
        else:
            from .live import LiveCamera

            cam = LiveCamera(
                camera_index=cam_source,
                device_id=resolved_uid,
                on_demand=self.on_demand_camera,
                preroll=cfg.preroll_sec,
                postroll=postroll,
                permission_checker=self._check_permission,
                paths=self.paths,
            )
            cam.start()
            cam.ready.wait(timeout=5.0)

        state = getattr(cam, "camera_state", "on")
        if state == "on":
            with self._cam_lock:
                self._cam = cam
                self._cam_state = "on"
                self._cam_device_spec = spec_key
                if self._preview_on:
                    cam.set_preview(True)
        else:
            try:
                cam.shutdown()
            except Exception:
                pass
            with self._cam_lock:
                self._cam_state = state
        return state, devices

    def _maybe_release_idle_camera(self) -> None:
        """With pre-built on-demand LiveCamera, sensor suspension happens inside LiveCamera itself."""
        return

    def _standby_camera_state(self) -> tuple[str, list[dict[str, Any]]]:
        """Check camera readiness without opening hardware (green LED stays off)."""
        devices = self._list_devices()
        if not self.replay_video:
            perm = self._check_permission()
            if perm != "authorized":
                self._stop_camera()
                with self._cam_lock:
                    self._cam_state = "refused"
                return "refused", devices
            if not devices:
                self._stop_camera()
                with self._cam_lock:
                    self._cam_state = "missing"
                return "missing", devices
        return "on", devices
    def _safe_load_config(self) -> SaylessConfig:
        try:
            return load_config(self.paths)
        except Exception as exc:
            _log(f"Failed loading config.json, using defaults: {exc}")
            return SaylessConfig()

    def _emit_training_status(self) -> None:
        try:
            status = reader_mod.get_training_status(paths=self.paths)
            self.emit("training_status", **status)
        except Exception as exc:
            _log(f"get_training_status failed: {exc}")
            self.emit("error", code="training_status_failed", message=str(exc), fatal=False)

    # MARK: - Decode & Monitor Loops

    def _decode_chunk(self, engine: Any, frames: list, *, finish: bool = True) -> tuple[str | None, str | None]:
        """Decode a single chunk of frames. Returns `(text, failure_reason)`.

        When `finish=False` (live `guess`), returns lowercase, unpunctuated text per `SPEC.md`.
        """
        if len(frames) < MIN_FRAMES:
            return None, "short"
        dur = float(frames[-1].ts - frames[0].ts)
        if dur < MIN_HOLD_SEC:
            return None, "short"
        try:
            res = engine.transcribe(frames)
        except ValueError as exc:
            msg = str(exc).lower()
            if "face" in msg:
                return None, "no_face"
            if "short" in msg or "between" in msg:
                return None, "short"
            return None, "still"
        except Exception as exc:
            _log(f"Decode error: {exc}")
            return None, "still"

        if finish:
            text = finish_sentence(res.text)
        else:
            raw = _GUESS_STRIP_PUNCT_RE.sub("", str(res.text or "")).lower()
            text = " ".join(raw.split())
        if not text:
            return None, "still"
        return text, None

    def _classify_nothing(self, frames: list, hold_dur: float, last_reason: str | None) -> str:
        if hold_dur < MIN_HOLD_SEC or len(frames) < MIN_FRAMES:
            return "short"
        if frames:
            tracked = [f for f in frames if getattr(f, "tracked", True)]
            if not tracked:
                return "no_face"
            visible = sum(1 for f in tracked if f.obs is not None) / len(tracked)
            if visible < 0.85:
                return "no_face"
        if last_reason in ("short", "no_face", "still"):
            return last_reason
        return "still"

    def _decode_loop(self) -> None:
        while self._running:
            try:
                _prio, _seq, job = self._decode_queue.get(timeout=0.2)
            except queue.Empty:
                continue

            if job.kind == "shutdown":
                self._decode_queue.task_done()
                break

            self._decode_busy = True
            try:
                self._process_decode_job(job)
            except Exception as exc:
                _log(f"Unhandled decode job error ({job.kind}): {exc}")
            finally:
                self._decode_busy = False
                self._decode_queue.task_done()

    def _process_decode_job(self, job: _DecodeJob) -> None:
        hold = job.hold
        if hold is None or hold.cancelled:
            return

        if job.kind == "guess":
            if hold.ending or hold.hold_gen != self._hold_gen:
                return
            engine = self._get_engine()
            if engine is None:
                return
            text, _why = self._decode_chunk(engine, job.frames, finish=False)
            if text and not hold.cancelled and not hold.ending and hold.hold_gen == self._hold_gen:
                # Never overwrite an already-locked sentence at this index.
                if job.index not in hold.locked_results:
                    self.emit("guess", hold=hold.hold_id, index=job.index, text=text)
            return

        if job.kind == "locked":
            if hold.cancelled:
                return
            if not self._engine_ready.is_set():
                self._engine_ready.wait(timeout=30.0)
            engine = self._get_engine()
            if engine is None or hold.cancelled:
                return
            text, _why = self._decode_chunk(engine, job.frames, finish=False)
            if text and not hold.cancelled:
                hold.locked_results[job.index] = text
                self.emit("sentence", hold=hold.hold_id, index=job.index, text=text)
            return

        if job.kind == "finish":
            if hold.cancelled:
                return
            cam = self._get_camera()
            cfg = self._safe_load_config()
            postroll = self._postroll_override if self._postroll_override is not None else cfg.postroll_sec
            remaining = cam.finish_hold(hold_gen=hold.cam_gen, postroll=postroll) if cam is not None else []
            # Turn off the camera LED right after capture finishes if not previewing.
            self._maybe_release_idle_camera()
            if hold.cancelled:
                return

            if hold.hold_for == "read":
                split_norm = hold.split if hold.split in ("train", "test") else "train"
                session_id = f"reader-{split_norm}-{self._sitting_stamp}"
                try:
                    res = reader_mod.save_take(
                        remaining,
                        sentence_id=hold.sentence_id or "",
                        sentence_text=hold.sentence or "",
                        for_split=split_norm,
                        session_id=session_id,
                        paths=self.paths,
                    )
                except Exception as exc:
                    _log(f"save_take error: {exc}")
                    res = {
                        "ok": False,
                        "take": None,
                        "sentence": hold.sentence or "",
                        "why": str(exc),
                    }
                self.emit(
                    "take",
                    ok=bool(res.get("ok", False)),
                    take=res.get("take"),
                    sentence=str(res.get("sentence", hold.sentence or "")),
                    why=res.get("why"),
                )
                self._emit_training_status()
                return

            # Dictation finalization
            if not self._engine_ready.is_set():
                self._engine_ready.wait(timeout=30.0)
            engine = self._get_engine()
            if engine is None:
                self.emit("error", code="no_engine", message="No inference engine loaded.", fatal=False)
                return

            tail_sentences: list[str] = []
            last_reason: str | None = None
            chunks = hold.segmenter.split_remaining(remaining) if (hold.segmenter and remaining) else ([remaining] if remaining else [])
            for chunk in chunks:
                if hold.cancelled:
                    return
                text, why = self._decode_chunk(engine, chunk)
                if text:
                    tail_sentences.append(text)
                elif why:
                    last_reason = why

            ordered_locked = [hold.locked_results[k] for k in sorted(hold.locked_results)]
            all_sentences = ordered_locked + tail_sentences
            if hold.cancelled:
                return

            if all_sentences:
                elapsed_ms = (time.perf_counter() - job.t_received) * 1000.0
                self.emit("draft", hold=hold.hold_id, sentences=all_sentences, ms=round(elapsed_ms, 1))
            else:
                hold_dur = time.monotonic() - hold.start_ts
                why = self._classify_nothing(remaining, hold_dur, last_reason)
                self.emit("nothing", hold=hold.hold_id, why=why)

    def _monitor_loop(self) -> None:
        period = 1.0 / MONITOR_HZ
        while self._running:
            t0 = time.monotonic()
            cam = self._get_camera()
            emitted_face = False

            if cam is not None and self._preview_on:
                signal, jpeg_b64 = cam.get_latest_preview()
                self.emit("face", **signal.to_payload())
                emitted_face = True
                if jpeg_b64 is not None and jpeg_b64 != self._last_emitted_jpeg:
                    self._last_emitted_jpeg = jpeg_b64
                    self.emit("picture", jpeg=jpeg_b64)

            with self._hold_lock:
                hold = self._active_hold
                if hold is not None and not hold.ending and not hold.cancelled and cam is not None:
                    if not emitted_face:
                        signal, _ = cam.get_latest_preview()
                        self.emit("face", **signal.to_payload())

                    if hold.hold_for == "dictate" and hold.segmenter is not None:
                        frames = cam.snapshot_segment(hold_gen=hold.cam_gen)
                        if frames:
                            dec = hold.segmenter.check(frames)
                            if dec.action == "trim_leading" and dec.next_start > 0:
                                cam.trim_segment_prefix(dec.next_start, hold_gen=hold.cam_gen)
                            elif dec.action == "cut" and dec.cut_end > 0:
                                chunk = cam.pop_segment_prefix(
                                    dec.cut_end,
                                    dec.next_start,
                                    hold_gen=hold.cam_gen,
                                )
                                if chunk:
                                    idx = hold.next_index
                                    hold.next_index += 1
                                    self._enqueue(
                                        0,
                                        _DecodeJob(kind="locked", hold=hold, index=idx, frames=chunk),
                                    )
                            else:
                                now = time.monotonic()
                                if (
                                    (now - hold.last_guess_ts) >= self.guess_interval_sec
                                    and not self._decode_busy
                                    and self._decode_queue.empty()
                                    and self._get_engine() is not None
                                    and len(frames) >= MIN_FRAMES
                                    and (frames[-1].ts - frames[0].ts) >= MIN_HOLD_SEC
                                ):
                                    hold.last_guess_ts = now
                                    self._enqueue(
                                        2,
                                        _DecodeJob(
                                            kind="guess",
                                            hold=hold,
                                            index=hold.next_index,
                                            frames=frames,
                                        ),
                                    )

            elapsed = time.monotonic() - t0
            sleep_for = period - elapsed
            if sleep_for > 0:
                time.sleep(sleep_for)

    def _enqueue(self, priority: int, job: _DecodeJob) -> None:
        self._decode_queue.put((priority, next(self._job_seq), job))

    # MARK: - Message Handlers

    def _handle_hello(self, msg: dict[str, Any]) -> None:
        _ = msg.get("protocol", PROTOCOL_VERSION)
        cfg = self._safe_load_config()
        profile = cfg.profile
        visual = cfg.resolved_visual(self.paths)
        adapter = cfg.resolved_adapter(self.paths, profile)

        # Load model in background thread so hello immediately returns camera & status.
        self._spawn_bg(
            lambda: self._load_model_sync(profile, visual, adapter),
            name="sayless-init-load",
        )

        if self.auto_start_camera:
            state, devices = self._start_camera(None)
        else:
            devices = self._list_devices()
            perm = self._check_permission()
            state = "refused" if perm != "authorized" else "off"
        self.emit("camera", state=state, devices=devices)
        self._emit_training_status()

    def _handle_load(self, msg: dict[str, Any]) -> None:
        cfg = self._safe_load_config()
        profile = str(msg.get("profile") or cfg.profile)
        raw_visual = msg.get("visual")
        raw_adapter = msg.get("adapter")

        visual = _resolve_checkpoint_path(raw_visual, self.paths) if raw_visual is not None else cfg.resolved_visual(self.paths)
        if profile == "standard":
            adapter = None
        elif "adapter" in msg:
            adapter = _resolve_checkpoint_path(raw_adapter, self.paths) if raw_adapter is not None else cfg.resolved_adapter(self.paths, profile)
        else:
            adapter = cfg.resolved_adapter(self.paths, profile)

        self._spawn_bg(
            lambda: self._load_model_sync(profile, visual, adapter),
            name="sayless-reload",
        )

    def _handle_camera(self, msg: dict[str, Any]) -> None:
        want_on = bool(msg.get("on", True))
        device = msg.get("device")
        device_str = str(device) if device is not None else None
        if not want_on:
            self._stop_camera()
            self.emit("camera", state="off", devices=self._list_devices())
            return
        if device_str is not None:
            self._preferred_device = device_str
        # Start (or pre-build suspended when on_demand_camera=True) so FaceTracker & AVCaptureSession
        # are already warm in memory while the green camera LED stays off when idle.
        state, devices = self._start_camera(device_str or self._preferred_device)
        self.emit("camera", state=state, devices=devices)

    def _handle_preview(self, msg: dict[str, Any]) -> None:
        want = bool(msg.get("on", False))
        self._preview_on = want
        if not want:
            self._last_emitted_jpeg = None
            cam = self._get_camera()
            if cam is not None:
                cam.set_preview(False)
            self._maybe_release_idle_camera()
            return
        cam = self._get_camera()
        if cam is None:
            state, devices = self._start_camera(self._preferred_device)
            self.emit("camera", state=state, devices=devices)
            cam = self._get_camera()
        if cam is not None:
            cam.set_preview(True)

    def _handle_hold_start(self, msg: dict[str, Any]) -> None:
        hold_id = str(msg.get("hold") or "h1")
        hold_for = str(msg.get("for") or "dictate")
        sentence = msg.get("sentence")
        sentence_id = msg.get("sentence_id")
        split = str(msg.get("split") or "train")

        cam = self._get_camera()
        if cam is None:
            # Start hardware camera on demand when user holds the dictation key.
            state, devices = self._start_camera(self._preferred_device or self._cam_device_spec)
            self.emit("camera", state=state, devices=devices)
            cam = self._get_camera()

        segmenter = None
        if hold_for == "dictate":
            from .live import PauseSegmenter

            resting = getattr(cam, "resting_movement", 0.002) if cam is not None else 0.002
            segmenter = PauseSegmenter(resting_movement=resting)

        with self._hold_lock:
            if self._active_hold is not None and not self._active_hold.ending:
                self._active_hold.cancelled = True
                if cam is not None:
                    cam.cancel_hold(self._active_hold.cam_gen)
            self._hold_gen += 1
            cam_gen = cam.start_hold(mode=hold_for) if cam is not None else 0
            self._active_hold = _ActiveHold(
                hold_id=hold_id,
                hold_gen=self._hold_gen,
                cam_gen=cam_gen,
                hold_for=hold_for,
                start_ts=time.monotonic(),
                sentence=str(sentence) if sentence is not None else None,
                sentence_id=str(sentence_id) if sentence_id is not None else None,
                split=split,
                segmenter=segmenter,
                last_guess_ts=time.monotonic(),
            )
        if cam is not None and self.on_demand_camera and not getattr(cam, "has_hold_frame", lambda: True)():
            # Let the HUD show a dim waking state until frame #1 arrives from the sensor.
            self.emit("face", seen=False, open=0.0, steady=False, distance="ok", light="ok")

    def _handle_hold_end(self, msg: dict[str, Any]) -> None:
        hold_id = str(msg.get("hold") or "")
        t_rec = time.perf_counter()
        with self._hold_lock:
            hold = self._active_hold
            if hold is None or hold.cancelled or hold.ending:
                return
            if hold_id and hold.hold_id != hold_id:
                return
            hold.ending = True
            self._enqueue(1, _DecodeJob(kind="finish", hold=hold, t_received=t_rec))

    def _handle_hold_cancel(self, msg: dict[str, Any]) -> None:
        hold_id = str(msg.get("hold") or "")
        cam = self._get_camera()
        with self._hold_lock:
            hold = self._active_hold
            if hold is None:
                return
            if hold_id and hold.hold_id != hold_id:
                return
            hold.cancelled = True
            hold.ending = True
            self._hold_gen += 1
            self._active_hold = None
            if cam is not None:
                cam.cancel_hold(hold.cam_gen)
        self._maybe_release_idle_camera()

    def _handle_sentences(self, msg: dict[str, Any]) -> None:
        for_split = str(msg.get("for") or "train")
        count = int(msg.get("count") or 50)
        try:
            res = reader_mod.get_sentences(for_split, count, paths=self.paths)
            self.emit("sentences", **res)
        except Exception as exc:
            self.emit("error", code="sentences_failed", message=str(exc), fatal=False)

    def _handle_take_redo(self, msg: dict[str, Any]) -> None:
        take_id = str(msg.get("take") or "")
        try:
            reader_mod.redo_take(take_id, paths=self.paths)
        except Exception as exc:
            self.emit("error", code="take_redo_failed", message=str(exc), fatal=False)
        self._emit_training_status()

    def _handle_take_skip(self, msg: dict[str, Any]) -> None:
        sentence_id = str(msg.get("sentence") or "")
        for_split = str(msg.get("for") or "train")
        try:
            reader_mod.skip_sentence(sentence_id, for_split=for_split, paths=self.paths)
        except Exception as exc:
            self.emit("error", code="take_skip_failed", message=str(exc), fatal=False)
        self._emit_training_status()

    def _handle_result_seen(self, msg: dict[str, Any]) -> None:
        run_id = str(msg.get("run") or "")
        with self._config_lock:
            try:
                reader_mod.mark_result_seen(run_id, paths=self.paths)
            except Exception as exc:
                self.emit("error", code="result_seen_failed", message=str(exc), fatal=False)
            self._emit_training_status()

    def _switch_model_with_rollback(
        self,
        action: Callable[[], dict[str, Any]],
        error_code: str,
        *,
        cleanup_run_id: str | None = None,
    ) -> None:
        """Execute reader switch (use_run / go_back), reload engine beside old one, rollback config.json on failure."""
        with self._config_lock:
            cfg_path = self.paths.config_path
            prev_bytes = cfg_path.read_bytes() if cfg_path.exists() else None
            try:
                info = action()
            except Exception as exc:
                self.emit("error", code=error_code, message=str(exc), fatal=False)
                return

            cfg = self._safe_load_config()
            with self._engine_lock:
                profile = self._profile or cfg.profile
            # If switching to a LoRA adapter while currently in standard profile, activate lora_fast.
            if info.get("adapter") is not None and profile == "standard":
                profile = "lora_fast"
            visual = cfg.resolved_visual(self.paths)
            adapter = cfg.resolved_adapter(self.paths, profile)

            ok = self._load_model_sync(
                profile,
                visual,
                adapter,
                emit_loading=True,
                emit_error=True,
                error_code=error_code,
            )
            if not ok:
                # Revert config.json atomically so persisted state matches the still-loaded old engine.
                try:
                    if prev_bytes is not None:
                        fd, tmp_name = tempfile.mkstemp(prefix=".config-rb-", suffix=".tmp", dir=str(cfg_path.parent))
                        tmp = Path(tmp_name)
                        with os.fdopen(fd, "wb") as f:
                            f.write(prev_bytes)
                        tmp.replace(cfg_path)
                    elif cfg_path.exists():
                        cfg_path.unlink()
                except Exception as exc:
                    _log(f"Failed to restore config.json after {error_code}: {exc}")
                return

            # Clean up feature-cache & recovery.pt and mark seen ONLY after the new model loaded cleanly.
            if cleanup_run_id:
                try:
                    reader_mod.cleanup_run_artifacts(cleanup_run_id, paths=self.paths)
                except Exception as exc:
                    _log(f"Cleanup after switch failed for {cleanup_run_id}: {exc}")

            self.emit(
                "in_use",
                visual=str(info.get("visual") or _display_ckpt(self._visual_path, self.paths) or ""),
                adapter=info.get("adapter"),
                since=info.get("since"),
                can_go_back=bool(info.get("can_go_back", False)),
            )
            self._emit_training_status()

    def _handle_use(self, msg: dict[str, Any]) -> None:
        run_id = str(msg.get("run") or "")
        self._spawn_bg(
            lambda: self._switch_model_with_rollback(
                lambda: reader_mod.use_run(run_id, cleanup=False, paths=self.paths),
                "use_failed",
                cleanup_run_id=run_id,
            ),
            name="sayless-use-run",
        )

    def _handle_go_back(self) -> None:
        self._spawn_bg(
            lambda: self._switch_model_with_rollback(
                lambda: reader_mod.go_back(paths=self.paths),
                "go_back_failed",
            ),
            name="sayless-go-back",
        )

    def _handle_edit(self, msg: dict[str, Any]) -> None:
        draft_id = str(msg.get("draft") or "")
        text = str(msg.get("text") or "")
        instruction = str(msg.get("instruction") or "")

        def _run() -> None:
            try:
                outcome = self._editor.edit(text, instruction)
            except FileNotFoundError:
                self.emit("edit_failed", draft=draft_id, why="no_editor_configured")
                return
            except ValueError as exc:
                self.emit("edit_failed", draft=draft_id, why=str(exc) or "invalid_output")
                return
            except Exception as exc:
                _log(f"Local edit failed: {exc}")
                self.emit("edit_failed", draft=draft_id, why=str(exc))
                return
            self.emit("edited", draft=draft_id, text=outcome.text, changed=outcome.changed)

        self._spawn_bg(_run, name="sayless-edit")

    def handle(self, msg: dict[str, Any]) -> None:
        t = msg.get("type")
        if t == "hello":
            self._handle_hello(msg)
        elif t == "load":
            self._handle_load(msg)
        elif t == "camera":
            self._handle_camera(msg)
        elif t == "preview":
            self._handle_preview(msg)
        elif t == "hold_start":
            self._handle_hold_start(msg)
        elif t == "hold_end":
            self._handle_hold_end(msg)
        elif t == "hold_cancel":
            self._handle_hold_cancel(msg)
        elif t == "edit":
            self._handle_edit(msg)
        elif t == "sentences":
            self._handle_sentences(msg)
        elif t == "take_redo":
            self._handle_take_redo(msg)
        elif t == "take_skip":
            self._handle_take_skip(msg)
        elif t == "training_status":
            self._emit_training_status()
        elif t == "use":
            self._handle_use(msg)
        elif t == "go_back":
            self._handle_go_back()
        elif t == "result_seen":
            self._handle_result_seen(msg)
        elif t == "quit":
            self.shutdown()
        else:
            self.emit("error", code="unknown_message", message=f"Unknown message type: {t!r}", fatal=False)

    def shutdown(self) -> None:
        if not self._running:
            return
        self._running = False
        self._preview_on = False
        with self._hold_lock:
            if self._active_hold is not None:
                self._active_hold.cancelled = True
                self._active_hold.ending = True
            self._active_hold = None
        self._stop_camera()
        if hasattr(self._editor, "unload"):
            try:
                self._editor.unload()
            except Exception:
                pass
        self._enqueue(0, _DecodeJob(kind="shutdown"))
        if self._decode_thread.is_alive() and threading.current_thread() is not self._decode_thread:
            self._decode_thread.join(timeout=3.0)
        if self._monitor_thread.is_alive() and threading.current_thread() is not self._monitor_thread:
            self._monitor_thread.join(timeout=2.0)
        for t in self._bg_threads:
            if t.is_alive() and threading.current_thread() is not t:
                t.join(timeout=2.0)

    def serve(self, in_stream: TextIO | None = None) -> int:
        src = in_stream or sys.stdin
        try:
            for raw in src:
                line = raw.strip()
                if not line:
                    continue
                try:
                    msg = decode_message(line)
                except Exception as exc:
                    self.emit("error", code="bad_json", message=str(exc), fatal=False)
                    continue
                self.handle(msg)
                if not self._running:
                    break
        finally:
            self.shutdown()
        return 0


def _isolate_stdout() -> TextIO:
    """Redirect OS fd 1 and sys.stdout to stderr; return a private handle to the original stdout."""
    orig_fd = os.dup(1)
    os.dup2(2, 1)
    json_out = os.fdopen(orig_fd, "w", encoding="utf-8", buffering=1)
    sys.stdout = sys.stderr
    return json_out


def main(argv: list[str] | None = None) -> int:
    os.environ.setdefault("OPENCV_AVFOUNDATION_SKIP_AUTH", "1")
    os.environ.setdefault("GLOG_minloglevel", "2")
    os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")

    json_out = _isolate_stdout()

    parser = argparse.ArgumentParser(description="Sayless JSON-lines inference & camera helper.")
    parser.add_argument("--replay", default=None, help="Optional video file path to replay instead of a webcam.")
    parser.add_argument("--no-auto-camera", action="store_true", help="Do not open camera on hello until requested.")
    args = parser.parse_args(argv)

    server = HelperServer(
        out_stream=json_out,
        replay_video=args.replay,
        auto_start_camera=not args.no_auto_camera,
    )
    return server.serve()


if __name__ == "__main__":
    raise SystemExit(main())
