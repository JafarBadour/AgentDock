"""Translating one provider's ACP vocabulary into the app's, and back.

Every agent adapter describes its models and its permission modes
differently: Claude puts both in session `configOptions`, codex-acp splits a
model into model × reasoning effort and calls plan mode a
`collaboration_mode`, Cursor advertises neither. The app has exactly one
shape for each — a `{modelId, name}` list with `model[effort=level]` presets,
and the three modes `ask` / `agent` / `plan`.

Pure functions only: no I/O, no ACP calls, no Worker state. That is the point
— these mappings are where the provider-specific guesswork lives, so they
have to be testable without a session (see `test_config_options.py` and
`tests/test_worker_codex.py`). [worker] holds the state they are applied to.
"""

from __future__ import annotations

from typing import Any, Optional

_CODEX_EFFORT_ATTR = "effort"


def _flatten_config_select_options(options: Any) -> list[dict[str, Any]]:
    """Flatten nested select option groups from ACP configOptions."""
    if not isinstance(options, list):
        return []
    out: list[dict[str, Any]] = []
    for entry in options:
        if not isinstance(entry, dict):
            continue
        nested = entry.get("options")
        if isinstance(nested, list):
            for sub in nested:
                if isinstance(sub, dict) and sub.get("value") is not None:
                    out.append(dict(sub))
        elif entry.get("value") is not None:
            out.append(dict(entry))
    return out


def models_from_config_options(config_options: Any) -> list[dict[str, Any]]:
    """Extract model catalogue from Claude-style session configOptions."""
    if not isinstance(config_options, list):
        return []
    model_opt: Optional[dict[str, Any]] = None
    for entry in config_options:
        if not isinstance(entry, dict):
            continue
        opt_id = entry.get("id") or entry.get("configId") or entry.get("config_id")
        category = entry.get("category")
        if opt_id == "model" or category == "model":
            model_opt = entry
            break
    if model_opt is None:
        return []
    out: list[dict[str, Any]] = []
    for item in _flatten_config_select_options(model_opt.get("options")):
        value = item.get("value")
        if value is None:
            continue
        name = item.get("name") or str(value)
        out.append({"modelId": str(value), "name": str(name)})
    return out


def current_model_from_config_options(config_options: Any) -> Optional[str]:
    if not isinstance(config_options, list):
        return None
    for entry in config_options:
        if not isinstance(entry, dict):
            continue
        opt_id = entry.get("id") or entry.get("configId") or entry.get("config_id")
        category = entry.get("category")
        if opt_id == "model" or category == "model":
            cur = entry.get("currentValue") or entry.get("current_value")
            return str(cur) if cur is not None else None
    return None


def _uses_config_options(provider: str) -> bool:
    """Providers whose ACP adapter exposes models via session configOptions."""
    return (provider or "").lower() in ("claude", "codex")


def _config_option(config_options: Any, opt_id: str) -> Optional[dict[str, Any]]:
    if not isinstance(config_options, list):
        return None
    for entry in config_options:
        if not isinstance(entry, dict):
            continue
        eid = entry.get("id") or entry.get("configId") or entry.get("config_id")
        if eid == opt_id:
            return entry
    return None


def split_codex_model_id(model_id: str) -> tuple[str, Optional[str]]:
    """`gpt-5.5[effort=high]` -> (`gpt-5.5`, `high`); plain ids pass through."""
    mid = (model_id or "").strip()
    open_i = mid.find("[")
    close_i = mid.rfind("]")
    if open_i < 0 or close_i <= open_i:
        return mid, None
    base = mid[:open_i]
    effort: Optional[str] = None
    for pair in mid[open_i + 1 : close_i].split(","):
        k, _, v = pair.partition("=")
        if k.strip() == _CODEX_EFFORT_ATTR and v.strip():
            effort = v.strip()
    return base, effort


def codex_models_from_config_options(config_options: Any) -> list[dict[str, Any]]:
    """Codex exposes model and reasoning effort as two independent selects.

    The app treats a model as a single preset string (like Cursor's
    `model[thinking=true]` ids), so we advertise the cross product as
    `model[effort=level]` presets. Without an effort option the plain model
    list is returned unchanged.
    """
    base = models_from_config_options(config_options)
    effort_opt = _config_option(config_options, "reasoning_effort")
    if not base or effort_opt is None:
        return base
    levels = [
        str(o.get("value"))
        for o in _flatten_config_select_options(effort_opt.get("options"))
        if o.get("value") is not None
    ]
    if not levels:
        return base
    out: list[dict[str, Any]] = []
    for m in base:
        for level in levels:
            out.append(
                {
                    "modelId": f"{m['modelId']}[{_CODEX_EFFORT_ATTR}={level}]",
                    "name": m["name"],
                }
            )
    return out


