# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

import json

import pytest

from verbalog import ask, config
from verbalog.session import Session


def _meeting(rows, notes=(), **fields):
    session = Session.create("Revue Acme", mode="visio", participants=["Sophie Martin"], **fields)
    with (session.path / "live.jsonl").open("w", encoding="utf-8") as out:
        for row in rows:
            out.write(json.dumps(row, ensure_ascii=False) + "\n")
        out.write('{"track": "mic", "start": 99, "te')  # the line being written
    with session.notes_path.open("w", encoding="utf-8") as out:
        for note in notes:
            out.write(json.dumps(note, ensure_ascii=False) + "\n")
    return session


def _fake_reply(answer, seen):
    def reply(system, messages, on_text):
        seen.append(messages)
        for i in range(0, len(answer), 3):  # cut anywhere, aliases included
            on_text(answer[i:i + 3])
        return answer, False
    return reply


def test_context_has_live_text_and_notes_but_no_private_note():
    session = _meeting(
        [
            {"track": "system", "start": 65.0, "end": 70, "text": "Le budget passe à cent mille.", "lang": "fr"},
            {"track": "mic", "start": 3.0, "end": 5, "text": "Bonjour à tous.", "lang": "fr"},
        ],
        notes=[
            {"t": 10, "text": "!envoyer le devis"},
            {"t": 11, "text": "~ il a l'air fatigué"},
            {"t": 12, "text": "@Sophie"},
        ],
        corrections=[{"heard": "cent mille", "write": "100 k€"}],
    )
    context, people, by_language = ask.build_context(session, config.load())
    lines = context.splitlines()
    assert lines.index("[00:00:03] Camille: Bonjour à tous.") < lines.index("[00:01:05] Distant: Le budget passe à 100 k€.")
    assert "[00:00:10] ACTION: envoyer le devis" in context
    assert "parle maintenant : Sophie Martin" in context
    assert "fatigué" not in context
    assert {"Sophie Martin", "Camille"} <= set(people)
    assert "fr" in by_language


def test_ask_masks_names_and_restores_them_in_the_stream():
    session = _meeting([{"track": "system", "start": 1, "end": 2, "text": "Sophie Martin valide le budget.", "lang": "fr"}])
    seen, events = [], []
    mapping_alias = "PERSONNE_1"
    result = ask.ask(
        session, {"question": "Qu'a dit Sophie Martin ?"},
        emit=lambda name, **f: events.append((name, f)),
        use_pseudonyms=True,
        reply=_fake_reply(f"{mapping_alias} valide le budget [00:00:01].", seen),
    )
    sent = json.dumps(seen[0], ensure_ascii=False)
    assert "Sophie" not in sent and "Martin" not in sent
    assert mapping_alias in sent
    assert result["answer"] == "Sophie Martin valide le budget [00:00:01]."
    streamed = "".join(f["text"] for name, f in events if name == "delta")
    assert streamed == result["answer"]


def test_follow_up_sends_history_and_the_meeting_once():
    session = _meeting([{"track": "mic", "start": 1, "end": 2, "text": "On part sur mars.", "lang": "fr"}])
    seen = []
    ask.ask(
        session,
        {"question": "Et la date ?", "history": [{"question": "Quel mois ?", "answer": "Mars."}, {"question": "", "answer": "x"}]},
        use_pseudonyms=False,
        reply=_fake_reply("En mars.", seen),
    )
    messages = seen[0]
    assert [m["role"] for m in messages] == ["user", "assistant", "user"]
    assert messages[0]["content"].startswith("<meeting>") and "On part sur mars." in messages[0]["content"]
    assert messages[2]["content"] == "Et la date ?"


def test_final_transcript_replaces_live_one_once_processed():
    session = _meeting([{"track": "mic", "start": 1, "end": 2, "text": "provisoire", "lang": "fr"}])
    session.transcript_path.write_text(json.dumps({
        "speakers": {"S1": {"display": "Sophie Martin", "name": "Sophie Martin"}},
        "turns": [{"label": "S1", "start": 1, "end": 2, "text": "définitif", "lang": "fr"}],
    }), encoding="utf-8")
    context, _, _ = ask.build_context(session, config.load())
    assert "définitif" in context and "provisoire" not in context


def test_empty_question_is_refused():
    session = _meeting([])
    with pytest.raises(ValueError):
        ask.ask(session, {"question": "  "}, reply=_fake_reply("x", []))


def test_prepare_returns_the_masked_text():
    session = _meeting([{"track": "system", "start": 1, "end": 2, "text": "Sophie Martin arrive.", "lang": "fr"}])
    result = ask.prepare(session, {"question": "Qui arrive ?"}, use_pseudonyms=True)
    assert "Sophie" not in result["payload"] and "Qui arrive ?" in result["payload"]
    assert {"alias": "PERSONNE_1", "name": "Sophie Martin"} in result["aliases"]
    assert all(entry["alias"] in result["payload"] for entry in result["aliases"])


def test_reidentifier_never_cuts_an_alias():
    out = []
    restore = ask.Reidentifier({"PERSONNE_1": "Sophie", "PERSONNE_10": "Paul"}, lambda name, **f: out.append(f["text"]))
    for piece in ["PERSO", "NNE_1", "0 et PERSONNE", "_1."]:
        restore.feed(piece)
    assert restore.finish() == "Paul et Sophie."
    assert "".join(out) == "Paul et Sophie."


def test_local_engine_sends_real_names_and_no_aliases(monkeypatch):
    session = _meeting([{"track": "system", "start": 2.0, "end": 5, "text": "Sophie Martin propose le 15 mars.", "lang": "fr"}])
    seen = []
    result = ask.ask(session, {"question": "Qui propose ?", "engine": "local"}, reply=_fake_reply("Sophie Martin.", seen), use_pseudonyms=True)
    assert result["pseudonymized"] is False and result["engine"] == "local" and result["aliases"] == 0
    assert "Sophie Martin propose" in seen[0][-1]["content"]
    assert result["answer"] == "Sophie Martin."
