"""Turn runs + grades into reports/search-eval/report.md (and results.json for charts).

Accuracy is graded precision: the mean grade (0, 1, 2 -> 0, 0.5, 1) of the top 10 / 20 results, so a list
full of clear matches scores 1.0. nDCG@20 also rewards putting the best matches first.
For "hard" queries (good, best, frame-worthy) the share of the top 20 that you have hearted is shown too:
your own judgement, independent of the vision model.

    uv run python -m taste.searcheval.report
"""
from __future__ import annotations

import json
import math
import sqlite3
import statistics as st
from collections import defaultdict

from ..index import connect
from .judge import DEPTH, GRADES
from .run import OUT, QUERIES, SUITE, runs_dir

CATS = ["object", "vibe", "hard", "compound", "place-time", "negation", "text", "multi", "video", "none"]
CAT_NAMES = {"object": "Objects", "vibe": "Vibes and aesthetics", "hard": "Hard (good, best, funny)",
             "compound": "Compound (who + what + where)", "place-time": "Places and dates", "negation": "Negation (no people, no cars)",
             "text": "Text in the image", "multi": "Several people", "video": "Videos", "none": "Nothing should match"}


def ndcg(gs: list[float], ideal: list[float], k: int = 20) -> float:
    dcg = lambda xs: sum((2 ** g - 1) / math.log2(i + 2) for i, g in enumerate(xs[:k]))
    best = dcg(sorted(ideal, reverse=True))
    return dcg(gs) / best if best > 0 else 0.0


def satisfies(row, truth: dict) -> bool:
    """Photos' own metadata agrees with the query's facts (place, date range, people)."""
    from datetime import datetime
    if truth.get("places") and not any(p.lower() in (row["places"] or "").lower() for p in truth["places"]):
        return False
    if truth.get("date_from") and (row["created"] or 0) < datetime.fromisoformat(truth["date_from"]).timestamp():
        return False
    if truth.get("date_to") and (row["created"] or 0) > datetime.fromisoformat(truth["date_to"]).replace(hour=23, minute=59).timestamp():
        return False
    if any(n not in (row["people"] or "") for n in truth.get("people", [])):
        return False
    if any(n in (row["people"] or "") for n in truth.get("not_people", [])):
        return False
    return True


