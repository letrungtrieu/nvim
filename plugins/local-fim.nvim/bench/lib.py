"""Shared helpers for the local-fim benchmark harness (GĐ1)."""
from __future__ import annotations

import http.client
import json
import os
import statistics
import subprocess
import tempfile
import time
import urllib.parse
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parent
PLUGIN_DIR = BENCH_DIR.parent
GEN_LUA = BENCH_DIR / "lua" / "gen.lua"
RESULTS_DIR = BENCH_DIR / "results"
CACHE_DIR = Path(os.environ.get("LOCAL_FIM_BENCH_CACHE", Path.home() / ".cache" / "local-fim-bench"))

DEFAULT_URL = "http://127.0.0.1:8012/completion"


def run_gen(job: dict) -> object:
    """Run the Lua generator headless with the given job; returns the decoded `out` JSON."""
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="lf-job-") as td:
        job = dict(job)
        job.setdefault("out", str(Path(td) / "out.json"))
        import hashlib
        tag = hashlib.sha1(str(job.get("root", "")).encode()).hexdigest()[:8]
        job.setdefault("index_cache", str(CACHE_DIR / f"type_index_{tag}.json"))
        jp = Path(td) / "job.json"
        jp.write_text(json.dumps(job))
        r = subprocess.run(
            ["nvim", "--headless", "-u", "NONE", "-l", str(GEN_LUA), str(jp)],
            capture_output=True, text=True, timeout=600,
        )
        if r.returncode != 0:
            raise RuntimeError(f"gen.lua failed: {r.stderr or r.stdout}")
        return json.loads(Path(job["out"]).read_text())


class Llama:
    """Minimal keep-alive client for llama-server `/completion` (raw prompt, no /infill)."""

    def __init__(self, url: str = DEFAULT_URL, timeout: float = 120.0):
        u = urllib.parse.urlparse(url)
        self.host, self.port, self.path = u.hostname, u.port or 80, u.path or "/"
        self.timeout = timeout
        self.conn = http.client.HTTPConnection(self.host, self.port, timeout=timeout)

    def post(self, path: str, body: dict) -> dict:
        data = json.dumps(body)
        for attempt in (0, 1):
            try:
                self.conn.request("POST", path, data, {"Content-Type": "application/json"})
                resp = self.conn.getresponse()
                return json.loads(resp.read())
            except (http.client.HTTPException, ConnectionError, OSError):
                self.conn.close()
                self.conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
                if attempt:
                    raise
        raise RuntimeError("unreachable")

    def complete(self, prompt: str, params: dict) -> dict:
        body = dict(params)
        body["prompt"] = prompt
        t0 = time.perf_counter()
        r = self.post(self.path, body)
        r["_wall_ms"] = (time.perf_counter() - t0) * 1000
        return r

    def flush(self) -> None:
        """Evict the slot's cached prompt so configs don't contaminate each other."""
        self.post(self.path, {"prompt": f"flush-{time.time_ns()}", "n_predict": 1, "cache_prompt": True, "id_slot": 0})

    def health(self) -> bool:
        try:
            c = http.client.HTTPConnection(self.host, self.port, timeout=3)
            c.request("GET", "/health")
            return json.loads(c.getresponse().read()).get("status") == "ok"
        except Exception:
            return False


def pct(xs, p):
    xs = sorted(xs)
    if not xs:
        return float("nan")
    k = (len(xs) - 1) * p / 100
    f = int(k)
    c = min(f + 1, len(xs) - 1)
    return xs[f] + (xs[c] - xs[f]) * (k - f)


def mean(xs):
    return statistics.fmean(xs) if xs else float("nan")


def md_table(headers, rows) -> str:
    out = ["| " + " | ".join(headers) + " |", "|" + "|".join("---" for _ in headers) + "|"]
    for r in rows:
        out.append("| " + " | ".join(str(c) for c in r) + " |")
    return "\n".join(out)


def save_results(name: str, data: dict, markdown: str) -> None:
    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    (RESULTS_DIR / f"{name}.json").write_text(json.dumps(data, indent=2))
    (RESULTS_DIR / f"{name}.md").write_text(markdown + "\n")
