"""Living albums, corrections and this-or-that: the parts of esoji that learn from what you keep and reject.

Living album = a saved search (rules table) tied to an album in Photos. When new photos match, a proposed plan
"New for <album>" appears for review; nothing is added to Photos until you press Add in the app.
Every review teaches: kept photos become positives and unticked ones negatives for that album (feedback table),
and the album's ranking moves toward the positives and away from the negatives (Rocchio-style).

This-or-that: two near-identical shots side by side; your pick becomes a (winner, loser) pair that the keeper
score learns from. Approving both records two keeper examples in feedback.
"""
from __future__ import annotations

import json
import random
import sqlite3
import time

import numpy as np

from .index import load_vectors, now, tx

# How strongly an album's own history steers it. Each is a weight on a z-scored similarity.
POSITIVE_PULL = 0.6
NEGATIVE_PUSH = 0.8
MAX_NEW = 120


def ensure_columns(db: sqlite3.Connection) -> None:
    have = {r[1] for r in db.execute("PRAGMA table_info(plans)")}
    if "rule_id" not in have:
        db.execute("ALTER TABLE plans ADD COLUMN rule_id INTEGER")
    if "search" not in have:
        db.execute("ALTER TABLE plans ADD COLUMN search TEXT")


def create_rule(db, title: str, plan: dict, album_local_id: str | None = None) -> int:
    from .searcheval.engine import normalize
    cur = db.execute("INSERT INTO rules(title, plan, album_local_id, created) VALUES (?, ?, ?, ?)",
                     (title.strip(), json.dumps(plan if plan.get("like_album") else normalize(plan)), album_local_id, now()))
    return int(cur.lastrowid)


def members(db, rule_id: int) -> set[str]:
    """Photos already in the album: items of this rule's applied plans that you kept."""
    out = set()
    for items, in db.execute("SELECT items FROM plans WHERE rule_id = ? AND status = 'applied'", (rule_id,)):
        out |= {i["uuid"] for i in json.loads(items)}
    rejected = {r[0] for r in db.execute("SELECT uuid FROM feedback WHERE context = ? AND signal < 0", (f"rule:{rule_id}",))}
    return out - rejected


def _feedback(db, context: str) -> tuple[set[str], set[str]]:
    pos, neg = set(), set()
    for u, s in db.execute("SELECT uuid, signal FROM feedback WHERE context = ? ORDER BY id", (context,)):
        (pos if s > 0 else neg).add(u)
        (neg if s > 0 else pos).discard(u)
    return pos, neg


def _z(x):
    x = np.asarray(x, dtype=np.float64)
    return (x - x.mean()) / (x.std() + 1e-9) if len(x) > 1 else np.zeros_like(x)


def refresh(db, lib, rule_id: int) -> dict:
    """Find new matches for one living album and write (or update) its pending review plan."""
    from .searcheval.engine import rank
    r = db.execute("SELECT * FROM rules WHERE id = ?", (rule_id,)).fetchone()
    if not r or r["status"] != "active":
        return {"rule": rule_id, "new": 0}
    plan = json.loads(r["plan"])
    if plan.get("like_album"):
        return {"rule": rule_id, "new": 0, "skipped": "suggested from the album's photos by the app"}
    got = rank(lib, plan, k=800, captions=True)
    have = members(db, rule_id)
    pos, neg = _feedback(db, f"rule:{rule_id}")
    pos |= have
    pending = db.execute("SELECT id FROM plans WHERE rule_id = ? AND status = 'proposed' ORDER BY id DESC LIMIT 1",
                         (rule_id,)).fetchone()
    # strong matches only, or the top of a pure filter; never something you already rejected
    cands = [u for u in got.ids[:max(got.strong, 0)] if u not in have and u not in neg]
    if not cands:
        db.execute("UPDATE rules SET last_checked = ? WHERE id = ?", (now(), rule_id))
        return {"rule": rule_id, "new": 0}
    # steer by what you kept and rejected for this album
    ids, mat = load_vectors(db, cands)
    score = -np.arange(len(ids), dtype=np.float64) / max(len(ids), 1) * 2      # keep the engine's order as the base
    if pos:
        _, pm = load_vectors(db, list(pos))
        if len(pm):
            score += POSITIVE_PULL * _z(mat @ pm.mean(0))
    if neg:
        _, nm = load_vectors(db, list(neg))
        if len(nm):
            score -= NEGATIVE_PUSH * _z((mat @ nm.T).max(1))
    order = [ids[i] for i in np.argsort(-score)][:MAX_NEW]
    # one per near-duplicate group
    dup = {u: d for u, d in db.execute(f"SELECT uuid, dup_group FROM assets WHERE uuid IN ({','.join('?' * len(order))})", order)}
    seen, picks = set(), []
    for u in order:
        d = dup.get(u)
        if d is not None and d in seen:
            continue
        seen.add(d); picks.append(u)
    items = [{"uuid": u, "confidence": round(max(0.3, 1 - i / max(len(picks), 1) * 0.6), 2),
              "reason": f"Matches “{r['title']}”" + (" and looks like photos you kept there" if pos else "")}
             for i, u in enumerate(picks)]
    title = f"New for {r['title']}"
    summary = (f"New photos that match your living album “{r['title']}”. Untick any that don't belong; "
               f"esoji learns from what you untick.")
    if pending:
        db.execute("UPDATE plans SET items = ?, summary = ?, title = ? WHERE id = ?", (json.dumps(items), summary, title, pending[0]))
        pid = pending[0]
    else:
        pid = db.execute("INSERT INTO plans(kind, title, items, left_out, summary, created, rule_id, search) "
                         "VALUES ('album', ?, ?, '[]', ?, ?, ?, ?)",
                         (title, json.dumps(items), summary, now(), rule_id, r["plan"])).lastrowid
    db.execute("UPDATE rules SET last_checked = ? WHERE id = ?", (now(), rule_id))
    return {"rule": rule_id, "new": len(picks), "plan": pid}