def main():
    grades = json.loads(GRADES.read_text()) if GRADES.exists() else {}
    db = connect()
    meta = {r["uuid"]: r for r in db.execute("SELECT uuid, places, created, people FROM assets")}
    qtruth = {q["id"]: q.get("truth") for q in QUERIES}
    hearts = {r[0] for r in db.execute("SELECT uuid FROM assets WHERE favorite = 1")}
    runs = {json.loads(f.read_text())["system"]: json.loads(f.read_text()) for f in sorted(runs_dir().glob("*.json"))}
    qcat = {q["id"]: q["cat"] for q in QUERIES}
    qtext = {q["id"]: q["q"] for q in QUERIES}

    # all graded photos per query, for the ideal ordering
    pool = defaultdict(list)
    for key, g in grades.items():
        if g is not None:
            qid, _ = key.split("|", 1)
            pool[qid].append(g)

    table = {}
    per_query = defaultdict(dict)
    for sys, run in runs.items():
        rows = {"p10": [], "p20": [], "ndcg": [], "secs": [], "plan_secs": [], "empty": 0, "hearts": [], "graded": 0, "slots": 0, "facts": []}
        bycat = defaultdict(lambda: {"p20": [], "ndcg": []})
        for r in run["results"]:
            ids = r["uuids"][:DEPTH]
            gs = [grades.get(f"{r['id']}|{u}") for u in ids]
            rows["slots"] += len(ids)
            rows["graded"] += sum(g is not None for g in gs)
            known = [g if g is not None else 0 for g in gs]
            p10 = (sum(known[:10]) / 2 / 10) if ids else 0.0
            p20 = (sum(known[:20]) / 2 / 20) if ids else 0.0
            nd = ndcg(known, pool[r["id"]]) if ids else 0.0
            if not ids:
                rows["empty"] += 1
            rows["p10"].append(p10); rows["p20"].append(p20); rows["ndcg"].append(nd)
            rows["secs"].append(r.get("seconds", 0)); rows["plan_secs"].append(r.get("plan_seconds", 0))
            if qtruth.get(r["id"]):
                rows["facts"].append(sum(satisfies(meta[u], qtruth[r["id"]]) for u in ids if u in meta) / DEPTH)
            if qcat[r["id"]] == "hard":
                rows["hearts"].append(sum(u in hearts for u in ids) / max(len(ids), 1))
            bycat[qcat[r["id"]]]["p20"].append(p20)
            bycat[qcat[r["id"]]]["ndcg"].append(nd)
            per_query[r["id"]][sys] = p20
        table[sys] = {
            "p10": st.mean(rows["p10"]), "p20": st.mean(rows["p20"]), "ndcg": st.mean(rows["ndcg"]),
            "median_s": st.median(rows["secs"]), "p90_s": sorted(rows["secs"])[int(0.9 * (len(rows["secs"]) - 1))],
            "plan_median_s": st.median(rows["plan_secs"]), "empty": rows["empty"],
            "hearts_hard": st.mean(rows["hearts"]) if rows["hearts"] else None,
            "facts": st.mean(rows["facts"]) if rows["facts"] else None,
            "coverage": rows["graded"] / max(rows["slots"], 1),
            "cost_usd": run.get("cost_usd"), "load_s": run.get("load_seconds"),
            "bycat": {c: st.mean(bycat[c]["p20"]) for c in CATS if bycat[c]["p20"]},
        }

    order = sorted(table, key=lambda s: -table[s]["p20"])
    L = ["# esoji search eval", "",
         f"{len(QUERIES)} queries in {len(CATS)} groups over ~38,600 photos and videos. Every contender returns a ranked list;",
         f"the top {DEPTH} of each are graded on this Mac by MiniCPM-V 4.7 (2 = clearly fits, 1 = partly, 0 = no).",
         "Photos never leave the Mac: the grader is local, and Claude contenders see only query text (planners) or",
         "query text plus photo metadata (the agent).", "",
         "## Overall", "",
         "| Contender | Accuracy @20 | Accuracy @10 | Best-first (nDCG@20) | Median time | Slowest 10% | Empty results | Cost |",
         "| --- | --- | --- | --- | --- | --- | --- | --- |"]
    for s in order:
        t = table[s]
        cost = f"${t['cost_usd']:.2f}" if t["cost_usd"] else "free (local)" if not s.startswith(("plan:claude", "agent:claude")) else "–"
        L.append(f"| {s} | **{t['p20']:.2f}** | {t['p10']:.2f} | {t['ndcg']:.2f} | {t['median_s']:.2f} s | {t['p90_s']:.2f} s | {t['empty']} | {cost} |")
    L += ["", "Accuracy is graded precision: 1.00 means every result clearly fits. Times include planning and searching;",
          "local models also have a one-time load (" + ", ".join(f"{s}: {table[s]['load_s']:.0f} s" for s in order if table[s].get("load_s")) + ").", ""]

    L += ["## By query type (accuracy @20)", "", "| Contender | " + " | ".join(CAT_NAMES[c] for c in CATS) + " |",
          "| --- |" + " --- |" * len(CATS)]
    for s in order:
        L.append(f"| {s} | " + " | ".join(f"{table[s]['bycat'].get(c, 0):.2f}" for c in CATS) + " |")

    L += ["", "## Places, dates and people checked against Photos' own data", "",
          "The grader only sees pixels, so it can't tell Yosemite from Sequoia or 2025 from 2026. Here, for the 11 queries that",
          "name a place, a date range or people, is the share of the top 20 whose place, date and People tags actually match.",
          "", "| Contender | Facts right |", "| --- | --- |"]
    L += [f"| {s} | {table[s]['facts']:.0%} |" for s in sorted(order, key=lambda s: -(table[s]['facts'] or 0)) if table[s]["facts"] is not None]

    L += ["", "## Hard queries checked against your favorites", "",
          "Share of the top 20 for \"good\", \"my best photos\", \"photos I'd frame\", \"funny\" and \"pure joy\" that you favorited yourself.",
          "", "| Contender | Favorites share |", "| --- | --- |"]
    L += [f"| {s} | {table[s]['hearts_hard']:.0%} |" for s in order if table[s]["hearts_hard"] is not None]

    L += ["", "## Every query (accuracy @20)", "", "| Query | Type | " + " | ".join(order) + " |", "| --- | --- |" + " --- |" * len(order)]
    for q in QUERIES:
        vals = [per_query[q["id"]].get(s) for s in order]
        best = max(v for v in vals if v is not None) if any(v is not None for v in vals) else None
        cells = [("**%.2f**" % v if v == best and best > 0 else "%.2f" % v) if v is not None else "–" for v in vals]
        L.append(f"| {q['q']} | {q['cat']} | " + " | ".join(cells) + " |")

    cov = min(t["coverage"] for t in table.values()) if table else 0
    L += ["", f"Grading coverage: at least {cov:.0%} of every contender's top {DEPTH} was graded (the rest had no local thumbnail and count as 0)."]
    suffix = f"-{SUITE}" if SUITE else ""
    (OUT / f"report{suffix}.md").write_text("\n".join(L) + "\n")
    (OUT / f"results{suffix}.json").write_text(json.dumps({"order": order, "table": table, "per_query": per_query, "queries": QUERIES}, indent=1))
    print("\n".join(L[:25]))


if __name__ == "__main__":
    main()
