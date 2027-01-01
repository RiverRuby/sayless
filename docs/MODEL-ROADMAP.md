# Model Improvement Roadmap

Concise guide to the highest-leverage model improvements for Sayless, based on public-data benchmarks (edit eval on Colab L4; beam-ranker eval on Modal L4 across 49 public `review-kit` hard beam lists + 10 public `blind.mp4` clips).

## Current Stack

| Stage | Current Model | Role | Footprint |
|---|---|---|---|
| Lip-reading encoder + decoder | Personal visual + encoder LoRA | Video → top-K beam candidates | ~0.8 GB |
| Beam ranker | `Qwen2.5-0.5B` (fp16, MPS, prefix-cached) | `visual_score + 0.075 * lm_logp_per_word` | ~1.0 GB, ~18 ms |
| Draft finisher | Deterministic rules (`src/sayless/finish.py`) | Capitalization + `?` (word-invariant) | 0 MB, <1 ms |
| Typed edit (double-tap) | `Qwen2.5-1.5B-Instruct-4bit` (MLX, lazy-loaded) | Applies typed edit instructions | ~0.84 GB (unloads after 5 min idle) |

## Next Steps (Ranked by Impact)

### 1. More personal silent-speech training data + encoder LoRA *(biggest accuracy lever)*
- On public hard beam lists (`review-kit`, 49 utterances, 392 words), even a perfect **10-beam oracle** leaves **30.1% WER** (`118/392` vs `151/392` current) — most errors never enter the beam at all.
- **Next steps:**
  - Record 100–200 additional natural, conversational sentences (longer clauses + real everyday/technical vocabulary) in the in-app trainer and run visual + LoRA fine-tuning.
  - Add an opt-in **"learn from accepted edits"** capture path so clips are only kept when a user fixes a misread draft via double-tap Edit, concentrating new training data on real failure modes.

### 2. Upgrade the Edit LLM to `Qwen3-4B-Instruct-2507-4bit` *(biggest UX lever)*
- Colab L4 benchmark (24 synthetic cases: 12 implicit/fuzzy lip-reading replacements + 12 standard edits, adjusted scores):
  - **`Qwen/Qwen3-4B-Instruct-2507`:** **23/24 (96%)** — 11/12 fuzzy, 12/12 standard *(clear winner)*.
  - `Qwen/Qwen3-4B` (thinking off): 21/24.
  - `Qwen/Qwen2.5-1.5B-Instruct` (bf16; worse at 4-bit): 21/24.
  - `Qwen/Qwen2.5-3B-Instruct` / `Phi-4-mini-instruct`: 19/24.
  - `Qwen/Qwen3-1.7B` (thinking off): 13/24.
- **Tradeoff:** `mlx-community/Qwen3-4B-Instruct-2507-4bit` is **2.28 GB** on disk (~2.5–2.8 GB RAM while active), lazy-loaded only on double-tap Edit and auto-unloaded after idle — **0 ms / 0 MB impact on normal dictation**.

### 3. Protect decoder context in live capture
- Bump `PAUSE_LOCK_SEC` (`0.75s` → `1.5s` in `src/sayless/live.py`) so brief mid-thought pauses don't split a sentence across two independent decodes.
- Keep pre-built suspended camera capture so hold-to-first-frame latency stays under ~200 ms (`blind.mp4` WER rises from `10.3%` at `0–200 ms` lead clip to `19.0%` at `500 ms` and `25.9%` at `700 ms`).

### 4. Shallow-fusion LM / custom vocabulary *inside* beam search *(medium effort, higher ceiling than reranking)*
- Biasing token probabilities *during* decoding (shallow fusion + personal hotwords/names) can pull the right words into the beam rather than choosing among misses after decoding.