def refresh_all(db, lib) -> list[dict]:
    ensure_columns(db)
    return [refresh(db, lib, r[0]) for r in db.execute("SELECT id FROM rules WHERE status = 'active'").fetchall()]


def record_review(db, plan_id: int, kept: list[str], rejected: list[str]) -> dict:
    """After Apply: what you kept and unticked in a plan teaches the album (or the suggestions) it came from."""
    p = db.execute("SELECT kind, rule_id, title FROM plans WHERE id = ?", (plan_id,)).fetchone()
    if not p:
        return {"ok": False}
    ctx = f"rule:{p['rule_id']}" if p["rule_id"] else ("hearts" if p["kind"] == "hearts" else f"plan:{plan_id}")
    t = now()
    with tx(db):
        db.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, ?, ?)",
                       [(u, ctx, 1, t) for u in kept] + [(u, ctx, -1, t) for u in rejected])
    return {"ok": True, "context": ctx, "kept": len(kept), "rejected": len(rejected)}


def reject(db, uuids: list[str], context: str) -> dict:
    """"Not this one" on a suggestion (context 'hearts', 'lens:nature', 'rule:3')."""
    t = now()
    with tx(db):
        db.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, -1, ?)",
                       [(u, context, t) for u in uuids])
    return {"ok": True, "rejected": len(uuids)}


def negatives(db, contexts: list[str]) -> set[str]:
    q = ",".join("?" * len(contexts))
    pos, neg = set(), set()
    for u, s in db.execute(f"SELECT uuid, signal FROM feedback WHERE context IN ({q}) ORDER BY id", contexts):
        (neg if s < 0 else pos).add(u)
        (pos if s < 0 else neg).discard(u)
    return neg


# ---- this or that ---------------------------------------------------------------------------

PAIR_APPROVAL = "this-or-that"


def approved_pair_photos(db) -> set[str]:
    return {r[0] for r in db.execute("SELECT DISTINCT uuid FROM feedback WHERE context = ? AND signal = 1",
                                    (PAIR_APPROVAL,))}


def approve_pair(db, uuids: list[str]) -> dict:
    if len(uuids) != 2 or uuids[0] == uuids[1]:
        return {"ok": False, "error": "Expected two different photos"}
    t = now()
    with tx(db):
        db.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, ?)",
                       [(u, PAIR_APPROVAL, t) for u in uuids])
    return {"ok": True}


