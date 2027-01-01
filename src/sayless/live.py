"""Live camera capture, face signals, device selection, and pause-based dictation segmentation.

Extends the kit's `silentdict.capture.CameraEngine` without modifying anything in `silentdict`.
"""
from __future__ import annotations

import base64
import ctypes
import os
import threading
import time
from collections import deque
from dataclasses import dataclass
from typing import Any, Callable

# Swift requests camera permission on the main thread; never let OpenCV prompt from a background thread.
os.environ.setdefault("OPENCV_AVFOUNDATION_SKIP_AUTH", "1")

import cv2
import numpy as np

from .config import SaylessPaths, ensure_kit_path

ensure_kit_path()

from silentdict.activity import motion_score, mouth_series, movement  # noqa: E402
from silentdict.capture import CameraEngine, Frame, to_work_size  # noqa: E402
from silentdict.face import FaceObs, FaceTracker  # noqa: E402

# PauseSegmenter timing constants (dictation only; never used for reader takes).
PAUSE_LOCK_SEC = 0.75
KEEP_STILL_SIDE_SEC = 0.30
SOFT_CAP_SEC = 9.0
SOFT_PAUSE_SEC = 0.25
HARD_CAP_SEC = 11.0
HARD_LOOKBACK_SEC = 2.0
HARD_CAP_RESAMPLED_FRAMES = 285  # safely under the 300-frame / 12 s model limit at 25 fps

MIN_ACTIVE_FRAMES = 3
MIN_CHUNK_DURATION_SEC = 0.35
MIN_MOTION = 0.015
LEADING_STILL_TRIM_AFTER_SEC = 1.2
LEADING_STILL_KEEP_SEC = 0.50

# FaceSignal thresholds
IOD_FAR_PX = 30.0
IOD_NEAR_PX = 160.0
LIGHT_DARK_MEAN = 50.0
STEADY_WINDOW_SEC = 1.0
STEADY_MIN_SPAN_SEC = 0.80
STEADY_MIN_FRAMES = 5
STEADY_MIN_RATIO = 0.90

_CONTINUITY_HINTS = (
    "iphone",
    "ipad",
    "continuity",
    "desk view",
    "virtual",
    "obs ",
    "obs-",
    "camo",
    "epoccam",
    "ndi",
    "snap camera",
)
_BUILTIN_HINTS = (
    "facetime",
    "macbook",
    "built-in",
    "builtin",
    "imac",
    "apple studio display",
)


@dataclass(frozen=True)
class FaceSignal:
    """Live face status matching the `face` JSON-lines protocol message."""

    seen: bool
    open: float
    steady: bool
    distance: str  # "ok" | "far" | "near"
    light: str  # "ok" | "dark"

    def to_payload(self) -> dict[str, Any]:
        return {
            "seen": bool(self.seen),
            "open": round(float(self.open), 3),
            "steady": bool(self.steady),
            "distance": self.distance,
            "light": self.light,
        }


def compute_face_signal(
    obs: FaceObs | None,
    gray: np.ndarray | None,
    tracked_history: list[tuple[float, bool]] | deque[tuple[float, bool]],
    *,
    now: float | None = None,
) -> FaceSignal:
    """Compute FaceSignal from latest observation, gray frame, and tracked-frame history."""
    seen = obs is not None
    if obs is not None:
        open_val = max(0.0, min(1.0, float(obs.mouth_open) / 0.45))
        if obs.iod < IOD_FAR_PX:
            distance = "far"
        elif obs.iod > IOD_NEAR_PX:
            distance = "near"
        else:
            distance = "ok"
    else:
        open_val = 0.0
        distance = "ok"

    if gray is not None and gray.size > 0 and float(gray.mean()) < LIGHT_DARK_MEAN:
        light = "dark"
    else:
        light = "ok"

    steady = False
    if tracked_history:
        ref_now = now if now is not None else tracked_history[-1][0]
        cutoff = ref_now - STEADY_WINDOW_SEC
        win = [(t, ok) for t, ok in tracked_history if t >= cutoff]
        if len(win) >= STEADY_MIN_FRAMES and (win[-1][0] - win[0][0]) >= STEADY_MIN_SPAN_SEC:
            ratio = sum(1 for _, ok in win if ok) / len(win)
            steady = ratio >= STEADY_MIN_RATIO

    return FaceSignal(
        seen=seen,
        open=round(open_val, 3),
        steady=steady,
        distance=distance,
        light=light,
    )


def camera_permission_state(replay_path: str | None = None) -> str:
    """Return 'authorized' or 'refused' without ever triggering a blocking macOS prompt."""
    if replay_path or os.environ.get("SILENTDICT_FAKE_CAMERA"):
        return "authorized"
    try:
        from AVFoundation import AVCaptureDevice, AVMediaTypeVideo

        status = int(AVCaptureDevice.authorizationStatusForMediaType_(AVMediaTypeVideo))
        return "authorized" if status == 3 else "refused"
    except Exception:
        return "refused"


