#!/usr/bin/env python3
"""Tiny fake llama-server for plugin tests.  Records every request to <log> (JSON lines) and
answers after FAKE_DELAY seconds with the content of FAKE_REPLY (file path) -- or echoes."""
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = os.environ.get("FAKE_LOG", "/tmp/lf/fake_log.jsonl")
REPLY = os.environ.get("FAKE_REPLY", "/tmp/lf/fake_reply.txt")
DELAY = float(os.environ.get("FAKE_DELAY", "0.05"))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(n))
        with open(LOG, "a") as f:
            f.write(json.dumps({"t": time.time(), "body": body}) + "\n")
        time.sleep(DELAY)
        try:
            content = open(REPLY).read()
        except FileNotFoundError:
            content = "ok"
        out = json.dumps({
            "content": content, "stop_type": "eos",
            "timings": {"cache_n": 100, "prompt_n": 20, "prompt_ms": 12.5, "predicted_n": 8, "predicted_per_second": 95.0},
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
