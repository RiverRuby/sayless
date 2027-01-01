"""Self-contained LoRA & Motion adapter utilities with load-time weight merging."""
from __future__ import annotations

import math
from pathlib import Path
from typing import Iterable

import torch
from torch import nn

LORA_TARGET_PROJS = ("q_proj", "k_proj", "v_proj", "o_proj")
DEFAULT_LORA_RANK = 8
DEFAULT_LORA_ALPHA = 16.0
MOTION_MAGNITUDE = 0.45


class LoRALinear(nn.Module):
    """Drop-in LoRA wrapper around a frozen nn.Linear layer (matches Mac-Trial lora.pt)."""

    def __init__(self, base: nn.Linear, r: int = DEFAULT_LORA_RANK, alpha: float = DEFAULT_LORA_ALPHA):
        super().__init__()
        if not isinstance(base, nn.Linear):
            raise TypeError(f"LoRALinear expects nn.Linear, got {type(base).__name__}")
        self.base = base
        self.base.weight.requires_grad_(False)
        if self.base.bias is not None:
            self.base.bias.requires_grad_(False)
        self.r = r
        self.alpha = float(alpha)
        self.scaling = self.alpha / r
        self.A = nn.Parameter(torch.empty(r, base.in_features, dtype=base.weight.dtype, device=base.weight.device))
        self.B = nn.Parameter(torch.zeros(base.out_features, r, dtype=base.weight.dtype, device=base.weight.device))
        nn.init.kaiming_uniform_(self.A, a=math.sqrt(5))

    @property
    def weight(self) -> torch.Tensor:
        return self.base.weight

    @property
    def bias(self) -> torch.Tensor | None:
        return self.base.bias

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.base(x) + ((x @ self.A.t()) @ self.B.t()) * self.scaling


def install_lora_trainable(
    encoder: nn.Module,
    r: int = DEFAULT_LORA_RANK,
    alpha: float = DEFAULT_LORA_ALPHA,
    target_projs: Iterable[str] = LORA_TARGET_PROJS,
) -> dict[str, nn.Parameter]:
    """Freeze encoder and wrap self-attention projections in trainable LoRALinear layers."""
    encoder.requires_grad_(False)
    targets = tuple(target_projs)
    trainable: dict[str, nn.Parameter] = {}
    for layer_idx, block in enumerate(encoder.layers):
        att = block.self_attn
        for proj_name in targets:
            orig = getattr(att, proj_name)
            if isinstance(orig, LoRALinear):
                lora_mod = orig
            else:
                lora_mod = LoRALinear(orig, r=r, alpha=alpha)
                setattr(att, proj_name, lora_mod)
            lora_mod.A.requires_grad_(True)
            lora_mod.B.requires_grad_(True)
            prefix = f"layers.{layer_idx}.self_attn.{proj_name}"
            trainable[f"{prefix}.A"] = lora_mod.A
            trainable[f"{prefix}.B"] = lora_mod.B
    return trainable


def _extract_adapter_payload(path: Path) -> tuple[str, dict[str, torch.Tensor], dict]:
    data = torch.load(path, map_location="cpu", weights_only=True)
    if "weights" not in data:
        raise ValueError(f"Adapter checkpoint {path} missing 'weights'")
    method = data.get("method", "lora")
    return method, data["weights"], data


def _lora_hook(a: torch.Tensor, b: torch.Tensor, scaling: float):
    def apply(module, inputs, output):
        x = inputs[0]
        return output + ((x @ a.t()) @ b.t()) * scaling

    return apply


def _motion_hook(params: dict[str, torch.Tensor]):
    def apply(module, inputs, output):
        scaled = output.float() / MOTION_MAGNITUDE
        previous = torch.cat([scaled[:, :1], scaled[:, :-1]], dim=1)
        features = scaled @ params["params.down"] + (scaled - previous) @ params["params.velocity"]
        shift = params["params.bias"] + params["params.gain"] * scaled.clamp(-3, 3)
        shift = shift + features.tanh() @ params["params.up"]
        return (output + (MOTION_MAGNITUDE * 0.5) * (2.0 * shift).tanh()).to(output.dtype)

    return apply


