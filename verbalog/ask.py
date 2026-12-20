# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

"""Questions about a meeting while it's going on: `verbalog ask`.

The context is the live transcript (or the final one, once processed) and the notes, private
ones left out. Answered by Claude through the API, or by a local model (`"engine": "local"`).
With pseudonymization on, names sent to Claude leave the Mac as aliases and come back real in
the streamed answer; a local model gets them as they are, since nothing leaves the Mac. Answers aren't saved: the app keeps them for the meeting's window only.
"""

from __future__ import annotations

import json
import re
from typing import Any

from . import config, corrections, pseudonymize
from .events import Emit, null_emit
from .export import hms
from .i18n import t
from .notes import EXPORT_LABELS, load_notes
from .session import Session

# Joins the pieces pseudonymized in one pass, so one name gets one alias everywhere.
SEPARATOR = "\n\u241e\n"
MAX_HISTORY = 6

SYSTEM_PROMPT = """You help someone during a meeting, usually while it's still going on. You get the meeting so far: an automatic transcript and the notes they typed.

The live transcript is provisional: it comes from a small speech recognition model, has recognition mistakes, and doesn't know who is speaking, only which microphone heard it. Notes such as "now speaking: X" say who was talking at that moment.

Answer their question from the meeting only. Be brief: a few sentences or a short list, because they're reading it during the meeting. Answer in the language of the question. Quote times as [hh:mm:ss] when it helps them find the passage. If the meeting doesn't say, say so plainly: never guess or invent.

Names, companies and figures may have been replaced by placeholders such as PERSONNE_1 or ORGANISATION_A. Use them exactly as written, never try to guess what they stand for."""


def _track_label(session: Session, track: str, user_name: str) -> str:
    if track == "system":
        return t("Remote")
    if session.mode == "visio" and session.data.get("headset", True):
        return user_name or t("Me")
    return t("Room")


def _live_lines(session: Session, user_name: str) -> tuple[list[str], dict[str, list[str]]]:
    path = session.path / "live.jsonl"
    lines: list[str] = []
    by_language: dict[str, list[str]] = {}
    if not path.exists():
        return lines, by_language
    rows = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        try:
            rows.append(json.loads(raw))
        except json.JSONDecodeError:
            continue  # the line being written
    fixes = corrections.load(session)
    for row in sorted(rows, key=lambda r: float(r.get("start", 0))):
        text = corrections.apply_to_text(str(row.get("text", "")).strip(), fixes)
        if not text:
            continue
        lines.append(f"[{hms(float(row['start']))}] {_track_label(session, row.get('track', 'mic'), user_name)}: {text}")
        if row.get("lang"):
            by_language.setdefault(row["lang"], []).append(text)
    return lines, by_language


def _final_lines(doc: dict[str, Any]) -> tuple[list[str], dict[str, list[str]]]:
    lines: list[str] = []
    by_language: dict[str, list[str]] = {}
    for turn in doc["turns"]:
        speaker = doc["speakers"][turn["label"]]["display"]
        lines.append(f"[{hms(turn['start'])}] {speaker}: {turn['text']}")
        if turn.get("lang"):
            by_language.setdefault(turn["lang"], []).append(turn["text"])
    return lines, by_language


def _note_lines(session: Session, cfg: dict[str, Any], expected: list[str]) -> tuple[list[str], list[str]]:
    lines: list[str] = []
    speakers: list[str] = []
    for note in load_notes(session.notes_path, cfg["speakers"]["naming_patterns"], expected):
        if note.type == "speaker" and note.speaker:
            lines.append(f"[{hms(note.t)}] ({t('next speaker: {name}', name=note.speaker) if note.announce else t('now speaking: {name}', name=note.speaker)})")
            speakers.append(note.speaker)
        elif note.type in EXPORT_LABELS:  # never "private"
            lines.append(f"[{hms(note.t)}] {t(EXPORT_LABELS[note.type])}" + (f": {note.text}" if note.text else ""))
    return lines, speakers


def build_context(session: Session, cfg: dict[str, Any]) -> tuple[str, list[str], dict[str, str]]:
    """The meeting as sent, the people in it (for pseudonymization) and its text by language."""
    user_name = cfg["general"]["user_name"]
    expected = list(session.data.get("participants") or [])
    people = expected + ([user_name] if user_name else [])
    if session.transcript_path.exists():
        doc = session.load_transcript()
        transcript, by_language = _final_lines(doc)
        people += [s["name"] for s in doc["speakers"].values() if s.get("name")]
        heading = t("Transcript")
    else:
        transcript, by_language = _live_lines(session, user_name)
        heading = t("Live transcript (provisional)")
    notes, named = _note_lines(session, cfg, expected)
    people += named

    parts = [f"{t('Meeting')}: {session.data.get('title', '')}"]
    if expected:
        parts.append(f"{t('Expected participants')}: {', '.join(expected)}")
    parts += ["", f"## {heading}", *(transcript or [t("(nothing transcribed yet)")])]
    if notes:
        parts += ["", f"## {t('Notes')}", *notes]
    return "\n".join(parts), people, {lang: "\n".join(lines) for lang, lines in by_language.items()}


