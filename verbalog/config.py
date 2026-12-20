# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

"""~/.verbalog/config.toml, merged over defaults."""

from __future__ import annotations

import copy
import fcntl
import json
import os
import tomllib
from pathlib import Path
from typing import Any

import tomli_w

DEFAULTS: dict[str, Any] = {
    "general": {
        # Not ~/Documents: "Desktop & Documents" sync would upload every transcript to iCloud.
        "output_dir": "~/Verbalog",
        "user_name": "",
        # When the audio goes once the transcript is validated: "transcription", "copy" (the
        # transcript copied, exported or sent to an LLM), "2d", "7d", "30d" or "manual".
        "delete_audio": "transcription",
        "language": "en",  # interface, messages and exports: "en" | "fr"
    },
    "session": {"default_mode": "visio", "remember_last": True, "auto_process": True},
    "speakers": {
        "naming_patterns": [
            "ici c'est {nom}",
            "c'est {nom} qui parle",
            "{nom} parle",
            "this is {nom}",
            "{nom} speaking",
            "hier ist {nom}",
            "hier spricht {nom}",
            "hier is {nom}",
            "{nom} spreekt",
            "soy {nom}",
            "aquí habla {nom}",
            "qui parla {nom}",
            "sono {nom}",
            "aqui fala {nom}",
            "sou {nom}",
        ],
        "lookback_seconds": 5,
        "voiceprints_dir": "~/.verbalog/voiceprints",
        "voiceprint_threshold": 0.75,
    },
    "capture": {"mic_device": "default", "system_source": "all"},
    "transcription": {
        "model": "mlx-community/whisper-large-v3-turbo",
        "live_enabled": True,
        "live_model": "mlx-community/whisper-small-mlx",
        "glossary_file": "~/.verbalog/glossary.txt",
        # Ticked by default for a new meeting, among "fr", "en", "de", "nl", "es", "it", "pt".
        "languages": ["fr", "en"],
    },
    "diarization": {"model": "pyannote/speaker-diarization-community-1", "device": "mps"},
    "notes": {"anchor": "first_keystroke"},
    "privacy": {
        "pseudonymize": True,
        "sensitive_file": "~/.verbalog/sensitive.txt",
        "preview_before_send": True,
    },
    "claude": {"mode": "manual", "model": "claude-opus-5-5", "output_language": "fr"},
    # An OpenAI-compatible server on this Mac, for questions during a meeting (Ollama by default).
    "local_llm": {"url": "http://127.0.0.1:11434/v1", "model": "qwen3.5:4b"},
}


def home() -> Path:
    return Path(os.environ.get("VERBALOG_HOME", "~/.verbalog")).expanduser()


def config_path() -> Path:
    return home() / "config.toml"


def expand(path: str) -> Path:
    # Default paths live under the home, wherever VERBALOG_HOME puts it.
    if path == "~/.verbalog" or path.startswith("~/.verbalog/"):
        return home() / path.removeprefix("~/.verbalog").lstrip("/")
    return Path(path).expanduser()


def deep_merge(base: dict[str, Any], over: dict[str, Any]) -> dict[str, Any]:
    out = copy.deepcopy(base)
    for key, value in over.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = deep_merge(out[key], value)
        else:
            out[key] = value
    return out


# Until 0.1.0, every save wrote all the defaults into the file, freezing this list there:
# recognized and dropped, so that the patterns for newer languages apply.
_FROZEN_NAMING_PATTERNS = ["ici c'est {nom}", "c'est {nom} qui parle", "{nom} parle", "this is {nom}", "{nom} speaking"]


def _read_file() -> dict[str, Any]:
    path = config_path()
    if not path.exists():
        return {}
    with path.open("rb") as fh:
        data = tomllib.load(fh)
    general = data.get("general")
    # Until 0.4.3, a single switch: kept for good, or deleted once transcribed.
    if isinstance(general, dict) and "keep_audio" in general:
        keep = general.pop("keep_audio")
        if keep:
            general.setdefault("delete_audio", "manual")
    speakers = data.get("speakers")
    if isinstance(speakers, dict) and speakers.get("naming_patterns") == _FROZEN_NAMING_PATTERNS:
        del speakers["naming_patterns"]
    return data


def _without_defaults(values: dict[str, Any], defaults: dict[str, Any]) -> dict[str, Any]:
    """Only what differs from the defaults, so that improved defaults reach existing users."""
    out: dict[str, Any] = {}
    for key, value in values.items():
        default = defaults.get(key)
        if isinstance(value, dict) and isinstance(default, dict):
            if nested := _without_defaults(value, default):
                out[key] = nested
        elif value != default:
            out[key] = value
    return out


def load() -> dict[str, Any]:
    return deep_merge(DEFAULTS, _read_file())


def update(changes: dict[str, Any]) -> dict[str, Any]:
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    # Each save is its own process. The lock spans read to replace, or one save erases another.
    with path.with_suffix(".lock").open("wb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        saved = _without_defaults(deep_merge(_read_file(), changes), DEFAULTS)
        tmp = path.with_suffix(".tmp")
        with tmp.open("wb") as fh:
            tomli_w.dump(saved, fh)
        tmp.replace(path)
    return deep_merge(DEFAULTS, saved)


def parse_glossary(text: str) -> list[str]:
    """One term per line or comma-separated; lines starting with # are comments."""
    terms: list[str] = []
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            terms.extend(t.strip() for t in line.split(",") if t.strip())
    return terms


def folder_glossary(folder: str | None) -> list[str]:
    """The glossary of a sidebar folder, kept in library.json by the app."""
    if not folder:
        return []
    try:
        library = json.loads((home() / "library.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    text = (library.get("glossaries") or {}).get(folder)
    return parse_glossary(text) if isinstance(text, str) else []


def read_glossary(cfg: dict[str, Any], folder: str | None = None) -> list[str]:
    """The folder's terms first, as the more specific ones, then the global glossary."""
    path = expand(cfg["transcription"]["glossary_file"])
    terms = folder_glossary(folder) + (parse_glossary(path.read_text(encoding="utf-8")) if path.exists() else [])
    return list(dict.fromkeys(terms))
