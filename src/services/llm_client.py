"""LLM client for the CVE triage step (zstream-cve-triage skill).

Loads the dedicated system prompt + skill from disk, builds the user message from
the selected CVEs and their chai-bot analysis, calls the configured
OpenAI-compatible chat API, and returns the model's raw text.

Config lives under ``llm`` in config.json (see src/core/config.py). The API key
is read from config (left empty in config.json.template) or the LLM_API_KEY env
var. When the LLM is not configured, ``is_configured()`` is False and callers
fall back to a deterministic local bucketing so the pipeline never breaks.
"""
from __future__ import annotations

import logging
import os
from pathlib import Path

from src.core.config import get_settings

logger = logging.getLogger(__name__)

_PROJECT_ROOT = Path(__file__).resolve().parents[2]


def _resolve(path: str) -> Path:
    """Resolve a config path against the project root when it is relative."""
    p = Path(path)
    return p if p.is_absolute() else (_PROJECT_ROOT / p)


def get_api_key() -> str:
    """API key from config.json (llm.api_key) or the LLM_API_KEY env var."""
    return (get_settings().llm.api_key or os.environ.get("LLM_API_KEY", "")).strip()


def is_configured() -> bool:
    """True when the triage LLM is enabled and has a key + model."""
    cfg = get_settings().llm
    return bool(cfg.enabled and get_api_key() and cfg.model)


def load_system_prompt() -> str:
    """Read the dedicated triage system prompt from the configured path."""
    path = _resolve(get_settings().llm.system_prompt_path)
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        logger.warning("Could not read system prompt at %s: %s", path, exc)
        return ""


def load_skill() -> str:
    """Read the zstream-cve-triage SKILL.md the LLM must follow."""
    path = _resolve(get_settings().llm.skill_path)
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        logger.warning("Could not read skill at %s: %s", path, exc)
        return ""


def build_system_message() -> str:
    """System message = the dedicated system prompt plus the skill it follows."""
    system_prompt = load_system_prompt()
    skill = load_skill()
    if skill:
        return f"{system_prompt}\n\n--- SKILL: zstream-cve-triage ---\n{skill}"
    return system_prompt


def complete(system_message: str, user_message: str) -> str:
    """Call the configured OpenAI-compatible chat API and return the reply text.

    Raises RuntimeError on any transport/API error so the caller can fall back.
    """
    import httpx  # local import: keeps module import cheap for the fallback path

    cfg = get_settings().llm
    api_key = get_api_key()
    url = cfg.base_url.rstrip("/") + "/chat/completions"
    payload = {
        "model": cfg.model,
        "temperature": cfg.temperature,
        "max_tokens": cfg.max_tokens,
        "messages": [
            {"role": "system", "content": system_message},
            {"role": "user", "content": user_message},
        ],
    }
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }
    try:
        resp = httpx.post(url, json=payload, headers=headers, timeout=cfg.timeout_s)
        resp.raise_for_status()
        data = resp.json()
        return data["choices"][0]["message"]["content"]
    except Exception as exc:  # noqa: BLE001 - normalise all failures for the caller
        raise RuntimeError(f"LLM request failed: {exc}") from exc