def next_pair(db, days: int = 365) -> dict:
    """Two near-identical shots you haven't compared: same near-duplicate group (or same moment, a minute apart),
    neither hearted, closest keeper scores first (where your pick teaches the most). With too few hearts for a keeper
    score yet, the suggestion score stands in, so a new library can start teaching esoji here."""
    since = time.time() - days * 86400
    done = {(w, l) for w, l in db.execute("SELECT winner, loser FROM pairs")}
    seen = {u for pair in done for u in pair} | negatives(db, ["hearts"]) | approved_pair_photos(db)
    # photos with no near-duplicate group are left out: they would all be compared with each other
    rows = db.execute("""SELECT uuid, dup_group, moment, created, COALESCE(taste, suggest) AS taste FROM assets
                         WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0 AND created >= ?
                           AND COALESCE(taste, suggest) IS NOT NULL AND dup_group IS NOT NULL
                         ORDER BY dup_group, created""", (since,)).fetchall()
    groups: dict = {}
    for r in rows:
        if r["uuid"] in seen:
            continue
        groups.setdefault(r["dup_group"], []).append(r)
    cands = []
    for g in groups.values():
        if len(g) >= 2:
            g = sorted(g, key=lambda r: r["taste"])
            for a, b in zip(g, g[1:]):
                cands.append((abs(a["taste"] - b["taste"]), a["uuid"], b["uuid"]))
    if not cands:
        return {"pair": None}
    cands.sort()
    gap, a, b = random.choice(cands[:40])
    if random.random() < 0.5:
        a, b = b, a
    return {"pair": [a, b], "remaining": len(cands), "done": len(done)}


def record_pair(db, winner: str, loser: str) -> dict:
    db.execute("INSERT INTO pairs(winner, loser, created) VALUES (?, ?, ?)", (winner, loser, now()))
    n = db.execute("SELECT COUNT(*) FROM pairs").fetchone()[0]
    return {"ok": True, "pairs": n}


def pair_diffs(db, ids: list[str], mat: np.ndarray) -> list[np.ndarray]:
    pos = {u: i for i, u in enumerate(ids)}
    return [mat[pos[w]] - mat[pos[l]] for w, l in db.execute("SELECT winner, loser FROM pairs") if w in pos and l in pos]


# ---- suggestions for an album you already have ----------------------------------------------------

LIKE_K = 5               # a candidate's score: mean similarity to its 5 closest photos in the album
LIKE_PERCENTILE = 35     # bar: as close as the album's own 35th-percentile photo is to the rest (tested Oct 31 on a dog-at-the-beach album)
PERSON_SHARE = 0.7       # if this share of the album has a person in it, suggestions must too
MAX_ADD = 200
ALREADY_SIM = 0.95       # this alike to a photo in the album = the same shot (copy, burst frame, retake): never suggested
SAME_MOMENT_SIM = 0.88   # another take from a moment the album already has, this alike: skipped


