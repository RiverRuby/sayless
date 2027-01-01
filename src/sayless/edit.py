"""Offline local typed-edit engine backed by MLX (Qwen2.5-1.5B-Instruct-4bit).

Lazy-loads the model on the first `edit` call so engine startup speed and idle
memory are completely unaffected. Never touches the network (`HF_HUB_OFFLINE=1`).
"""
from __future__ import annotations

import gc
import os
import re
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .config import SaylessPaths, get_paths

DEFAULT_LLM_CANDIDATES = (
    "Qwen2.5-1.5B-Instruct-4bit",
    "Qwen3-0.6B-4bit",
)

SYSTEM_PROMPT = (
    "You fix and edit messages from a silent lip-reading dictater. "
    "You receive <message> (which may contain misread/garbled words) and <instruction>. "
    "Rules:\n"
    "1. If <instruction> is a correction or phrase like 'X, not Y' or just a corrected phrase 'X', "
    "find the misread or similar-sounding span in <message> and REPLACE it with X — never keep both the misread words and X.\n"
    "2. If <instruction> is an edit command (e.g. 'make it Friday', 'add thanks', 'cut the first sentence', 'more casual'), apply it.\n"
    "3. Keep every other word of <message> unchanged. Output ONLY the final full message with no tags, quotes, labels, or explanations."
)

FEW_SHOT_MESSAGES = [
    {"role": "user", "content": "<message>the sink is set for Tuesday</message>\n<instruction>sync, not sink</instruction>"},
    {"role": "assistant", "content": "the sync is set for Tuesday"},
    {"role": "user", "content": "<message>we should test the new batter tonight.</message>\n<instruction>the new button</instruction>"},
    {"role": "assistant", "content": "we should test the new button tonight."},
    {"role": "user", "content": "<message>I want to finish the evil first.</message>\n<instruction>eval</instruction>"},
    {"role": "assistant", "content": "I want to finish the eval first."},
    {"role": "user", "content": "<message>Can we move the call to Tuesday?</message>\n<instruction>make it 4pm</instruction>"},
    {"role": "assistant", "content": "Can we move the call to Tuesday at 4pm?"},
    {"role": "user", "content": "<message>First line here. Second line stays.</message>\n<instruction>cut the first sentence</instruction>"},
    {"role": "assistant", "content": "Second line stays."},
    {"role": "user", "content": "<message>The test passed.</message>\n<instruction>add thanks</instruction>"},
    {"role": "assistant", "content": "The test passed, thanks."},
]

# Explicit unambiguous replacement patterns: (regex, old_group, new_group)
_EXPLICIT_REPLACE_PATTERNS = (
    # "X, not Y" / "X not Y" (require comma or clear "not" boundary)
    (re.compile(r"^\s*(.+?)\s*,\s*not\s+(.+?)\s*\.?\s*$", re.IGNORECASE), 2, 1),
    (re.compile(r"^\s*(.+?)\s+instead\s+of\s+(.+?)\s*\.?\s*$", re.IGNORECASE), 2, 1),
    (re.compile(r"^\s*(?:replace|swap|change)\s+(.+?)\s+(?:with|to|for)\s+(.+?)\s*\.?\s*$", re.IGNORECASE), 1, 2),
    (re.compile(r"^\s*(.+?)\s*->\s*(.+?)\s*$"), 1, 2),
    (re.compile(r"^\s*(.+?)\s+should\s+be\s+(.+?)\s*\.?\s*$", re.IGNORECASE), 1, 2),
)


def _match_case(replacement: str, matched: str) -> str:
    if not replacement or not matched:
        return replacement
    # Preserve explicit uppercase inside replacement (e.g. "Vivek", "API", "OAuth").
    if any(ch.isupper() for ch in replacement):
        return replacement
    if matched[0].isupper():
        return replacement[0].upper() + replacement[1:]
    return replacement


def _try_explicit_replacement(draft: str, instruction: str) -> str | None:
    """Handle unambiguous explicit replacement instructions when the target span exists verbatim."""
    instr = instruction.strip()
    # Skip compound instructions like "change A to B and C to D" — let the LLM handle those.
    if " and " in instr.lower() and (instr.lower().startswith("change ") or instr.lower().startswith("replace ")):
        return None
    for pat, old_g, new_g in _EXPLICIT_REPLACE_PATTERNS:
        m = pat.match(instr)
        if not m:
            continue
        old_span = m.group(old_g).strip().strip('"\'\u201c\u201d')
        new_span = m.group(new_g).strip().strip('"\'\u201c\u201d')
        if not old_span or not new_span:
            continue
        # Match whole-word boundaries case-insensitively in draft.
        span_pat = re.compile(r"(?<!\w)" + re.escape(old_span) + r"(?!\w)", re.IGNORECASE)
        found = span_pat.search(draft)
        if found is None:
            continue
        rep = _match_case(new_span, found.group(0))
        updated = draft[: found.start()] + rep + draft[found.end() :]
        if updated != draft:
            return updated
    return None