def _is_continuity_name(name: str, model: str = "", dev_type: str = "") -> bool:
    combined = f"{name} {model} {dev_type}".lower()
    return any(h in combined for h in _CONTINUITY_HINTS)


def _is_builtin_camera(name: str, model: str = "", dev_type: str = "") -> bool:
    if _is_continuity_name(name, model, dev_type):
        return False
    combined = f"{name} {model} {dev_type}".lower()
    return any(h in combined for h in _BUILTIN_HINTS)


def _list_camera_devices_detailed() -> list[dict[str, Any]]:
    """Query AVFoundation video devices in OpenCV CAP_AVFOUNDATION uniqueID-sorted order."""
    try:
        from AVFoundation import AVCaptureDevice, AVMediaTypeMuxed, AVMediaTypeVideo

        video_devs = list(AVCaptureDevice.devicesWithMediaType_(AVMediaTypeVideo) or [])
        muxed_devs = list(AVCaptureDevice.devicesWithMediaType_(AVMediaTypeMuxed) or [])
        raw = sorted(video_devs + muxed_devs, key=lambda d: str(d.uniqueID() or ""))
    except Exception:
        return []

    out: list[dict[str, Any]] = []
    for idx, dev in enumerate(raw):
        name = str(dev.localizedName() or f"Camera {idx}")
        unique_id = str(dev.uniqueID() or f"camera-{idx}")
        model = str(dev.modelID() or "") if hasattr(dev, "modelID") else ""
        dev_type = str(dev.deviceType() or "") if hasattr(dev, "deviceType") else ""
        out.append(
            {
                "id": unique_id,
                "name": name,
                "index": idx,
                "builtin": _is_builtin_camera(name, model, dev_type),
                "continuity": _is_continuity_name(name, model, dev_type),
            }
        )
    return out


def list_camera_devices() -> list[dict[str, Any]]:
    """Return protocol-ready list of `{id, name, index}` dicts in OpenCV index order."""
    return [
        {"id": d["id"], "name": d["name"], "index": d["index"]}
        for d in _list_camera_devices_detailed()
    ]


def _select_camera_entry(
    device: str | None = None,
    devices: list[dict[str, Any]] | None = None,
) -> dict[str, Any] | None:
    detailed = devices if devices is not None else _list_camera_devices_detailed()
    if not detailed:
        return None

    if device is not None and str(device).strip():
        target = str(device).strip()
        # 1. Exact uniqueID match
        for d in detailed:
            if d.get("id") == target:
                return d
        # 2. Exact localizedName match
        for d in detailed:
            if d.get("name") == target:
                return d
        # 3. Case-insensitive name match or substring
        t_low = target.lower()
        for d in detailed:
            if str(d.get("name", "")).lower() == t_low:
                return d
        for d in detailed:
            if t_low in str(d.get("name", "")).lower():
                return d
        # 4. Numeric index fallback
        if target.isdigit():
            want = int(target)
            for d in detailed:
                if int(d["index"]) == want:
                    return d

    # Prefer built-in Mac camera over Continuity iPhone / virtual cameras.
    for d in detailed:
        is_builtin = d.get("builtin")
        if is_builtin is None:
            is_builtin = _is_builtin_camera(str(d.get("name", "")))
        is_cont = d.get("continuity")
        if is_cont is None:
            is_cont = _is_continuity_name(str(d.get("name", "")))
        if is_builtin and not is_cont:
            return d

    for d in detailed:
        is_cont = d.get("continuity")
        if is_cont is None:
            is_cont = _is_continuity_name(str(d.get("name", "")))
        if not is_cont:
            return d

    return detailed[0]


def resolve_camera_index(
    device: str | None = None,
    devices: list[dict[str, Any]] | None = None,
) -> int | None:
    """Resolve a camera uniqueID / name / index to an OpenCV CAP_AVFOUNDATION index.

    When `device` is None or empty, prefers the built-in Mac camera over Continuity iPhone cameras.
    """
    entry = _select_camera_entry(device, devices)
    return int(entry["index"]) if entry is not None else None


def resolve_camera_unique_id(
    device: str | None = None,
    devices: list[dict[str, Any]] | None = None,
) -> str | None:
    """Resolve a camera spec to its exact macOS AVFoundation `uniqueID`."""
    entry = _select_camera_entry(device, devices)
    return str(entry["id"]) if entry is not None and entry.get("id") else None


