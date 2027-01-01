# sayless Progress

Current branch: `native-app` (local only, never pushed)
Current phase: **Phases 0–4 COMPLETE — ready for Vivek's live run in `~/Applications/sayless dev.app`**

## Phase 0 — Set up (Done)

- Copied handoff folders (`design/`, `docs/BUILD-PLAN.md`, `docs/PACKAGING-PLAN.md`, `.agents/rules/sayless-design.md`, `.claude/rules/sayless-design.md`) into project root without overwriting existing `docs/`.
- Created branch `native-app` and committed handoff files (`776d9a1`).
- **Baseline unit tests (`unittest discover -s tests -v`):** 8/8 passed.
- **Baseline benchmark (`./scripts/sayless bench`, saved to `~/local-models/sayless-local/benchmarks/baseline-phase0.json`):**
  - `sample.mp4` (0–2.73s) exact text across all 4 presets: `"I wonder what this is about."`
  - `lora_fast`: 2.7s **105.7 ms** (enc 50 + dec 37 + rnk 18), 5.5s **180.3 ms**, 8.2s **292.2 ms**; `blind.mp4` **6/58** (7/10 exact, med **149.6 ms**)
  - `lora_accurate`: 2.7s **121.8 ms**; `blind.mp4` **6/58** (7/10 exact, med **214.5 ms**)
  - `standard`: 2.7s **123.6 ms**; `blind.mp4` **6/58** (8/10 exact, med **140.4 ms**)
  - `stock_mac_trial`: 2.7s **278.6 ms**; `blind.mp4` **6/58** (7/10 exact, med **334.0 ms**)
