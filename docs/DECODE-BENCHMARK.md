# M4 Max Decode Autoresearch Benchmark

Offline benchmark on Apple M4 Max (14 CPU cores, 36 GB RAM, PyTorch 2.9.1 with Metal/MPS). All inputs are public media only (`sample.mp4` tiled 1×/2×/3× for 2.7s/5.5s/8.2s scaling, plus all 10 face-tracked segments from `review-kit/blind.mp4`). Raw data: `~/local-models/sayless-local/benchmarks/decode-bench.json`.

## Summary Verdict

**Yes — running the decoder on GPU (MPS `fp16` with static KV cache) clearly beats CPU on M4 Max**, contrary to the common assumption that small autoregressive beam search is always CPU-bound. Moving all three stages (encoder, beam-search decoder, and Qwen2.5-0.5B ranker) onto MPS `fp16` with merged LoRA, static KV buffers, SDPA, and prefix KV caching yields:

- **2.1×–3.2× faster decode** across real utterances (`blind.mp4` median **457 ms → 145–215 ms**)
- **Zero WER regression** (`6/58` edits on `blind.mp4` across every preset; exact token match on `sample.mp4`)
- **Additional 100 ms perceived latency win** in `Sayless.app` / `sayless preview` by trimming `CameraEngine` `postroll_sec` from `0.25s` → `0.15s`

## End-to-End Presets

| Preset | 2.7s (enc + dec + rnk) | 5.5s | 8.2s | `blind.mp4` (10 clips) | Speedup (`blind` med) |
|---|---:|---:|---:|---|---:|
| `stock_mac_trial` (MPS fp32 enc hook, CPU 4t fp32 stock dec, MPS fp32 eager ranker) | 267.3 ms (57 + 170 + 38) | 411.5 ms | 562.1 ms | 6/58 (7/10 exact, med 457.4 ms) | 1.0× |
| `lora_accurate` (all-MPS fp16, merged LoRA, static KV b=10, SDPA + prefix cache) | **126.7 ms** (53 + 47 + 27) | **201.8 ms** | **327.6 ms** | 6/58 (7/10 exact, med **215.1 ms**) | **2.1×** |
| `lora_fast` (all-MPS fp16, merged LoRA, static KV b=4, SDPA + prefix cache) | **118.8 ms** (54 + 44 + 20) | **176.9 ms** | **297.8 ms** | 6/58 (7/10 exact, med **144.7 ms**) | **3.2×** |
| `standard` (visual-95 only, all-MPS fp16, static KV b=10, SDPA + prefix cache) | **125.5 ms** (52 + 46 + 26) | **197.7 ms** | **307.0 ms** | 6/58 (8/10 exact, med **151.0 ms**) | **3.0×** |

All presets decoded `sample.mp4` identically as `"I wonder what this is about."`.

## Stage-by-Stage Ablations (Warm Median, 5 Repeats)

### Encoder

| Config | 2.7s | 5.5s | 8.2s | Max Abs Diff vs fp32 hook | Finite |
|---|---:|---:|---:|---:|:---:|
| `mps_fp32_hook` | 54.8 ms | 98.7 ms | 143.7 ms | 0.00000 | Yes |
| `mps_fp32_merged` | 53.7 ms | 98.6 ms | 142.7 ms | 0.00000 | Yes |
| `mps_fp16_merged` | **50.0 ms** | **87.2 ms** | **126.1 ms** | 0.00999 | Yes |
| `mps_bf16_merged` | 50.5 ms | 89.7 ms | 129.5 ms | 0.09720 | Yes |
| `cpu_fp32_merged_8t` | 1332.7 ms | 1865.6 ms | 2495.7 ms | 0.00000 | Yes |

### Decoder (CPU vs. MPS)

| Config | 2.7s | 5.5s | 8.2s | Exact Tokens (2.7s) |
|---|---:|---:|---:|:---:|
| `cpu_fp32_stock_4t_b10` | 175.7 ms | 239.6 ms | 318.6 ms | Yes |
| `cpu_fp32_static_4t_b10` | 174.5 ms | 235.0 ms | 363.4 ms | Yes |
| `cpu_fp32_static_8t_b10` | 136.5 ms | 257.6 ms | 391.1 ms | Yes |
| `cpu_fp32_static_10t_b10` | 151.2 ms | 233.0 ms | 304.9 ms | Yes |
| `cpu_fp32_static_14t_b10` | 198.8 ms | 321.8 ms | 374.5 ms | Yes |
| `cpu_bf16_static_8t_b10` | 78.2 ms | 122.4 ms | 168.8 ms | Yes |
| `mps_fp32_static_b10` | 70.7 ms | 137.4 ms | 250.9 ms | Yes |
| `mps_fp16_static_b10` | **47.3 ms** | **72.5 ms** | 164.9 ms | Yes |
| `mps_bf16_static_b10` | 51.0 ms | 82.6 ms | **159.1 ms** | Yes |
| `cpu_fp32_static_8t_b6` | 204.5 ms | 205.8 ms | 384.8 ms | No (width 6) |
| `cpu_fp32_static_8t_b4` | 162.6 ms | 203.6 ms | 311.6 ms | No (width 4) |
| `mps_fp16_static_b4` | 74.7 ms | 109.7 ms | 209.2 ms | No (width 4) |

> **Note:** In the isolated decoder sweep on `sample.mp4`, `beam=10` finished faster than `beam=4` on MPS due to batch/early-EOS timing noise, whereas across the 10 diverse `blind.mp4` clips and tiled 5.5s/8.2s end-to-end runs, `lora_fast` (`beam=4`) led comfortably (**144.7 ms** vs **215.1 ms** median on `blind.mp4`).

### Qwen2.5-0.5B Ranker (10 Candidates)

| Config | Median | p90 | Max Score Diff vs Baseline | Same Pick |
|---|---:|---:|---:|:---:|
| `mps_fp32_eager_nocache_10` | 38.0 ms | 39.4 ms | 0.0000 | Yes |
| `mps_fp16_sdpa_nocache_10` | 31.8 ms | 32.0 ms | 0.0415 | Yes |
| `mps_fp16_sdpa_cache_10` | **26.1 ms** | **26.8 ms** | 0.0459 | Yes |
| `mps_bf16_sdpa_cache_10` | 26.5 ms | 27.3 ms | 0.2162 | Yes |
| `mps_fp16_sdpa_cache_4` | 34.2 ms | 39.8 ms | 0.0459 | Yes |
| `cpu_fp32_sdpa_cache_8t_10` | 119.8 ms | 122.6 ms | 0.0014 | Yes |
| `cpu_bf16_sdpa_cache_8t_10` | 342.1 ms | 376.2 ms | 0.1657 | Yes |

## Reproduce

```bash
./scripts/sayless bench
```
