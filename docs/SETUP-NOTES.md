# Setup Notes

Operational details about the local setup that are not already covered in [README.md](../README.md), [DECODE-BENCHMARK.md](DECODE-BENCHMARK.md), or [DATA-COLLECTION-PLAN.md](DATA-COLLECTION-PLAN.md). No recordings, transcripts, or hashes are stored here.

## 1. Environment & What Was Installed

- **Host:** Apple M4 Max (14 CPU cores, 36 GB RAM, macOS 26.2).
- **Pre-existing tools reused (no Homebrew installs performed):**
  - Homebrew Python 3.12 framework (`/opt/homebrew/opt/python@3.12/Frameworks/Python.framework/Versions/3.12`)
  - `uv`, `ffmpeg`, `git`, `clang`, `swiftc`, and Xcode Command Line Tools
- **Local runtime unpacked:** Extracted `Mac-Trial.zip` into `~/local-models/sayless-local/Mac-Trial/`.
- **Base models copied locally (no network re-downloads):** Copied the pre-converted runtime directories (`sd/` containing the FLARE visual model + MediaPipe `face_landmarker.task`, and `language/` containing Qwen2.5-0.5B) directly into `~/local-models/sayless-local/Mac-Trial/.cache/` instead of running `install-mac.sh`, skipping the ~4.85 GB + ~1 GB upstream downloads.
- **Python environment:** Created `~/local-models/sayless-local/Mac-Trial/.venv` with `uv` (Python 3.12) and installed the 56 pinned packages from `mac.lock` (including `torch==2.9.1`, `transformers==4.57.3`, `mediapipe==0.10.32`, `opencv-contrib-python==4.12.0.88`, `sentencepiece==0.2.1`, `pyobjc-*==13.x`, and `faster-whisper==1.2.1`), then created the `.venv/.trial-ready` marker.
- **Local hotkey tweak in `Mac-Trial`:** Updated `~/local-models/sayless-local/Mac-Trial/dictate.py` to default push-to-talk from `right_option` (which collided with an existing voice-to-text app) to `right_shift`, with a `SAYLESS_KEY` environment-variable override.
- **Installed app bundle:** Built and ad-hoc signed `~/Applications/Sayless.app` (`com.sayless.app`) via `bash scripts/build-app.sh --no-open`.

## 2. Where Things Live (Outside Git)

- **Git-ignored private files left untouched in repo root:**
  - `Silent-Dictation/` — immutable historical handoff archive
  - `CLOUDY-TRANSFER-README.md` — transfer notes
- **Local runtime root (`~/local-models/sayless-local/`, default `SAYLESS_HOME`):**
  - `Mac-Trial/` — unpacked trial package, `.venv/`, `.cache/{sd,language}/`, local checkpoints, and `Reading-Recorder/`
  - `reserved_hashes.json` — local sealed-sentence evaluation guard (moved out of `src/sayless/` so it is never committed)
  - `benchmarks/decode-bench.json` — raw M4 Max benchmark output
  - `runs/`, `data/`, `data/corrections/` — created, currently empty
  - `logs/app.log` and `app.lock` — runtime log and single-instance lock for `Sayless.app`
  - `config.json` — not created yet; written on the first `sayless promote` or menu-bar setting change
- **App bundle:** `~/Applications/Sayless.app`

## 3. Commands Confirmed Working

- **Offline archive & checkpoint verification (from `Silent-Dictation/`):**
  ```bash
  python3.12 -B verify.py
  ~/local-models/sayless-local/Mac-Trial/.venv/bin/python -B verify.py --weights --replay
  ```
- **Stock `Mac-Trial` preview (from `~/local-models/sayless-local/Mac-Trial/`):**
  ```bash
  bash Trial.command check
  bash Trial.command lora        # live webcam test worked in Terminal with Camera + Input Monitoring
  SAYLESS_KEY=right_command bash Trial.command lora
  ```
- **Sayless CLI & benchmark (from repo root):**
  ```bash
  ./scripts/sayless bench
  ./scripts/sayless preview --profile lora_fast --replay ~/local-models/sayless-local/Mac-Trial/sample.mp4 --end 2.73
  ./scripts/sayless preview --profile lora_fast
  ```
- **Automated test suite (8/8 passing):**
  ```bash
  PYTHONPATH=src HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 PYTORCH_ENABLE_MPS_FALLBACK=1 \
    ~/local-models/sayless-local/Mac-Trial/.venv/bin/python -m unittest discover -s tests -v
  ```
- **App build, signature check, and headless self-check:**
  ```bash
  bash scripts/build-app.sh --no-open
  codesign -v ~/Applications/Sayless.app
  ~/Applications/Sayless.app/Contents/MacOS/Sayless --self-check
  ```

## 4. What Failed & Known Gotchas

- **`Sayless.app` launch crash in Camera permission prompt (unfixed):**
  - Calling upstream `silentdict.permissions.ensure_camera_access()` crashes with:
    `OC_PythonException: ValueError: <lambda>: did not return None, expecting void return value`
  - Cause: upstream `permissions.py` passes `lambda granted: answer.setdefault("granted", bool(granted))` (which returns a `bool`) to `AVCaptureDevice.requestAccessForMediaType_completionHandler_`, and PyObjC 13 strictly requires void completion blocks to return `None`.
  - Fix needed: replace with a local helper in `src/sayless/app.py` (and `src/sayless/cli.py`) whose completion handler returns `None`.
- **Missing Recording HUD debounce (minor UX bug):**
  - `PushToTalk` cancels normal `Shift + letter` typing cleanly, but `src/sayless/app.py` displays the Recording pill immediately on key-down without a ~150–200 ms debounce, so ordinary typing can briefly flash the pill.
- **Resolved issues already fixed in the repo:**
  - Homebrew Python 3.12 framework paths: `scripts/build-app.sh` queries `sysconfig.get_path('include')` and `sysconfig.get_config_var('LIBDIR')` instead of assuming `$PYHOME/include`.
  - Missing `python -m sayless` entry point: added `src/sayless/__main__.py`.
  - `transformers==4.57.3` in-place `DynamicCache` mutation: `FastRanker` rebuilds a fresh `DynamicCache` per batch from cloned prefix KV tensors and matches uncached log-probabilities in tests.

## 5. Half-Finished / Not Yet Done

- **`Sayless.app` interactive launch & permissions:** Passes `--self-check`, but real GUI launch is blocked on the `ensure_camera_access` PyObjC bug above. Camera, Input Monitoring, and Accessibility permissions for `Sayless.app` have not been granted yet.
- **App icon & menu-bar icon:** Currently displays plain `"Sayless"` text in the menu bar and has no `AppIcon.icns`. Icon concepts and a UX brief were explored, but no final icon has been chosen or wired in.
- **Real personal data, `Reading-Recorder`, and M4 Max retraining:** `src/sayless/train.py` and `src/sayless/eval.py` have only been tested on synthetic/public fixtures. `Reading-Recorder` (Swift compilation, camera shutdown, compact export) has not been tested on-device, and no `dev-v2` evaluation wave or real retrain has been run.
- **Streaming & removing the 12s cap:** `MAX_SECONDS = 12.0` is still a software cap. Incremental ConvNeXt frontend streaming, pause-based chunking, and live speculative HUD drafts were evaluated conceptually but not implemented.
- **Deferred extensions:** Coast Local screen-context reranking (`ContextProvider` protocol stub only in `src/sayless/engine.py`) and AirPods motion (`CMHeadphoneMotionManager`) are intentionally deferred until after more personal data is collected.
