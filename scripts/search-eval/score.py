#!/usr/bin/env python3
"""Scores the search benchmark: the simulator's results.json (and, when present, the Mac replay core-results.json and
the strong-match sweep in margins.json) against queries.json and manifest.json. Prints a Markdown report.

  python3 -I scripts/search-eval/score.py [--cache DIR] [--source sim|core] [--json out.json]

Metrics (per query, then averaged per query type):
  P@10   share of the top 10 that is relevant (out of min(10, relevant), so a small truth set can still reach 1)
  R@10   share of the primary truth (the object covers 4%+ of the picture) found in the top 10, out of min(10, primary)
  R@50   share of all relevant photos found in the top 50
  MRR    caption queries: 1 / rank of the one photo described (0 when it isn't returned); hit@1, hit@10
  excl   exclusion queries: top-10 photos that have what was excluded (violations)
  filter date/place queries: a returned photo outside the dates or more than 50 km from the place is a failure
  places three ways (place queries): with Settings › Places on, the main rows (Apple Maps asked live in the
         simulator; "filter ok" above); with it off (instant_off / refined_off rows), "didn't guess" = no GPS filter,
         the notice shown (a place was named) and results shown; and the Mac replay of the recorded answers
  strong how many results the engine calls strong (what the screen shows before "Show N more"); with none it says
         "Nothing clearly matches. Closest N:".
"""
import argparse
import json
import math
import os
import re
import statistics as st
from pathlib import Path

HERE = Path(__file__).resolve().parent
CACHE = Path(os.environ.get("ESOJI_SEARCH_EVAL_CACHE", Path.home() / "Library/Caches/esoji-search-eval"))
CONTENT = ["object", "scene", "caption", "multi", "exclusion", "colloquial"]
TYPES = CONTENT + ["date", "place", "negative"]
PLACE_KM = 50


def km(a, b, c, d):
    p1, p2 = math.radians(a), math.radians(c)
    h = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(d - b) / 2) ** 2
    return 2 * 6371 * math.asin(min(1, math.sqrt(h)))


class Truth:
    def __init__(self, q, M):
        self.q = q
        t = q["truth"]
        imgs = M["images"]
        prim = M["primary_share"]
        self.places = M["places"]

        def ok(e, strict):
            c = e["categories"]
            if "cats" in t and not all((c.get(x, 0) >= prim) if strict else (x in c) for x in t["cats"]):
                return False
            if "any_cats" in t and not any((c.get(x, 0) >= prim) if strict else (x in c) for x in t["any_cats"]):
                return False
            if "scene" in t and t["scene"] not in e["scenes"]:
                return False
            if any(x in c for x in t.get("not_cats", [])):
                return False
            if "date" in t and not (t["date"][0] <= e["date"][:10] <= t["date"][1]):
                return False
            if "place" in t and e.get("place") != t["place"]:
                return False
            return True

        if "image" in t:
            self.relevant = {t["image"]}
            self.primary = {t["image"]}
        elif t.get("negative") or "place_absent" in t:
            self.relevant, self.primary = set(), set()
        else:
            self.relevant = {e["id"] for e in imgs if ok(e, False)}
            strict = {e["id"] for e in imgs if ok(e, True)}
            self.primary = strict if len(strict) >= 3 else self.relevant
        self.by = {e["id"]: e for e in imgs}

    def violates(self, cid):
        """For exclusions: the photo has something the query excludes."""
        e = self.by.get(cid)
        return e is not None and any(x in e["categories"] for x in self.q["truth"].get("not_cats", []))

    def in_dates(self, cid):
        lo, hi = self.q["truth"]["date"]
        e = self.by.get(cid)
        return e is not None and lo <= e["date"][:10] <= hi

    def at_place(self, cid):
        p = self.places[self.q["truth"]["place"]]
        e = self.by.get(cid)
        return e is not None and "lat" in e and km(p["lat"], p["lon"], e["lat"], e["lon"]) <= PLACE_KM


def coco(assets):
    out = {}
    for u, name in assets.items():
        m = re.match(r"coco-(\d+)\.", name or "")
        out[u] = int(m.group(1)) if m else None
    return out


