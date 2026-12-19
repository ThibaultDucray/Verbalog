# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

"""A meeting's word fixes, made on its live transcript: "heard X, write Y".

The final transcript is decoded again from the audio, so a fix can't be copied word for word.
Each one is used twice: Y is suggested to Whisper for this meeting, and X is replaced by Y in
the final text, as whole words, ignoring case.
"""

from __future__ import annotations

import re
from typing import Any, Sequence

from . import edit, merge
from .session import Session


def load(session: Session) -> list[dict[str, str]]:
    out = []
    for row in session.data.get("corrections") or []:
        heard, write = str(row.get("heard", "")).strip(), str(row.get("write", "")).strip()
        if heard and write and heard != write:
            out.append({"heard": heard, "write": write})
    return out


def terms(corrections: Sequence[dict[str, str]]) -> list[str]:
    seen: list[str] = []
    for row in corrections:
        if row["write"] not in seen:
            seen.append(row["write"])
    return seen


def _pattern(heard: str) -> re.Pattern[str]:
    words = [re.escape(word) for word in heard.split()]
    return re.compile(r"(?<!\w)" + r"\s+".join(words) + r"(?!\w)", re.IGNORECASE)


def apply_to_text(text: str, corrections: Sequence[dict[str, str]]) -> str:
    for row in corrections:
        text = _pattern(row["heard"]).sub(lambda _: row["write"], text)
    return text


def apply(turns: list[dict[str, Any]], corrections: Sequence[dict[str, str]]) -> int:
    """Rewrites the turns in place, keeping the timing of untouched words. Returns how many changed."""
    changed = 0
    for turn in turns:
        fixed = apply_to_text(turn["text"], corrections)
        if fixed == turn["text"]:
            continue
        tokens = [" " + token for token in re.findall(r"\S+", fixed)]
        turn["words"] = edit._retimed(turn["words"], tokens, turn)
        merge.finish_turn(turn)
        changed += 1
    return changed
