#!/usr/bin/env python3
"""Suite B — Empty Function Fill: real compiler scoring.

For 15-25 real functions the body is wiped (`{}` or `todo!()`), the model fills it using three
context levels (L3-only / L3+L2 / L3+L2+L1), and the result is scored with
`cargo check --message-format=json`:

  Syntax Valid %           Treesitter parse of the patched file has no ERROR node
  Compile Pass %           0 compiler errors whose primary span lies inside the function
  Hallucinated Symbol Rate E0599 / E0609 / E0425 inside the function (primary metric for L2)

SAFETY: patching happens ONLY inside the disposable snapshot copy (`--work`, default
~/.cache/local-fim-bench/dragonball, made with `git archive`); every edit is restored in a
`finally`, and an on-disk journal restores a half-patched file after a crash. The real
working tree is never touched.
"""
from __future__ import annotations

import argparse
import atexit
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lib import CACHE_DIR, Llama, md_table, mean, pct, run_gen, save_results  # noqa: E402

HALLUC = {"E0599", "E0609", "E0425"}
LEVELS = ["l3", "l3_l2", "l3_l2_l1"]
SOURCE_DIRS = ["crates/shared/src", "crates/domain/src", "crates/server/src", "crates/api/src", "crates/client/src"]

JOURNAL = CACHE_DIR / "restore_journal.json"


# --------------------------------------------------------------------------- safe patching
class Patcher:
    """Patch a file inside the work copy; always restore (finally / signal / atexit / journal)."""

    def __init__(self, work: Path):
        self.work = work
        self.active: tuple[Path, str] | None = None
        atexit.register(self.restore)
        for sig in (signal.SIGINT, signal.SIGTERM):
            signal.signal(sig, self._on_signal)
        self.recover()

    def _on_signal(self, signum, frame):
        self.restore()
        sys.exit(130)

    def recover(self):
        if JOURNAL.exists():
            j = json.loads(JOURNAL.read_text())
            Path(j["path"]).write_text(j["original"])
            JOURNAL.unlink()
            print(f"[recover] restored {j['path']} from journal", file=sys.stderr)

    def patch(self, rel: str, new_text: str):
        p = self.work / rel
        original = p.read_text()
        JOURNAL.write_text(json.dumps({"path": str(p), "original": original}))
        self.active = (p, original)
        p.write_text(new_text)

    def restore(self):
        if self.active:
            p, original = self.active
            p.write_text(original)
            self.active = None
        if JOURNAL.exists():
            JOURNAL.unlink()


# --------------------------------------------------------------------------- cargo
def crate_of(work: Path, rel: str) -> str:
    d = (work / rel).parent
    while d != work:
        t = d / "Cargo.toml"
        if t.exists():
            m = re.search(r'\[package\][^\[]*?\bname\s*=\s*"([^"]+)"', t.read_text(), re.S)
            if m:
                return m.group(1)
        d = d.parent
    raise RuntimeError("no crate for " + rel)


def cargo_check(work: Path, target: Path, crate: str, timeout=900) -> tuple[list[dict], float, bool]:
    env = dict(os.environ, CARGO_TARGET_DIR=str(target), CARGO_TERM_COLOR="never")
    t0 = time.time()
    r = subprocess.run(
        ["cargo", "check", "-p", crate, "--message-format=json"],
        cwd=work, env=env, capture_output=True, text=True, timeout=timeout,
    )
    msgs = []
    for line in r.stdout.splitlines():
        try:
            j = json.loads(line)
        except json.JSONDecodeError:
            continue
        if j.get("reason") == "compiler-message":
            msgs.append(j["message"])
    return msgs, time.time() - t0, r.returncode == 0


def extract_errors(msgs: list[dict]) -> list[list]:
    """Reduce compiler messages to [file, line, code] for every primary span of every error."""
    out = []
    for m in msgs:
        if m.get("level") != "error":
            continue
        code = (m.get("code") or {}).get("code") or "parse"
        spans = [sp for sp in m.get("spans", []) if sp.get("is_primary")] or [None]
        out.append([spans[0]["file_name"] if spans[0] else "", spans[0]["line_start"] if spans[0] else 0, code])
    return out


def score_errors(errors: list[list], rel: str, start_line: int, end_line: int) -> dict:
    in_range, halluc, codes = 0, 0, {}
    for f, line, code in errors:
        if f == rel and start_line <= line <= end_line:
            in_range += 1
            codes[code] = codes.get(code, 0) + 1
            if code in HALLUC:
                halluc += 1
    return {"errors_in_fn": in_range, "errors_total": len(errors), "halluc": halluc, "codes": codes}


SCORE_CACHE = CACHE_DIR / "suite_b_score_cache.json"


def load_score_cache() -> dict:
    return json.loads(SCORE_CACHE.read_text()) if SCORE_CACHE.exists() else {}