_CHATTY_PREFIXES = (
    "sure",
    "here is",
    "here's",
    "here\u2019s",
    "certainly",
    "i can",
    "i cannot",
    "i can't",
    "i'm sorry",
    "as an ai",
    "revised:",
    "draft:",
    "text:",
    "updated:",
    "edited:",
)

_TRAILING_PUNCT = frozenset('.?!,;:"\'\u201d\u2019)')


@dataclass(frozen=True)
class EditOutcome:
    text: str
    changed: list[dict[str, int]]


def clean_candidate(raw: str) -> str:
    """Strip think tags, XML wrappers, or accidental wrapping quotes without inventing content."""
    s = (raw or "").strip()
    if "</think>" in s:
        s = s.split("</think>", 1)[1].strip()
    for open_tag, close_tag in (("<message>", "</message>"), ("<output>", "</output>")):
        if s.startswith(open_tag) and s.endswith(close_tag):
            s = s[len(open_tag) : -len(close_tag)].strip()
    if len(s) >= 2 and ((s[0] == '"' and s[-1] == '"') or (s[0] == "\u201c" and s[-1] == "\u201d")):
        s = s[1:-1].strip()
    return s


_DELETION_HINTS = ("cut", "delete", "drop", "remove", "shorter", "trim", "only", "just keep")


