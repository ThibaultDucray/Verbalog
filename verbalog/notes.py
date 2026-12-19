# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

"""Parse notes.jsonl: typed prefixes, live speaker naming hints, name matching.

The file is a journal, appended to even during the meeting so a crash loses nothing. A row
may carry an "id": a later row with the same id replaces the note, or removes it with
"deleted": true. A "track" pins a naming hint to the voice on that track, when the hint was
given on a sentence of the live transcript rather than typed at the right moment."""

from __future__ import annotations

import difflib
import json
import re
import unicodedata
from dataclasses import dataclass
from pathlib import Path

PREFIXES = {"!": "action", "#": "decision", "?": "question", "~": "private"}
EXPORT_LABELS = {"note": "NOTE", "action": "ACTION", "decision": "DECISION", "question": "QUESTION", "bookmark": "BOOKMARK"}


@dataclass
class Note:
    t: float
    type: str
    text: str = ""
    speaker: str | None = None  # naming hints only
    announce: bool = False  # "@Jim+": the next person to speak
    track: str | None = None  # naming hints given on a live sentence: "mic" or "system"


def _fold(name: str) -> str:
    decomposed = unicodedata.normalize("NFKD", name)
    return "".join(c for c in decomposed if not unicodedata.combining(c)).casefold().strip()


def match_participant(name: str, expected: list[str]) -> str | None:
    """Closest expected participant, tolerating typos ("jmi" -> "Jim") and first-name-only input."""
    folded = {_fold(p): p for p in expected}
    target = _fold(name)
    if target in folded:
        return folded[target]
    for key, value in folded.items():
        if target and target in key.split():
            return value
    close = difflib.get_close_matches(target, list(folded), n=1, cutoff=0.6)
    if close:
        return folded[close[0]]
    # Compare against first names too, for a typo on "Sophie" when "Sophie Martin" is expected.
    firsts = {key.split()[0]: value for key, value in folded.items() if key}
    close = difflib.get_close_matches(target, list(firsts), n=1, cutoff=0.6)
    return firsts[close[0]] if close else None


def _pattern_regexes(patterns: list[str]) -> list[re.Pattern[str]]:
    regexes = []
    for pattern in patterns:
        body = re.escape(pattern.replace("’", "'")).replace(r"\{nom\}", r"(?P<nom>[^\W\d_][\w'\- ]{0,39})")
        regexes.append(re.compile(rf"^{body}[.!]?$", re.IGNORECASE))
    return regexes


def parse_note(t: float, raw: str, patterns: list[str], expected: list[str]) -> Note:
    text = raw.strip()
    if not text:
        return Note(t, "bookmark")

    if text.startswith("@"):
        name = text[1:].strip()
        announce = name.endswith("+")
        name = name.rstrip("+").strip()
        if name:
            return Note(t, "speaker", speaker=match_participant(name, expected) or name, announce=announce)

    if text[0] in PREFIXES:
        return Note(t, PREFIXES[text[0]], text[1:].strip())

    normalized = text.replace("’", "'")
    for regex in _pattern_regexes(patterns):
        match = regex.match(normalized)
        if not match:
            continue
        name = match.group("nom").strip()
        known = match_participant(name, expected)
        # "le client parle" fits "{nom} parle": with a participant list, an unknown
        # name means an ordinary note, and a note must never be silently consumed.
        if known or not expected:
            return Note(t, "speaker", speaker=known or name)

    return Note(t, "note", text)


def _current_rows(path: Path) -> list[dict]:
    rows: dict[str, dict] = {}  # insertion order: an edited note keeps its place among equal times
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines()):
        line = line.strip()
        if not line:
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue  # a line cut by a crash; the others are intact
        key = str(row.get("id") or f"line-{number}")
        if row.get("deleted"):
            rows.pop(key, None)
        elif "t" in row:
            rows[key] = {**row, "id": key}
    return list(rows.values())


def compact(path: Path) -> None:
    """Drops the earlier versions of edited and deleted notes, private ones included."""
    if not path.exists():
        return
    rows = _current_rows(path)
    tmp = path.with_suffix(".tmp")
    tmp.write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows), encoding="utf-8")
    tmp.chmod(0o600)
    tmp.replace(path)


def load_notes(path: Path, patterns: list[str], expected: list[str]) -> list[Note]:
    if not path.exists():
        return []
    notes = []
    for row in _current_rows(path):
        note = parse_note(float(row["t"]), row.get("text", ""), patterns, expected)
        if note.type == "speaker" and row.get("track") in ("mic", "system"):
            note.track = row["track"]
        notes.append(note)
    return sorted(notes, key=lambda n: n.t)
