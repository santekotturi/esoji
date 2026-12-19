"""Run every contender over the query set; write one JSON file per contender with ranked ids, plans and timings.

    uv run --extra eval python -m taste.searcheval.run --systems labels gemma hybrid plan:apple plan:qwen plan:claude agent:claude

Results go to reports/search-eval/runs/<system>.json. Re-running a system overwrites its file.
"""
from __future__ import annotations

import argparse
import json
import os
import sqlite3
import subprocess
import time
from pathlib import Path

from ..index import DEFAULT_INDEX, connect
from .. import search as S
from .engine import Library, gemma_only, labels_only, merge, rank, run_plan
from .understand import quick_plan
from .planners import ROOT, ApplePlanner, ClaudePlanner, MLXPlanner
from ..index import private_dir
from ..mcp_server import sandboxed_command

OUT = ROOT / "reports" / "search-eval"
# Your own queries (names, trips) stay in data/, which git ignores; queries.json is a generic example set.
_MINE = ROOT / "data" / "searcheval-queries.json"
QUERIES = json.loads((_MINE if _MINE.exists() else Path(__file__).parent / "queries.json").read_text())
EVAL_INDEX = private_dir("eval") / "index.sqlite"   # a copy, so agent runs never touch the app's index
K = 50


def eval_index() -> Path:
    if not EVAL_INDEX.exists():
        EVAL_INDEX.parent.mkdir(parents=True, exist_ok=True)
        src = sqlite3.connect(os.environ.get("LIBRARY_INDEX", str(DEFAULT_INDEX)))
        dst = sqlite3.connect(EVAL_INDEX)
        src.backup(dst)
        dst.close(); src.close()
    return EVAL_INDEX


SUITE = os.environ.get("EVAL_SUITE", "")          # "" = whole library; "recent" = last 6 months (has captions)


def runs_dir() -> Path:
    return OUT / ("runs" if not SUITE else f"runs-{SUITE}")


def save(system: str, rows: list[dict], extra: dict | None = None):
    runs_dir().mkdir(parents=True, exist_ok=True)
    tag = os.environ.get("RUN_TAG", "")
    f = runs_dir() / f"{(system + tag).replace(':', '_')}.json"
    system = system + tag
    f.write_text(json.dumps({"system": system, "k": K, **(extra or {}), "results": rows}, indent=1))
    print(f"wrote {f} ({len(rows)} queries)", flush=True)


def run_simple(lib: Library, system: str):
    rows = []
    for q in QUERIES:
        t0 = time.perf_counter()
        if system == "labels":
            ids = labels_only(lib, q["q"], K)
        elif system == "gemma":
            ids = gemma_only(lib, q["q"], K)
        else:  # hybrid: the app's current search
            ids = S.search(lib.db, text=q["q"], limit=K, sort="relevance")["uuids"]
        if system == "hybrid" and SUITE == "recent":   # the app's search sees the whole library; keep only recent ids
            ids = [u for u in ids if u in lib.pos]
        rows.append({"id": q["id"], "uuids": ids, "seconds": time.perf_counter() - t0})
    save(system, rows)


def run_planner(lib: Library, planner, extra: dict | None = None, captions: bool = False):
    rows = []
    for q in QUERIES:
        t0 = time.perf_counter()
        plan = planner(q["q"])
        t_plan = time.perf_counter() - t0
        r = rank(lib, merge(quick_plan(lib, q["q"]), plan, q["q"]), K, captions=captions)
        ids = r.ids
        rows.append({"id": q["id"], "uuids": ids, "strong": r.strong, "plan": plan, "plan_ok": bool(plan),
                     "plan_seconds": t_plan, "seconds": time.perf_counter() - t0})
        print(f"  {planner.name} {q['id']}: {t_plan:.1f}s plan={json.dumps(plan)[:140]}", flush=True)
    save(planner.name + ("+captions" if captions else ""), rows, {**(extra or {}), "cost_usd": getattr(planner, "cost", 0.0)})


AGENT_PROMPT = """Find photos in my library for this request: "{q}"
Use the library tools (search, describe, best_per_moment). When you are confident, call show exactly once with
your final ranked list of at most 50 asset ids, best match first, titled "eval". Do not write a plan. Reply "done"."""