# --------------------------------------------------------------------------- main
def select_files(work: Path) -> list[str]:
    files = []
    for d in SOURCE_DIRS:
        for p in sorted((work / d).rglob("*.rs")):
            rel = str(p.relative_to(work))
            if "test" in p.name or "/tests/" in rel:
                continue
            files.append(rel)
    return files


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default=str(CACHE_DIR / "dragonball"))
    ap.add_argument("--target", default=str(CACHE_DIR / "target"))
    ap.add_argument("--repo-name", default="dragonball")
    ap.add_argument("--per-group", type=int, default=7)
    ap.add_argument("--ceiling", default="6k")
    ap.add_argument("--fim-order", default="psm")
    ap.add_argument("--n-predict", type=int, default=320)
    ap.add_argument("--url", default="http://127.0.0.1:8012/completion")
    ap.add_argument("--limit", type=int, default=0, help="only first N cases (smoke)")
    ap.add_argument("--out", default="suite_b")
    args = ap.parse_args()

    work, target = Path(args.work), Path(args.target)
    llama = Llama(args.url)
    if not llama.health():
        sys.exit("llama-server not healthy")
    patcher = Patcher(work)

    files = select_files(work)
    job = {
        "cmd": "fill_cases", "root": str(work), "repo_name": args.repo_name, "files": files,
        "per_group": args.per_group, "n_predict": args.n_predict,
        "config": {"ceiling": args.ceiling, "fim_order": args.fim_order, "cache_reuse": 64},
    }
    cases = run_gen(job)
    if args.limit:
        cases = cases[: args.limit]
    print(f"{len(cases)} cases", file=sys.stderr)

    # 1) completions
    for c in cases:
        c["raws"] = {}
        c["gen"] = {}
        for lvl in LEVELS:
            pr = c["prompts"][lvl]
            r = llama.complete(pr["prompt"], pr["params"])
            t = r.get("timings", {})
            c["raws"][lvl] = r.get("content", "")
            c["gen"][lvl] = {"prompt_n": t.get("prompt_n"), "cache_n": t.get("cache_n"), "prompt_ms": t.get("prompt_ms"),
                             "predicted_n": t.get("predicted_n"), "tok_s": t.get("predicted_per_second"),
                             "est_tokens": pr["meta"]["est_tokens"]["total"], "stop": r.get("stop_type")}
        print(f"  completed case {c['id']}/{len(cases)} {c['name']}", file=sys.stderr, flush=True)

    # 2) post-process + patch text (Lua, same code as the plugin)
    asm_cases = [{
        "id": c["id"], "emptied": c["emptied"], "cut_b": c["cut_b"], "rest_b": c["rest_b"], "fn_sb": c["fn_sb"],
        "fn_eb_emptied": c["fn_eb_emptied"], "row": c["row"], "raws": c["raws"],
        "prompts": {k: {"mode": v["mode"], "suffix": v["suffix"]} for k, v in c["prompts"].items()},
    } for c in cases]
    assembled = {a["id"]: a["levels"] for a in run_gen({"cmd": "assemble", "root": str(work), "cases": asm_cases})}

    # 4) compile-score
    results = []
    score_cache = load_score_cache()
    baselines: dict[str, bool] = {}
    for c in cases:
        crate = crate_of(work, c["rel"])
        if crate not in baselines:
            msgs, secs, ok = cargo_check(work, target, crate)
            baselines[crate] = ok
            print(f"baseline {crate}: ok={ok} ({secs:.1f}s)", file=sys.stderr, flush=True)
        entry = {"id": c["id"], "group": c["group"], "name": c["name"], "rel": c["rel"], "variant": c["variant"], "levels": {}}
        for lvl in LEVELS:
            a = assembled[c["id"]][lvl]
            ckey = hashlib.sha256((c["rel"] + "\0" + a["patched"]).encode()).hexdigest()
            if ckey in score_cache:
                errors, secs = score_cache[ckey], 0.0
            else:
                try:
                    patcher.patch(c["rel"], a["patched"])
                    msgs, secs, ok = cargo_check(work, target, crate)
                finally:
                    patcher.restore()
                errors = extract_errors(msgs)
                score_cache[ckey] = errors
                SCORE_CACHE.write_text(json.dumps(score_cache))
            sc = score_errors(errors, c["rel"], a["start_line"], a["end_line"])
            sc.update({"syntax_valid": bool(a["syntax_valid"]), "compile_pass": bool(a["syntax_valid"]) and sc["errors_in_fn"] == 0,
                       "completion": a["text"], "check_secs": round(secs, 1), **c["gen"][lvl]})
            entry["levels"][lvl] = sc
            print(f"  case {c['id']:>2} {c['group']:<12} {lvl:<9} syntax={sc['syntax_valid']} errs={sc['errors_in_fn']} halluc={sc['halluc']} ({secs:.1f}s)", file=sys.stderr, flush=True)
        results.append(entry)

    md = render(results, args)
    save_results(args.out, {"args": vars(args), "baselines": baselines, "cases": results}, md)
    print(md)


def render(results, args) -> str:
    out = [f"# Suite B — Empty Function Fill ({len(results)} functions, ceiling={args.ceiling}, order={args.fim_order})\n"]
    headers = ["context", "n", "Syntax Valid %", "Compile Pass %", "Halluc. cases %", "Halluc. errs / fn",
               "mean err / fn", "prompt tokens", "prompt_ms p50"]

    def table(rows_by_level):
        rows = []
        for lvl in LEVELS:
            xs = rows_by_level[lvl]
            if not xs:
                continue
            rows.append([
                lvl, len(xs), f"{100*mean([x['syntax_valid'] for x in xs]):.1f}", f"{100*mean([x['compile_pass'] for x in xs]):.1f}",
                f"{100*mean([x['halluc'] > 0 for x in xs]):.1f}", f"{mean([x['halluc'] for x in xs]):.2f}",
                f"{mean([x['errors_in_fn'] for x in xs]):.2f}", f"{mean([x['est_tokens'] for x in xs]):.0f}",
                f"{pct([x['prompt_ms'] or 0 for x in xs], 50):.0f}",
            ])
        return md_table(headers, rows)

    allv = {lvl: [e["levels"][lvl] for e in results] for lvl in LEVELS}
    out.append("## Overall\n\n" + table(allv) + "\n")
    for g in ("helper", "method_call", "error_borrow"):
        sub = {lvl: [e["levels"][lvl] for e in results if e["group"] == g] for lvl in LEVELS}
        out.append(f"## Group `{g}`\n\n" + table(sub) + "\n")
    return "\n".join(out)


if __name__ == "__main__":
    main()