### 5. Bidirectional PLL ranker or low-margin listwise tie-breaker *(smaller ceiling, bounded by beam oracle)*
- Modal L4 beam-ranker benchmark (59 public clips: 49 `review-kit` rank-ordered lists + 10 `blind.mp4` clips with exact visual scores):
  - **Bidirectional masked-LM PLL** beat every causal LM on `review-kit` (`ModernBERT-large` 395M: **151/392**, `RoBERTa-large` 355M: **153/392** + **5/58** on `blind.mp4` vs causal LMs' `157–162/392`) because it uses both left and right context around a confused word. Tradeoff: ~3× slower than a single causal pass (~50–100 ms at `beam=4`).
  - **Listwise selection (`Qwen3-4B-Instruct-2507`)** also hit **151/392** on `review-kit` without numeric visual scores; running it *only* on low-margin clips (~25% of utterances) would keep easy clips fast while reusing the Edit model.

## Ruled Out (Measured on Public Data)

| Idea | Benchmark Result | Why to Skip |
|---|---|---|
| Larger causal LM post-hoc ranker (`1.5B–4B`) | `157–162/392` on `review-kit` (flat vs `0.5B`'s `157/392`) | Left-to-right perplexity scaling doesn't fix lip-reading ambiguities without bidirectional context or better visual scores. |
| CoLA / grammatical acceptability classifiers | `180–189/392` on `review-kit` (worse than no ranker `163/392`) | Lip-reading errors are usually grammatically valid nonsense (*"the firearm went off during lunch"*), so syntax classifiers mislead selection. |
| Unconditional N-best generative rewriting | `160/392` on `review-kit` (worse than listwise `151/392`) | Adds ~400–600 ms on every dictation and occasionally rewrites valid words (*"worm"* → *"warm"*). |

## Future Work: Screen Context & AirPods Motion

### Local Screen Context (e.g., Coast Local) — *High promise when injected early*
- **Why window titles alone aren't enough:** Prepending a coarse window title to the post-hoc `Qwen2.5-0.5B` ranker showed no net gain in prior experiments — if a name or technical term never enters the top-10 beam, post-hoc reranking cannot recover it.
- **High-ROI places to inject local screen context:**
  1. **Trie shallow fusion *inside* `fast_beam_search`:** Extract ~50–300 rare/domain words & names from the active screen/thread into a prefix Trie and apply a small logit bonus `β` during decoding (`<1 ms`/step, `0 MB` weights; validate against a mismatched-screen control to prevent over-biasing).
  2. **Context-aware double-tap Edit:** Pass the active field and ~200 chars of surrounding text into `src/sayless/edit.py` (`Qwen3-4B`) to nail names, terminology, and fuzzy fixes.
  3. **Low-margin context-conditioned repair:** Only when `top_margin` is low, combine top-K beams with the reply context under a strict phonetic/viseme-similarity guard.

### AirPods Motion (`CMHeadphoneMotionManager`) — *High UX upside, low open-vocab WER upside*
- **API reality on macOS 14+:** `CMHeadphoneMotionManager` streams 6-DoF head-tracking IMU at ~25 Hz (up to ~50 Hz on newer stacks/Pro 3) with `.leftEar`/`.rightEar` `sensorLocation` — no developer-configurable sample rate and no access to the bone-conduction speech accelerometer or inward mic.
- **Promising:**
  - **Hands-free HUD actions & small silent commands (5–10 phrases):** Personal DTW / tiny classifier on 25–50 Hz jaw/TMJ motion or simple head nod/shake gestures for confirm/dismiss/undo — works even in the dark or with camera off.
  - **Low-power jaw-activity gating:** Reject accidental key taps, tighten pause segmentation in low light, or wake the camera only when jaw motion begins.
- **Low ROI today:** Fusing 25 Hz head-tracking IMU into the open-vocabulary visual encoder (the 25 fps camera already sees jaw motion with higher spatial detail, and 25 Hz IMU lacks vocal-fold voicing cues needed to split `/p/b/m/` or `/t/d/n/`). Worth revisiting if Apple exposes bone-conduction or ear-canal acoustic/optical sensing in the future.