def run_agent(model: str | None = None):
    """The app's chat setup: claude -p with only Library's MCP tools. Sees text and metadata, never images.
    Developer eval only; runs only when Claude is turned on in the app (the same cloud.json)."""
    from .. import cloud
    if not cloud.allowed():
        raise SystemExit("Claude is off in esoji (Settings > Privacy); the agent eval needs it on.")
    idx = eval_index()
    (idx.parent / "cloud.json").write_text(cloud.policy_path().read_text())   # the eval index's tool server reads its own
    cfg = idx.parent / "mcp.json"
    cfg.write_text(json.dumps({"mcpServers": {"library": {
        "command": (cmd := sandboxed_command(idx))[0], "args": cmd[1:],     # the same sandbox as the app's chat
        "env": {"LIBRARY_INDEX": str(idx), "TOKENIZERS_PARALLELISM": "false", "HF_HUB_OFFLINE": "1"}}}}))
    db = sqlite3.connect(idx)
    rows, cost = [], 0.0
    name = f"agent:claude-{model or 'default'}"
    for q in QUERIES:
        before = db.execute("SELECT COALESCE(MAX(id), 0) FROM views").fetchone()[0]
        args = ["claude", "-p", "--output-format", "json", "--mcp-config", str(cfg), "--strict-mcp-config",  # cloud: checked above
                "--tools", "", "--allowedTools", "mcp__library", "--setting-sources", "", "--no-session-persistence"]
        if model:
            args += ["--model", model]
        t0 = time.perf_counter()
        r = subprocess.run(args + [AGENT_PROMPT.format(q=q["q"])], capture_output=True, text=True, timeout=600,
                           stdin=subprocess.DEVNULL, cwd=idx.parent)
        secs = time.perf_counter() - t0
        try:
            out = json.loads(r.stdout)
        except json.JSONDecodeError:
            out = {}
        cost += float(out.get("total_cost_usd") or 0)
        v = db.execute("SELECT uuids FROM views WHERE id > ? ORDER BY id DESC LIMIT 1", (before,)).fetchone()
        ids = json.loads(v[0])[:K] if v else []
        rows.append({"id": q["id"], "uuids": ids, "seconds": secs, "turns": out.get("num_turns"),
                     "cost_usd": out.get("total_cost_usd"), "showed": bool(v)})
        print(f"  {name} {q['id']}: {secs:.0f}s, {len(ids)} ids, ${float(out.get('total_cost_usd') or 0):.2f}", flush=True)
    save(name, rows, {"cost_usd": cost})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--systems", nargs="+", required=True)
    args = ap.parse_args()
    os.environ["HF_HUB_OFFLINE"] = "1"
    lib = Library.load(connect(), since=(time.time() - 183 * 86400) if SUITE == "recent" else None)
    from . import planners as _P   # this library's own names, as the app's worker does
    _P.set_people(lib.owner, lib.pet, sorted(lib.person_names, key=lambda n: -lib.person_names[n])[:10])
    for s in args.systems:
        print(f"== {s}", flush=True)
        caps = s.endswith("+captions")
        s = s.removesuffix("+captions")
        if s == "gemma" and caps:
            rows = []
            for q in QUERIES:
                t0 = time.perf_counter()
                rows.append({"id": q["id"], "uuids": gemma_only(lib, q["q"], K, captions=True), "seconds": time.perf_counter() - t0})
            save("gemma+captions", rows)
        elif s == "instant":
            # the app's new instant search: quick understanding (rules + the library's names) and the fused ranking
            rows = []
            for q in QUERIES:
                t0 = time.perf_counter()
                plan = quick_plan(lib, q["q"])
                r = rank(lib, plan, K, captions=True)
                rows.append({"id": q["id"], "uuids": r.ids, "strong": r.strong, "plan": plan, "seconds": time.perf_counter() - t0})
            save("instant", rows)
        elif s.startswith("replan:"):
            # re-run a planner's saved plans through today's engine (no model calls)
            src = json.loads((runs_dir() / f"{s.split(':', 1)[1]}.json").read_text())
            plans = {r["id"]: r.get("plan") for r in src["results"]}
            fresh = [q for q in QUERIES if q["id"] not in plans]
            rows = []
            for q in QUERIES:
                if q["id"] not in plans:
                    continue
                t0 = time.perf_counter()
                r = rank(lib, merge(quick_plan(lib, q["q"]), plans[q["id"]], q["q"]), K, captions=True)
                rows.append({"id": q["id"], "uuids": r.ids, "strong": r.strong, "plan": plans[q["id"]], "seconds": time.perf_counter() - t0})
            save("engine2+" + src["system"].replace("plan:", ""), rows)
            if fresh:
                print(f"  ({len(fresh)} newer queries have no saved plan)")
        elif s in ("labels", "gemma", "hybrid"):
            run_simple(lib, s)
        elif s == "plan:apple":
            p = ApplePlanner(ROOT / "Tools" / "AppleFM" / ".build" / "release" / "apple-fm")
            run_planner(lib, p, captions=caps)
        elif s == "plan:qwen":
            p = MLXPlanner("mlx-community/Qwen3.8-27B-4bit", "qwen3.8-27b")   # from the local cache (offline)
            run_planner(lib, p, {"load_seconds": p.load_s}, captions=caps)
        elif s.startswith("plan:claude"):
            model = s.split("-", 1)[1] if "-" in s else None
            run_planner(lib, ClaudePlanner(model), captions=caps)
        elif s.startswith("agent:claude"):
            model = s.split("-", 1)[1] if "-" in s else None
            run_agent(model)
        else:
            print(f"unknown system {s}")


if __name__ == "__main__":
    main()
