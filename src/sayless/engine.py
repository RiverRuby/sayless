"""Optimized local silent-speech inference engine for Apple Silicon (M4 Max)."""
from __future__ import annotations

import hashlib
import math
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Protocol

import numpy as np
import torch

from .config import SaylessPaths, ensure_kit_path, get_paths
from .lora import apply_adapter, load_visual_checkpoint

RANKER_PROMPT_PREFIX = "Here is something a person typed:\n"
MIN_FRAMES = 10
MAX_SECONDS = 12.0
MIN_MOTION = 0.015


class ContextProvider(Protocol):
    """Pluggable optional context source (e.g. Coast Local) for future gated reranking."""

    def get_hint(self, target_bundle: str | None = None) -> str | None: ...


@dataclass(frozen=True)
class DecodeProfile:
    name: str
    encoder_device: str = "mps"
    encoder_dtype: str = "float32"
    decoder_device: str = "cpu"
    decoder_dtype: str = "float32"
    cpu_threads: int = 8
    beam_size: int = 10
    fast_kv_cache: bool = True
    merge_lora: bool = True
    use_lora: bool = True
    ranker_enabled: bool = True
    ranker_device: str = "mps"
    ranker_dtype: str = "float16"
    ranker_attn: str = "sdpa"
    ranker_prefix_cache: bool = True
    ranker_max_candidates: int | None = None
    ranker_weight: float = 0.075


# Tuned from M4 Max autoresearch (`sayless bench` -> decode-bench.json).
# All-MPS fp16 (merged LoRA + static KV beam search + SDPA cached-prefix Qwen ranker)
# beat CPU fp32/bf16 on every stage while keeping token-exact parity on sample.mp4.
PROFILES: dict[str, DecodeProfile] = {
    "stock_mac_trial": DecodeProfile(
        name="stock_mac_trial",
        encoder_device="mps",
        encoder_dtype="float32",
        decoder_device="cpu",
        decoder_dtype="float32",
        cpu_threads=4,
        beam_size=10,
        fast_kv_cache=False,
        merge_lora=False,
        use_lora=True,
        ranker_enabled=True,
        ranker_device="mps",
        ranker_dtype="float32",
        ranker_attn="eager",
        ranker_prefix_cache=False,
    ),
    "lora_accurate": DecodeProfile(
        name="lora_accurate",
        encoder_device="mps",
        encoder_dtype="float16",
        decoder_device="mps",
        decoder_dtype="float16",
        cpu_threads=8,
        beam_size=10,
        fast_kv_cache=True,
        merge_lora=True,
        use_lora=True,
        ranker_enabled=True,
        ranker_device="mps",
        ranker_dtype="float16",
        ranker_attn="sdpa",
        ranker_prefix_cache=True,
    ),
    "lora_fast": DecodeProfile(
        name="lora_fast",
        encoder_device="mps",
        encoder_dtype="float16",
        decoder_device="mps",
        decoder_dtype="float16",
        cpu_threads=8,
        beam_size=4,
        fast_kv_cache=True,
        merge_lora=True,
        use_lora=True,
        ranker_enabled=True,
        ranker_device="mps",
        ranker_dtype="float16",
        ranker_attn="sdpa",
        ranker_prefix_cache=True,
    ),
    "standard": DecodeProfile(
        name="standard",
        encoder_device="mps",
        encoder_dtype="float16",
        decoder_device="mps",
        decoder_dtype="float16",
        cpu_threads=8,
        beam_size=10,
        fast_kv_cache=True,
        merge_lora=True,
        use_lora=False,
        ranker_enabled=True,
        ranker_device="mps",
        ranker_dtype="float16",
        ranker_attn="sdpa",
        ranker_prefix_cache=True,
    ),
}


def resolve_dtype(name: str) -> torch.dtype:
    mapping = {
        "float32": torch.float32,
        "fp32": torch.float32,
        "float16": torch.float16,
        "fp16": torch.float16,
        "bfloat16": torch.bfloat16,
        "bf16": torch.bfloat16,
    }
    if name not in mapping:
        raise ValueError(f"Unsupported dtype {name!r}")
    return mapping[name]


