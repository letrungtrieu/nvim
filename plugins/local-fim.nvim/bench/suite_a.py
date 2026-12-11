#!/usr/bin/env python3
"""Suite A — Typing Replay: speed & KV-cache behaviour.

Replays keystroke-by-keystroke typing (incl. Enter/indent chars) of real functions with jumps
between functions, once per configuration, against a running llama-server `/completion`.

  python3 bench/suite_a.py --root ~/Desktop/Workspaces/Bevy/DragonBall [--only ts_psm_r64,ts_spm_r64] [--limit 300]
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lib import RESULTS_DIR, Llama, md_table, mean, pct, run_gen, save_results  # noqa: E402

DEFAULT_FILES = [
    "crates/shared/src/prediction.rs",
    "crates/server/src/coordination/mod.rs",
    "crates/client/src/network/connection.rs",
]

# name -> generator config (see bench/lua/gen.lua make_cfg).  `group` drives the report sections.
CONFIGS = {
    # 1) context selection: sliding window vs TS-anchored (no L1/L2, same ceiling, PSM, reuse 64)
    "sliding64_psm_r64": dict(group="1 anchor", anchor="window", window_before=64, window_after=20, fim_order="psm", cache_reuse=64, ceiling="6k"),
    "ts_psm_r64_noctx": dict(group="1 anchor", anchor="ts", fim_order="psm", cache_reuse=64, ceiling="6k"),
    # 2) order / reuse (TS anchored + L1 + L2, 6K)
    "ts_psm_cacheprompt": dict(group="2 order/reuse", anchor="ts", use_l1=True, use_l2=True, fim_order="psm", cache_reuse=0, ceiling="6k"),
    "ts_psm_r64": dict(group="2 order/reuse", anchor="ts", use_l1=True, use_l2=True, fim_order="psm", cache_reuse=64, ceiling="6k"),
    "ts_psm_r128": dict(group="2 order/reuse", anchor="ts", use_l1=True, use_l2=True, fim_order="psm", cache_reuse=128, ceiling="6k"),
    "ts_spm_r64": dict(group="2 order/reuse", anchor="ts", use_l1=True, use_l2=True, fim_order="spm", cache_reuse=64, ceiling="6k"),
    # 3) prompt ceiling (TS anchored + L1 + L2, PSM, reuse 64)
    "ceil4k": dict(group="3 ceiling", anchor="ts", use_l1=True, use_l2=True, fim_order="psm", cache_reuse=64, ceiling="4k"),
    "ceil6k": dict(group="3 ceiling", anchor="ts", use_l1=True, use_l2=True, fim_order="psm", cache_reuse=64, ceiling="6k"),
    "ceil8k": dict(group="3 ceiling", anchor="ts", use_l1=True, use_l2=True, fim_order="psm", cache_reuse=64, ceiling="8k"),
}


def common_prefix_len(a: str, b: str) -> int:
    n = min(len(a), len(b))
    lo, hi = 0, n
    while lo < hi:  # binary search on equal prefix
        mid = (lo + hi + 1) // 2
        if a[:mid] == b[:mid]:
            lo = mid
        else:
            hi = mid - 1
    return lo


def run_config(name: str, cfg: dict, args, llama: Llama) -> dict:
    gen_cfg = {k: v for k, v in cfg.items() if k != "group"}
    job = {
        "cmd": "trace", "root": args.root, "repo_name": args.repo_name,
        "files": [{"rel": f} for f in args.files], "config": gen_cfg,
        "chunk": args.chunk, "fns_per_file": args.fns_per_file, "n_predict": args.n_predict,
    }
    events = run_gen(job)
    if args.limit:
        events = events[: args.limit]
    llama.flush()
    recs = []
    prev = None
    t_start = time.time()
    for e in events:
        r = llama.complete(e["prompt"], e["params"])
        t = r.get("timings", {})
        cache_n, prompt_n = t.get("cache_n", 0), t.get("prompt_n", 0)
        same_scope = bool(prev and prev["file"] == e["file"] and prev["scope_key"] == e["scope_key"])
        th, pth = e["meta"]["tier_hashes"], (prev["meta"]["tier_hashes"] if prev else {})
        rec = {
            "i": e["i"], "typing": same_scope,
            "cache_n": cache_n, "prompt_n": prompt_n,
            "hit": cache_n / (cache_n + prompt_n) if (cache_n + prompt_n) else 0.0,
            "prompt_ms": t.get("prompt_ms", 0.0), "predicted_ms": t.get("predicted_ms", 0.0),
            "total_ms": r["_wall_ms"], "tps": t.get("predicted_per_second", 0.0),
            "est_tokens": e["meta"]["est_tokens"]["total"],
            "l0l1_same": bool(prev and th["l0_l1"] == pth.get("l0_l1")),
            "l0l1l2_same": bool(prev and th["l0_l1_l2"] == pth.get("l0_l1_l2")),
            "common_prefix_chars": common_prefix_len(prev["prompt"], e["prompt"]) if prev else 0,
            "prompt_chars": len(e["prompt"]),
        }
        recs.append(rec)
        prev = e
        if len(recs) % 200 == 0:
            print(f"  [{name}] {len(recs)}/{len(events)} ...", file=sys.stderr, flush=True)
    return summarize(name, cfg, recs, time.time() - t_start)


def summarize(name, cfg, recs, secs) -> dict:
    typing = [r for r in recs if r["typing"]]
    jumps = [r for r in recs if not r["typing"]]
    total_cache = sum(r["cache_n"] for r in recs)
    total_prompt = sum(r["prompt_n"] for r in recs)
    # cache slips: tier hash says "stable through L2" but the server re-evaluated most of the prompt
    slips = [r for r in typing if r["l0l1l2_same"] and r["hit"] < 0.5]
    reuse_ratio = [
        min(1.0, r["cache_n"] / max(1.0, r["common_prefix_chars"] / 3.2)) for r in typing if r["common_prefix_chars"]
    ]
    return {
        "name": name, "config": cfg, "n": len(recs), "seconds": round(secs, 1),
        "cache_hit_rate_mean": mean([r["hit"] for r in recs]),
        "cache_hit_rate_typing": mean([r["hit"] for r in typing]),
        "cache_hit_rate_jump": mean([r["hit"] for r in jumps]),
        "cache_hit_rate_tokens": total_cache / max(1, total_cache + total_prompt),
        "prompt_n_mean": mean([r["prompt_n"] for r in recs]),
        "prompt_ms_p50": pct([r["prompt_ms"] for r in recs], 50),
        "prompt_ms_p95": pct([r["prompt_ms"] for r in recs], 95),
        "total_ms_p50": pct([r["total_ms"] for r in recs], 50),
        "total_ms_p95": pct([r["total_ms"] for r in recs], 95),
        "tok_s_mean": mean([r["tps"] for r in recs if r["tps"]]),
        "prompt_tokens_mean": mean([r["cache_n"] + r["prompt_n"] for r in recs]),
        "l0l1_stable_pct": 100 * mean([1.0 if r["l0l1_same"] else 0.0 for r in recs]),
        "l0l1l2_stable_pct": 100 * mean([1.0 if r["l0l1l2_same"] else 0.0 for r in recs]),
        "cache_slips": len(slips),
        "slip_pct_of_typing": 100 * len(slips) / max(1, len(typing)),
        "prefix_reuse_ratio": mean(reuse_ratio),
        "records": recs,
    }


def render(results: list[dict]) -> str:
    out = ["# Suite A — Typing Replay\n"]
    groups: dict[str, list] = {}
    for r in results:
        groups.setdefault(r["config"]["group"], []).append(r)
    headers = ["config", "n", "hit% typing", "hit% jump", "hit% tokens", "prompt_n", "prompt_ms p50", "p95",
               "total_ms p50", "p95", "tok/s", "L0+L1 stable%", "L0..L2 stable%", "slips"]
    for g in sorted(groups):
        out.append(f"## Group {g}\n")
        rows = []
        for r in groups[g]:
            rows.append([
                r["name"], r["n"], f"{100*r['cache_hit_rate_typing']:.1f}", f"{100*r['cache_hit_rate_jump']:.1f}",
                f"{100*r['cache_hit_rate_tokens']:.1f}", f"{r['prompt_n_mean']:.0f}",
                f"{r['prompt_ms_p50']:.1f}", f"{r['prompt_ms_p95']:.1f}", f"{r['total_ms_p50']:.0f}", f"{r['total_ms_p95']:.0f}",
                f"{r['tok_s_mean']:.1f}", f"{r['l0l1_stable_pct']:.1f}", f"{r['l0l1l2_stable_pct']:.1f}", r["cache_slips"],
            ])
        out.append(md_table(headers, rows) + "\n")
    return "\n".join(out)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(Path.home() / "Desktop/Workspaces/Bevy/DragonBall"))
    ap.add_argument("--repo-name", default="dragonball")
    ap.add_argument("--files", nargs="*", default=DEFAULT_FILES)
    ap.add_argument("--only", default="", help="comma-separated config names")
    ap.add_argument("--limit", type=int, default=0, help="cap events per config (smoke runs)")
    ap.add_argument("--chunk", type=int, default=60)
    ap.add_argument("--fns-per-file", type=int, default=3)
    ap.add_argument("--n-predict", type=int, default=8)
    ap.add_argument("--url", default="http://127.0.0.1:8012/completion")
    ap.add_argument("--out", default="suite_a")
    args = ap.parse_args()

    llama = Llama(args.url)
    if not llama.health():
        sys.exit("llama-server not healthy at " + args.url)
    names = [n for n in args.only.split(",") if n] or list(CONFIGS)
    results = []
    for n in names:
        print(f"== {n}", file=sys.stderr, flush=True)
        results.append(run_config(n, CONFIGS[n], args, llama))
    md = render(results)
    slim = [{k: v for k, v in r.items() if k != "records"} for r in results]
    save_results(args.out, {"results": slim}, md)
    (RESULTS_DIR / f"{args.out}_records.json").write_text(json.dumps({r["name"]: r["records"] for r in results}))
    print(md)


if __name__ == "__main__":
    main()