def suggest_for_album(db, lib, album_id: str, title: str, members: list[str] | None = None,
                      description: str | None = None) -> dict:
    """Photos that belong in an existing album: they look like its photos (nearest neighbours), at least as much as
    the album's own photos look like each other. Writes (or refreshes) a review plan tied to the album, so Apply
    adds them to it. The album becomes a living album: new photos are suggested as they arrive."""
    title = title.strip()
    import json as _j
    ensure_columns(db)
    if members is None:
        members = [r[0] for r in db.execute("SELECT uuid FROM album_members WHERE album_id = ?", (album_id,))]
    rule0 = album_rule(db, album_id)
    if description is None and rule0:
        description = _j.loads(rule0["plan"]).get("description")
    pos = [lib.pos[u] for u in members if u in lib.pos]
    if len(pos) < 3:
        return {"error": "esoji needs at least 3 photos of this album indexed to suggest more", "count": 0}
    M = lib.mat[pos]
    k = min(LIKE_K, len(pos) - 1)
    # the album's own consistency sets the bar
    inner = M @ M.T
    np.fill_diagonal(inner, -np.inf)
    own = np.sort(inner, axis=1)[:, -k:].mean(1)
    bar = float(np.percentile(own, LIKE_PERCENTILE))
    # everyone else
    S = lib.mat @ M.T
    score = np.sort(S, axis=1)[:, -k:].mean(1)
    if description:
        # your words steer which kind of "like these" counts: the bar stays the album's own, the order blends both
        from .searcheval.engine import embed_text
        tq = lib.mat @ embed_text(description)
        order_score = _z(score) + 0.7 * _z(tq)
    else:
        order_score = score
    mask = np.ones(len(lib.ids), dtype=bool)
    mask[pos] = False
    kinds = set(lib.kind[pos].tolist())
    mask &= np.isin(lib.kind, list(kinds))
    who = {}
    for i in pos:
        for p in (lib.people[i] or "").split("|"):
            if p:
                who[p] = who.get(p, 0) + 1
    must = [p for p, n in who.items() if n / len(pos) >= PERSON_SHARE]
    for p in must:
        mask &= np.array([p in (x or "").split("|") for x in lib.people])
    # the rule that ties this album to its suggestions (one per album)
    r = db.execute("SELECT id FROM rules WHERE album_local_id = ? AND status != 'deleted'", (album_id,)).fetchone()
    rid = r[0] if r else create_rule(db, title, {"like_album": True, "description": description}, album_local_id=album_id)
    if r:
        db.execute("UPDATE rules SET title = ? WHERE id = ?", (title, rid))
    _, neg = _feedback(db, f"rule:{rid}")
    member_dups = {lib.dup[i] for i in pos}
    # Not the same shot again: skip copies and near-copies of a photo already in the album, and other takes from a
    # moment the album already has (an album usually holds one pick per moment). Measured on a real 231-photo album
    # (Oct 31): 23 of 200 suggestions were >= 0.95 alike to an album photo; kNN favours an album photo's neighbours.
    closest = S.max(1)
    moment = {r[0]: r[1] for r in db.execute("SELECT uuid, moment FROM assets")}
    member_moments = {moment.get(lib.ids[i]) for i in pos} - {None}
    cand = np.flatnonzero(mask & (score >= bar) & (closest < ALREADY_SIM))
    cand = cand[np.argsort(-order_score[cand])]
    picks, seen, moments_used, skipped = [], set(member_dups), set(), 0
    for i in cand:
        u = lib.ids[i]
        m = moment.get(u)
        if u in neg or (lib.dup[i] in seen and lib.dup[i] >= 0):
            continue
        if m is not None and ((m in member_moments and closest[i] >= SAME_MOMENT_SIM) or m in moments_used):
            skipped += 1
            continue
        seen.add(lib.dup[i]); picks.append(i)
        if m is not None:
            moments_used.add(m)
        if len(picks) >= MAX_ADD:
            break
    pending = db.execute("SELECT id FROM plans WHERE rule_id = ? AND status = 'proposed' ORDER BY id DESC LIMIT 1", (rid,)).fetchone()
    db.execute("UPDATE rules SET last_checked = ? WHERE id = ?", (now(), rid))
    if not picks:
        if pending:
            db.execute("UPDATE plans SET status = 'discarded' WHERE id = ?", (pending[0],))
        return {"count": 0, "rule": rid, "bar": bar, "people": must}
    lo, hi = float(order_score[picks[-1]]), float(order_score[picks[0]])
    items = [{"uuid": lib.ids[i], "confidence": round(0.4 + 0.6 * (float(order_score[i]) - lo) / max(hi - lo, 1e-6), 2),
              "reason": f"Looks like the photos in “{title}”" + (f" and has {', '.join(must)} in it" if must else "")}
             for i in picks]
    summary = (f"Photos that look like the ones already in “{title}”"
               + (f", all with {', '.join(must)}" if must else "") + ". Untick any that don't belong; esoji learns from it.")
    copies = int((mask & (score >= bar) & (closest >= ALREADY_SIM)).sum())
    left_out = _j.dumps([x for x in [
        {"reason": "copies or near-copies of photos already in the album", "count": copies} if copies else None,
        {"reason": "other takes from moments the album already has, or a second pick from the same moment", "count": skipped} if skipped else None,
    ] if x])
    if pending:
        db.execute("UPDATE plans SET items = ?, summary = ?, title = ?, left_out = ? WHERE id = ?", (_j.dumps(items), summary, f"Add to {title}", left_out, pending[0]))
        pid = pending[0]
    else:
        pid = db.execute("INSERT INTO plans(kind, title, items, left_out, summary, created, rule_id, search) VALUES ('album', ?, ?, ?, ?, ?, ?, ?)",
                         (f"Add to {title}", _j.dumps(items), left_out, summary, now(), rid, _j.dumps({"like_album": True}))).lastrowid
    return {"count": len(picks), "plan": pid, "rule": rid, "bar": round(bar, 3), "people": must,
            "skipped_copies": int((mask & (score >= bar) & (closest >= ALREADY_SIM)).sum()), "skipped_same_moment": skipped}


# ---- album context: what an album is about ---------------------------------------------------------

def snapshot_album(db, album_id: str, title: str, members: list[str]) -> dict:
    title = title.strip()
    from .index import tx
    with tx(db):
        db.execute("DELETE FROM album_members WHERE album_id = ?", (album_id,))
        db.executemany("INSERT OR IGNORE INTO album_members(album_id, uuid) VALUES (?, ?)", [(album_id, u) for u in members])
    return {"ok": True, "members": len(members)}