def resolve_device(name: str) -> str:
    if name == "auto":
        return "mps" if torch.backends.mps.is_available() else "cpu"
    if name == "mps" and not torch.backends.mps.is_available():
        return "cpu"
    return name


def sync_device(device: torch.device | str) -> None:
    dev_type = device.type if isinstance(device, torch.device) else str(device).split(":")[0]
    if dev_type == "mps" and torch.backends.mps.is_available():
        torch.mps.synchronize()


def sha256_file(path: Path) -> str:
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


@dataclass
class TranscribeResult:
    text: str
    raw_top1: str
    candidates: list[tuple[str, float]] = field(default_factory=list)
    top_margin: float = 0.0
    crop_ms: float = 0.0
    encode_ms: float = 0.0
    decode_ms: float = 0.0
    rank_ms: float = 0.0
    total_ms: float = 0.0
    frames: int = 0
    motion: float = 0.0
    face_fraction: float = 0.0


def _decode_step_static(decoder, tok: torch.Tensor, step: int, k_bufs, v_bufs, cross):
    """Single incremental decoder step using pre-allocated static KV cache buffers."""
    x = decoder.embed_tokens(tok)[:, None] + decoder.positions[1 + 1 + step]  # PAD=1 -> PAD+1+step
    sl = slice(0, step + 1)
    for i, (layer, (ck, cv)) in enumerate(zip(decoder.layers, cross)):
        h = layer.self_attn_layer_norm(x)
        sa = layer.self_attn
        k_new = sa.heads(sa.k_proj(h))
        v_new = sa.heads(sa.v_proj(h))
        k_bufs[i][:, :, step : step + 1, :] = k_new
        v_bufs[i][:, :, step : step + 1, :] = v_new
        x = x + sa(sa.q_proj(h), k_bufs[i][:, :, sl, :], v_bufs[i][:, :, sl, :])
        h = layer.encoder_attn_layer_norm(x)
        x = x + layer.encoder_attn(layer.encoder_attn.q_proj(h), ck, cv)
        x = x + layer.fc2(torch.relu(layer.fc1(layer.final_layer_norm(x))))
    return (decoder.layer_norm(x) @ decoder.embed_tokens.weight.t())[:, 0]


