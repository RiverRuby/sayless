"""Light capitalization and punctuation finisher on top of plain sentence_case.

Only adjusts capitalization (sentence start, "I" contractions, days of the week,
months) and terminal punctuation (`.` -> `?` for natural question openers).
Protected by a strict word-invariance guard: if any word is changed, added, or
dropped, returns the plain input unchanged.
"""
from __future__ import annotations

from typing import Callable

QUESTION_OPENERS: frozenset[str] = frozenset({
    "can",
    "could",
    "would",
    "will",
    "do",
    "does",
    "did",
    "is",
    "are",
    "was",
    "were",
    "have",
    "has",
    "had",
    "should",
    "what",
    "where",
    "when",
    "why",
    "who",
    "how",
    "which",
    "shall",
    "may",
    "might",
    "won't",
    "don't",
    "doesn't",
    "didn't",
    "isn't",
    "aren't",
    "wasn't",
    "weren't",
    "haven't",
    "hasn't",
    "can't",
    "couldn't",
    "wouldn't",
    "shouldn't",
})

_PRONOUN_I: dict[str, str] = {
    "i": "I",
    "i'm": "I'm",
    "i've": "I've",
    "i'll": "I'll",
    "i'd": "I'd",
}

DAYS_OF_WEEK: dict[str, str] = {
    "monday": "Monday",
    "tuesday": "Tuesday",
    "wednesday": "Wednesday",
    "thursday": "Thursday",
    "friday": "Friday",
    "saturday": "Saturday",
    "sunday": "Sunday",
    "monday's": "Monday's",
    "tuesday's": "Tuesday's",
    "wednesday's": "Wednesday's",
    "thursday's": "Thursday's",
    "friday's": "Friday's",
    "saturday's": "Saturday's",
    "sunday's": "Sunday's",
}

UNAMBIGUOUS_MONTHS: dict[str, str] = {
    "january": "January",
    "february": "February",
    "april": "April",
    "june": "June",
    "july": "July",
    "august": "August",
    "september": "September",
    "october": "October",
    "november": "November",
    "december": "December",
}

AMBIGUOUS_MONTHS: dict[str, str] = {
    "march": "March",
    "may": "May",
}

ALL_MONTH_KEYS: frozenset[str] = frozenset(UNAMBIGUOUS_MONTHS) | frozenset(AMBIGUOUS_MONTHS)

# Words that strongly indicate a following "may" or "march" is a calendar month.
_MONTH_CUES: frozenset[str] = frozenset({
    "in",
    "on",
    "by",
    "before",
    "after",
    "until",
    "till",
    "through",
    "during",
    "from",
    "since",
    "next",
    "last",
    "of",
    "early",
    "late",
    "mid",
    "around",
    "every",
    "month",
})

_TRAILING_PUNCT = ".?!"


def _word_sequence(text: str) -> list[str]:
    """Lowercased word sequence with terminal punctuation stripped."""
    return [w.strip(_TRAILING_PUNCT) for w in text.lower().split() if w.strip(_TRAILING_PUNCT)]


def _split_punct(token: str) -> tuple[str, str, str]:
    """Split leading/trailing sentence punctuation from a word token."""
    start = 0
    while start < len(token) and token[start] in _TRAILING_PUNCT:
        start += 1
    end = len(token)
    while end > start and token[end - 1] in _TRAILING_PUNCT + ",;:":
        end -= 1
    return token[:start], token[start:end], token[end:]


def _apply_finish_rules(text: str) -> str:
    stripped = text.strip()
    if not stripped:
        return ""

    raw_tokens = stripped.split()
    parsed = [_split_punct(tok) for tok in raw_tokens]
    cores_lower = [core.lower() for _, core, _ in parsed]

    out_tokens: list[str] = []
    n = len(parsed)
    for idx, (lead, core, trail) in enumerate(parsed):
        low = core.lower()
        prev_low = cores_lower[idx - 1] if idx > 0 else ""
        next_low = cores_lower[idx + 1] if idx + 1 < n else ""

        new_core = core
        if low in _PRONOUN_I:
            new_core = _PRONOUN_I[low]
        elif low in DAYS_OF_WEEK:
            new_core = DAYS_OF_WEEK[low]
        elif low in UNAMBIGUOUS_MONTHS:
            new_core = UNAMBIGUOUS_MONTHS[low]
        elif low in AMBIGUOUS_MONTHS:
            # Capitalize "May"/"March" when used in date/month context or adjacent to another month.
            if prev_low in _MONTH_CUES or prev_low in ALL_MONTH_KEYS or next_low in ALL_MONTH_KEYS:
                new_core = AMBIGUOUS_MONTHS[low]

        if idx == 0 and new_core:
            new_core = new_core[0].upper() + new_core[1:]

        out_tokens.append(f"{lead}{new_core}{trail}")

    result = " ".join(out_tokens)
    if not result:
        return ""

    first_word = cores_lower[0] if cores_lower else ""
    is_question = first_word in QUESTION_OPENERS

    if result[-1] == "!":
        return result
    if result[-1] in ".?":
        return result[:-1] + ("?" if is_question else ".")
    return result + ("?" if is_question else ".")


def finish_with_guard(plain: str, transform: Callable[[str], str]) -> str:
    """Apply `transform` to `plain`, reverting to `plain` if any word changed, was added, or dropped."""
    if not plain or not plain.strip():
        return plain
    candidate = transform(plain)
    if not candidate or _word_sequence(plain) != _word_sequence(candidate):
        return plain
    return candidate


def finish_sentence(text: str) -> str:
    """Apply light capitalization & punctuation finishing with strict word invariance."""
    return finish_with_guard(text, _apply_finish_rules)


def finish_sentences(sentences: list[str]) -> list[str]:
    """Apply `finish_sentence` to each sentence in a list."""
    return [finish_sentence(s) for s in sentences if s and s.strip()]