GPS = {}   # uuid -> (lat, lon) for photos outside the manifest (the simulator's own samples), from the cached index


def load_gps(cache):
    import sqlite3
    db = cache / "index.sqlite"
    if db.exists():
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        for u, la, lo in con.execute("SELECT uuid, lat, lon FROM assets WHERE lat IS NOT NULL"):
            GPS[u] = (la, lo)


def score_row(row, T, ids_of):
    r = {"id": row["id"], "q": row["q"], "type": T.q["type"]}
    if "error" in row:
        r["error"] = row["error"]
        return r
    ids = [ids_of.get(u) for u in row["ids"]]
    strong = row["strong"]
    r["n"] = len(ids)
    r["strong"] = strong
    r["seconds"] = row.get("seconds")
    r["model_seconds"] = row.get("model_seconds")
    r["plan"] = row.get("plan")
    top10 = ids[:10]
    t = T.q["truth"]
    rel, prim = T.relevant, T.primary
    if rel:
        r["p10"] = sum(1 for c in top10 if c in rel) / min(10, len(rel))
        r["r10"] = sum(1 for c in top10 if c in prim) / min(10, len(prim))
        r["r50"] = sum(1 for c in ids[:50] if c in rel) / len(rel)
        r["strong_rel"] = sum(1 for c in ids[:strong] if c in rel)
        r["n_rel"] = len(rel)
    if "image" in t:
        rank = ids.index(t["image"]) + 1 if t["image"] in ids else None
        r["rank"] = rank
        r["rr"] = 1 / rank if rank else 0.0
        r["hit1"] = rank == 1
        r["hit10"] = bool(rank and rank <= 10)
    if "not_cats" in t:
        r["violations"] = sum(1 for c in top10 if T.violates(c))
        r["strong_violations"] = sum(1 for c in ids[:strong] if T.violates(c))
    if "date" in t or "place" in t:
        def at_place(u, c):
            if c is None and u in GPS:      # a sample photo: its real GPS
                p = T.places[t["place"]]
                return km(p["lat"], p["lon"], *GPS[u]) <= PLACE_KM
            return T.at_place(c)
        out = [c for u, c in zip(row["ids"], ids) if ("date" in t and not T.in_dates(c)) or ("place" in t and not at_place(u, c))]
        r["outside"] = len(out)
        r["filter_ok"] = len(out) == 0 and len(ids) > 0
    r["place"] = row.get("place")
    r["unmatched_near"] = row.get("unmatched_near")
    if "place_absent" in t:
        plan = row.get("plan") or {}
        r["filter_ok"] = len(ids) > 0 and (row.get("unmatched_near") or not plan.get("near"))
        r["unmatched_near"] = row.get("unmatched_near")
    if t.get("negative"):
        r["says_nothing"] = strong == 0
    r["top"] = top10[:3]
    r["top_rel"] = [c in rel for c in top10[:3]]
    return r


