# SPDX-FileCopyrightText: 2026 Thibault Ducray
# SPDX-License-Identifier: GPL-3.0-or-later

"""The local model client, against a small OpenAI-compatible server on a free port."""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from verbalog import local_llm


class FakeServer:
    def __init__(self, pieces=("Le 15 ", "mars."), finish="stop", reject_reasoning=False, models=("qwen3.5:4b",)):
        self.requests = []
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self._json(200, {"data": [{"id": m} for m in models]})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                owner.requests.append(body)
                if body["model"] not in models:
                    return self._json(404, {"error": {"message": f"model '{body['model']}' not found"}})
                if reject_reasoning and "reasoning_effort" in body:
                    return self._json(400, {"error": {"message": "unknown field reasoning_effort"}})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                chunks = [{"choices": [{"delta": {"reasoning": "hmm"}}]}]
                chunks += [{"choices": [{"delta": {"content": p}}]} for p in pieces]
                chunks += [{"choices": [{"delta": {}, "finish_reason": finish}]}]
                for chunk in chunks:
                    self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
                self.wfile.write(b"data: [DONE]\n\n")

            def _json(self, status, payload):
                data = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def cfg(self, model="qwen3.5:4b"):
        return {"local_llm": {"url": f"http://127.0.0.1:{self.server.server_port}/v1/", "model": model}}

    def close(self):
        self.server.shutdown()


@pytest.fixture
def server(request):
    fake = FakeServer(**getattr(request, "param", {}))
    yield fake
    fake.close()


def test_streams_the_answer_with_thinking_off(server):
    seen = []
    text, truncated = local_llm.stream_reply("system", [{"role": "user", "content": "Quand ?"}], server.cfg(), seen.append)
    assert (text, truncated) == ("Le 15 mars.", False)
    assert seen == ["Le 15 ", "mars."]  # the reasoning delta isn't shown
    body = server.requests[0]
    assert body["reasoning_effort"] == "none" and body["stream"] is True
    assert body["messages"][0] == {"role": "system", "content": "system"}


@pytest.mark.parametrize("server", [{"reject_reasoning": True}], indirect=True)
def test_retries_without_reasoning_effort_when_refused(server):
    text, _ = local_llm.stream_reply("s", [{"role": "user", "content": "q"}], server.cfg(), lambda _: None)
    assert text == "Le 15 mars."
    assert "reasoning_effort" not in server.requests[-1]


@pytest.mark.parametrize("server", [{"finish": "length"}], indirect=True)
def test_reports_a_cut_answer(server):
    assert local_llm.stream_reply("s", [{"role": "user", "content": "q"}], server.cfg(), lambda _: None)[1] is True


def test_unknown_model_and_unreachable_server(server):
    with pytest.raises(local_llm.LocalModelError, match="gemma"):
        local_llm.stream_reply("s", [{"role": "user", "content": "q"}], server.cfg("gemma"), lambda _: None)
    with pytest.raises(local_llm.LocalModelError, match="127.0.0.1:9"):
        local_llm.stream_reply("s", [{"role": "user", "content": "q"}], {"local_llm": {"url": "http://127.0.0.1:9/v1", "model": "m"}}, lambda _: None)


def test_lists_models(server):
    assert local_llm.list_models(server.cfg()) == ["qwen3.5:4b"]
