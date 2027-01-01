# sayless

**Type without speaking.** A native macOS silent dictation app for Apple Silicon — hold **Right Shift**, mouth what you want to say into your MacBook camera, review or edit inline, and press **Return** to insert. Everything runs 100% locally on your Mac; video never leaves your machine and the camera only activates while you hold the key.

<p align="center">
  <img src="design/screens/01-opener@2x.png" alt="sayless — Type without speaking" width="760" />
</p>

| Draft ready over any app | Double-tap Right Shift for inline LLM edit |
|---|---|
| ![Draft ready](design/screens/11-draft-ready@2x.png) | ![Inline edit](design/screens/12-editing@2x.png) |

> **Interactive prototype:** Open [`design/prototype/index.html`](design/prototype/index.html) in a browser to click through the full interaction model (dictation, inline editing, menu bar, and on-device training).

---

## How the ML pipeline works

```mermaid
flowchart LR
    A["MacBook camera<br/>(AVFoundation, on hold only)"] --> B["MediaPipe FaceTracker<br/>96×96 lip + face crops (25 fps)"]
    B --> C["FLARE visual encoder<br/>+ personal LoRA adapter"]
    C --> D["Autoregressive decoder<br/>static-KV beam search (beam 4 / 10)"]
    D --> E["Qwen2.5-0.5B ranker<br/>visual + 0.075 × LM logp/word"]
    E --> F["Deterministic finisher<br/>capitalization & ? (word-invariant)"]
    F --> G["Floating HUD draft<br/>Return to insert"]
    G -- "Double-tap Right Shift" --> H["Local MLX edit LLM<br/>Qwen2.5-1.5B-Instruct-4bit"]
    H --> G

    R["In-app sentence reader<br/>(96×96 crops only)"] -.-> T["On-device MPS training<br/>visual / encoder LoRA"]
    T -.-> V["Blind held-out A/B verdict<br/>(user decides to switch)"]
    V -.-> C
```