def mean(xs):
    xs = [x for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else None


def pct(x):
    return "–" if x is None else f"{100 * x:.0f}"


def num(x, f="{:.2f}"):
    return "–" if x is None else f.format(x)


def aggregate(rows):
    """Per type and overall numbers for one run's scored rows."""
    out = {}
    for ty in TYPES + ["all"]:
        rs = [r for r in rows if (ty == "all" or r["type"] == ty) and "error" not in r]
        if not rs:
            continue
        a = {"n": len(rs), "errors": sum(1 for r in rows if (ty == "all" or r["type"] == ty) and "error" in r)}
        a["p10"] = mean([r.get("p10") for r in rs if "rank" not in r])
        a["r10"] = mean([r.get("r10") for r in rs if "rank" not in r])
        a["r50"] = mean([r.get("r50") for r in rs if "rank" not in r])
        a["mrr"] = mean([r.get("rr") for r in rs if "rank" in r])
        a["hit10"] = mean([float(r["hit10"]) for r in rs if "rank" in r])
        a["violations"] = mean([r.get("violations") for r in rs if "violations" in r])
        a["any_violation"] = mean([float(r["violations"] > 0) for r in rs if "violations" in r])
        a["filter_ok"] = mean([float(bool(r["filter_ok"])) for r in rs if "filter_ok" in r])
        withtruth = [r for r in rs if r.get("n_rel")]
        a["has_strong"] = mean([float(r["strong"] > 0) for r in withtruth])
        cal = [r for r in withtruth if "rank" not in r]
        s = sum(r["strong"] for r in cal)
        a["strong_precision"] = sum(r["strong_rel"] for r in cal) / s if s else None
        a["strong_recall"] = mean([r["strong_rel"] / r["n_rel"] for r in cal])
        a["says_nothing"] = mean([float(r["says_nothing"]) for r in rs if "says_nothing" in r])
        a["seconds"] = mean([r.get("seconds") for r in rs])
        sec = sorted(r["seconds"] for r in rs if r.get("seconds") is not None)
        a["p90_seconds"] = sec[int(0.9 * (len(sec) - 1))] if sec else None
        a["model_seconds"] = mean([r.get("model_seconds") for r in rs])
        out[ty] = a
    return out


def table(cols):
    """cols: [(title, {type: agg})]. One row per type, the runs side by side."""
    keys = [("P@10", "p10", pct), ("R@10", "r10", pct), ("R@50", "r50", pct), ("MRR", "mrr", num), ("hit@10", "hit10", pct),
            ("excl. viol./q", "violations", num), ("filter ok", "filter_ok", pct), ("has strong", "has_strong", pct),
            ("strong prec.", "strong_precision", pct), ("strong recall", "strong_recall", pct),
            ("says nothing", "says_nothing", pct)]
    lines = []
    for title, agg in cols:
        lines.append(f"\n**{title}**\n")
        lines.append("| type | n | " + " | ".join(k[0] for k in keys) + " |")
        lines.append("|---|---|" + "---|" * len(keys))
        for ty in TYPES + ["all"]:
            a = agg.get(ty)
            if not a:
                continue
            lines.append(f"| {ty} | {a['n']}{' (' + str(a['errors']) + ' err)' if a['errors'] else ''} | "
                         + " | ".join(f(a.get(k)) for _, k, f in keys) + " |")
    return "\n".join(lines)


def spread(aggs, ty, key):
    vals = [a[ty][key] for a in aggs if ty in a and a[ty].get(key) is not None]
    if not vals:
        return "–"
    f = num if key in ("mrr", "violations") else pct
    return f(st.mean(vals)) + (f" ({f(min(vals))}–{f(max(vals))})" if len(vals) > 1 else "")


def plan_line(p):
    if not p:
        return ""
    bits = []
    for k in ("date_from", "date_to", "avoid", "kind"):
        if p.get(k):
            bits.append(f"{k}={p[k]}")
    if p.get("near"):
        n = p["near"]
        bits.append(f"near=({n['lat']:.2f},{n['lon']:.2f},{n.get('km')}km)")
    if p.get("quality"):
        bits.append("best-first")
    if p.get("queries"):
        bits.append("alts=" + "; ".join(p["queries"]))
    return ", ".join(bits)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cache", default=str(CACHE))
    ap.add_argument("--json")
    args = ap.parse_args()
    cache = Path(args.cache)
    M = json.load(open(HERE / "manifest.json"))
    Q = json.load(open(HERE / "queries.json"))
    truths = {q["id"]: Truth(q, M) for q in Q["queries"]}
    R = json.load(open(cache / "results.json"))
    load_gps(cache)
    ids_of = coco(R["assets"])
    extra = sum(1 for v in ids_of.values() if v is None)

    def run(rows):
        return [score_row(r, truths[r["id"]], ids_of) for r in rows if r["id"] in truths]

    inst = run(R["instant"])
    refined = [run(rs) for rs in R.get("refined", [])]
    A_inst = aggregate(inst)
    A_ref = [aggregate(r) for r in refined]

    out = []
    w = out.append
    w(f"Library: {len(R['assets'])} photos in the simulator ({len(R['assets']) - extra} benchmark photos, {extra} of the "
      f"simulator's own sample photos), {R.get('indexed')} indexed with `{R.get('embedder')}` in "
      f"{num(R.get('index_seconds'), '{:.0f}')} s. Vision quality scores: {R.get('quality_scored')}. "
      f"Today pinned to {R.get('today')}. Apple Intelligence: "
      + ("available" if R.get("ai_available") else f"unavailable ({R.get('ai_unavailable')})")
      + f", {len(refined)} refined run(s).")
    cols = [("Instant (the words as typed; deterministic)", A_inst)]
    if A_ref:
        cols.append((f"Refined with Apple Intelligence, run 1 of {len(A_ref)}", A_ref[0]))
    w(table(cols))

    if A_ref:
        w("\n**Instant vs refined** (refined: mean over runs, range in brackets)\n")
        keys = [("P@10", "p10"), ("R@10", "r10"), ("MRR", "mrr"), ("excl. viol./q", "violations"), ("filter ok", "filter_ok"),
                ("has strong", "has_strong"), ("strong prec.", "strong_precision"), ("says nothing", "says_nothing")]
        w("| type | " + " | ".join(f"{k} instant | {k} refined" for k, _ in keys) + " |")
        w("|---|" + "---|---|" * len(keys))
        for ty in TYPES + ["all"]:
            if ty not in A_inst:
                continue
            cells = []
            for _, k in keys:
                f = num if k in ("mrr", "violations") else pct
                cells += [f(A_inst[ty].get(k)), spread(A_ref, ty, k)]
            w(f"| {ty} | " + " | ".join(cells) + " |")

    w("\n**Timings** (s per query)\n")
    w("| | mean | p90 | model mean |")
    w("|---|---|---|---|")
    w(f"| instant | {num(A_inst['all']['seconds'], '{:.3f}')} | {num(A_inst['all']['p90_seconds'], '{:.3f}')} | |")
    for i, a in enumerate(A_ref):
        w(f"| refined run {i + 1} (rank only; plus the model) | {num(a['all']['seconds'], '{:.3f}')} | "
          f"{num(a['all']['p90_seconds'], '{:.3f}')} | {num(a['all']['model_seconds'])} |")

    if refined:
        same = 0
        for qid in truths:
            plans = [json.dumps(next((r.get("plan") for r in rs if r["id"] == qid), None), sort_keys=True) for rs in refined]
            same += len(set(plans)) == 1
        w(f"\nThe model gave the same final plan in every run for {same} of {len(truths)} queries.")

    # sweep of the strong-match bar (margins.json from the Mac replay)
    mp = cache / "margins.json"
    if mp.exists():
        margins = json.load(open(mp))
        w("\n**Strong-match bar sweep** (instant plans, Mac replay; the engine's bar is 0.10 over the generic \"a photo\" "
          "texts; exclusions left out)\n")
        w("| bar | has strong (content q.) | strong precision | strong recall | negatives say nothing |")
        w("|---|---|---|---|---|")
        for gate in [0.04, 0.05, 0.06, 0.07, 0.08, 0.09, 0.10, 0.12]:
            hs, sp_n, sp_d, rec, neg = [], 0, 0, [], []
            for qid, mg in margins.items():
                T = truths.get(qid)
                if T is None or "not_cats" in T.q["truth"] or T.q["type"] not in CONTENT + ["negative"]:
                    continue
                strong = {ids_of.get(u) for u, v in mg.items() if v >= gate}
                if T.q["type"] == "negative":
                    neg.append(float(not strong))
                    continue
                hs.append(float(bool(strong)))
                if T.q["type"] != "caption":
                    sp_n += len(strong & T.relevant)
                    sp_d += len(strong)
                    rec.append(len(strong & T.relevant) / len(T.relevant) if T.relevant else 0)
            w(f"| {gate:.2f} | {pct(mean(hs))} | {pct(sp_n / sp_d if sp_d else None)} | {pct(mean(rec))} | {pct(mean(neg))} |")
        # where the relevant photos sit
        best_rel, best_neg = [], []
        for qid, mg in margins.items():
            T = truths.get(qid)
            if T is None or T.q["type"] not in CONTENT + ["negative"] or "not_cats" in T.q["truth"]:
                continue
            if T.q["type"] == "negative":
                best_neg.append(max(mg.values()))
            elif T.relevant:
                rv = [v for u, v in mg.items() if ids_of.get(u) in T.relevant]
                if rv:
                    best_rel.append(max(rv))
        if best_rel and best_neg:
            q = lambda xs, p: sorted(xs)[int(p * (len(xs) - 1))]
            w(f"\nBest margin of a relevant photo per content query: median {q(best_rel, .5):.3f}, p10 {q(best_rel, .1):.3f}, "
              f"min {min(best_rel):.3f}. Best margin of any photo per negative query: median {q(best_neg, .5):.3f}, "
              f"max {max(best_neg):.3f}.")

    # Mac replay agreement
    cp = cache / "core-results.json"
    if cp.exists():
        C = json.load(open(cp))
        w(f"\nMac replay (`swift test --filter SearchEvalTests`): instant top 10 identical to the simulator for "
          f"{C.get('instant_same_top10')} of {C.get('instant_compared')} queries; refined plans replayed with the same top 10 "
          f"for {C.get('refined_same_top10')} of {C.get('refined_compared')}.")

    # places, three ways
    pq = [qid for qid, T in truths.items() if T.q["type"] == "place"]
    if pq:
        w("\n**Places** (Settings › Places " + ("on in this run: Apple Maps asked live" if R.get("place_lookup") else "OFF in this run")
          + "; filter ok = every result within 50 km of the place and inside any dates; for a place with no photos, results shown and no GPS filter applied)\n")
        offi = {r["id"]: r for r in run(R.get("instant_off", []))}
        offr = [{r["id"]: r for r in run(rs)} for rs in R.get("refined_off", [])]
        on_i = {r["id"]: r for r in inst}
        on_r = {r["id"]: r for r in refined[0]} if refined else {}

        def guessed_not(r):
            if r is None:
                return None
            plan = r.get("plan") or {}
            return (not plan.get("near")) and r.get("n", 0) > 0

        w("| query | named | Apple Maps answer | on: filter ok inst. / ref. | off: notice inst. / ref. | off: didn't guess inst. / ref. |")
        w("|---|---|---|---|---|---|")
        tallies = {"on_i": [], "on_r": [], "notice_i": [], "notice_r": [], "dg_i": [], "dg_r": []}
        P = R.get("places", {})
        for qid in pq:
            a, b = on_i.get(qid), on_r.get(qid)
            pl = (b or {}).get("place") or (a or {}).get("place") or {}
            ans = P.get((pl.get("name") or "").lower().strip(), pl)
            if ans.get("status") == "found":
                tp = M["places"].get(truths[qid].q["truth"].get("place") or "", None)
                off_km = f", {km(tp['lat'], tp['lon'], ans['lat'], ans['lon']):.0f} km from the photos' center" if tp else ""
                desc = f"{ans['display']} ({ans['lat']:.3f}, {ans['lon']:.3f}, r {ans['km']:.0f} km{off_km})"
            else:
                desc = ans.get("status", "–") + (f": {ans['reason']}" if ans.get("reason") else "")
            fi, fr = (a or {}).get("filter_ok"), (b or {}).get("filter_ok")
            ni, nr = qid in offi, any(qid in o for o in offr)
            gi = guessed_not(offi.get(qid)) if ni else guessed_not(a) if not (a or {}).get("place") else None
            gr = guessed_not(offr[0].get(qid)) if offr and qid in offr[0] else None
            for k, v in (("on_i", fi), ("on_r", fr), ("notice_i", ni), ("notice_r", nr if refined else None), ("dg_i", gi), ("dg_r", gr)):
                if v is not None:
                    tallies[k].append(float(bool(v)))
            yn = lambda x: "–" if x is None else ("✓" if x else "✗")
            w(f"| {truths[qid].q['q']} | {pl.get('name', '')} | {desc} | {yn(fi)} / {yn(fr)} | {yn(ni)} / {yn(nr if refined else None)} | {yn(gi)} / {yn(gr)} |")
        w(f"\nSetting on, filter ok: instant {pct(mean(tallies['on_i']))}%, refined {pct(mean(tallies['on_r']))}% "
          f"of {len(pq)}. Setting off: notice shown instant {pct(mean(tallies['notice_i']))}%, refined {pct(mean(tallies['notice_r']))}%; "
          f"didn't guess (no GPS filter, results shown) {pct(mean(tallies['dg_i'] + tallies['dg_r']))}% of the off rows.")
        # a place named in a query of another type is a false positive
        fp = [(r["q"], (r.get("place") or {}).get("name")) for r in inst + (refined[0] if refined else [])
              if r["type"] != "place" and r.get("place")]
        w(f"Place named in a query of another type (false positives): {len(fp)}" + (": " + "; ".join(f"{q} → {n}" for q, n in fp) if fp else "") + ".")

    # worst failures
    w("\n**Worst failures (instant)**\n")
    worst = []
    for r in inst:
        if "error" in r:
            worst.append((-1, r, "error: " + r["error"]))
            continue
        ty = r["type"]
        if ty == "negative" and not r["says_nothing"]:
            worst.append((0.0, r, f"{r['strong']} strong"))
        elif "rank" in r and (r["rank"] is None or r["rank"] > 3):
            worst.append((r["rr"], r, f"rank {r['rank']}"))
        elif r.get("violations"):
            worst.append((1 - r["violations"] / 10, r, f"{r['violations']} excluded in top 10"))
        elif "filter_ok" in r and not r["filter_ok"]:
            worst.append((0.05, r, f"{r.get('outside')} outside of {r['n']}"))
        elif r.get("p10") is not None and r["p10"] < 0.6:
            worst.append((r["p10"], r, f"P@10 {pct(r['p10'])}"))
        elif r.get("n_rel") and r["strong"] == 0 and ty in CONTENT:
            worst.append((0.5, r, "no strong match although the top is right" if r.get("p10", 0) >= 0.6 else "no strong match"))
    worst.sort(key=lambda x: x[0])
    w("| query | type | what | strong | top 3 (✓ relevant; COCO id, largest categories) | plan |")
    w("|---|---|---|---|---|---|")
    by = {e["id"]: e for e in M["images"]}
    for _, r, what in worst[:40]:
        top = "; ".join((("✓ " if ok else "✗ ") + f"{c} ({', '.join(sorted(by[c]['categories'], key=lambda k: -by[c]['categories'][k])[:3])})")
                        if c in by else "✗ sample photo" for c, ok in zip(r.get("top", []), r.get("top_rel", [])))
        w(f"| {r['q']} | {r['type']} | {what} | {r.get('strong', '')} | {top} | {plan_line(r.get('plan'))} |")

    if refined:
        w("\n**Refined vs instant, per query (run 1)**: where refinement changed P@10/MRR/violations/filter by a lot\n")
        w("| query | instant | refined | refined plan |")
        w("|---|---|---|---|")
        ref1 = {r["id"]: r for r in refined[0]}
        for r in inst:
            f = ref1.get(r["id"])
            if not f or "error" in r:
                continue
            if "error" in f:
                w(f"| {r['q']} | | error: {f['error'][:80]} | |")
                continue

            def key(x):
                if "rr" in x:
                    return x["rr"]
                if "violations" in x:
                    return 1 - x["violations"] / 10
                if "filter_ok" in x:
                    return float(bool(x["filter_ok"]))
                if "says_nothing" in x:
                    return float(x["says_nothing"])
                return x.get("p10")
            a, b = key(r), key(f)
            if a is not None and b is not None and abs(a - b) >= 0.25:
                w(f"| {r['q']} | {num(a)} (strong {r['strong']}) | {num(b)} (strong {f['strong']}) | {plan_line(f.get('plan'))} |")

    print("\n".join(out))
    if args.json:
        json.dump({"instant": A_inst, "refined": A_ref, "rows_instant": inst, "rows_refined": refined}, open(args.json, "w"), indent=1, default=str)


if __name__ == "__main__":
    main()