- **Original 95 training clips relocated & deduplicated:**
  - Copied the 95 training clips (330.4 MB) + approved sheets (`recorder-silent.csv`, `recorder-next45.csv`) into `~/local-models/sayless-local/data/original-95/` (`total=95, by_split={'silent': 95}`, 95/95 matching `lora.pt` prompt keys, 0 sealed matches under either hash).
  - Removed the 95 duplicate training videos from `~/Library/Application Support/mac-dictation-v2/` (with Vivek's approval; sealed `dev`/`test` clips untouched).
- **Sealed test list dual-hash audit:** `reserved_hashes.json` and `Reading-Recorder/reserved.json` are identical (55 hashes). Checked all 95 historical training sentences, `visual-95.pt` & `lora.pt` `prompt/` keys, and `calibration_en.txt` / `harvard.txt` under both hash styles: **0 matches**.

## Phase 1 — Proofs & Shared Foundation (Done — all 4 proofs PASSED)

- **Environment:** Apple M4 Max, macOS 26.2, Swift 6.2.3, local Apple Development signing identity, Apple `FoundationModels` available on-device.
- **Proof 1 (Swift -> Python camera under `com.sayless.app.dev`):** PASSED (`5` frames, `1920x1080`, MacBook Pro Camera cold start `1045.5 ms` / `first_frame_ms: 1049.4 ms`).
- **Proof 2 (Active `CGEventTap` Return swallowing in TextEdit):** PASSED (pure Accessibility, zero Automation prompt; Return swallowed down+up while draft open, passed through when no draft).
- **Rebuild permission persistence:** PASSED (all 3 permissions — Camera, Input Monitoring, Accessibility — survive release rebuilds).
- **Proof 3 (Non-activating edit `NSPanel` while TextEdit stays active):** PASSED (`frontmostApplication == com.apple.TextEdit` throughout, focus restored cleanly).
- **Proof 4 (Engine decode during live MPS LoRA training):** PASSED (`lora_fast` med `118.4 ms`, 5/5 exact `"I wonder what this is about."`).
- Built shared foundation: `src/sayless/protocol.py`, `scripts/fake_helper.py`, `scripts/build-dev-app.sh`, `app/Package.swift`, `Contract`, `Look` (bundled `Archivo-Variable.ttf`), `--show`, `--snapshot`, `--list-states`.

## Phase 2 — Parallel Build & Merge (Done — all 6 branches merged cleanly)

1. **Keys & System** (`app/Sources/State/`, `app/Sources/System/`): `DictationStateMachine`, `KeyEventTap`, `TextInserter`, `FocusManager`, `PermissionsManager`, `CameraDiscovery`, `SingleInstanceLock`, `SubprocessEngineClient`, `SubprocessTrainerClient`.
2. **HUD** (`app/Sources/HUD/`): `HUDPanel`, `HUDView`, `HUDWordsView`, `HUDEditField`, `HUDGeometry` — 10/10 exact pixel matches vs `design/pieces/*@2x.png`.
3. **Menu** (`app/Sources/Menu/`): `MenuPanel`, `MenuView`, `MenuViewModel`, `DraftStore`, `SettingsStore` — 7/7 exact pixel matches vs `design/pieces/menu-*@2x.png`.
4. **Setup & Training UI** (`app/Sources/Setup/`, `app/Sources/Training/`): `01`–`09` + `03b`, `08b`–`08d`, `40`–`46` — 20/20 exact pixel matches (`1920x1280`) vs `design/screens/*@2x.png`.
5. **App Wiring** (`app/Sources/App/`): `AppCoordinator`, `LocalTextEditor`, `SnapshotRunner`, `Diagnostics`, `main.swift`.
6. **Python Engine** (`src/sayless/helper.py`, `live.py`, `finish.py`, `engine.py`, `lora.py`): OS fd 1 isolation, pause-based sentence locking (60s hold < 100 MB, zero overlap), short-take tracked-frame fix, strict missing/mismatched checkpoint errors, built-in camera preference matching OpenCV's `devicesWithMediaType:` order.
7. **Python Trainer & Reader** (`src/sayless/train_worker.py`, `reader.py`, `verdict.py`, `train.py`, `data.py`, `eval.py`, `config.py`): full sentence reader (crops-only `.npz`, side locking before showing, dual-hash sealed filtering), paired sign-flip permutation `verdict.py`, deterministic CPU stop+add+resume, `caffeinate` while training, atomic `config.json` switching & rollback.

## Phase 3 — Integration, Offline Typed Edits, & Parity Verification (Done)

- **30-instruction typed-edit benchmark** (offline on M4 Max):
  - `MLX Qwen2.5-1.5B-Instruct-4bit` (839 MB, 4-shot): **28/30** (29/30 semantic), **105 ms median**, **114 ms p90**, **max 185 ms**, load 389 ms — selected as primary offline local editor (`src/sayless/edit.py`), with 5-min idle unload (`mx.clear_cache()`) so steady-state dictation RAM stays lean.
  - Apple `FoundationModels` (0 MB, macOS 26.2): **21/30**, **270 ms median**, **327 ms p90**, max 9.7 s cold start — wired as automatic zero-download fallback (`LocalTextEditor.swift`) if no local MLX model is present.
  - `MLX Qwen3-0.6B-4bit` (335 MB): **16/30**, **33 ms median** — kept as secondary fallback candidate only.
- **Post-integration baseline parity (`./scripts/sayless bench --quick`):**
  - `sample.mp4` exact text: `"I wonder what this is about."` across all 4 presets.
  - `blind.mp4`: `lora_fast` **6/58** (7/10 exact, med **130.3 ms**), `lora_accurate` **6/58** (7/10 exact, med **173.4 ms**), `standard` **6/58** (8/10 exact, med **138.2 ms**), `stock_mac_trial` **6/58** (7/10 exact, med **342.3 ms**).
  - `lora_fast` timings: 2.7s **106.2 ms** (+0.5% vs 105.7 ms baseline), 5.5s **169.2 ms**, 8.2s **258.5 ms**; bundled app release-to-draft **313.4 ms** (< 450 ms target).
- **Offline bundled-app check (`cwd=/tmp`, `HF_HUB_OFFLINE=1`):** verified `~/Applications/sayless dev.app/Contents/Resources/python` runs `sayless.helper`, decodes, runs MLX typed edits, rejects no-op edits, and serves reader sentences with zero repo path dependency.

## Phase 4 — Fresh-Eyes Reviews & Fixes (Done)

Two independent read-only reviewers (Design & Behavior, Data & Safety) audited the entire codebase and all 37 2x snapshots. Every genuine finding was fixed and regression-tested:

- Fixed `edit.py` `changed` payload format (`[{"start": ..., "end": ...}]` matching Swift `TextChangeRange`).
- Fixed `MenuViewModel` -> `AppCoordinator` settings diff bug (`lastAppliedSettings`) so Model, Camera, and Open-at-login changes actually send `.load` / `.camera` / `SMAppService` updates, and synced saved profile on engine `.ready`.
- Fixed double-tap replace-last `oldText` (`stateMachine.previousInsertedText`) and `DraftStore` updates on edit.
- Fixed `train_worker.py` relative `--visual`/`--adapter` path resolution (`resolve_checkpoint_path`) and added OS fd 1 isolation (`os.dup(1)` + `os.dup2(2, 1)`).
- Fixed cross-split duplicate clip digest guard in `data.py` so train/eval digest collisions always raise `ValueError`.
- Fixed `config.json` race on `"Use the new one"` (unique temp files in `save_config`, `_config_lock`, removed redundant `.resultSeen` from `useNewModel`, deferred `cleanup_run_artifacts` until after `_load_model_sync` succeeds, preserved active `self._profile`).
- Fixed Return key autorepeat suppression in `KeyEventProcessor` and replaced background-thread AppKit/state reads in `KeyEventTap.shouldSwallow` with a lock-protected `SwallowGate`.
- Fixed live `guess` formatting (lowercase, unpunctuated per `SPEC.md`), hot-pink `needsYou` toast opacity (100% full pink), live `TrainingViewModel` persistence across window close/reopen, reader `place` resumption & `take_skip` split propagation, ISO date formatting (`"Trained today"` / `"Trained Apr 12"`), onboarding step 8 reader handoff completing onboarding, HUD font smoothing (`setShouldSmoothFonts(false)`), sRGB snapshot color space (`.deviceRGB`), and MPS/MLX cache release on model swap / eval / idle edit.
- **Final verification:**
  - Swift: **93/93 tests passing** (`swift test --package-path app`).
  - Python: **45/45 tests passing** (`unittest discover -s tests -v` + targeted re-run of `tests.test_edit` & `test_train_worker_stop_continue_score_use_and_go_back`).
  - `~/Applications/sayless dev.app` rebuilt, signed with local Apple Development identity, verified all 3 permissions kept, and all 37 2x snapshots regenerated cleanly.
  - `~/Applications/Sayless.app` untouched; old app code preserved until Vivek approves `sayless dev.app`.
  - Git history (`main..HEAD`) clean: zero recordings, checkpoints, drafts, or `reserved_hashes.json`; zero occurrences of `"mouth"` in `app/Sources/`.

## Live Polish & Model Evals (Post-Phase 4)

- **Camera & latency fixes:**
  - Replaced OpenCV integer-index capture with direct PyObjC `_AVFoundationCapture` bound to hardware `uniqueID` (`live.py`), preventing iPhone Continuity Camera hijacking.
  - Shipped pre-built suspended on-demand camera (`start_suspended=True`, `suspend()`/`resume()`) + dim listening tile while waking — green camera LED stays off when idle while preserving fast hold-to-first-frame start (`e671e0e`).
- **HUD, menu, onboarding, and training UX fixes:**
  - Fixed double-tap Right Shift HUD flicker and snapped `HUDPanel` frame on `.editing` transitions (`fc6862b`).
  - Eliminated macOS 26 `NSStatusItem` `effectiveAppearance` KVO / `drawingHandler` redraw loop — idle CPU dropped from 55–95% to **0.6%** (`5ae1c7b`).
  - Added `stop_check` in `collect_training_sources()` so Stop cancels immediately during `"Checking N recordings"` (`fc6862b`).
  - Fixed infinite recursion stack-overflow crash when clicking **Finish later** in the training reader + added regression test (`c181c5a`, **94/94 Swift tests passing**).
  - Updated `06-first-try` to show `return ↩` right of `right shift` with pulsing pink cue, added `Try 5` training demo option, rightmost menu-bar status item placement, and **Settings → Onboarding → Run setup again** (`c6af4bd`, `ad456c0`).
- **Model evaluations & roadmap:**
  - Ran Colab L4 edit-model eval (24 synthetic cases): `Qwen/Qwen3-4B-Instruct-2507` won at **23/24 (96%)**.
  - Ran Modal L4 beam-ranker eval (59 public utterances: 49 `review-kit` + 10 `blind.mp4`): bidirectional PLL (`ModernBERT-large` / `RoBERTa-large`) and listwise `Qwen3-4B-Instruct-2507` beat causal LM log-prob; CoLA classifiers and unconditional generative N-best rewriting regressed.
  - Documented findings + Future Work (Coast Local Trie shallow fusion, AirPods `CMHeadphoneMotionManager` UX/commands) in `docs/MODEL-ROADMAP.md` and `README.md`.

  - Removed legacy Python UI files (`src/sayless/app.py`, `src/sayless/hud.py`, `macos/`, `scripts/build-app.sh`).

## Next

1. Optional: promote `~/Applications/sayless dev.app` → `~/Applications/Sayless.app` (`com.sayless.app`).
2. Optional: act on `docs/MODEL-ROADMAP.md` items (e.g. `Qwen3-4B-Instruct-2507-4bit` for Edit, `PAUSE_LOCK_SEC = 1.5s`, or Coast Local Trie shallow fusion).
