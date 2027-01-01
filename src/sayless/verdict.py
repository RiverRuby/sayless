"""Paired sign-flip permutation verdict for comparing current vs newly trained models."""
from __future__ import annotations

from dataclasses import asdict, dataclass
from typing import Sequence

import numpy as np

DEFAULT_MIN_SENTENCES = 20
DEFAULT_PERMUTATIONS = 10_000
DEFAULT_ALPHA = 0.05
DEFAULT_SEED = 20260101


@dataclass(frozen=True)
class VerdictResult:
    verdict: str  # "untested" | "not_better" | "better" | "too_close"
    sentences: int
    words: int
    wrong_now: int
    wrong_new: int
    perfect_now: int
    perfect_new: int
    total_gain: int
    luck: float

    def to_dict(self) -> dict:
        return asdict(self)

    def to_protocol_fields(self, run_id: str) -> dict:
        return {
            "run": run_id,
            "verdict": self.verdict,
            "sentences": self.sentences,
            "words": self.words,
            "wrong_now": self.wrong_now,
            "wrong_new": self.wrong_new,
            "perfect_now": self.perfect_now,
            "perfect_new": self.perfect_new,
        }


def compute_verdict(
    wrong_now_per_sent: Sequence[int],
    wrong_new_per_sent: Sequence[int],
    words_per_sent: Sequence[int] | None = None,
    *,
    min_sentences: int = DEFAULT_MIN_SENTENCES,
    n_permutations: int = DEFAULT_PERMUTATIONS,
    alpha: float = DEFAULT_ALPHA,
    seed: int = DEFAULT_SEED,
) -> VerdictResult:
    """Evaluate paired sentence-level word error counts using a sign-flip permutation test.

    Checks in exact order (BUILD-PLAN §6):
      1. len(gain) < min_sentences (20) -> "untested"
      2. total <= 0                     -> "not_better"
      3. luck <= alpha (0.05)           -> "better"
      4. else                           -> "too_close"
    """
    now_list = [int(x) for x in wrong_now_per_sent]
    new_list = [int(x) for x in wrong_new_per_sent]
    if len(now_list) != len(new_list):
        raise ValueError(
            f"Mismatched sentence counts: wrong_now has {len(now_list)}, wrong_new has {len(new_list)}"
        )
    if words_per_sent is not None:
        words_list = [int(x) for x in words_per_sent]
        if len(words_list) != len(now_list):
            raise ValueError(
                f"Mismatched words count: words has {len(words_list)}, expected {len(now_list)}"
            )
        total_words = sum(words_list)
    else:
        total_words = 0

    n = len(now_list)
    gain = np.asarray([w_now - w_new for w_now, w_new in zip(now_list, new_list)], dtype=np.int64)
    total = int(gain.sum()) if n > 0 else 0
    wrong_now = sum(now_list)
    wrong_new = sum(new_list)
    perfect_now = sum(1 for w in now_list if w == 0)
    perfect_new = sum(1 for w in new_list if w == 0)

    if n > 0:
        rng = np.random.default_rng(seed)
        signs = rng.integers(0, 2, size=(n_permutations, n), dtype=np.int8) * 2 - 1
        sim_totals = signs.astype(np.int64) @ gain
        luck = float(np.mean(sim_totals >= total))
    else:
        luck = 1.0

    if n < min_sentences:
        verdict = "untested"
    elif total <= 0:
        verdict = "not_better"
    elif luck <= alpha:
        verdict = "better"
    else:
        verdict = "too_close"

    return VerdictResult(
        verdict=verdict,
        sentences=n,
        words=total_words,
        wrong_now=wrong_now,
        wrong_new=wrong_new,
        perfect_now=perfect_now,
        perfect_new=perfect_new,
        total_gain=total,
        luck=round(luck, 6),
    )