def apply_adapter(
    encoder: nn.Module,
    adapter_path: Path,
    *,
    merge: bool = True,
    scaling: float = DEFAULT_LORA_ALPHA / DEFAULT_LORA_RANK,
    expected_base_sha: str | None = None,
    held_out_keys: Iterable[str] = (),
) -> tuple[str, list]:
    """Attach or merge a verified LoRA or Motion adapter onto a FLARE encoder.

    Returns `(method, removable_hook_handles)`.
    """
    method, raw_weights, meta = _extract_adapter_payload(Path(adapter_path))
    adapter_base = meta.get("parent_sha256") or meta.get("base")
    if expected_base_sha is not None and adapter_base not in (None, expected_base_sha):
        raise ValueError(
            f"Adapter base mismatch: expected {expected_base_sha[:12]}, got {str(adapter_base)[:12]}"
        )
    if held_out_keys:
        train_keys = set(meta.get("keys") or meta.get("training_keys") or ())
        overlap = train_keys.intersection(held_out_keys)
        if overlap:
            raise ValueError(f"Adapter {adapter_path.name} overlaps held-out evaluation keys ({len(overlap)})")

    if method == "lora" and "settings" in meta and "alpha" in meta["settings"] and "r" in meta["settings"]:
        scaling = float(meta["settings"]["alpha"]) / float(meta["settings"]["r"])

    handles: list = []
    if method == "motion":
        param_dev = next(encoder.parameters()).device
        params = {k: v.to(device=param_dev, dtype=torch.float32) for k, v in raw_weights.items()}
        handles.append(encoder.register_forward_hook(_motion_hook(params)))
        return method, handles

    if method != "lora":
        raise ValueError(f"Unsupported adapter method: {method!r}")

    remaining = dict(raw_weights)
    for name, module in encoder.named_modules():
        key_a = f"{name}.A"
        key_b = f"{name}.B"
        if key_a in remaining and key_b in remaining:
            a = remaining.pop(key_a)
            b = remaining.pop(key_b)
            if merge:
                if not isinstance(module, nn.Linear):
                    raise TypeError(f"Cannot merge LoRA into non-Linear module {name}: {type(module).__name__}")
                with torch.no_grad():
                    delta = (b.to(torch.float32) @ a.to(torch.float32)) * scaling
                    updated = module.weight.detach().to("cpu", dtype=torch.float32) + delta
                    module.weight.copy_(updated.to(device=module.weight.device, dtype=module.weight.dtype))
            else:
                a_dev = a.to(device=module.weight.device, dtype=module.weight.dtype)
                b_dev = b.to(device=module.weight.device, dtype=module.weight.dtype)
                handles.append(module.register_forward_hook(_lora_hook(a_dev, b_dev, scaling)))

    if remaining:
        raise ValueError(f"Unmatched LoRA tensors ({len(remaining)}): {sorted(remaining)[:4]}")
    return method, handles


def load_visual_checkpoint(reader, ckpt_path: Path, *, held_out_keys: Iterable[str] = ()) -> dict:
    """Load a visual-95 / light / full checkpoint dict onto a FlareReader."""
    state = torch.load(ckpt_path, map_location="cpu", weights_only=True)
    if held_out_keys:
        train_keys = set(state.get("training_keys") or state.get("keys") or ())
        overlap = train_keys.intersection(held_out_keys)
        if overlap:
            raise ValueError(f"Checkpoint {ckpt_path.name} overlaps held-out evaluation keys ({len(overlap)})")
    weights = state["weights"] if "weights" in state else state
    missing, unexpected = reader.model.load_state_dict(
        {k: v.float() if v.is_floating_point() else v for k, v in weights.items()},
        strict=False,
    )
    if unexpected:
        raise ValueError(f"Unexpected keys in visual checkpoint {ckpt_path.name}: {unexpected[:5]}")
    # Light checkpoints update only encoder front-ends, norms, and biases — missing keys are expected.
    return state
