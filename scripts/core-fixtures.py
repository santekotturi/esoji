"""Parity fixtures for EsojiCore (Core/): runs the Python ranking on a snapshot of a real index and writes what it
was given and what it returned, for the Swift tests to compare against.

    cd taste && uv run python ../scripts/core-fixtures.py [--source INDEX] [--out DIR]

The source index (default: the app's, ~/Library/Application Support/Library/index.sqlite) is only ever opened
read-only: it is copied with SQLite's backup API into DIR/index.sqlite, and everything runs on that copy (the taste
ranking writes, so it runs on a second, throwaway copy). Fixtures hold photo ids, so DIR (default
~/Library/Caches/esoji-core-fixtures) is private to this user and outside the repo. Nothing is printed but counts.
Plans that need a person, a place or a point on the map take the library's own most common ones, so no name or
location is written in this file.

Some fixtures need feedback or edits the real index doesn't have (This or That answers, bursts and photo/video copies,
a videos-only library). Those run on throwaway copies of the snapshot, and the fixture records each step so the Swift
test can make the same changes to its own copy.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import shutil
import sqlite3
import subprocess
import sys
import time
import types
from collections import Counter
from pathlib import Path

import numpy as np

SOURCE = Path.home() / "Library" / "Application Support" / "Library" / "index.sqlite"
OUT = Path.home() / "Library" / "Caches" / "esoji-core-fixtures"


def snapshot(source: Path, out: Path) -> Path:
    dst = out / "index.sqlite"
    for p in (dst, Path(f"{dst}-wal"), Path(f"{dst}-shm"), Path(f"{dst}-journal")):
        p.unlink(missing_ok=True)
    src = sqlite3.connect(f"file:{source}?mode=ro", uri=True)
    d = sqlite3.connect(dst)
    src.backup(d)
    src.close()
    d.execute("PRAGMA journal_mode = DELETE")      # a read-only connection can open it without a -shm file
    d.close()
    dst.chmod(0o600)
    return dst


# ---- every text the Python embeds, recorded ----------------------------------------------------

TEXTS: dict[str, list[float]] = {}


def record_embeddings():
    from taste import search, suggest
    from taste.searcheval import engine
    real = search.embed_text

    def embed(text: str) -> np.ndarray:
        v = real(text)
        TEXTS[text] = [float(x) for x in np.asarray(v, dtype=np.float32)]
        return v

    search.embed_text = embed
    engine.embed_text = embed
    suggest.embed_text = embed


def pin_time(now: float):
    """suggest.py and sets.py read time.time() for "recent": pinned so the Swift side can use the same moment."""
    from taste import living, sets, suggest
    fake = types.SimpleNamespace(time=lambda: now, perf_counter=time.perf_counter)
    suggest.time = fake
    sets.time = fake
    living.time = fake


def f(x):
    return None if x is None or not np.isfinite(x) else float(x)


def scratch_copy(snap: Path, name: str) -> Path:
    """A throwaway copy of the snapshot (a clone on APFS, so it costs no disk), for the fixtures that write."""
    dst = snap.parent / name
    for p in snap.parent.glob(name + "*"):
        p.unlink()
    if subprocess.run(["cp", "-c", str(snap), str(dst)], capture_output=True).returncode != 0:
        shutil.copyfile(snap, dst)
    return dst


def drop_scratch(snap: Path, name: str) -> None:
    for p in snap.parent.glob(name + "*"):
        p.unlink()


def name_inside_another(db: sqlite3.Connection) -> str:
    """A word of a People name that also sits inside another name, but not as a whole word there (as "Dan" sits in
    "Jordan"), taken from this library's own names; else the most common name's first word without its first letter,
    which is inside that name and never a whole word of it. Never printed."""
    from taste.searcheval.engine import named
    people = Counter(p for (ps,) in db.execute("SELECT people FROM assets WHERE people != ''") for p in ps.split("|") if p)
    names = [p for p, _ in people.most_common()]
    for n in names[:300]:
        for w in n.split():
            if len(w) >= 3 and any(w.lower() in o.lower() and not named(w, o) for o in names if o != n):
                return w
    first = names[0].split(" ")[0] if names else ""
    return first[1:] if len(first) > 2 else "zz"


# ---- search plans ----------------------------------------------------------------------------------

def search_plans(db: sqlite3.Connection, lib, rnd: random.Random) -> list[dict]:
    """At least one plan per feature of engine.rank(), with names and places taken from this library."""
    people = Counter(p for (ps,) in db.execute("SELECT people FROM assets WHERE people != ''") for p in ps.split("|") if p)
    places = Counter(p for (ps,) in db.execute("SELECT places FROM assets WHERE places != ''") for p in ps.split("|")[:1] if p)
    person = people.most_common(1)[0][0] if people else "nobody in particular"
    person2 = people.most_common(2)[-1][0] if len(people) > 1 else person
    place = places.most_common(1)[0][0] if places else "nowhere"
    misspelt = place[:-2] + place[-1] + place[-2] if len(place) > 4 else place + "x"
    years = Counter(time.localtime(c).tm_year for (c,) in db.execute("SELECT created FROM assets WHERE created IS NOT NULL"))
    year = years.most_common(1)[0][0]
    hearts = [u for u, k in zip(lib.ids, lib.favorite) if k > 0]
    like = rnd.sample(hearts, 3) if len(hearts) >= 3 else hearts
    within = rnd.sample(lib.ids, 40)
    exclude = rnd.sample(lib.ids, 200)
    inside = name_inside_another(db)
    return [
        {"name": "plain", "plan": {"text": "a dog running on the beach"}},
        {"name": "plain-short", "plan": {"text": "sunset"}},
        {"name": "avoids", "plan": {"text": "mountains", "avoids": ["cars", "people"]}},
        {"name": "avoid-string", "plan": {"text": "a lake", "avoid": "boats"}},
        {"name": "dates", "plan": {"text": "food on a table", "date_from": f"{year}-01-01", "date_to": f"{year}-06-30"}},
        {"name": "favorites", "plan": {"text": "people smiling", "favorite": True}},
        {"name": "video", "plan": {"text": "people laughing", "kind": "video"}},
        {"name": "video-best", "plan": {"kind": "video", "quality": True}},
        {"name": "video-sound", "plan": {"text": "the ocean", "kind": "video", "sound": "waves crashing"}},
        {"name": "photo-quality", "plan": {"text": "a beautiful landscape", "quality": True, "kind": "photo"}},
        {"name": "best-of", "plan": {"quality": True, "date_from": f"{year}-01-01", "date_to": f"{year}-12-31"}},
        {"name": "person", "plan": {"people": [person]}},
        {"name": "person-text", "plan": {"text": "hiking in the mountains", "people": [person]}},
        {"name": "not-person", "plan": {"text": "a picnic", "not_people": [person2]}},
        {"name": "person-first-word", "plan": {"people": [person.split(" ")[0]]}},
        {"name": "person-inside-other", "plan": {"people": [inside]}},
        {"name": "not-person-inside", "plan": {"text": "a picnic", "not_people": [inside]}},
        {"name": "people-and-not", "plan": {"text": "outdoors", "people": [person], "not_people": [inside]}},
        {"name": "nobody", "plan": {"text": "a quiet forest", "nobody": True}},
        {"name": "place", "plan": {"places": [place]}},
        {"name": "place-text", "plan": {"text": "a sunny day", "places": [place]}},
        {"name": "place-misspelt", "plan": {"text": "the water", "places": [misspelt]}},
        {"name": "place-unknown", "plan": {"text": "the water", "places": ["Qqzzxw"]}},
        {"name": "not-place", "plan": {"text": "a road trip", "not_places": [place]}},
        {"name": "labels", "plan": {"text": "a beach", "labels": ["Beach", "Shore"]}},
        {"name": "fan-out", "plan": {"text": "snow", "queries": ["skiing", "a winter mountain", "Snow", "snowy trees", "a snowman", "ice"]}},
        {"name": "gate-text", "plan": {"text": "a golden retriever fetching a ball on a sandy beach", "gate_text": "dog beach"}},
        {"name": "words", "plan": {"text": "birthday cake with candles", "words": ["birthday", "cake"]}},
        {"name": "words-only", "plan": {"words": ["dog", "snow"]}},
        {"name": "screenshot-words", "plan": {"text": "invoice"}},
        {"name": "screenshots", "plan": {"kind": "screenshot", "text": "receipt total"}},
        {"name": "like", "plan": {"like": like}},
        {"name": "like-text", "plan": {"like": like, "text": "outdoors"}},
        {"name": "within", "plan": {"within": within}},
        {"name": "within-text", "plan": {"within": within, "text": "the sky"}},
        {"name": "exclude", "plan": {"text": "a car", "exclude": exclude}},
        {"name": "prefix", "plan": {"text": "mount", "words": ["mount"]}, "prefix_last": True},
        {"name": "no-captions", "plan": {"text": "a dog running on the beach"}, "captions": False},
        {"name": "messy", "plan": {"text": ["a red", "barn"], "avoid": ["fences"], "avoids": "null", "quality": "true",
                                   "people": "null", "kind": "None", "queries": "a farm building", "favorite": "yes"}},
        {"name": "saved-rule", "plan": {"text": "a lake", "avoid": "boats, docks", "avoids": ["boats", "docks"]}},
    ]


def chat_searches(db: sqlite3.Connection) -> list[dict]:
    """search.search(): the chat's search, with `near` from the photos' own GPS (the middle of the most common place)."""
    places = Counter(p for (ps,) in db.execute("SELECT places FROM assets WHERE places != ''") for p in ps.split("|")[:1] if p)
    place = places.most_common(1)[0][0] if places else ""
    pts = np.array([(a, o) for a, o, ps in db.execute("SELECT lat, lon, places FROM assets WHERE lat IS NOT NULL")
                    if ps and ps.split("|")[0] == place] or [(0.0, 0.0)])
    lat, lon = float(np.median(pts[:, 0])), float(np.median(pts[:, 1]))
    people = Counter(p for (ps,) in db.execute("SELECT people FROM assets WHERE people != ''") for p in ps.split("|") if p)
    person = people.most_common(1)[0][0] if people else ""
    return [
        {"name": "text", "args": {"text": "a dog in the snow"}},
        {"name": "near-text", "args": {"text": "a view", "near": {"lat": lat, "lon": lon, "km": 30}}},
        {"name": "near-only", "args": {"near": {"lat": lat, "lon": lon, "km": 5}, "limit": 600}},
        {"name": "near-default-km", "args": {"near": {"lat": lat, "lon": lon}, "sort": "date"}},
        {"name": "person-label", "args": {"person": person.split(" ")[0], "label": "Mountain hiking"}},
        {"name": "person-inside-other", "args": {"person": name_inside_another(db), "limit": 600}},
        {"name": "person-whole", "args": {"person": person, "sort": "date", "limit": 600}},
        {"name": "place-phrase", "args": {"place": place, "text": "the beach"}},
        {"name": "favorite-taste", "args": {"favorite": True, "date_from": "2023-01-01", "date_to": "2024-12-31", "sort": "taste"}},
        {"name": "min-taste", "args": {"min_taste_pct": 0.9, "sort": "date", "limit": 300}},
        {"name": "video-text", "args": {"kind": "video", "text": "kids playing"}},
        {"name": "screenshots", "args": {"include_screenshots": True, "text": "a message", "date_from": "2025-01-01T08:30"}},
    ]


# ---- sets ----------------------------------------------------------------------------------------

def set_defs(db: sqlite3.Connection, lib, rnd: random.Random) -> list[dict]:
    labels = {u: l for u, l in db.execute("SELECT uuid, labels FROM assets WHERE labels IS NOT NULL")}
    with_label = lambda w: [u for u in lib.ids if w in (labels.get(u) or "").split(" ")]
    photos = [u for u, k in zip(lib.ids, lib.kind) if k == 0]
    videos = [u for u, k in zip(lib.ids, lib.kind) if k == 1]
    hearts = [u for u, k, fav in zip(lib.ids, lib.kind, lib.favorite) if fav > 0 and k == 0]
    # one moment with several hearts: a small, tight set
    moments = Counter(m for (m,) in db.execute("SELECT moment FROM assets WHERE favorite = 1 AND kind = 0 AND moment IS NOT NULL"))
    m = next((m for m, n in moments.most_common() if 4 <= n <= 15), None)
    tight = [u for (u,) in db.execute("SELECT uuid FROM assets WHERE moment = ? AND favorite = 1 ORDER BY created", (m,))
             if u in lib.pos][:12] if m is not None else rnd.sample(hearts, 6)
    pick = lambda xs, n: rnd.sample(xs, min(n, len(xs)))
    dogs, cars, beach = with_label("Dog"), with_label("Car"), with_label("Beach")
    return [
        {"name": "small-moment", "positives": tight, "negatives": []},
        {"name": "small-mixed", "positives": pick(dogs, 3) + pick(with_label("Sunset"), 3), "negatives": []},
        {"name": "small-negatives", "positives": pick(dogs, 10), "negatives": pick(cars, 3)},
        {"name": "large", "positives": pick(beach, 60), "negatives": []},
        {"name": "large-negatives", "positives": pick(with_label("Mountain"), 200), "negatives": pick(cars, 20)},
        {"name": "huge", "positives": hearts, "negatives": pick(photos, 30)},
        {"name": "videos", "positives": pick(videos, 5), "negatives": []},
        {"name": "unknown-ids", "positives": ["not-a-photo", *pick(photos, 2)], "negatives": ["also-not"]},
    ]


# ---- Daily esoji ---------------------------------------------------------------------------------

def digest_cases(db: sqlite3.Connection, snap: Path, now: float) -> list[dict]:
    """digest.build("daily")'s window and hearts (the part the phone has) at several moments: each case is (now,
    period, and optionally a previous digest: then every stored digest is removed and that one inserted first) and
    what the Python made of it."""
    from datetime import date, datetime, time as dtime, timedelta
    from taste import digest
    days = Counter(date.fromtimestamp(t) for (t,) in db.execute(
        "SELECT COALESCE(first_seen, created) FROM assets WHERE kind = 0 AND suggest_pct >= 0.6 AND created IS NOT NULL"))
    busy = [d for d, _ in days.most_common(4)]
    specs = [{"now": now, "period": date.fromtimestamp(now).isoformat()}]
    specs += [{"now": datetime.combine(d, dtime(20, 0)).timestamp(), "period": d.isoformat()} for d in busy]
    if busy:
        end = datetime.combine(busy[0] + timedelta(days=3), dtime(9, 0)).timestamp()
        specs.append({"now": end, "period": (busy[0] + timedelta(days=3)).isoformat(),
                      "previous": {"period": (busy[0] - timedelta(days=7)).isoformat(), "until": end - 10 * digest.DAY}})

    def build(d_, s_):
        since, until = digest.window(d_, "daily", s_["period"], s_["now"])
        return since, until, digest.hearts(d_, digest._window_rows(d_, since, until), digest.DAILY)

    out = []
    for s in specs:
        if "previous" not in s:
            since, until, hearts = build(db, s)
        else:
            sc = scratch_copy(snap, "digest-scratch.sqlite")
            try:
                sdb = sqlite3.connect(sc)
                sdb.row_factory = sqlite3.Row
                sdb.execute("DELETE FROM digests")
                p = s["previous"]
                sdb.execute("INSERT INTO digests(kind, period, since, until, sections, counts, created) VALUES ('daily', ?, ?, ?, '{}', '{}', ?)",
                            (p["period"], p["until"] - digest.DAY, p["until"], p["until"]))
                since, until, hearts = build(sdb, s)
                sdb.close()
            finally:
                drop_scratch(snap, "digest-scratch.sqlite")
        out.append({**s, "since": since, "until": until, "hearts": hearts})
    return out


def face_cases(db: sqlite3.Connection, lib, rnd: random.Random) -> list[dict]:
    from taste import people
    people._faces.clear()
    per = Counter(u for (u,) in db.execute("SELECT f.uuid FROM faces f JOIN assets a USING (uuid)"))
    if not per:
        return []
    photos = sorted(per)
    multi = [u for u in photos if per[u] > 1]
    cases = []
    named = Counter(p for (ps,) in db.execute("SELECT people FROM assets WHERE people != ''") for p in ps.split("|") if p)
    for name, _ in named.most_common(3):
        alone = [lib.ids[i] for i in np.argsort(-lib.created) if people._names(lib.people[i]) == [name]]
        alone = [u for u in alone if u in per][:12]
        if alone:
            cases.append({"examples": alone, "limit": 120, "exclude": []})
    for n in (1, 3, 5, 12):
        cases.append({"examples": rnd.sample(photos, n), "limit": 600, "exclude": []})
    if len(multi) >= 2:
        cases.append({"examples": rnd.sample(multi, 2), "limit": 600, "exclude": []})
        cases.append({"examples": [rnd.choice(multi)], "limit": 600, "exclude": []})
    cases.append({"examples": rnd.sample(photos, 4), "limit": 60, "exclude": rnd.sample(photos, min(40, len(photos)))})
    cases.append({"examples": [u for u in lib.ids if u not in per][:3], "limit": 600, "exclude": []})
    for c in cases:
        m = people.face_matches(db, lib, c["examples"], limit=c["limit"], exclude=c["exclude"])
        c["uuids"], c["scores"] = m["uuids"], m["scores"]
    return cases


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", type=Path, default=SOURCE)
    ap.add_argument("--out", type=Path, default=OUT)
    a = ap.parse_args()
    out: Path = a.out
    out.mkdir(parents=True, exist_ok=True, mode=0o700)
    out.chmod(0o700)
    now = time.time()
    t0 = time.time()
    snap = snapshot(a.source, out)
    print(f"snapshot: {snap.stat().st_size >> 20} MB", file=sys.stderr)

    record_embeddings()
    pin_time(now)
    from taste import dupes, quality, search, sets, suggest, worker
    from taste.searcheval import engine

    db = sqlite3.connect(f"file:{snap}?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    rnd = random.Random(7)
    lib = engine.Library.load(db)
    write = lambda name, obj: (out / name).write_text(json.dumps(obj))
    write("library.json", {"ids": lib.ids, "shots": lib.shots, "keeper_strength": lib.keeper_strength,
                           "quality": [f(x) for x in lib.quality]})

    # search: the plan engine
    rows = []
    for spec in search_plans(db, lib, rnd):
        cap = spec.get("captions", True)
        r = engine.rank(lib, spec["plan"], k=600, captions=cap, prefix_last=spec.get("prefix_last", False))
        rows.append({**spec, "captions": cap, "normalized": engine.normalize(spec["plan"]), "ids": r.ids, "scores": r.scores,
                     "strong": r.strong, "total": r.total, "seek": r.seek, "avoided": r.avoided, "unmatched": r.unmatched_places})
    write("search.json", rows)
    print(f"search: {len(rows)} plans", file=sys.stderr)

    # the chat's search
    rows = []
    for spec in chat_searches(db):
        r = search.search(db, **spec["args"])
        rows.append({**spec, "uuids": r["uuids"], "count": r["count"]})
    write("chat-search.json", rows)

    # sets: Find More Like These, with each result's score; Suggested Hearts like a set
    rows = []
    for spec in set_defs(db, lib, rnd):
        r = sets.more_like(lib, spec["positives"], spec["negatives"], limit=300)
        pos = [lib.pos[u] for u in sets._clean(spec["positives"]) if u in lib.pos]
        neg = [lib.pos[u] for u in sets._clean(spec["negatives"]) if u in lib.pos and u not in set(spec["positives"])]
        score = sets.set_scores(lib.mat, pos, neg, lib.quality)[0] if pos else None
        like = sets.suggest_like(db, lib, spec["positives"]) if pos else {"uuids": []}
        rows.append({**spec, "uuids": r["uuids"], "strong": r.get("strong", 0), "error": r.get("error"),
                     "scores": [float(score[lib.pos[u]]) for u in r["uuids"]] if score is not None else [],
                     "suggest_like": like["uuids"]})
    write("sets.json", {"now": now, "sets": rows})
    print(f"sets: {len(rows)}", file=sys.stderr)

    # Suggested Hearts under each lens, and with your own words
    rows = []
    for lens in [*suggest.LENSES, None]:
        args = {"lens": lens} if lens else {"lens": "nature", "prompt": "a sunny day at the lake"}
        r = suggest.suggest(db, **args)
        rows.append({"args": args, "uuids": r["uuids"]})
    write("suggest.json", {"now": now, "runs": rows})

    # This or That: the candidates next_pair draws from (random.choice is recorded, not used), for two spans
    from taste import living
    rows = []
    for days in (365, 3650):
        drawn: list = []
        living.random = types.SimpleNamespace(choice=lambda xs: (drawn.append(list(xs)), xs[0])[1], random=lambda: 0.9)
        r = living.next_pair(db, days=days)
        rows.append({"days": days, "pair": r.get("pair"), "remaining": r.get("remaining"), "done": r.get("done"),
                     "drawn": [[float(g), a, b] for g, a, b in (drawn[0] if drawn else [])]})
    living.random = random
    write("pairs.json", {"now": now, "runs": rows})
    print(f"pairs: {[r['remaining'] for r in rows]} candidates", file=sys.stderr)

    # This or That after answers: "Neither is good" (hearts), "Not this one" in a lens (not read here), "Both are
    # good", a turn-down taken back, and a "Both are good" on one photo twice (refused). Each step is recorded in order.
    def draw(d, days):
        drawn: list = []
        living.random = types.SimpleNamespace(choice=lambda xs: (drawn.append(list(xs)), xs[0])[1], random=lambda: 0.9)
        r = living.next_pair(d, days=days)
        living.random = random
        return {"days": days, "pair": r.get("pair"), "remaining": r.get("remaining"), "done": r.get("done"),
                "drawn": [[float(g), a, b] for g, a, b in (drawn[0] if drawn else [])]}

    fb = scratch_copy(snap, "feedback-scratch.sqlite")
    try:
        from taste import index as I
        fdb = I.connect(fb)
        cands = [(c[1], c[2]) for c in rows[1]["drawn"]] or [(c[1], c[2]) for c in rows[0]["drawn"]]
        used: set = set()
        free = []
        for a_, b_ in cands:
            if a_ not in used and b_ not in used:
                free.append((a_, b_)); used |= {a_, b_}
        steps = []
        def step(kind, uuids, context=None):
            steps.append({"step": kind, "uuids": uuids, "context": context})
            if kind == "reject":
                living.reject(fdb, uuids, context)
            elif kind == "undo":
                fdb.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, ?)",
                                [(u, context, now) for u in uuids])
            elif kind == "approve":
                steps[-1]["ok"] = living.approve_pair(fdb, uuids)["ok"]
        plan_steps = [("reject", 1, "hearts"), ("reject", 1, "lens:nature"), ("approve", 2, None), ("reject", 1, "hearts"),
                      ("undo", 1, "hearts"), ("approve", 1, None)]
        for (kind, n, ctx), (a_, b_) in zip(plan_steps, free):
            if kind == "undo":
                prev = steps[-1]["uuids"]          # takes back the turn-down just made
                step("undo", prev, ctx)
            elif kind == "approve" and n == 1:
                step("approve", [a_, a_])          # the same photo twice: refused, nothing written
            else:
                step(kind, [a_, b_][:n], ctx)
        write("pairs-feedback.json", {"now": now, "steps": steps, "runs": [draw(fdb, d) for d in (365, 3650)],
                                      "strength": quality.library_strength(fdb), "examples": len(quality.keeper_examples(fdb))})

        # the keeper with approved pairs: "Both are good" on more pairs, then the rank op on this copy
        more = [list(p) for p in free[len(plan_steps):len(plan_steps) + 40]]
        for p in more:
            living.approve_pair(fdb, p)
        fdb.close()
        os.environ["LIBRARY_INDEX"] = str(fb)
        summary = worker.rank()
        rdb = I.connect(fb)
        cols = "uuid, taste, taste_pct, beauty, suggest, suggest_pct, dup_group"
        ranked = [list(r) for r in rdb.execute(f"SELECT {cols} FROM assets")]
        weights = json.loads(rdb.execute("SELECT v FROM meta WHERE k = 'suggest_weights'").fetchone()[0])
        write("taste-approved.json", {"approved": more, "summary": {k: v for k, v in summary.items() if k != "duplicate_groups"},
                                      "weights": weights, "columns": cols.split(", "), "rows": ranked,
                                      "strength": quality.library_strength(rdb), "examples": len(quality.keeper_examples(rdb))})
        rdb.close()
        print(f"this-or-that answers: {len(steps)} steps, then {len(more)} pairs approved: keeper {summary['keeper']}",
              file=sys.stderr)
    finally:
        os.environ.pop("LIBRARY_INDEX", None)
        drop_scratch(snap, "feedback-scratch.sqlite")

    # Daily esoji (digest.py, daily, hearts only): today's window as it is, then the busiest days of the library as
    # first digests (no earlier one), then one whose previous digest is ten days old (the seven-day cap), on a copy
    write("digest.json", {"cases": digest_cases(db, snap, now)})
    print("digest: daily windows written", file=sys.stderr)

    # Remove a Person's face ranking (people.face_matches), for the phone's port (Core's Faces.matches): example sets
    # as photos_of makes them (up to 12 photos of just one named person, the most photographed ones first), photos
    # with faces drawn at random (one, three, five, twelve; some with two or more faces), and one with an exclude list
    write("faces.json", {"cases": face_cases(db, lib, rnd)})
    print("faces: face_matches cases written", file=sys.stderr)

    # photo quality helpers
    some = rnd.sample(lib.ids, 1000)
    write("quality.json", {"uuids": some, "best_first": [{"uuid": x["uuid"], "score": x["score"]} for x in quality.best_first(db, some)],
                           "strength": quality.library_strength(db)})

    # duplicates
    found = {k: dupes.find(db, kind=k) for k in ("duplicates", "similar")}
    write("dupes.json", found)
    print(f"dupes: {found['duplicates']['counts']}", file=sys.stderr)

    # duplicates with bursts and photo/video pairs: some sets of copies become frames of one burst (all of them, or
    # the first two of three, so a saved copy sits beside two frames), and in others one copy becomes a video
    edits: list = []
    for n, g in enumerate(found["duplicates"]["groups"][:90]):
        us = g["uuids"]
        if n % 3 == 0:
            edits += [{"uuid": u, "burst": f"fixture-burst-{n}"} for u in us]
        elif n % 3 == 1:
            edits.append({"uuid": us[-1], "kind": 1})
        else:
            edits += [{"uuid": u, "burst": f"fixture-burst-{n}"} for u in us[:2]]
    ed = scratch_copy(snap, "dupes-scratch.sqlite")
    try:
        from taste import index as I
        edb = I.connect(ed)
        for e in edits:
            if "burst" in e:
                edb.execute("UPDATE assets SET burst = ? WHERE uuid = ?", (e["burst"], e["uuid"]))
            else:
                edb.execute("UPDATE assets SET kind = ? WHERE uuid = ?", (e["kind"], e["uuid"]))
        write("dupes-edited.json", {"edits": edits, **{k: dupes.find(edb, kind=k) for k in ("duplicates", "similar")}})
        edb.close()
    finally:
        drop_scratch(snap, "dupes-scratch.sqlite")

    # the rank op on a library with no embedded photos (videos only): no scores, but near-duplicate groups still
    vo = scratch_copy(snap, "videos-scratch.sqlite")
    try:
        from taste import index as I
        vdb = I.connect(vo)
        vdb.execute("DELETE FROM embeddings WHERE uuid IN (SELECT uuid FROM assets WHERE kind = 0)")
        vdb.close()
        os.environ["LIBRARY_INDEX"] = str(vo)
        summary = worker.rank()
        vdb = I.connect(vo)
        groups = {u: g for u, g in vdb.execute("SELECT uuid, dup_group FROM assets")}
        scored = vdb.execute("SELECT COUNT(*) FROM assets WHERE taste IS NOT NULL OR suggest IS NOT NULL").fetchone()[0]
        vdb.close()
        write("rank-videos-only.json", {"summary": summary, "dup_group": groups, "scored": scored})
        print(f"videos only: {summary['duplicate_groups']}", file=sys.stderr)
    finally:
        os.environ.pop("LIBRARY_INDEX", None)
        drop_scratch(snap, "videos-scratch.sqlite")

    # the taste rank op (keeper, beauty, suggestion score, duplicate groups) writes: run it on a throwaway copy
    scratch = out / "rank-scratch.sqlite"
    shutil.copyfile(snap, scratch)
    os.environ["LIBRARY_INDEX"] = str(scratch)
    try:
        summary = worker.rank()
        rdb = sqlite3.connect(scratch)
        cols = "uuid, taste, taste_pct, beauty, suggest, suggest_pct, dup_group"
        ranked = [list(r) for r in rdb.execute(f"SELECT {cols} FROM assets")]
        weights = json.loads(rdb.execute("SELECT v FROM meta WHERE k = 'suggest_weights'").fetchone()[0])
        rdb.close()
    finally:
        for p in out.glob("rank-scratch.sqlite*"):
            p.unlink()
    write("taste.json", {"summary": {k: v for k, v in summary.items() if k != "duplicate_groups"}, "weights": weights,
                         "columns": cols.split(", "), "rows": ranked})
    print(f"taste: {summary['ranked']} photos ranked", file=sys.stderr)

    write("texts.json", TEXTS)
    write("meta.json", {"created": now, "source_bytes": a.source.stat().st_size, "seconds": round(time.time() - t0, 1)})
    for p in out.iterdir():
        p.chmod(0o600)
    print(f"done in {time.time() - t0:.0f}s: {len(TEXTS)} texts embedded, fixtures in {out}", file=sys.stderr)


if __name__ == "__main__":
    main()
