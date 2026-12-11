"""Tests for the Streamlit frontend against a fake vLLM (OpenAI-compatible) server."""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest
import streamlit as st
from streamlit.testing.v1 import AppTest

APP = str(Path(__file__).resolve().parents[1] / "app.py")
REPLY_CHUNKS = ["Hello", " from", " fake", " vLLM!"]


class FakeVLLM(BaseHTTPRequestHandler):
    requests: list = []

    def log_message(self, *args):  # keep test output quiet
        pass

    def _json(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/v1/models":
            self._json({"object": "list", "data": [{"id": "qwen", "object": "model", "owned_by": "vllm"}]})
        else:
            self._json({"error": "not found"}, 404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        FakeVLLM.requests.append(body)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for i, text in enumerate(REPLY_CHUNKS):
            chunk = {
                "id": "chatcmpl-test",
                "object": "chat.completion.chunk",
                "created": 0,
                "model": body["model"],
                "choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}],
            }
            if i == len(REPLY_CHUNKS) - 1:
                chunk["choices"][0]["finish_reason"] = "stop"
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


@pytest.fixture(autouse=True)
def clear_cache():
    st.cache_resource.clear()
    yield
    st.cache_resource.clear()


@pytest.fixture
def fake_vllm(monkeypatch):
    FakeVLLM.requests = []
    server = ThreadingHTTPServer(("127.0.0.1", 0), FakeVLLM)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    monkeypatch.setenv("VLLM_BASE_URL", f"http://127.0.0.1:{server.server_port}/v1")
    yield server
    server.shutdown()


def test_lists_models_from_vllm(fake_vllm):
    at = AppTest.from_file(APP, default_timeout=30).run()
    assert not at.exception
    assert at.title[0].value == "💬 Chat with Qwen"
    assert at.sidebar.selectbox[0].options == ["qwen"]


def test_chat_streams_reply_and_sends_history(fake_vllm):
    at = AppTest.from_file(APP, default_timeout=30).run()
    at.chat_input[0].set_value("Hi there").run()

    assert not at.exception
    assert len(at.chat_message) == 2
    assert at.chat_message[1].markdown[0].value == "".join(REPLY_CHUNKS)

    sent = FakeVLLM.requests[-1]
    assert sent["model"] == "qwen"
    assert sent["stream"] is True
    assert sent["messages"][0]["role"] == "system"
    assert sent["messages"][-1] == {"role": "user", "content": "Hi there"}


def test_shows_error_when_vllm_unreachable(monkeypatch):
    monkeypatch.setenv("VLLM_BASE_URL", "http://127.0.0.1:9/v1")
    at = AppTest.from_file(APP, default_timeout=60).run()
    assert not at.exception
    assert "Can't reach vLLM" in at.error[0].value