def split_codex_native_model_id(model_id: str) -> tuple[str, Optional[str]]:
    """codex-acp's legacy `models` ids look like `gpt-6-astra[high]`."""
    mid = (model_id or "").strip()
    open_i = mid.find("[")
    close_i = mid.rfind("]")
    if open_i < 0 or close_i <= open_i:
        return mid, None
    inner = mid[open_i + 1 : close_i].strip()
    if not inner or "=" in inner:
        return split_codex_model_id(mid)
    return mid[:open_i], inner


def codex_presets_from_native_models(models: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Turn `gpt-6-astra[high]` / `6 Astra (high)` into app presets
    `gpt-6-astra[effort=high]` / `6 Astra` (effort becomes a badge)."""
    out: list[dict[str, Any]] = []
    for m in models:
        raw = str(m.get("modelId") or m.get("model_id") or "")
        if not raw:
            continue
        base, eff = split_codex_native_model_id(raw)
        name = str(m.get("name") or base)
        if eff:
            suffix = f" ({eff})"
            if name.endswith(suffix):
                name = name[: -len(suffix)]
            out.append({"modelId": f"{base}[{_CODEX_EFFORT_ATTR}={eff}]", "name": name})
        else:
            out.append({"modelId": base, "name": name})
    return out


def codex_current_model_from_config_options(config_options: Any) -> Optional[str]:
    cur = current_model_from_config_options(config_options)
    if cur is None:
        return None
    effort_opt = _config_option(config_options, "reasoning_effort")
    if effort_opt is None:
        return cur
    level = effort_opt.get("currentValue") or effort_opt.get("current_value")
    if level is None:
        return cur
    return f"{cur}[{_CODEX_EFFORT_ATTR}={level}]"


def app_mode_id(
    native: str, *, provider: str, codex_plan: bool = False
) -> str:
    """Map a provider mode id back to the app's ask/agent/plan.

    [codex_plan] is the chat's current `collaboration_mode`: Codex reports
    plan mode as read-only plus that option, so the native id alone cannot
    say which of `ask` and `plan` the user is in.
    """
    n = (native or "").strip()
    low = n.lower()
    if provider == "codex":
        if codex_plan:
            return "plan"
        if low in ("ask", "agent"):
            return low
        if low == "read-only":
            return "ask"
        if low in ("agent-full-access", "full-access", "auto"):
            return "agent"
        return n
    if low in ("ask", "agent", "plan"):
        return low
    if provider == "claude":
        if low == "dontask":
            return "ask"
        if low in ("default", "acceptedits", "bypasspermissions", "auto"):
            return "agent"
        return n
    return n


def resolve_mode_id(
    mode_id: str,
    *,
    provider: str,
    available_modes: Optional[list[str]] = None,
    full_access: bool = True,
) -> str:
    """Map app modes (ask/agent/plan) onto provider ACP mode ids."""
    mid = (mode_id or "").strip()
    if not mid:
        return mid
    available = list(available_modes or [])
    by_lower = {m.lower(): m for m in available}
    # Codex advertises an `agent` id too, but the app's "agent" must
    # become full access when the chat runs with the allow-all policy,
    # so map before the exact-match shortcut.
    if mid.lower() in by_lower and provider != "codex":
        return by_lower[mid.lower()]
    if provider == "codex":
        # codex-acp approval presets: read-only ("ask for approval"),
        # agent ("approve for me"), agent-full-access. Plan is a separate
        # `collaboration_mode` config option layered on read-only (see
        # Worker.set_mode), so it maps to read-only here.
        if mid.lower() == "agent":
            candidates = (
                ["agent-full-access", "full-access", "agent", "auto"]
                if full_access
                else ["agent", "auto"]
            )
        elif mid.lower() in ("ask", "plan"):
            candidates = ["read-only"]
        else:
            candidates = [mid]
        for c in candidates:
            if c.lower() in by_lower:
                return by_lower[c.lower()]
        return candidates[0]
    if provider == "claude":
        # Claude ACP: auto/default/acceptEdits/plan/dontAsk/bypassPermissions
        if mid.lower() == "agent":
            prefer = (
                "bypassPermissions" if full_access else "default"
            )
        elif mid.lower() == "ask":
            prefer = "dontAsk"
        elif mid.lower() == "plan":
            prefer = "plan"
        else:
            prefer = mid
        if prefer.lower() in by_lower:
            return by_lower[prefer.lower()]
        if full_access and "bypasspermissions" in by_lower:
            return by_lower["bypasspermissions"]
        if "default" in by_lower:
            return by_lower["default"]
        return prefer
    return mid
