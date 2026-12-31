# Sayless

Local, private silent speech dictation for Apple Silicon (M4 Max).

- **Heavy runtime, models, recordings, runs, and benchmarks** live outside the repo at `~/local-models/sayless-local/` (override via `SAYLESS_HOME`).

## Layout

| Path | Purpose |
|---|---|
| `src/sayless/config.py` | Local paths, settings (`config.json`), and reserved-hash loader |
| `src/sayless/lora.py` | Self-contained LoRA/Motion adapter loading + load-time weight merging |
| `src/sayless/engine.py` | `SaylessEngine`, static-KV `fast_beam_search`, cached-prefix `FastRanker`, and `ContextProvider` protocol |
| `src/sayless/bench.py` | M4 Max decode autoresearch benchmark (`decode-bench.json`) |
| `src/sayless/data.py` | Video CSV, `Reading-Recorder` compact `.zip`, and HUD correction loaders + split/reserved guards |
| `src/sayless/train.py` | Portable M4 Max trainer (`visual` light/full & `lora`) with per-epoch recovery |
| `src/sayless/eval.py` | Paired held-out evaluation with latency breakdown and W/L/T |
| `src/sayless/hud.py` | Floating non-activating AppKit HUD (listening, reading, Review/Edit/Insert) |
| `src/sayless/app.py` | Native menu-bar app (`Sayless.app`) with opt-in local correction logging |
| `macos/` | CPython 3.12 launcher + `Info.plist` for proper macOS permission scoping |
| `docs/` | Decode benchmark report & staged data collection plan |

## Quick Commands

```bash
# Fast M4 Max autoresearch benchmark (public clips only)
./scripts/sayless bench

# Fast terminal live preview (Right Shift by default)
./scripts/sayless preview --profile lora_fast

# Build ~/Applications/Sayless.app (pass --no-open to skip launching)
bash scripts/build-app.sh --no-open

# Validate / train / eval / promote
./scripts/sayless validate --zips ~/local-models/sayless-local/data/*.zip --corrections
./scripts/sayless train --run-id lora-v2 --method lora --zips ... --corrections
./scripts/sayless eval --split dev --sheets ... --candidates visual-95 lora_accurate lora-v2
./scripts/sayless promote lora-v2
```

See [docs/DATA-COLLECTION-PLAN.md](docs/DATA-COLLECTION-PLAN.md) for the staged collection roadmap and [docs/DECODE-BENCHMARK.md](docs/DECODE-BENCHMARK.md) for measured M4 Max latency numbers.