def album_rule(db, album_id: str):
    return db.execute("SELECT * FROM rules WHERE album_local_id = ? AND status != 'deleted' ORDER BY id DESC LIMIT 1", (album_id,)).fetchone()


def album_context(db, lib, album_id: str, title: str | None = None) -> dict:
    """What the album is about, inferred from its photos' metadata (people, the scene words that set it apart from
    the rest of the library, places, years), plus the description you gave it, if any."""
    from .albums import clean_place
    members = [r[0] for r in db.execute("SELECT uuid FROM album_members WHERE album_id = ?", (album_id,))]
    pos = [lib.pos[u] for u in members if u in lib.pos]
    rule = album_rule(db, album_id)
    saved = json.loads(rule["plan"]).get("description") if rule else None
    if not pos:
        return {"album_id": album_id, "title": title, "photos": len(members), "inferred": None, "description": saved}
    n, N = len(pos), len(lib.ids)
    people, places, labels = {}, {}, {}
    for i in pos:
        for p in (lib.people[i] or "").split("|"):
            if p:
                people[p] = people.get(p, 0) + 1
        for p in set(clean_place(x) for x in (lib.places[i] or "").split("|")[:3] if x):
            places[p] = places.get(p, 0) + 1
    meta = {r[0]: r[1] for r in db.execute(f"SELECT uuid, labels FROM assets WHERE uuid IN ({','.join('?' * len(members))})", members)}
    for u in members:
        for w in set((meta.get(u) or "").split(" ")):
            if w:
                labels[w] = labels.get(w, 0) + 1
    def lift(w, c):
        from .searcheval.engine import stem
        L = len(lib.postings.get(stem(w), [])) or 1
        return (c / n) / (L / N)
    names = {x.lower() for p in people for x in p.split()}
    filler = {"activity", "pack", "outdoor", "land", "sky", "plant", "animal", "mammal", "people", "adult", "person",
              "structure", "material", "water", "body", "liquid", "canine", "vehicle", "machine"}
    words = sorted([(lift(w, c) * (c / n), w) for w, c in labels.items()
                    if c / n >= 0.15 and w.lower() not in names and w.lower() not in filler], reverse=True)[:5]
    who = [p for p, c in sorted(people.items(), key=lambda x: -x[1]) if c / n >= 0.3]
    where = [p for p, c in sorted(places.items(), key=lambda x: -x[1]) if c / n >= 0.1 and len(p) > 2][:3]
    years = sorted({__import__("datetime").datetime.fromtimestamp(lib.created[i]).year for i in pos})
    span = f"{years[0]}–{years[-1]}" if years and years[0] != years[-1] else (str(years[0]) if years else "")
    parts = [", ".join(who), ", ".join(w for _, w in words), ", ".join(where), span]
    return {"album_id": album_id, "title": title or (rule["title"] if rule else None), "photos": len(members),
            "indexed": n, "people": who, "scenes": [w for _, w in words], "places": where, "years": span,
            "inferred": " · ".join(p for p in parts if p), "description": saved}


def describe_album(db, album_id: str, title: str, description: str) -> dict:
    """Save what belongs in this album, in your words. Used with the album's photos for every suggestion."""
    title = title.strip()
    rule = album_rule(db, album_id)
    if rule:
        plan = json.loads(rule["plan"]); plan["description"] = description.strip() or None
        db.execute("UPDATE rules SET plan = ?, title = ? WHERE id = ?", (json.dumps(plan), title, rule["id"]))
        return {"rule": rule["id"]}
    rid = create_rule(db, title, {"like_album": True, "description": description.strip() or None}, album_local_id=album_id)
    return {"rule": rid}


SUGGEST_PROMPT = """Write one short line (8 to 16 words) describing what belongs in a personal photo album, so a
photo search can find more photos for it. Use plain words, no quotes, no dates unless they matter.
You only get metadata, never photos. The owner is "{owner}"; their dog, if any, is "{pet}".
Album title: {title}
People in most photos: {people}
Scene words that set it apart: {scenes}
Main places: {places}
Years: {years}
Line:"""