| Stage | Model / method | Role | Typical cost (M4 Max) |
|---|---|---|---|
| **Face & ROI tracking** | MediaPipe FaceLandmarker + `MouthCropper` | Extracts paired `96×96` grayscale lip + face crops at 25 fps; pauses lock segments for long holds | Real-time during hold |
| **Visual speech reader** | [FLARE](https://github.com/KeWang0622/silent-dictation) dual-stream encoder-decoder + personal visual/LoRA weights (merged at load) | Encodes lip + face motion on MPS (fp16) and runs static-KV beam search (`beam=4` fast / `beam=10` accurate) | ~90–150 ms per utterance |
| **Beam ranker** | `Qwen2.5-0.5B` (fp16, MPS, prefix-cached KV) | Scores top-K beam candidates in one forward pass: `visual_score + 0.075 × logp / word` | ~18 ms (~1 GB RAM) |
| **Draft finisher** | Rule-based (`src/sayless/finish.py`) | Fixes sentence case, `I` contractions, days/months, and `?` with a strict word-invariance guard | <1 ms (0 MB) |
| **Inline typed edit** | `Qwen2.5-1.5B-Instruct-4bit` (MLX, lazy-loaded; Apple Foundation Models fallback) | Applies typed corrections/instructions on double-tap (`"accuracy, not that quiz"`, `"make it Friday"`); auto-unloads after 5 min idle | ~105 ms (~0.84 GB while active) |
| **Personalization** | On-device MPS LoRA / visual fine-tuning + paired permutation verdict (`src/sayless/verdict.py`) | Fine-tunes on in-app reader takes and compares old vs. new model on held-out sentences before letting you switch | Background on Mac |

---

## Try the native app UI (no models or camera needed)

Requires macOS 14+ and Swift 5.9+ (Xcode Command Line Tools):

```bash
# Run all 94 Swift tests across Contract, Look, State, System, HUD, Menu, Setup, and Training
swift test --package-path app

# Launch the full native macOS UI backed by the deterministic fake helper
swift run --package-path app sayless --fake-helper --onboarding

# Render any of the 37 UI states at 2x PNG
swift run --package-path app sayless --list-states
swift run --package-path app sayless --snapshot 11-draft-ready /tmp/draft.png
```

---

## Full local setup (real camera + engine)

Heavy runtime assets (Python venv, base lip-reading weights, personal checkpoints, recordings, runs, and local MLX edit weights) stay outside the repo at `~/local-models/sayless-local/` (override with `SAYLESS_HOME`).

- **Base lip-reading runtime (`silentdict`):** `src/sayless/` imports the FLARE lip-reading model, face tracker, and mouth cropper from the open-source [`KeWang0622/silent-dictation`](https://github.com/KeWang0622/silent-dictation) package (Apache-2.0), expected at `$SAYLESS_HOME/Mac-Trial/.cache/sd/silentdict` alongside the base FLARE weights and `Qwen2.5-0.5B` ranker. All inference, live capture, editing, training, and verdict logic lives in `src/sayless/`.

1. **Build & install the native app bundle (`~/Applications/sayless dev.app`):**
   ```bash
   # Auto-detects your Apple Development signing identity (or set SAYLESS_SIGN_IDENTITY)
   ./scripts/build-dev-app.sh --open
   ```
2. **Grant macOS permissions** during onboarding (Camera, Input Monitoring, Accessibility).
3. **Run tests & local benchmarks:**
   ```bash
   # Swift unit & integration tests (94 tests)
   swift test --package-path app

   # Python engine, live capture, edit, and training-suite tests (46 tests)
   "$HOME/local-models/sayless-local/Mac-Trial/.venv/bin/python" -m unittest discover -s tests

   # M4 Max decode benchmark on public clips
   ./scripts/sayless bench --quick

   # CLI training & evaluation tools
   ./scripts/sayless preview --profile lora_fast
   ./scripts/sayless validate --zips ~/local-models/sayless-local/data/*.zip --corrections
   ./scripts/sayless train --run-id lora-v2 --method lora --zips ... --corrections
   ./scripts/sayless eval --split dev --sheets ... --candidates visual-95 lora_accurate lora-v2
   ./scripts/sayless promote lora-v2
   ```

---

## Repository layout

| Path | Purpose |
|---|---|
| `app/` | Native macOS SwiftUI + AppKit app (`Contract`, `Look`, `State`, `System`, `HUD`, `Menu`, `Setup`, `Training`, `App`) + 94 Swift tests |
| `src/sayless/helper.py` | JSON-lines engine helper subprocess bridging the Swift app to the Python lip-reading + edit engine |
| `src/sayless/engine.py` | `SaylessEngine`, static-KV `fast_beam_search`, cached-prefix `FastRanker`, and `ContextProvider` hook |
| `src/sayless/live.py` | Direct AVFoundation `uniqueID`-bound capture (pre-built suspended on-demand camera), face signals, and `PauseSegmenter` |
| `src/sayless/edit.py` | Offline MLX typed-edit engine + instant explicit-replacement fast path |
| `src/sayless/finish.py` | Deterministic, word-invariant capitalization and punctuation finisher |
| `src/sayless/reader.py`, `train_worker.py`, `train.py`, `eval.py`, `verdict.py` | In-app sentence reader, background M4 Max visual/LoRA trainer, and paired held-out verdict engine |
| `src/sayless/config.py`, `data.py`, `lora.py`, `protocol.py`, `bench.py`, `cli.py` | Local paths, dataset/hash guards, LoRA merging, protocol codec, benchmark runner, and CLI |
| `design/` | Final UI spec (`SPEC.md`), design tokens (`tokens.json`, `SaylessDesign.swift`), measurements, 2x reference screens, and interactive prototype |
| `scripts/` | App bundler (`build-dev-app.sh`), fake helper for UI testing (`fake_helper.py`), and CLI shim (`sayless`) |
| `tests/` | Python unit & integration tests (engine parity, live segmentation, offline edits, training/verdict safety) |
| `docs/` | Build plan, decode benchmarks, data collection plan, packaging plan, and model roadmap |

---

## Model next steps

1. **More personal silent-speech data + LoRA** — biggest accuracy lever (most remaining errors never enter the top-10 beam). Record more natural phrases and optionally save accepted double-tap edits as targeted training data.
2. **Upgrade edit LLM to `Qwen3-4B-Instruct-2507-4bit`** (2.28 GB, lazy-loaded) — scored 23/24 vs. 1.5B's 19–21/24 on fuzzy lip-reading edits with zero impact on normal dictation.
3. **Bump `PAUSE_LOCK_SEC` (`0.75s` → `1.5s`)** — stops brief mid-sentence pauses from splitting decoder context.
4. **Bidirectional PLL (`ModernBERT-large` / `RoBERTa-large`) or low-margin `Qwen3-4B` tie-breaker** — beat every causal LM ranker in Modal evals, though bounded by the beam oracle.
5. **Skip:** larger causal LM post-hoc rankers (`1.5B–4B`), CoLA grammar classifiers, and unconditional generative N-best rewriting (all flat or worse in Modal evals).

## Future work

- **Local screen context (e.g., Coast Local):** Inject active-screen vocabulary, names, and reply context *early* via **Trie shallow fusion inside `fast_beam_search`** (`<1 ms`/step, `0 MB` weights — pulls domain terms directly into the beam instead of reranking misses) and pass surrounding text into the **edit LLM** (`edit.py`). Validate with a mismatched-screen control to avoid over-biasing.
- **AirPods motion (`CMHeadphoneMotionManager` on macOS 14+):** Best suited for **UX and lightweight control** rather than open-vocabulary visual fusion (public API is ~25–50 Hz head-tracking IMU only, with no bone-conduction or inward-mic access):
  - Hands-free confirm/cancel/undo via subtle head gestures or a 5–10 phrase personal silent-command classifier (works in the dark / with camera off).
  - Near-zero-CPU jaw-activity gating for false-trigger rejection, pause segmentation, or camera wake.

See [docs/MODEL-ROADMAP.md](docs/MODEL-ROADMAP.md) for full Colab/Modal benchmark details, [docs/DECODE-BENCHMARK.md](docs/DECODE-BENCHMARK.md) for M4 Max latency numbers, and [docs/DATA-COLLECTION-PLAN.md](docs/DATA-COLLECTION-PLAN.md) for the training data roadmap.