class _AVFoundationCapture:
    """Direct macOS AVFoundation camera capture bound to an exact `uniqueID`.

    Eliminates OpenCV CAP_AVFOUNDATION integer-index drift and prevents macOS
    Continuity Camera (iPhone) from hijacking the built-in MacBook camera.
    """

    def __init__(
        self,
        unique_id: str,
        width: int = 1280,
        height: int = 720,
        fps: int = 30,
        *,
        start_suspended: bool = False,
    ):
        self.unique_id = unique_id
        self.width = int(width)
        self.height = int(height)
        self.fps = int(fps)
        self._start_suspended = bool(start_suspended)
        self._opened = False
        self._closed = False
        self._running_session = False
        self._cond = threading.Condition()
        self._latest_bgr: np.ndarray | None = None
        self._frame_seq = 0
        self._read_seq = 0
        self._session = None
        self._delegate = None
        self._output = None
        self._input = None
        self._queue_obj = None
        self.device_name: str = ""
        self._start()

    def _start(self) -> None:
        import CoreMedia
        import objc
        from AVFoundation import (
            AVCaptureDevice,
            AVCaptureDeviceInput,
            AVCaptureSession,
            AVCaptureSessionPreset1280x720,
            AVCaptureSessionPresetHigh,
            AVCaptureVideoDataOutput,
        )
        from Foundation import NSObject
        from Quartz import (
            CVPixelBufferGetBaseAddress,
            CVPixelBufferGetBytesPerRow,
            CVPixelBufferGetHeight,
            CVPixelBufferGetWidth,
            CVPixelBufferLockBaseAddress,
            CVPixelBufferUnlockBaseAddress,
            kCVPixelBufferLock_ReadOnly,
            kCVPixelBufferPixelFormatTypeKey,
            kCVPixelFormatType_32BGRA,
        )

        dev = AVCaptureDevice.deviceWithUniqueID_(self.unique_id)
        if dev is None:
            return
        self.device_name = str(dev.localizedName() or "")

        inp, err = AVCaptureDeviceInput.deviceInputWithDevice_error_(dev, None)
        if inp is None or err is not None:
            return

        session = AVCaptureSession.alloc().init()
        session.beginConfiguration()
        if session.canSetSessionPreset_(AVCaptureSessionPreset1280x720):
            session.setSessionPreset_(AVCaptureSessionPreset1280x720)
        elif session.canSetSessionPreset_(AVCaptureSessionPresetHigh):
            session.setSessionPreset_(AVCaptureSessionPresetHigh)

        if not session.canAddInput_(inp):
            session.commitConfiguration()
            return
        session.addInput_(inp)

        output = AVCaptureVideoDataOutput.alloc().init()
        output.setAlwaysDiscardsLateVideoFrames_(True)
        output.setVideoSettings_({str(kCVPixelBufferPixelFormatTypeKey): int(kCVPixelFormatType_32BGRA)})

        parent = self

        class _SampleDelegate(NSObject):
            def captureOutput_didOutputSampleBuffer_fromConnection_(self, _out, sample_buf, _conn):
                if parent._closed:
                    return
                pix = CoreMedia.CMSampleBufferGetImageBuffer(sample_buf)
                if pix is None:
                    return
                CVPixelBufferLockBaseAddress(pix, kCVPixelBufferLock_ReadOnly)
                try:
                    w = int(CVPixelBufferGetWidth(pix))
                    h = int(CVPixelBufferGetHeight(pix))
                    bpr = int(CVPixelBufferGetBytesPerRow(pix))
                    base = CVPixelBufferGetBaseAddress(pix)
                    if base is None or w <= 0 or h <= 0 or bpr < w * 4:
                        return
                    if isinstance(base, int):
                        raw = ctypes.string_at(base, h * bpr)
                    else:
                        # PyObjC returns an objc.varlist / memoryview-compatible buffer
                        raw = bytes(base.as_buffer(h * bpr)) if hasattr(base, "as_buffer") else bytes(memoryview(base)[: h * bpr])
                    bgra = np.frombuffer(raw, dtype=np.uint8).reshape((h, bpr // 4, 4))
                    bgr = np.ascontiguousarray(bgra[:, :w, :3])
                except Exception:
                    return
                finally:
                    CVPixelBufferUnlockBaseAddress(pix, kCVPixelBufferLock_ReadOnly)

                with parent._cond:
                    parent._latest_bgr = bgr
                    parent._frame_seq += 1
                    parent._cond.notify_all()

        libdispatch = ctypes.CDLL("/usr/lib/system/libdispatch.dylib")
        libdispatch.dispatch_queue_create.argtypes = [ctypes.c_char_p, ctypes.c_void_p]
        libdispatch.dispatch_queue_create.restype = ctypes.c_void_p
        q_ptr = libdispatch.dispatch_queue_create(b"com.sayless.avcapture", None)
        q_obj = objc.objc_object(c_void_p=q_ptr)

        delegate = _SampleDelegate.alloc().init()
        output.setSampleBufferDelegate_queue_(delegate, q_obj)

        if not session.canAddOutput_(output):
            session.commitConfiguration()
            return
        session.addOutput_(output)
        session.commitConfiguration()

        self._session = session
        self._input = inp
        self._output = output
        self._delegate = delegate
        self._queue_obj = q_obj
        if self._start_suspended:
            self._opened = True
            self._running_session = False
        else:
            session.startRunning()
            self._running_session = bool(session.isRunning())
            self._opened = self._running_session

    def suspend(self) -> None:
        """Stop sensor capture (green LED off) while keeping session configured for fast resume."""
        with self._cond:
            if not self._running_session:
                return
            self._running_session = False
            self._latest_bgr = None
            self._cond.notify_all()
        try:
            if self._session is not None:
                self._session.stopRunning()
        except Exception:
            pass

    def resume(self) -> bool:
        """Start sensor capture on the already-configured AVCaptureSession."""
        with self._cond:
            if self._closed or self._session is None:
                return False
            if self._running_session:
                return True
            self._latest_bgr = None
            self._read_seq = self._frame_seq
        try:
            self._session.startRunning()
            ok = bool(self._session.isRunning())
        except Exception:
            ok = False
        with self._cond:
            self._running_session = ok
            self._cond.notify_all()
        return ok

    def isOpened(self) -> bool:
        return self._opened and not self._closed

    def set(self, _prop: int, _val: float) -> bool:
        return True

    def read(self) -> tuple[bool, np.ndarray | None]:
        with self._cond:
            if self._closed:
                return False, None
            if self._frame_seq == self._read_seq:
                self._cond.wait(timeout=0.5)
            if self._closed or self._latest_bgr is None or self._frame_seq == self._read_seq:
                return False, None
            self._read_seq = self._frame_seq
            return True, self._latest_bgr

    def release(self) -> None:
        with self._cond:
            self._closed = True
            self._opened = False
            self._latest_bgr = None
            self._cond.notify_all()
        try:
            if self._output is not None:
                self._output.setSampleBufferDelegate_queue_(None, None)
        except Exception:
            pass
        try:
            if self._session is not None:
                self._session.stopRunning()
        except Exception:
            pass
        self._session = None
        self._output = None
        self._input = None
        self._delegate = None
        self._queue_obj = None


@dataclass(frozen=True)
class CutDecision:
    """Decision returned by `PauseSegmenter.check(frames)`."""

    action: str  # "none" | "cut" | "trim_leading"
    cut_end: int = 0
    next_start: int = 0
    reason: str = ""  # "pause" | "soft_cap" | "hard_cap" | "leading_still"


def _still_runs(still_mask: np.ndarray) -> list[tuple[int, int]]:
    """Return maximal contiguous `[start, end)` runs where `still_mask` is True."""
    runs: list[tuple[int, int]] = []
    n = len(still_mask)
    i = 0
    while i < n:
        if still_mask[i]:
            s = i
            while i < n and still_mask[i]:
                i += 1
            runs.append((s, i))
        else:
            i += 1
    return runs


def _split_pause_bounds(
    ts: np.ndarray,
    s: int,
    e: int,
    keep_side: float = KEEP_STILL_SIDE_SEC,
) -> tuple[int, int]:
    """Compute non-overlapping `(cut_end, next_start)` inside still run `[s, e)`.

    Guarantees `s <= cut_end <= next_start <= e`, keeping up to `keep_side` seconds
    of stillness on each side of the cut and NEVER duplicating lip-movement frames.
    """
    n = len(ts)
    pause_start_ts = float(ts[s - 1])
    pause_end_ts = float(ts[e]) if e < n else float(ts[-1])
    mid_ts = 0.5 * (pause_start_ts + pause_end_ts)

    chunk1_limit = min(pause_start_ts + keep_side, mid_ts)
    chunk2_floor = max(pause_end_ts - keep_side, mid_ts)

    # First index in [s, e] strictly after chunk1_limit
    cut_end = s
    while cut_end < e and float(ts[cut_end]) <= chunk1_limit:
        cut_end += 1

    # First index in [cut_end, e] at or after chunk2_floor
    next_start = cut_end
    while next_start < e and float(ts[next_start]) < chunk2_floor:
        next_start += 1

    return cut_end, next_start


class PauseSegmenter:
    """Pure, pause-based sentence cutter for dictation holds (NEVER used for reader takes).

    Rules:
    - Locks a sentence when lips have been still for >= 0.75 s (`PAUSE_LOCK_SEC`),
      keeping up to 0.30 s of stillness on each side and never duplicating lip movement.
    - Past 9.0 s in an active chunk, cuts at the next pause of >= 0.25 s.
    - By 11.0 s (or >= 285 resampled 25 fps frames), hard-cuts at the stillest moment
      in the last 2.0 s with zero overlap.
    """

    def __init__(
        self,
        *,
        resting_movement: float = 0.002,
        pause_lock_sec: float = PAUSE_LOCK_SEC,
        keep_still_side_sec: float = KEEP_STILL_SIDE_SEC,
        soft_cap_sec: float = SOFT_CAP_SEC,
        soft_pause_sec: float = SOFT_PAUSE_SEC,
        hard_cap_sec: float = HARD_CAP_SEC,
        hard_lookback_sec: float = HARD_LOOKBACK_SEC,
    ):
        self.resting_movement = float(max(0.0005, min(0.012, resting_movement)))
        self.pause_lock_sec = float(pause_lock_sec)
        self.keep_still_side_sec = float(keep_still_side_sec)
        self.soft_cap_sec = float(soft_cap_sec)
        self.soft_pause_sec = float(soft_pause_sec)
        self.hard_cap_sec = float(hard_cap_sec)
        self.hard_lookback_sec = float(hard_lookback_sec)

    def update_resting(self, obs_list: list[FaceObs | None]) -> float:
        """Update resting lip-movement baseline from idle frames."""
        s = mouth_series(obs_list)
        if s is None or len(s) < 5:
            return self.resting_movement
        m = movement(s)
        est = float(np.median(m))
        self.resting_movement = float(max(0.0005, min(0.012, est)))
        return self.resting_movement

    def _threshold(self, mov: np.ndarray) -> float:
        return max(0.004, self.resting_movement * 2.2, 0.20 * float(np.percentile(mov, 90)))

    def _hard_cut(self, ts: np.ndarray, mov: np.ndarray | None) -> CutDecision:
        n = len(ts)
        if n <= 1:
            return CutDecision("none")
        floor_ts = float(ts[-1]) - self.hard_lookback_sec
        lo = int(np.searchsorted(ts, floor_ts, side="left"))
        lo = max(1, min(lo, n - 1))
        hi = n - 1
        if mov is not None and len(mov) == n:
            cut_idx = lo + int(np.argmin(mov[lo : hi + 1]))
        else:
            cut_idx = (lo + hi) // 2
        cut_idx = max(1, min(cut_idx, n - 1))
        return CutDecision(action="cut", cut_end=cut_idx, next_start=cut_idx, reason="hard_cap")

    def check(self, frames: list[Frame]) -> CutDecision:
        """Inspect current unfinished dictation buffer and decide whether to cut or trim."""
        n = len(frames)
        if n < 2:
            return CutDecision("none")

        ts = np.array([f.ts for f in frames], dtype=np.float64)
        duration = float(ts[-1] - ts[0])
        resampled_est = int(round(duration * 25.0)) + 1
        hard_triggered = duration >= self.hard_cap_sec or resampled_est >= HARD_CAP_RESAMPLED_FRAMES

        obs_list = [f.obs for f in frames]
        series = mouth_series(obs_list)
        if series is None:
            if hard_triggered:
                return self._hard_cut(ts, None)
            if duration >= LEADING_STILL_TRIM_AFTER_SEC:
                keep_from = int(np.searchsorted(ts, float(ts[-1]) - LEADING_STILL_KEEP_SEC, side="left"))
                if keep_from > 0:
                    return CutDecision("trim_leading", 0, keep_from, "leading_still")
            return CutDecision("none")

        mov = movement(series)
        thr = self._threshold(mov)
        active_idx = np.flatnonzero(mov > thr)
        has_speech = len(active_idx) >= MIN_ACTIVE_FRAMES and float(motion_score(obs_list)) >= MIN_MOTION

        if not has_speech:
            if hard_triggered:
                return self._hard_cut(ts, mov)
            if duration >= LEADING_STILL_TRIM_AFTER_SEC:
                keep_from = int(np.searchsorted(ts, float(ts[-1]) - LEADING_STILL_KEEP_SEC, side="left"))
                if keep_from > 0:
                    return CutDecision("trim_leading", 0, keep_from, "leading_still")
            return CutDecision("none")

        first_active = int(active_idx[0])
        still_mask = mov <= thr
        runs = _still_runs(still_mask)

        # Collect valid pauses occurring after real speech.
        valid_pauses: list[tuple[int, int, float]] = []
        for s, e in runs:
            if s <= first_active:
                continue
            prefix_dur = float(ts[s - 1] - ts[0])
            if prefix_dur < MIN_CHUNK_DURATION_SEC:
                continue
            if int(np.count_nonzero(mov[:s] > thr)) < MIN_ACTIVE_FRAMES:
                continue
            if float(motion_score(obs_list[:s])) < MIN_MOTION:
                continue
            pause_start_ts = float(ts[s - 1])
            pause_end_ts = float(ts[e]) if e < n else float(ts[-1])
            pause_dur = pause_end_ts - pause_start_ts
            valid_pauses.append((s, e, pause_dur))

        # Regime A: Normal pause lock (>= 0.75 s stillness) — earliest qualifying pause.
        for s, e, pause_dur in valid_pauses:
            if pause_dur >= self.pause_lock_sec:
                cut_end, next_start = _split_pause_bounds(ts, s, e, self.keep_still_side_sec)
                return CutDecision("cut", cut_end, next_start, "pause")

        # Regime B: Soft cap (>= 9.0 s) — latest pause >= 0.25 s.
        if duration >= self.soft_cap_sec:
            for s, e, pause_dur in reversed(valid_pauses):
                if pause_dur >= self.soft_pause_sec and (float(ts[s - 1] - ts[0]) >= 0.5):
                    cut_end, next_start = _split_pause_bounds(ts, s, e, self.keep_still_side_sec)
                    return CutDecision("cut", cut_end, next_start, "soft_cap")

        # Regime C: Hard cap (>= 11.0 s or >= 285 resampled frames) — stillest moment in last 2.0 s, zero overlap.
        if hard_triggered:
            return self._hard_cut(ts, mov)

        return CutDecision("none")

    def split_remaining(self, frames: list[Frame]) -> list[list[Frame]]:
        """Split a completed buffer (e.g. on hold_end) so no chunk exceeds the hard cap."""
        chunks: list[list[Frame]] = []
        buf = list(frames)
        while buf:
            dec = self.check(buf)
            if dec.action == "cut" and dec.cut_end > 0:
                chunks.append(buf[: dec.cut_end])
                buf = buf[dec.next_start :]
            elif dec.action == "trim_leading" and dec.next_start > 0:
                buf = buf[dec.next_start :]
            else:
                chunks.append(buf)
                break
        return chunks


class LiveCamera(CameraEngine):
    """Low-memory, permission-safe CameraEngine subclass for `sayless.helper`.

    - Marks `frame.tracked = track` on every frame (fixes bug #3 short-take tracking ratio).
    - Drops `frame.bgr = None` immediately after tracking & optional preview JPEG encoding
      (fixes bug #7: 60 s hold stays well under 500 MB and releases locked chunks immediately).
    - Never opens the real macOS camera without authorization (fixes bug #17).
    - Never silently auto-terminates a dictation hold at 12 s (fixes bug #1).
    """

    def __init__(
        self,
        on_segment: Callable[[list[Frame]], None] | None = None,
        *,
        camera_index: int | str = 0,
        device_id: str | None = None,
        on_demand: bool = False,
        width: int = 1280,
        height: int = 720,
        fps: int = 30,
        preroll: float = 0.30,
        postroll: float = 0.15,
        max_seconds: float = 3600.0,
        preview_fps: float = 15.0,
        preview_width: int = 480,
        preview_quality: int = 70,
        replay_fast: bool = False,
        on_frame: Callable[[Frame, FaceSignal, str | None], None] | None = None,
        permission_checker: Callable[[], str] | None = None,
        paths: SaylessPaths | None = None,
    ):
        ensure_kit_path(paths)
        super().__init__(
            on_segment=on_segment or (lambda _frames: None),
            camera_index=camera_index,
            width=width,
            height=height,
            fps=fps,
            preroll=preroll,
            postroll=postroll,
            max_seconds=max_seconds,
        )
        self.device_id = device_id
        self.on_demand = bool(on_demand)
        self._active_event = threading.Event()
        if not self.on_demand:
            self._active_event.set()
        self._cap_ref: Any = None
        self._hold_has_frame: bool = False
        self.preview_fps = float(preview_fps)
        self.preview_width = int(preview_width)
        self.preview_quality = int(preview_quality)
        self.replay_fast = bool(replay_fast)
        self.on_frame = on_frame
        self._permission_checker = permission_checker

        self.camera_state: str = "off"
        self.preview_enabled: bool = False
        self.latest_jpeg: str | None = None
        self.latest_signal: FaceSignal = FaceSignal(
            seen=False, open=0.0, steady=False, distance="ok", light="ok"
        )
        self._tracked_history: deque[tuple[float, bool]] = deque(maxlen=120)
        self._idle_obs: deque[FaceObs | None] = deque(maxlen=90)
        self._resting_movement: float = 0.002
        self._hold_gen: int = 0
        self._hold_mode: str | None = None
        self._auto_finish_enabled: bool = False

    @property
    def resting_movement(self) -> float:
        with self.lock:
            return self._resting_movement

    def _update_demand_locked(self) -> tuple[bool, Any]:
        """Must be called with `self.lock` held. Returns `(should_be_active, cap_ref)`."""
        want_active = (not self.on_demand) or self.preview_enabled or (self.segment is not None)
        if want_active:
            self._active_event.set()
        else:
            self._active_event.clear()
        return want_active, self._cap_ref

    def _apply_demand(self, want_active: bool, cap: Any) -> None:
        if not self.on_demand or cap is None:
            return
        if want_active and hasattr(cap, "resume"):
            cap.resume()
        elif not want_active and hasattr(cap, "suspend"):
            cap.suspend()

    def set_preview(self, on: bool) -> None:
        with self.lock:
            self.preview_enabled = bool(on)
            self.full_rate = bool(on)
            if not on:
                self.latest_jpeg = None
            want_active, cap = self._update_demand_locked()
        self._apply_demand(want_active, cap)

    def get_latest_preview(self) -> tuple[FaceSignal, str | None]:
        with self.lock:
            return self.latest_signal, self.latest_jpeg

    def has_hold_frame(self) -> bool:
        with self.lock:
            return self._hold_has_frame

    def start_hold(self, mode: str = "dictate") -> int:
        """Start capturing a hold segment (dictate or read); returns hold generation token."""
        with self.lock:
            now = time.monotonic()
            self._hold_gen += 1
            self._hold_mode = mode
            self._auto_finish_enabled = False
            was_active = self._active_event.is_set()
            self._hold_has_frame = was_active and (len(self.ring) > 0)
            if self.on_demand and not was_active:
                self.latest_signal = FaceSignal(seen=False, open=0.0, steady=False, distance="ok", light="ok")
            self.segment = [] if (self.rewind or (self.on_demand and not was_active)) else [f for f in self.ring if f.ts >= now - self.preroll]
            self.stop_at = None
            self._rewind_now = self.rewind
            gen = self._hold_gen
            want_active, cap = self._update_demand_locked()
        self._apply_demand(want_active, cap)
        return gen

    def snapshot_segment(self, hold_gen: int | None = None) -> list[Frame]:
        with self.lock:
            if self.segment is None:
                return []
            if hold_gen is not None and hold_gen != self._hold_gen:
                return []
            return list(self.segment)

    def pop_segment_prefix(
        self,
        cut_end: int,
        next_start: int,
        hold_gen: int | None = None,
    ) -> list[Frame]:
        """Atomically pop `segment[:cut_end]` and keep `segment[next_start:]`."""
        with self.lock:
            if self.segment is None:
                return []
            if hold_gen is not None and hold_gen != self._hold_gen:
                return []
            if cut_end <= 0 or cut_end > len(self.segment):
                return []
            chunk = self.segment[:cut_end]
            self.segment = self.segment[min(next_start, len(self.segment)) :]
            return chunk

    def trim_segment_prefix(self, next_start: int, hold_gen: int | None = None) -> None:
        with self.lock:
            if self.segment is None:
                return
            if hold_gen is not None and hold_gen != self._hold_gen:
                return
            if 0 < next_start <= len(self.segment):
                self.segment = self.segment[next_start:]

    def finish_hold(self, hold_gen: int | None = None, postroll: float | None = None) -> list[Frame]:
        """Wait for optional postroll, then end the hold and return remaining frames."""
        wait = self.postroll if postroll is None else float(postroll)
        if wait > 0 and self.running and self.camera_state == "on":
            deadline = time.monotonic() + wait
            while time.monotonic() < deadline and self.running:
                with self.lock:
                    if self.segment is None or (hold_gen is not None and hold_gen != self._hold_gen):
                        return []
                time.sleep(min(0.015, max(0.0, deadline - time.monotonic())))
        with self.lock:
            if self.segment is None:
                return []
            if hold_gen is not None and hold_gen != self._hold_gen:
                return []
            remaining = self.segment
            self.segment = None
            self.stop_at = None
            self._hold_mode = None
            self._hold_has_frame = False
            self._hold_gen += 1
            want_active, cap = self._update_demand_locked()
        self._apply_demand(want_active, cap)
        return remaining

    def cancel_hold(self, hold_gen: int | None = None) -> None:
        with self.lock:
            if hold_gen is not None and hold_gen != self._hold_gen:
                return
            self.segment = None
            self.stop_at = None
            self._hold_mode = None
            self._hold_has_frame = False
            self._hold_gen += 1
            want_active, cap = self._update_demand_locked()
        self._apply_demand(want_active, cap)

    def shutdown(self) -> None:
        self.running = False
        self._active_event.set()
        super().shutdown()

    def start_segment(self):
        """Legacy CameraEngine compatibility."""
        with self.lock:
            now = time.monotonic()
            self._hold_gen += 1
            self._auto_finish_enabled = True
            self.segment = [] if self.rewind else [f for f in self.ring if f.ts >= now - self.preroll]
            self.stop_at = None
            self._rewind_now = self.rewind

    def _encode_preview_jpeg(self, small_bgr: np.ndarray) -> str | None:
        h, w = small_bgr.shape[:2]
        if w > self.preview_width:
            img = cv2.resize(
                small_bgr,
                (self.preview_width, int(round(h * self.preview_width / w))),
                interpolation=cv2.INTER_AREA,
            )
        else:
            img = small_bgr
        ok, buf = cv2.imencode(".jpg", img, [int(cv2.IMWRITE_JPEG_QUALITY), self.preview_quality])
        if not ok:
            return None
        return base64.b64encode(buf.tobytes()).decode("ascii")

    def run(self):
        w, h, fps = self.size
        replay = isinstance(self.camera_index, str)

        if not replay:
            perm = (
                self._permission_checker()
                if self._permission_checker is not None
                else camera_permission_state()
            )
            if perm != "authorized":
                self.camera_state = "refused"
                self.error = "Camera access not authorized."
                self.ready.set()
                return

        if replay:
            cap = cv2.VideoCapture(self.camera_index)
            file_fps = cap.get(cv2.CAP_PROP_FPS) or 25.0
            if not (1.0 < file_fps < 240.0):
                file_fps = 25.0
        else:
            file_fps = float(fps)
            uid = self.device_id or resolve_camera_unique_id(str(self.camera_index))
            cap = None
            if uid:
                try:
                    av_cap = _AVFoundationCapture(
                        uid,
                        width=w,
                        height=h,
                        fps=fps,
                        start_suspended=self.on_demand and not self._active_event.is_set(),
                    )
                    if av_cap.isOpened():
                        cap = av_cap
                    else:
                        av_cap.release()
                except Exception:
                    cap = None
            if cap is None:
                cap = cv2.VideoCapture(int(self.camera_index), cv2.CAP_AVFOUNDATION)

        if not cap.isOpened():
            devices = [] if replay else list_camera_devices()
            self.camera_state = "busy" if devices else "missing"
            self.error = "Can't open this camera."
            self.ready.set()
            return

        if not replay:
            cap.set(cv2.CAP_PROP_FRAME_WIDTH, w)
            cap.set(cv2.CAP_PROP_FRAME_HEIGHT, h)
            cap.set(cv2.CAP_PROP_FPS, fps)

        tracker = FaceTracker(video_mode=True)
        with self.lock:
            self._cap_ref = cap
            want_now, _ = self._update_demand_locked()
        if want_now:
            self._apply_demand(True, cap)
        stamps: deque[float] = deque(maxlen=30)
        self.camera_state = "on"
        self.ready.set()
        next_due = time.monotonic()
        last_preview_ts = 0.0
        count = 0
        try:
            while self.running:
                if self.on_demand and not self._active_event.is_set():
                    self._active_event.wait(timeout=0.1)
                    continue
                if self._rewind_now:
                    cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
                    self._rewind_now = False
                    next_due = time.monotonic()
                ok, bgr = cap.read()
                if not ok:
                    if replay:
                        cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
                        continue
                    time.sleep(0.01)
                    continue
                if replay and not self.replay_fast:
                    next_due = max(next_due + 1.0 / file_fps, time.monotonic() - 0.05)
                    time.sleep(max(0.0, next_due - time.monotonic()))

                ts = time.monotonic()
                count += 1
                with self.lock:
                    is_recording = self.segment is not None
                    want_full = self.full_rate
                    want_preview = self.preview_enabled
                track = is_recording or want_full or (count % self.idle_every == 0)

                small = to_work_size(bgr)
                obs = tracker(cv2.cvtColor(small, cv2.COLOR_BGR2RGB), ts * 1000.0) if track else None
                gray = cv2.cvtColor(small, cv2.COLOR_BGR2GRAY)

                jpeg_b64: str | None = None
                if want_preview and (ts - last_preview_ts) >= (1.0 / max(1.0, self.preview_fps)):
                    jpeg_b64 = self._encode_preview_jpeg(small)
                    last_preview_ts = ts

                # Drop color image immediately so 60 s holds stay well under 500 MB.
                del small
                frame = Frame(ts, None, gray, obs)
                frame.tracked = track  # type: ignore[attr-defined]

                if obs is not None:
                    self.last_obs, self.last_obs_ts = obs, ts
                elif track:
                    self.last_obs = None

                if track:
                    self._tracked_history.append((ts, obs is not None))
                    if not is_recording:
                        self._idle_obs.append(obs)
                        if len(self._idle_obs) >= 15 and count % 15 == 0:
                            s = mouth_series(list(self._idle_obs))
                            if s is not None and len(s) >= 5:
                                est = float(np.median(movement(s)))
                                with self.lock:
                                    self._resting_movement = float(max(0.0005, min(0.012, est)))

                # Expire stale last_obs if tracking hasn't seen a face recently.
                effective_obs = obs if track else (self.last_obs if (ts - self.last_obs_ts) < 0.6 else None)
                signal = compute_face_signal(effective_obs, gray, self._tracked_history, now=ts)

                stamps.append(ts)
                if len(stamps) > 1:
                    self.measured_fps = (len(stamps) - 1) / max(1e-6, stamps[-1] - stamps[0])

                done = None
                with self.lock:
                    self.latest = frame
                    self.latest_signal = signal
                    if jpeg_b64 is not None:
                        self.latest_jpeg = jpeg_b64
                    self.ring.append(frame)
                    if self.segment is not None:
                        self._hold_has_frame = True
                        self.segment.append(frame)
                        if self._auto_finish_enabled:
                            too_long = ts - self.segment[0].ts > self.max_seconds
                            if too_long and self.stop_at is None:
                                self.stop_at = ts
                            if self.stop_at is not None and ts >= self.stop_at:
                                done, self.segment, self.stop_at = self.segment, None, None

                if self.on_frame is not None:
                    try:
                        self.on_frame(frame, signal, jpeg_b64)
                    except Exception:
                        pass
                if done:
                    self.on_segment(done)
        finally:
            with self.lock:
                self._cap_ref = None
            cap.release()
            tracker.close()
            if self.camera_state == "on":
                self.camera_state = "off"
