# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

"""A model running on this Mac, through an OpenAI-compatible server: Ollama, LM Studio,
llama.cpp… Nothing leaves the Mac, so nothing is masked. Standard library only.

`local_llm.url` is the server's base address, `/v1` included (Ollama: http://127.0.0.1:11434/v1).
"""

from __future__ import annotations

import json
import urllib.error
import urllib.request
from typing import Any, Callable

from .i18n import t

# Long enough for a server reading an hour of meeting before the first word (about a minute on
# an M1 Pro with a 4B model), on each read rather than for the whole answer.
READ_TIMEOUT = 600


class LocalModelError(Exception):
    pass


def _base(cfg: dict[str, Any]) -> str:
    return str(cfg["local_llm"]["url"]).strip().rstrip("/")


def _open(url: str, body: dict[str, Any] | None, timeout: float):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    return urllib.request.urlopen(request, timeout=timeout)


def _error_text(exc: urllib.error.HTTPError) -> str:
    try:
        payload = json.loads(exc.read() or b"{}")
    except ValueError:
        return str(exc)
    error = payload.get("error", payload)
    return str(error.get("message", error) if isinstance(error, dict) else error)


def list_models(cfg: dict[str, Any]) -> list[str]:
    """The models the server offers, for the settings; raises if it can't be reached."""
    base = _base(cfg)
    try:
        with _open(base + "/models", None, timeout=5) as response:
            data = json.loads(response.read())
    except (urllib.error.URLError, OSError, ValueError) as exc:
        raise LocalModelError(t("Can't reach the local model server at {url}. Is it running?", url=base)) from exc
    return sorted(str(m["id"]) for m in data.get("data", []) if m.get("id"))


def stream_reply(
    system_prompt: str,
    messages: list[dict[str, Any]],
    cfg: dict[str, Any],
    on_text: Callable[[str], None],
    max_tokens: int = 1500,
) -> tuple[str, bool]:
    """Same contract as claude_client.stream_reply: the text, and whether it was cut off."""
    base, model = _base(cfg), str(cfg["local_llm"]["model"]).strip()
    if not model:
        raise LocalModelError(t("No local model chosen: pick one in Settings."))
    body: dict[str, Any] = {
        "model": model,
        "messages": [{"role": "system", "content": system_prompt}, *messages],
        "stream": True,
        "max_tokens": max_tokens,
        "temperature": 0.2,
        # Thinking models (qwen3.5…) otherwise reason at length before answering: on Ollama,
        # 11 s instead of 0.7 s for one sentence. Its own `think: false` is ignored here.
        "reasoning_effort": "none",
    }
    try:
        response = _post_chat(base, body)
    except urllib.error.HTTPError as exc:
        message = _error_text(exc)
        if exc.code == 404 or "not found" in message.lower():
            raise LocalModelError(t("The local model server has no model named {model}.", model=model)) from exc
        raise LocalModelError(t("Local model error ({status}): {message}", status=exc.code, message=message)) from exc
    except (urllib.error.URLError, OSError) as exc:
        raise LocalModelError(t("Can't reach the local model server at {url}. Is it running?", url=base)) from exc

    parts: list[str] = []
    truncated = False
    with response:
        for raw in response:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            chunk = json.loads(data)
            if "error" in chunk:
                raise LocalModelError(str(chunk["error"].get("message", chunk["error"]) if isinstance(chunk["error"], dict) else chunk["error"]))
            for choice in chunk.get("choices", []):
                piece = (choice.get("delta") or {}).get("content") or ""  # "reasoning" is left out
                if piece:
                    parts.append(piece)
                    on_text(piece)
                if choice.get("finish_reason") == "length":
                    truncated = True
    text = "".join(parts).strip()
    if not text:
        raise LocalModelError(t("Empty response from the model."))
    return text, truncated


def _post_chat(base: str, body: dict[str, Any]):
    try:
        return _open(base + "/chat/completions", body, READ_TIMEOUT)
    except urllib.error.HTTPError as exc:
        # A server that doesn't know reasoning_effort, or not the value "none": once without.
        if exc.code == 400 and "reasoning" in _error_text(exc).lower():
            return _open(base + "/chat/completions", {k: v for k, v in body.items() if k != "reasoning_effort"}, READ_TIMEOUT)
        raise
