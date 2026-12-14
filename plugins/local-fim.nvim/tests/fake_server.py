#!/usr/bin/env python3
"""Tiny fake llama-server for plugin tests.  Records every request to <log> (JSON lines) and
answers after FAKE_DELAY seconds with the content of FAKE_REPLY (file path) -- or echoes.
Supports both non-streaming JSON and SSE streaming (`stream: true`)."""
import json
import os
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = os.environ.get("FAKE_LOG", "/tmp/lf/fake_log.jsonl")
REPLY = os.environ.get("FAKE_REPLY", "/tmp/lf/fake_reply.txt")
DELAY = float(os.environ.get("FAKE_DELAY", "0.05"))
CHUNK_DELAY = float(os.environ.get("FAKE_CHUNK_DELAY", "0.005"))


def split_tokens(s: str):
    """Split text into small token-like pieces, keeping newlines and punctuation distinct."""
    parts = re.findall(r"\n|[ \t]+|[A-Za-z0-9_]+|.", s)
    return parts if parts else [""]


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(n))
        with open(LOG, "a") as f:
            f.write(json.dumps({"t": time.time(), "path": self.path, "body": body}) + "\n")
        time.sleep(DELAY)
        try:
            content = open(REPLY).read()
        except FileNotFoundError:
            content = "ok"
        timings = {
            "cache_n": 100, "prompt_n": 20, "prompt_ms": 12.5,
            "predicted_n": 8, "predicted_per_second": 95.0,
        }
        is_chat = isinstance(body.get("messages"), list)
        if is_chat:
            reasoning = ""
            finish_reason = "stop"
            if content.startswith("REASON:::"):
                rest = content[len("REASON:::"):]
                if ":::CONTENT:::" in rest:
                    reasoning, content = rest.split(":::CONTENT:::", 1)
                else:
                    reasoning, content, finish_reason = rest, "", "length"
            if body.get("stream"):
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()
                    first_ev = {
                        "id": "chatcmpl-test", "object": "chat.completion.chunk",
                        "choices": [{"index": 0, "delta": {"role": "assistant", "content": None}, "finish_reason": None}],
                    }
                    self.wfile.write(("data: " + json.dumps(first_ev) + "\n\n").encode())
                    self.wfile.flush()
                    if reasoning:
                        for tok in split_tokens(reasoning):
                            ev = {
                                "id": "chatcmpl-test", "object": "chat.completion.chunk",
                                "choices": [{"index": 0, "delta": {"reasoning_content": tok}, "finish_reason": None}],
                            }
                            self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
                            self.wfile.flush()
                            if CHUNK_DELAY > 0:
                                time.sleep(CHUNK_DELAY)
                    if content:
                        for tok in split_tokens(content):
                            ev = {
                                "id": "chatcmpl-test", "object": "chat.completion.chunk",
                                "choices": [{"index": 0, "delta": {"content": tok}, "finish_reason": None}],
                            }
                            self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
                            self.wfile.flush()
                            if CHUNK_DELAY > 0:
                                time.sleep(CHUNK_DELAY)
                    final_ev = {
                        "id": "chatcmpl-test", "object": "chat.completion.chunk",
                        "choices": [{"index": 0, "delta": {}, "finish_reason": finish_reason}],
                        "timings": timings,
                    }
                    self.wfile.write(("data: " + json.dumps(final_ev) + "\n\n").encode())
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return

            out = json.dumps({
                "id": "chatcmpl-test", "object": "chat.completion",
                "choices": [{
                    "index": 0, "finish_reason": finish_reason,
                    "message": {"role": "assistant", "content": content, "reasoning_content": reasoning},
                }],
                "timings": timings,
            }).encode()
            try:
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return

        if body.get("stream"):
            try:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                toks = split_tokens(content)
                for idx, tok in enumerate(toks, 1):
                    ev = {
                        "index": 0, "content": tok, "stop": False,
                        "tokens_predicted": idx, "tokens_evaluated": 20,
                    }
                    self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
                    self.wfile.flush()
                    if CHUNK_DELAY > 0:
                        time.sleep(CHUNK_DELAY)
                final_ev = {
                    "index": 0, "content": "", "stop": True, "stop_type": "eos",
                    "tokens_predicted": len(toks), "tokens_evaluated": 20,
                    "timings": timings,
                }
                self.wfile.write(("data: " + json.dumps(final_ev) + "\n\n").encode())
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            return

        out = json.dumps({
            "content": content, "stop_type": "eos", "timings": timings,
        }).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        except (BrokenPipeError, ConnectionResetError):
            pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8099
    ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