class Reidentifier:
    """Restores real names in a streamed answer. An alias is one word, so text is released up
    to the last whitespace, where no alias can be cut in two."""

    def __init__(self, mapping: dict[str, str], emit: Emit):
        self.engine = pseudonymize.Pseudonymizer(mapping)
        self.emit = emit
        self.pending = ""
        self.text = ""

    def feed(self, delta: str) -> None:
        self.pending += delta
        cut = max(self.pending.rfind(" "), self.pending.rfind("\n"))
        if cut >= 0:
            self._release(self.pending[: cut + 1])
            self.pending = self.pending[cut + 1 :]

    def finish(self) -> str:
        if self.pending:
            self._release(self.pending)
            self.pending = ""
        return self.text

    def _release(self, chunk: str) -> None:
        chunk = self.engine.reidentify(chunk)
        self.text += chunk
        self.emit("delta", text=chunk)


def _pseudonymize(pieces: list[str], cfg: dict[str, Any], people: list[str], session: Session, by_language: dict[str, str]) -> tuple[list[str], dict[str, str]]:
    joined, mapping = pseudonymize.pseudonymize_text(SEPARATOR.join(pieces), cfg, people, session.mapping_path, by_language)
    out = joined.split(SEPARATOR)
    if len(out) != len(pieces):  # a rule matched across the separator: one at a time, same mapping file
        out = [pseudonymize.pseudonymize_text(piece, cfg, people, session.mapping_path, by_language)[0] for piece in pieces]
        mapping = json.loads(session.mapping_path.read_text(encoding="utf-8"))
    return out, mapping


def build_messages(context: str, question: str, history: list[dict[str, str]]) -> list[dict[str, Any]]:
    messages: list[dict[str, Any]] = []
    for index, turn in enumerate(history[-MAX_HISTORY:]):
        first = f"<meeting>\n{context}\n</meeting>\n\n" if index == 0 else ""
        messages.append({"role": "user", "content": first + turn["question"]})
        messages.append({"role": "assistant", "content": turn["answer"]})
    first = "" if messages else f"<meeting>\n{context}\n</meeting>\n\n"
    messages.append({"role": "user", "content": first + question})
    return messages


def ask(session: Session, request: dict[str, Any], emit: Emit = null_emit, use_pseudonyms: bool | None = None, reply=None) -> dict[str, Any]:
    """`reply(system, messages, on_text)` stands in for the API in tests."""
    question = str(request.get("question", "")).strip()
    if not question:
        raise ValueError(t("The question is empty."))
    history = [
        {"question": str(h.get("question", "")), "answer": str(h.get("answer", ""))}
        for h in request.get("history") or [] if h.get("question") and h.get("answer")
    ][-MAX_HISTORY:]
    cfg = config.load()
    local = request.get("engine") == "local"
    if local:
        use_pseudonyms = False
    elif use_pseudonyms is None:
        use_pseudonyms = bool(cfg["privacy"]["pseudonymize"])

    context, people, by_language = build_context(session, cfg)
    mapping: dict[str, str] = {}
    if use_pseudonyms:
        pieces = [context, question] + [part for h in history for part in (h["question"], h["answer"])]
        pieces, mapping = _pseudonymize(pieces, cfg, people, session, by_language)
        context, question = pieces[0], pieces[1]
        history = [{"question": q, "answer": a} for q, a in zip(pieces[2::2], pieces[3::2])]

    messages = build_messages(context, question, history)
    restore = Reidentifier(mapping, emit)
    if reply is None and local:
        from .local_llm import stream_reply as local_reply

        def reply(system, msgs, on_text):
            return local_reply(system, msgs, cfg, on_text)
    elif reply is None:
        from .claude_client import stream_reply

        def reply(system, msgs, on_text):
            return stream_reply(system, msgs, cfg, emit, max_tokens=4000, effort="low", on_text=on_text)

    _, truncated = reply(SYSTEM_PROMPT, messages, restore.feed)
    answer = restore.finish().strip()
    if truncated:
        emit("warning", message=t("The answer reached the maximum length and may be cut off."))
    return {"session": session.id, "answer": answer, "pseudonymized": use_pseudonyms, "aliases": len(mapping), "engine": "local" if local else "claude"}


def prepare(session: Session, request: dict[str, Any], use_pseudonyms: bool | None = None) -> dict[str, Any]:
    """The text a question would send, for pasting into an LLM website, and what its aliases
    stand for, so the answer can be read with real names. The table never leaves the Mac."""
    cfg = config.load()
    if use_pseudonyms is None:
        use_pseudonyms = bool(cfg["privacy"]["pseudonymize"])
    context, people, by_language = build_context(session, cfg)
    question = str(request.get("question", "")).strip()
    mapping: dict[str, str] = {}
    if use_pseudonyms:
        (context, question), mapping = _pseudonymize([context, question], cfg, people, session, by_language)
    text = f"{SYSTEM_PROMPT}\n\n<meeting>\n{context}\n</meeting>\n\n{question}".rstrip() + "\n"
    used = [{"alias": alias, "name": name} for alias, name in sorted(mapping.items()) if re.search(rf"(?<!\w){re.escape(alias)}(?!\w)", text)]
    return {"session": session.id, "payload": text, "pseudonymized": use_pseudonyms, "aliases": used}

