# Sayless Data Collection Plan

This plan covers collecting fresh personal silent-speech data on your M4 Max **before** building Coast Local screen-context reranking or AirPods motion fusion. Every model and UX decision should be backed by a clean, uncontaminated evaluation set first.

## 1. Split Hygiene (Non-Negotiable)

- The **15 historical dev** and **40 historical final** sentences stay permanently sealed via `~/local-models/sayless-local/reserved_hashes.json` (kept local, never committed).
- `sayless validate` and `sayless train` automatically reject any training clip matching those 55 normalized prompts, duplicate clip digests, unapproved rows, digits left unspelled, or cross-split overlap on `file`, `session`, or `prompt`.
- Never tune hyperparameters or pick prompts on your new `test` / `dev-v2` sessions.

## 2. Three Collection Channels

| Channel | Effort | Realism | Best Use |
|---|---|---|---|
| **A. Opt-in HUD corrections** (`Sayless.app`) | Zero extra sitting time | Highest | Daily-driver adaptation + genuine `(raw_draft, edited_text, app_bundle)` pairs for future Coast Local context |
| **B. `Reading-Recorder` sprints** | 10–15 min / sitting | Medium | Fast batch growth (25–30 short natural phrases/sitting); spell out numbers and abbreviations |
| **C. Targeted hard cases & negatives** | 5–10 min | High | Viseme twins (*pat/bat/mat*, *ten/den*), numbers/dates, negations, plus stillness/accidental-tap controls |

## 3. Staged Milestones & Stop Conditions

### Wave 1 — Fresh Eval Set (`dev-v2`, ~50 clips)
- Record **40–60 natural messages** across **≥3 separate sittings** (vary posture, lighting, and time of day).
- Label this split `dev` (separate sessions from all training!).
- Run `sayless eval` comparing `visual-95`, `lora_accurate`, and `lora_fast` on `dev-v2`.
- **Gate:** Choose your daily-driver profile (`lora_fast` vs. `lora_accurate`) from real `dev-v2` edits + latency—not the historical 40-clip set.

### Wave 2 — First M4 Max Retrain (+100–150 new train clips)
- Combine 3–5 `Reading-Recorder` sprints (~100–150 phrases) with any opt-in HUD corrections.
- Aim for balanced coverage: short commands, ordinary chat sentences, proper names, dates/numbers (spelled out), and negative statements.
- Retrain both LoRA (fast, minutes on M4 Max) and visual `light` scope starting from `visual-95.pt` (or base) in separate isolated run folders.
- **Stop condition / promotion gate:** Promote only if the new checkpoint reduces pooled edits on `dev-v2` across sittings without introducing regressions on names/numbers/negations.

### Wave 3 — Unlocks Extensions (350–500+ clips + HUD corrections)
- Once you have real opt-in HUD correction pairs (`edited: true`) and a larger base dataset:
  1. **Coast Local screen context (Step 4):** Benchmark absent vs. matched vs. irrelevant vs. deliberately misleading context snippets against `dev-v2` and real correction pairs. Gate context boosting strictly on low top-1/top-2 beam margin.
  2. **AirPods motion (Step 5):** Add passive `CMHeadphoneMotionManager` logging in `Sayless.app` (25–50 Hz) during normal takes to test nod/shake HUD controls and optional small-vocabulary camera-off commands.

## 4. Exact Workflow Commands

```bash
# 1. Validate compact ZIPs, CSV sheets, and opt-in HUD corrections (checks reserved 55-hash guard)
./scripts/sayless validate --zips ~/local-models/sayless-local/data/*.zip --corrections

# 2. Train LoRA adapter on M4 Max (isolated run folder; supports --resume)
./scripts/sayless train --run-id lora-wave2 --method lora \
  --zips ~/local-models/sayless-local/data/*.zip --corrections

# 3. Train visual light fine-tune (separate run folder)
./scripts/sayless train --run-id visual-wave2 --method visual --scope light \
  --zips ~/local-models/sayless-local/data/*.zip --corrections

# 4. Paired evaluation against fresh dev-v2 sheet (rejects any training/eval overlap)
./scripts/sayless eval --split dev --sheets ~/local-models/sayless-local/data/dev-v2.csv \
  --candidates visual-95 lora_accurate lora-wave2 visual-wave2 \
  --out ~/local-models/sayless-local/benchmarks/eval-wave2.json

# 5. Promote winning checkpoint (preserves previous checkpoints)
./scripts/sayless promote lora-wave2
```