def suggested_description(db, ctx: dict, owner: str = "the owner", pet: str = "their dog") -> str | None:
    """A ready-to-accept description for the album (Tab in the app). Claude writes it from metadata only when the
    user turned Claude on (cloud.py), without people's names unless they allowed those too; cached per album and
    size; a plain rule on this Mac otherwise."""
    from . import cloud
    if not ctx.get("inferred"):
        return None
    names = cloud.names_allowed()
    # one cached line per name choice: a line written with names is never shown or reused once names are off
    key = f"album_suggestion:{ctx['album_id']}:{ctx.get('photos')}:{'names' if names else 'no-names'}"
    hit = db.execute("SELECT v FROM meta WHERE k = ?", (key,)).fetchone()
    if hit:
        return hit[0]
    text = None
    if not names:
        owner, pet = "the owner", "their dog"
    out = cloud.run_assistant(SUGGEST_PROMPT.format(
        owner=owner, pet=pet, title=ctx.get("title") or "untitled",
        people=(", ".join(ctx.get("people") or []) or "none named") if names else "not shared",
        scenes=", ".join(ctx.get("scenes") or []), places=", ".join(ctx.get("places") or []) or "various",
        years=ctx.get("years") or ""), purpose="album description", tier="fast", timeout=60)
    if out:
        text = (out.get("result") or "").strip().strip('"').split("\n")[0][:160] or None
    if not text:   # the rule is instant, so only Claude's lines are cached (turning Claude on later still helps)
        who = " and ".join(p.split()[0] for p in ctx.get("people") or [])   # local only: shown on this Mac
        what = ", ".join(w.lower() for w in (ctx.get("scenes") or [])[:4])
        return f"{who + ': ' if who else ''}{what}" + (f" in {', '.join(ctx['places'][:2])}" if ctx.get("places") else "")
    db.execute("INSERT OR REPLACE INTO meta(k, v) VALUES (?, ?)", (key, text))
    return text


# ---- refining a set of suggestions in place ------------------------------------------------------

REFINE_MARGIN = 0.06   # within a set already about one thing, a lower bar than search's 0.10 (Oct 31: "van" caught 40 of the
                       # 41 photos Apple labels as vehicles at 0.06, 29 at 0.10; "the van" caught none at 0.10)


def refine(db, lib, uuids: list[str], text: str) -> dict:
    """Which of these photos match `text` ("cars", "Biscuit", "people", "Big Sur")? The app removes them, or keeps
    only them. People and places use Photos' own names; the rest the picture (vs. a generic photo), captions,
    text in the photo and Apple's labels. Returns {"hits": [...]} in the given order."""
    from .searcheval.engine import embed_text, generic_vec
    from .searcheval.understand import quick_plan
    plan = quick_plan(lib, text)
    idx = [lib.pos[u] for u in uuids if u in lib.pos]
    if not idx:
        return {"hits": [], "plan": plan}
    hit = np.zeros(len(idx), dtype=bool)
    from .searcheval.engine import named
    for name in plan.get("people") or []:
        hit |= np.array([named(name, lib.people[i]) for i in idx])
    if plan.get("places"):
        pm = lib.place_mask(plan["places"])
        hit |= pm[idx]
    words = plan.get("words") or []
    looks = plan.get("text") or (text if not plan.get("people") and not plan.get("places") else None)
    if looks:   # "the van" scores differently from "van": drop articles and filler
        import re as _re
        looks = _re.sub(r"\b(the|a|an|ones?|photos?|pictures?|shots?|with|that|have|has|of|in|any)\b", " ", looks.lower())
        looks = " ".join(looks.split()) or None
    if looks:
        if lib.generic_sim is None:
            lib.generic_sim = lib.mat @ generic_vec()
        sims = lib.mat[idx] @ embed_text(looks)
        hit |= (sims - lib.generic_sim[idx]) >= REFINE_MARGIN
    if words:
        hit |= lib.coverage(words)[idx] >= 0.999
    present = [lib.ids[i] for i in idx]
    return {"hits": [u for u, h in zip(present, hit) if h], "plan": plan}


def album_filters(db, album_id: str, add: dict | None = None, remove_id: str | None = None) -> dict:
    """The refinements you kept for an album ({"id", "mode": "remove"|"only", "what", "kind": "frame"|"content"}),
    re-applied to every new set of suggestions."""
    rule = album_rule(db, album_id)
    if not rule:
        return {"filters": []}
    plan = json.loads(rule["plan"])
    fs = plan.get("filters") or []
    if add:
        fs.append(add)
    if remove_id:
        fs = [f for f in fs if f.get("id") != remove_id]
    if add or remove_id:
        plan["filters"] = fs
        db.execute("UPDATE rules SET plan = ? WHERE id = ?", (json.dumps(plan), rule["id"]))
    return {"filters": fs}
