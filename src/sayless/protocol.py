"""Shared JSON-lines protocol contract between Sayless.app (Swift) and Python workers.

Every message is a single compact JSON object per line on stdout/stdin with a `"type"` field.
All logs MUST go to stderr, never stdout.
"""
from __future__ import annotations

import json
import sys
from typing import Any, TextIO

PROTOCOL_VERSION = 1

# App -> Engine message types
APP_TO_ENGINE_TYPES = frozenset({
    "hello",
    "load",
    "camera",
    "preview",
    "hold_start",
    "hold_end",
    "hold_cancel",
    "edit",
    "sentences",
    "take_redo",
    "take_skip",
    "training_status",
    "use",
    "go_back",
    "result_seen",
    "quit",
})

# Engine -> App message types
ENGINE_TO_APP_TYPES = frozenset({
    "loading",
    "ready",
    "camera",
    "face",
    "picture",
    "guess",
    "sentence",
    "draft",
    "nothing",
    "edited",
    "edit_failed",
    "take",
    "sentences",
    "training_status",
    "in_use",
    "error",
})

# App -> Trainer message types
APP_TO_TRAINER_TYPES = frozenset({
    "pause",
    "resume",
    "stop",
})

# Trainer -> App message types
TRAINER_TO_APP_TYPES = frozenset({
    "stage",
    "progress",
    "skipped",
    "result",
    "stopped",
    "failed",
})


def encode_message(msg_type: str, **fields: Any) -> str:
    payload: dict[str, Any] = {"type": msg_type}
    payload.update(fields)
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":"))


def send_message(msg_type: str, stream: TextIO | None = None, **fields: Any) -> None:
    out = stream or sys.stdout
    out.write(encode_message(msg_type, **fields) + "\n")
    out.flush()


def decode_message(line: str) -> dict[str, Any]:
    obj = json.loads(line)
    if not isinstance(obj, dict) or not isinstance(obj.get("type"), str):
        raise ValueError("Protocol message must be a JSON object with a string 'type' field")
    return obj