@torch.inference_mode()
def fast_beam_search(
    decoder,
    enc: torch.Tensor,
    beam: int = 10,
    max_len: int | None = None,
    lenpen: float = 1.0,
    min_len: int = 1,
):
    """Drop-in replacement for silentdict.flare.model.beam_search with static KV buffers."""
    from silentdict.flare.model import DEC_HEADS, DIM, EOS, PAD, Hyp

    dec_param = next(decoder.parameters())
    dev = dec_param.device
    dtype = dec_param.dtype
    enc = enc.to(device=dev, dtype=dtype)

    max_len = max_len or enc.size(1)
    head_dim = DIM // DEC_HEADS
    num_layers = len(decoder.layers)

    cross = [(k.expand(beam, -1, -1, -1), v.expand(beam, -1, -1, -1)) for k, v in decoder.cross_kv(enc)]
    cap = max_len + 1
    k_bufs = [torch.empty((beam, DEC_HEADS, cap, head_dim), device=dev, dtype=dtype) for _ in range(num_layers)]
    v_bufs = [torch.empty((beam, DEC_HEADS, cap, head_dim), device=dev, dtype=dtype) for _ in range(num_layers)]

    tokens = torch.full((beam, 1), EOS, dtype=torch.long, device=dev)
    scores = torch.zeros(beam, device=dev, dtype=torch.float32)
    finished: list[Hyp] = []

    for step in range(max_len + 1):
        logits = _decode_step_static(decoder, tokens[:, -1], step, k_bufs, v_bufs, cross)
        lprobs = logits.float().log_softmax(-1)
        lprobs[:, PAD] = -math.inf
        if step >= max_len:
            keep_eos = lprobs[:, EOS].clone()
            lprobs.fill_(-math.inf)
            lprobs[:, EOS] = keep_eos
        if step < min_len:
            lprobs[:, EOS] = -math.inf
        cand = scores[:, None] + lprobs
        if step == 0:
            cand[1:] = -math.inf
        top, idx = cand.view(-1).topk(min(2 * beam, cand.numel()))
        vocab = lprobs.size(1)
        src = (idx // vocab).tolist()
        tok = (idx % vocab).tolist()
        top_list = top.tolist()

        keep_src: list[int] = []
        keep_tok: list[int] = []
        keep_score: list[float] = []
        for rank, (s, w, sc) in enumerate(zip(src, tok, top_list)):
            if sc == -math.inf:
                break
            if w == EOS:
                if rank < beam:
                    finished.append(Hyp(tokens[s, 1:].tolist(), sc / (step + 1) ** lenpen, sc))
            elif len(keep_src) < beam:
                keep_src.append(s)
                keep_tok.append(w)
                keep_score.append(sc)
        if len(finished) >= beam or not keep_src or step >= max_len:
            break
        while len(keep_src) < beam:
            keep_src.append(keep_src[-1])
            keep_tok.append(keep_tok[-1])
            keep_score.append(-math.inf)

        order = torch.tensor(keep_src, device=dev, dtype=torch.long)
        # Skip cache reordering when all live beams stayed in identity order.
        if keep_src != list(range(beam)):
            sl = slice(0, step + 1)
            for i in range(num_layers):
                k_bufs[i][:, :, sl, :] = k_bufs[i][:, :, sl, :].index_select(0, order)
                v_bufs[i][:, :, sl, :] = v_bufs[i][:, :, sl, :].index_select(0, order)
            tokens = tokens.index_select(0, order)
        next_tok = torch.tensor(keep_tok, device=dev, dtype=torch.long)[:, None]
        tokens = torch.cat([tokens, next_tok], 1)
        scores = torch.tensor(keep_score, device=dev, dtype=torch.float32)

    finished.sort(key=lambda h: -h.score)
    return finished[:beam]


def choose_candidate(options: list[tuple[str, float]], scores: list[float], weight: float) -> str:
    """Match Mac-Trial ranking.choose: visual per decoder step + weighted text logp per word."""

    def value(i: int) -> float:
        text, visual = options[i]
        return visual + weight * scores[i] / max(1, len(text.split()))

    return options[max(range(len(scores)), key=value)][0]


class FastRanker:
    """Local Qwen2.5-0.5B candidate scorer with SDPA, reduced precision, and prefix KV caching."""

    def __init__(
        self,
        model_dir: Path,
        *,
        device: str = "mps",
        dtype: str = "float16",
        attn_implementation: str = "sdpa",
        prefix_cache: bool = True,
        prefix_text: str = RANKER_PROMPT_PREFIX,
    ):
        from transformers import AutoModelForCausalLM, AutoTokenizer

        self.device = resolve_device(device)
        self.dtype = resolve_dtype(dtype)
        self.attn_implementation = attn_implementation
        self.prefix_cache = prefix_cache
        self.tokenizer = AutoTokenizer.from_pretrained(model_dir, local_files_only=True)
        self.model = (
            AutoModelForCausalLM.from_pretrained(
                model_dir,
                local_files_only=True,
                dtype=self.dtype,
                attn_implementation=attn_implementation,
            )
            .eval()
            .to(self.device)
        )
        self.prefix_ids = self.tokenizer.encode(prefix_text)
        self._prefix_kv: list[tuple[torch.Tensor, torch.Tensor]] | None = None
        if self.prefix_cache:
            self._build_prefix_cache()

    @torch.inference_mode()
    def _build_prefix_cache(self) -> None:
        from transformers.cache_utils import DynamicCache

        cache = DynamicCache()
        ids = torch.tensor([self.prefix_ids], device=self.device, dtype=torch.long)
        self.model(ids, past_key_values=cache, use_cache=True)
        pairs: list[tuple[torch.Tensor, torch.Tensor]] = []
        if hasattr(cache, "layers") and cache.layers:
            for layer in cache.layers:
                pairs.append((layer.keys.detach().clone(), layer.values.detach().clone()))
        else:
            for k, v in zip(cache.key_cache, cache.value_cache):
                pairs.append((k.detach().clone(), v.detach().clone()))
        self._prefix_kv = pairs

    def _make_batch_cache(self, batch_size: int):
        from transformers.cache_utils import DynamicCache

        assert self._prefix_kv is not None
        cache = DynamicCache()
        for layer_idx, (k, v) in enumerate(self._prefix_kv):
            cache.update(
                k.expand(batch_size, -1, -1, -1).contiguous(),
                v.expand(batch_size, -1, -1, -1).contiguous(),
                layer_idx,
            )
        return cache

    @torch.inference_mode()
    def logp(self, texts: list[str], *, hint: str | None = None) -> list[float]:
        from silentdict.text import sentence_case

        if not texts:
            return []
        if self.prefix_cache and self._prefix_kv is not None and not hint:
            return self._logp_cached([sentence_case(t) for t in texts])
        prefix = self.prefix_ids
        if hint:
            prefix = self.tokenizer.encode(f"Context: {hint.strip()}\n{RANKER_PROMPT_PREFIX}")
        ids = [prefix + self.tokenizer.encode(sentence_case(t)) for t in texts]
        return self._logp_uncached(ids, len(prefix))

    def _logp_uncached(self, ids: list[list[int]], prefix_len: int) -> list[float]:
        lengths = torch.tensor([len(i) for i in ids], device=self.device)
        x = torch.nn.utils.rnn.pad_sequence(
            [torch.tensor(i, dtype=torch.long) for i in ids],
            batch_first=True,
            padding_value=0,
        ).to(self.device)
        logits = self.model(x[:, :-1], use_cache=False).logits[:, prefix_len - 1 :, :].float()
        per_token = logits.log_softmax(-1).gather(-1, x[:, prefix_len:, None]).squeeze(-1)
        keep = torch.arange(prefix_len, x.size(1), device=self.device)[None, :] < lengths[:, None]
        return (per_token * keep).sum(1).tolist()

    def _logp_cached(self, formatted_texts: list[str]) -> list[float]:
        # Re-feed the last prefix token so its logit predicts the first candidate token without storing logits.
        last_tok = self.prefix_ids[-1]
        prefix_len = len(self.prefix_ids)
        seqs = [self.tokenizer.encode(t) for t in formatted_texts]
        batch_size = len(seqs)
        lengths = torch.tensor([len(s) for s in seqs], device=self.device)
        # Input starts at last prefix token followed by candidate tokens (excluding the very last token).
        inp_seqs = [[last_tok] + s[:-1] if len(s) > 0 else [last_tok] for s in seqs]
        max_len = max(len(s) for s in seqs)
        inp = torch.zeros((batch_size, max_len), dtype=torch.long, device=self.device)
        tgt = torch.zeros((batch_size, max_len), dtype=torch.long, device=self.device)
        for i, (inp_s, tgt_s) in enumerate(zip(inp_seqs, seqs)):
            if tgt_s:
                inp[i, : len(inp_s)] = torch.tensor(inp_s, dtype=torch.long)
                tgt[i, : len(tgt_s)] = torch.tensor(tgt_s, dtype=torch.long)

        # Build cache holding prefix[:-1] (length = prefix_len - 1).
        from transformers.cache_utils import DynamicCache

        assert self._prefix_kv is not None
        cache = DynamicCache()
        for layer_idx, (k, v) in enumerate(self._prefix_kv):
            cache.update(
                k[:, :, :-1, :].expand(batch_size, -1, -1, -1).contiguous(),
                v[:, :, :-1, :].expand(batch_size, -1, -1, -1).contiguous(),
                layer_idx,
            )
        cache_pos = torch.arange(prefix_len - 1, prefix_len - 1 + max_len, device=self.device)
        logits = self.model(
            inp,
            past_key_values=cache,
            cache_position=cache_pos,
            use_cache=True,
        ).logits.float()
        per_token = logits.log_softmax(-1).gather(-1, tgt[:, :, None]).squeeze(-1)
        keep = torch.arange(max_len, device=self.device)[None, :] < lengths[:, None]
        return (per_token * keep).sum(1).tolist()

    def select(self, options: list[tuple[str, float]], weight: float, *, hint: str | None = None) -> str:
        scores = self.logp([x[0] for x in options], hint=hint)
        return choose_candidate(options, scores, weight)


def read_video_frames(path: Path, start: float, end: float, paths: SaylessPaths | None = None):
    """Decode and face-track a video segment at 25 fps using the exact v2 contract."""
    ensure_kit_path(paths)
    import cv2
    from silentdict.capture import make_frame
    from silentdict.face import FaceTracker

    cv2.setNumThreads(1)
    path = Path(path).resolve(strict=True)
    if not (0 <= start < end and 0.4 <= end - start <= MAX_SECONDS and math.isfinite(end)):
        raise ValueError(f"Segment must last 0.4 to {MAX_SECONDS} seconds (got {end - start:.2f}s)")
    filters = "fps=25,scale=640:640:force_original_aspect_ratio=decrease,pad=640:640:(ow-iw)/2:(oh-ih)/2"
    cmd = [
        "ffmpeg", "-v", "error", "-nostdin",
        "-ss", str(start), "-i", str(path),
        "-t", str(end - start), "-an",
        "-vf", filters, "-pix_fmt", "bgr24", "-f", "rawvideo", "-",
    ]
    tracker = FaceTracker()
    frames = []
    try:
        with subprocess.Popen(cmd, stdout=subprocess.PIPE) as proc:
            assert proc.stdout is not None
            while raw := proc.stdout.read(640 * 640 * 3):
                image = np.frombuffer(raw, np.uint8).reshape(640, 640, 3)
                frame = make_frame(image, len(frames) / 25.0, tracker)
                frame.bgr = None
                frames.append(frame)
        if proc.returncode or len(frames) < MIN_FRAMES:
            raise ValueError(f"Could not read segment from {path.name} ({len(frames)} frames)")
    finally:
        tracker.close()
    return frames


def crop_frames_to_clip(frames, paths: SaylessPaths | None = None):
    """Crop tracked frames into paired `(lip, face)` uint8 arrays (`(T, 96, 96)`)."""
    ensure_kit_path(paths)
    from silentdict.activity import motion_score
    from silentdict.roi import MouthCropper, frames_to_clip

    if not frames:
        raise ValueError("empty clip")
    tracked_frames = [f for f in frames if getattr(f, "tracked", True)]
    if not tracked_frames:
        raise ValueError("face visible in only 0/0 tracked frames")
    found = sum(1 for f in tracked_frames if f.obs is not None)
    visible = found / len(tracked_frames)
    if visible < 0.85:
        raise ValueError(f"face visible in only {found}/{len(tracked_frames)} tracked frames")
    motion = float(motion_score([f.obs for f in frames]))
    if motion < MIN_MOTION:
        raise ValueError("Too little visible lip movement")
    clip = frames_to_clip(frames, MouthCropper(), min_face_ratio=0.0)
    return clip, motion, visible


class SaylessEngine:
    """Unified, configurable inference engine for live HUD, CLI preview, eval, and benchmarking."""

    def __init__(
        self,
        profile: DecodeProfile | str = "lora_fast",
        *,
        paths: SaylessPaths | None = None,
        visual_ckpt: Path | None = None,
        adapter_ckpt: Path | None = None,
        use_visual: bool = True,
        expected_base_sha: str | None = None,
        verify_adapter_base: bool = True,
        context_provider: ContextProvider | None = None,
        held_out_keys: tuple[str, ...] = (),
        load_ranker: bool | None = None,
    ):
        self.paths = ensure_kit_path(paths or get_paths())
        self.profile = PROFILES[profile] if isinstance(profile, str) else profile
        self.context_provider = context_provider

        import cv2
        from silentdict.flare.reader import FlareReader

        cv2.setNumThreads(1)
        torch.set_num_threads(max(1, int(self.profile.cpu_threads)))

        enc_dev = resolve_device(self.profile.encoder_device)
        dec_dev = resolve_device(self.profile.decoder_device)
        self.enc_device = torch.device(enc_dev)
        self.dec_device = torch.device(dec_dev)
        self.enc_dtype = resolve_dtype(self.profile.encoder_dtype)
        self.dec_dtype = resolve_dtype(self.profile.decoder_dtype)

        self.reader = FlareReader(device=enc_dev, search_device=dec_dev, personal=False)
        self.reader.model.eval().requires_grad_(False)

        # Preserve compatibility with eval.py's legacy sentinel until eval.py switches to use_visual=False.
        if visual_ckpt is not None and str(visual_ckpt) == "/__no_visual__":
            use_visual = False

        self.visual_ckpt: Path | None = None
        self.visual_sha256: str | None = None
        if use_visual:
            chosen_visual = Path(visual_ckpt) if visual_ckpt is not None else self.paths.default_visual_ckpt
            if not chosen_visual.exists():
                raise FileNotFoundError(f"Visual checkpoint not found: {chosen_visual}")
            load_visual_checkpoint(self.reader, chosen_visual, held_out_keys=held_out_keys)
            self.visual_ckpt = chosen_visual
            self.visual_sha256 = sha256_file(chosen_visual)

        self._adapter_handles: list = []
        self.adapter_ckpt: Path | None = None
        self.adapter_sha256: str | None = None
        if self.profile.use_lora:
            chosen_adapter = Path(adapter_ckpt) if adapter_ckpt is not None else self.paths.default_lora_ckpt
            if not chosen_adapter.exists():
                raise FileNotFoundError(f"Adapter checkpoint not found: {chosen_adapter}")
            eff_base_sha = (
                expected_base_sha
                if expected_base_sha is not None
                else (self.visual_sha256 if verify_adapter_base else None)
            )
            _, self._adapter_handles = apply_adapter(
                self.reader.model.encoder,
                chosen_adapter,
                merge=self.profile.merge_lora,
                expected_base_sha=eff_base_sha,
                held_out_keys=held_out_keys,
            )
            self.adapter_ckpt = chosen_adapter
            self.adapter_sha256 = sha256_file(chosen_adapter)

        self.reader.model.encoder.to(device=self.enc_device, dtype=self.enc_dtype)
        self.reader.model.decoder.to(device=self.dec_device, dtype=self.dec_dtype)

        # Ensure buffers like sinusoidal positions remain float32-accurate before casting to dec_dtype.
        self.reader.model.decoder.positions = self.reader.model.decoder.positions.to(
            device=self.dec_device, dtype=self.dec_dtype
        )

        want_ranker = self.profile.ranker_enabled if load_ranker is None else load_ranker
        self.ranker: FastRanker | None = None
        if want_ranker:
            self.ranker = FastRanker(
                self.paths.kit_language,
                device=self.profile.ranker_device,
                dtype=self.profile.ranker_dtype,
                attn_implementation=self.profile.ranker_attn,
                prefix_cache=self.profile.ranker_prefix_cache,
            )

    @torch.inference_mode()
    def encode_clip(self, lip: np.ndarray, face: np.ndarray | None = None) -> torch.Tensor:
        from silentdict.flare.reader import to_tensor

        lip_t = to_tensor(lip)
        face_t = to_tensor(face)
        assert lip_t is not None
        lip_t = lip_t.to(device=self.enc_device, dtype=self.enc_dtype)
        face_t = face_t.to(device=self.enc_device, dtype=self.enc_dtype) if face_t is not None else None
        enc = self.reader.model.encoder(face_t, lip_t)
        return enc

    @torch.inference_mode()
    def decode_encoded(self, enc: torch.Tensor, beam_size: int | None = None):
        from silentdict.flare.model import beam_search as stock_beam_search

        beam = beam_size or self.profile.beam_size
        enc_dec = enc.to(device=self.dec_device, dtype=self.dec_dtype)
        if self.profile.fast_kv_cache:
            return fast_beam_search(self.reader.model.decoder, enc_dec, beam=beam)
        return stock_beam_search(self.reader.model.decoder, enc_dec, beam=beam)

    @torch.inference_mode()
    def transcribe_clip(
        self,
        clip,
        *,
        motion: float = 0.0,
        face_fraction: float = 1.0,
        crop_ms: float = 0.0,
        target_bundle: str | None = None,
    ) -> TranscribeResult:
        from silentdict.text import sentence_case

        t0 = time.perf_counter()
        t_enc = time.perf_counter()
        enc = self.encode_clip(clip.lip, clip.face)
        sync_device(self.enc_device)
        encode_ms = (time.perf_counter() - t_enc) * 1000.0

        t_dec = time.perf_counter()
        hyps = self.decode_encoded(enc)
        sync_device(self.dec_device)
        decode_ms = (time.perf_counter() - t_dec) * 1000.0

        options: list[tuple[str, float]] = []
        seen: set[str] = set()
        for hyp in hyps:
            text = self.reader.tok.decode(hyp.tokens)
            if text and text not in seen:
                options.append((text, float(hyp.score)))
                seen.add(text)
        if not options:
            raise ValueError("Empty reading")

        top_margin = (options[0][1] - options[1][1]) if len(options) > 1 else 0.0
        selected = options[0][0]
        rank_ms = 0.0
        if self.ranker is not None and len(options) > 1:
            to_rank = options
            if self.profile.ranker_max_candidates is not None:
                to_rank = options[: self.profile.ranker_max_candidates]
            hint = self.context_provider.get_hint(target_bundle) if self.context_provider else None
            t_rank = time.perf_counter()
            selected = self.ranker.select(to_rank, self.profile.ranker_weight, hint=hint)
            sync_device(self.ranker.device)
            rank_ms = (time.perf_counter() - t_rank) * 1000.0

        total_ms = crop_ms + (time.perf_counter() - t0) * 1000.0
        return TranscribeResult(
            text=sentence_case(selected),
            raw_top1=sentence_case(options[0][0]),
            candidates=options,
            top_margin=top_margin,
            crop_ms=crop_ms,
            encode_ms=encode_ms,
            decode_ms=decode_ms,
            rank_ms=rank_ms,
            total_ms=total_ms,
            frames=int(len(clip.lip)),
            motion=motion,
            face_fraction=face_fraction,
        )

    @torch.inference_mode()
    def transcribe(self, frames, *, target_bundle: str | None = None) -> TranscribeResult:
        if len(frames) < MIN_FRAMES or frames[-1].ts - frames[0].ts > MAX_SECONDS:
            raise ValueError(f"Use a short take between 0.4 and {int(MAX_SECONDS)} seconds")
        t_crop = time.perf_counter()
        clip, motion, visible = crop_frames_to_clip(frames, self.paths)
        crop_ms = (time.perf_counter() - t_crop) * 1000.0
        return self.transcribe_clip(
            clip,
            motion=motion,
            face_fraction=visible,
            crop_ms=crop_ms,
            target_bundle=target_bundle,
        )

    def transcribe_video(self, path: Path, start: float, end: float) -> TranscribeResult:
        t0 = time.perf_counter()
        frames = read_video_frames(path, start, end, self.paths)
        result = self.transcribe(frames)
        result.total_ms = (time.perf_counter() - t0) * 1000.0
        return result