def is_acceptable(candidate: str, original: str, instruction: str = "") -> bool:
    """Reject empty, no-op, instruction-echo, chatty, multiline, or runaway model outputs."""
    trimmed = candidate.strip()
    if not trimmed:
        return False
    if trimmed == original.strip():
        return False
    if "\n\n" in trimmed:
        return False
    lower = trimmed.lower()
    orig_lower = original.strip().lower()
    if instruction:
        instr_low = instruction.strip().lower()
        # Reject bare echo of the user's edit instruction (e.g. "accuracy, not that quiz")
        if lower.rstrip(".!?") == instr_low.rstrip(".!?") and len(original.split()) >= 5:
            return False
        if not any(h in instr_low for h in _DELETION_HINTS):
            orig_words = original.split()
            cand_words = trimmed.split()
            if len(orig_words) >= 6 and len(cand_words) < max(2, len(orig_words) // 3):
                return False
    for prefix in _CHATTY_PREFIXES:
        if lower.startswith(prefix) and not orig_lower.startswith(prefix):
            return False
    max_allowed = max(len(original) * 3 + 60, 240)
    if len(trimmed) > max_allowed:
        return False
    return True


def compute_changed_ranges(old: str, new: str) -> list[dict[str, int]]:
    """Compute `{"start": start, "end": end}` character ranges in `new` for words added or changed vs `old`."""
    if old == new or not new:
        return []

    def tokenize(text: str) -> list[tuple[str, int, int]]:
        spans: list[tuple[str, int, int]] = []
        n = len(text)
        i = 0
        while i < n:
            while i < n and text[i].isspace():
                i += 1
            start = i
            while i < n and not text[i].isspace():
                i += 1
            if i > start:
                end = i
                while end > start and text[end - 1] in _TRAILING_PUNCT:
                    end -= 1
                eff_end = end if end > start else i
                spans.append((text[start:eff_end], start, eff_end))
        return spans

    old_toks = tokenize(old)
    new_toks = tokenize(new)
    n, m = len(old_toks), len(new_toks)
    if m == 0:
        return []

    dp = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        ow = old_toks[i][0]
        row = dp[i]
        nxt = dp[i + 1]
        for j in range(m - 1, -1, -1):
            if ow == new_toks[j][0]:
                row[j] = nxt[j + 1] + 1
            else:
                row[j] = nxt[j] if nxt[j] >= row[j + 1] else row[j + 1]

    matched_new = [False] * m
    i = j = 0
    while i < n and j < m:
        if old_toks[i][0] == new_toks[j][0]:
            matched_new[j] = True
            i += 1
            j += 1
        elif dp[i + 1][j] >= dp[i][j + 1]:
            i += 1
        else:
            j += 1

    ranges: list[list[int]] = []
    idx = 0
    while idx < m:
        if not matched_new[idx]:
            start = new_toks[idx][1]
            end = new_toks[idx][2]
            while idx + 1 < m and not matched_new[idx + 1]:
                idx += 1
                end = new_toks[idx][2]
            ranges.append({"start": start, "end": end})
        idx += 1
    return ranges


def resolve_local_llm_dir(paths: SaylessPaths | None = None) -> Path | None:
    """Locate an offline local MLX LLM directory without ever downloading."""
    env_override = os.environ.get("SAYLESS_EDIT_MODEL")
    if env_override:
        cand = Path(env_override).expanduser()
        if cand.is_dir() and (cand / "config.json").is_file():
            return cand
        return None

    p = paths or get_paths()
    llm_root = p.kit_sd / "models" / "llm"
    if not llm_root.is_dir():
        return None

    for name in DEFAULT_LLM_CANDIDATES:
        cand = llm_root / name
        if cand.is_dir() and (cand / "config.json").is_file():
            return cand

    for cand in sorted(llm_root.iterdir()):
        if cand.is_dir() and (cand / "config.json").is_file():
            return cand
    return None


class LocalMLXEditor:
    """Thread-safe lazy loader for local MLX typed edits with idle memory release."""

    def __init__(
        self,
        paths: SaylessPaths | None = None,
        model_dir: Path | None = None,
        idle_unload_sec: float = 300.0,
    ):
        self.paths = paths or get_paths()
        self._explicit_dir = model_dir
        self._idle_unload_sec = float(idle_unload_sec)
        self._lock = threading.Lock()
        self._model: Any = None
        self._tokenizer: Any = None
        self._sampler: Any = None
        self._loaded_dir: Path | None = None
        self._unload_timer: threading.Timer | None = None

    def unload(self) -> None:
        """Release MLX edit model weights and Metal cache back to macOS."""
        with self._lock:
            if self._unload_timer is not None:
                self._unload_timer.cancel()
                self._unload_timer = None
            if self._model is None:
                return
            self._model = None
            self._tokenizer = None
            self._sampler = None
            self._loaded_dir = None
        gc.collect()
        try:
            import mlx.core as mx

            if hasattr(mx, "clear_cache"):
                mx.clear_cache()
            elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
                mx.metal.clear_cache()
        except Exception:
            pass

    def _schedule_idle_unload(self) -> None:
        if self._idle_unload_sec <= 0:
            return
        with self._lock:
            if self._unload_timer is not None:
                self._unload_timer.cancel()
            t = threading.Timer(self._idle_unload_sec, self.unload)
            t.daemon = True
            t.start()
            self._unload_timer = t

    def model_dir(self) -> Path | None:
        if self._explicit_dir is not None:
            return self._explicit_dir if self._explicit_dir.is_dir() else None
        return resolve_local_llm_dir(self.paths)

    def is_available(self) -> bool:
        return self.model_dir() is not None

    def _ensure_loaded(self) -> tuple[Any, Any, Any]:
        with self._lock:
            target = self.model_dir()
            if target is None:
                raise FileNotFoundError("no_editor_configured")
            if self._model is not None and self._loaded_dir == target:
                return self._model, self._tokenizer, self._sampler

            os.environ["HF_HUB_OFFLINE"] = "1"
            os.environ["TRANSFORMERS_OFFLINE"] = "1"

            from mlx_lm import load
            from mlx_lm.sample_utils import make_sampler

            model, tokenizer = load(str(target))
            sampler = make_sampler(temp=0.0)
            self._model = model
            self._tokenizer = tokenizer
            self._sampler = sampler
            self._loaded_dir = target
            return model, tokenizer, sampler

    def edit(self, draft: str, instruction: str) -> EditOutcome:
        trimmed_draft = (draft or "").strip()
        trimmed_instr = (instruction or "").strip()
        if not trimmed_draft or not trimmed_instr:
            raise ValueError("empty_input")

        direct = _try_explicit_replacement(trimmed_draft, trimmed_instr)
        if direct is not None and is_acceptable(direct, trimmed_draft, trimmed_instr):
            return EditOutcome(text=direct, changed=compute_changed_ranges(trimmed_draft, direct))

        model, tokenizer, sampler = self._ensure_loaded()
        from mlx_lm import generate

        messages = (
            [{"role": "system", "content": SYSTEM_PROMPT}]
            + FEW_SHOT_MESSAGES
            + [{"role": "user", "content": f"<message>{trimmed_draft}</message>\n<instruction>{trimmed_instr}</instruction>"}]
        )
        kwargs: dict[str, Any] = {"tokenize": False, "add_generation_prompt": True}
        try:
            prompt = tokenizer.apply_chat_template(messages, enable_thinking=False, **kwargs)
        except TypeError:
            prompt = tokenizer.apply_chat_template(messages, **kwargs)

        max_tokens = min(256, max(128, len(trimmed_draft) // 2 + 80))
        with self._lock:
            raw = generate(
                model,
                tokenizer,
                prompt=prompt,
                max_tokens=max_tokens,
                sampler=sampler,
                verbose=False,
            )

        candidate = clean_candidate(raw)
        self._schedule_idle_unload()
        if not is_acceptable(candidate, trimmed_draft, trimmed_instr):
            raise ValueError("invalid_output")
        changed = compute_changed_ranges(trimmed_draft, candidate)
        return EditOutcome(text=candidate, changed=changed)
