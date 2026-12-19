"""Find More Like These, and saved sets: photos you chose, used as a target for what to find.

A set is photos you picked (positives) and photos you turned down while looking (negatives). Its results are every
other photo, ranked by how much it looks like the set:
  - a small set (under SMALL_SET photos): each photo's closest match to any one photo in the set, so a mixed set
    (a dog on summits and some sunsets) finds more of both, not the blur between them;
  - a larger set: the mean of its KNN_LARGE closest matches in the set, blended with a direction learned the way
    hearts teach the keeper score (the set's mean minus the library's mean): what the set has that photos in general
    don't.
Photos like ones you turned down are pushed down (the living-album rule, living.NEGATIVE_PUSH). Apple's aesthetic
score nudges the order a little; what is in the photo leads.

A saved set is a name (the sets table) and its photos as feedback rows with context "set:N" (+1 in the set, -1 turned
down); the latest signal for a photo wins. Only signals are stored, never a trained model: results are worked out
from the photos' vectors each time. Nothing here reads or writes Photos. Hidden and deleted photos leave a set with
the rest of the feedback table (index.prune); the set's name is your words and stays until you delete it or Erase.
"""
from __future__ import annotations

import re
import time

import numpy as np

from .index import now, tx
from .living import NEGATIVE_PUSH, _feedback, negatives

SMALL_SET = 20          # below this, closest match to any one photo in the set
KNN_LARGE = 3           # at or above it, the mean of the 3 closest, so one odd photo in a big set doesn't pull in its neighbours
DIRECTION_WEIGHT = 0.5  # ...plus half a z-score of the learned direction
QUALITY_NUDGE = 0.1     # Apple's aesthetic score, a tenth of a z-score: breaks ties, never outranks the subject
ALREADY_SIM = 0.95      # this alike to a photo in the set = the same shot (a copy, a burst frame): never a result
STRONG_SIM = 0.75       # as "More Like This": closest match at least this alike counts as a strong match
MAX_RESULTS = 300
MAX_MATCHED = 1000      # a bigger set is matched against 1,000 of its photos, spread evenly (memory and speed)


def _z(x: np.ndarray) -> np.ndarray:
    x = np.asarray(x, dtype=np.float64)
    if len(x) < 2 or not np.isfinite(x).any():
        return np.zeros_like(x)
    x = np.where(np.isfinite(x), x, np.nanmedian(x))
    return (x - x.mean()) / (x.std() + 1e-9)


def _spread(idx: list[int]) -> list[int]:
    """At most MAX_MATCHED of these, evenly spaced (the same ones every time)."""
    if len(idx) <= MAX_MATCHED:
        return list(idx)
    return [idx[i] for i in np.linspace(0, len(idx) - 1, MAX_MATCHED).astype(int)]


def _nearest(mat: np.ndarray, P: np.ndarray, k: int) -> tuple[np.ndarray, np.ndarray]:
    """Every row's similarity to its closest row of P, and the mean of its k closest, a few thousand rows at a time
    so a big set never needs a library-by-set matrix in memory."""
    closest = np.empty(len(mat), dtype=np.float32)
    knn = np.empty(len(mat), dtype=np.float32)
    for a in range(0, len(mat), 4096):
        S = mat[a:a + 4096] @ P.T
        closest[a:a + 4096] = S.max(1)
        knn[a:a + 4096] = np.partition(S, -k, axis=1)[:, -k:].mean(1) if k > 1 else closest[a:a + 4096]
    return closest, knn


def set_scores(mat: np.ndarray, pos: list[int], neg: list[int] | None = None,
               quality: np.ndarray | None = None) -> tuple[np.ndarray, np.ndarray]:
    """(score, closest) for every row of `mat`: how much it looks like the photos at `pos`, pushed away from those at
    `neg`. `closest` is the plain similarity to the nearest photo in the set (for "strong" and near-copies).
    A very large set (a whole album, Select All) is matched against MAX_MATCHED of its photos, spread evenly; its
    direction uses all of them."""
    P = mat[_spread(pos)]
    k = 1 if len(pos) < SMALL_SET else min(KNN_LARGE, len(P))
    closest, knn = _nearest(mat, P, k)
    if len(pos) < SMALL_SET:
        score = _z(closest)
    else:
        d = mat[pos].mean(0) - mat.mean(0)
        d /= np.linalg.norm(d) + 1e-9
        score = _z(knn) + DIRECTION_WEIGHT * _z(mat @ d)
    if neg:
        # only photos more like a turned-down one than usual are pushed: being unlike it earns nothing
        score = score - NEGATIVE_PUSH * np.maximum(_z(_nearest(mat, mat[_spread(neg)], 1)[0]), 0)
    if quality is not None and np.isfinite(quality).any():
        score = score + QUALITY_NUDGE * _z(quality)
    return score, closest


def _clean(uuids) -> list[str]:
    return list(dict.fromkeys(u for u in (uuids or []) if isinstance(u, str) and u))


def more_like(lib, positives: list[str], negatives_: list[str] | None = None, limit: int = MAX_RESULTS) -> dict:
    """Photos like these, best first: never the set's own photos, the ones turned down, or near-copies of either
    (same near-duplicate group, or 0.95 alike); one per near-duplicate group. Videos find videos when the set has
    videos, photos find photos."""
    t0 = time.time()
    pos_u, neg_u = _clean(positives), _clean(negatives_)
    neg_u = [u for u in neg_u if u not in set(pos_u)]
    pos = [lib.pos[u] for u in pos_u if u in lib.pos]
    neg = [lib.pos[u] for u in neg_u if u in lib.pos]
    if not pos:
        return {"uuids": [], "count": 0, "strong": 0, "error": "These photos aren't understood yet. Try again once indexing gets to them."}
    score, closest = set_scores(lib.mat, pos, neg, lib.quality)
    ok = np.isin(lib.kind, np.unique(lib.kind[pos])) & (closest < ALREADY_SIM)
    ok[pos + neg] = False
    taken = {d for d in lib.dup[pos + neg].tolist() if d >= 0}
    out, strong = [], 0
    for j in np.argsort(-score):
        if not ok[j]:
            continue
        d = lib.dup[j]
        if d >= 0:
            if d in taken:
                continue
            taken.add(d)
        out.append(lib.ids[j])
        strong += int(closest[j] >= STRONG_SIM)
        if len(out) >= limit:
            break
    return {"uuids": out, "count": len(out), "strong": strong, "set": len(pos), "turned_down": len(neg),
            "seconds": round(time.time() - t0, 3)}


# ---- saved sets ---------------------------------------------------------------------------------

def context(set_id: int) -> str:
    return f"set:{int(set_id)}"


def members(db, set_id: int) -> tuple[list[str], list[str]]:
    """(in the set, turned down), each in the order they were added; the latest signal for a photo wins."""
    pos, neg = _feedback(db, context(set_id))
    order = [u for u, in db.execute("SELECT uuid FROM feedback WHERE context = ? ORDER BY id", (context(set_id),))]
    first = {u: i for i, u in reversed(list(enumerate(order)))}
    return sorted(pos, key=first.get), sorted(neg, key=first.get)


def list_sets(db) -> list[dict]:
    out = []
    for r in db.execute("SELECT id, name, created FROM sets ORDER BY name COLLATE NOCASE"):
        pos, _ = _feedback(db, context(r["id"]))
        out.append({"id": r["id"], "name": r["name"], "count": len(pos), "created": r["created"]})
    return out


def create(db, name: str, positives: list[str], negatives_: list[str] | None = None) -> dict:
    """Save photos (and the ones turned down while looking) as a named set."""
    name = " ".join(str(name or "").split())[:120]
    pos = _clean(positives)
    if not name or not pos:
        return {"error": "A set needs a name and at least one photo."}
    neg = [u for u in _clean(negatives_) if u not in set(pos)]
    t = now()
    with tx(db):
        sid = int(db.execute("INSERT INTO sets(name, created) VALUES (?, ?)", (name, t)).lastrowid)
        db.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, ?, ?)",
                       [(u, context(sid), 1, t) for u in pos] + [(u, context(sid), -1, t) for u in neg])
    return {"set": sid, "name": name, "count": len(pos)}


def rename(db, set_id: int, name: str) -> dict:
    name = " ".join(str(name or "").split())[:120]
    if not name:
        return {"error": "A set needs a name."}
    db.execute("UPDATE sets SET name = ? WHERE id = ?", (name, int(set_id)))
    return {"ok": True}


def delete(db, set_id: int) -> dict:
    """The set and everything it learned (its feedback rows). Photos are untouched."""
    with tx(db):
        n = db.execute("DELETE FROM feedback WHERE context = ?", (context(set_id),)).rowcount
        db.execute("DELETE FROM sets WHERE id = ?", (int(set_id),))
    return {"ok": True, "forgot": n}


def teach(db, set_id: int, uuids: list[str], signal: int) -> dict:
    """Thumbs up (+1, into the set) or down (-1, turned down) on results of a saved set."""
    if not db.execute("SELECT 1 FROM sets WHERE id = ?", (int(set_id),)).fetchone():
        return {"error": "That set was deleted."}
    s = 1 if signal > 0 else -1
    t = now()
    db.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, ?, ?)",
                   [(u, context(set_id), s, t) for u in _clean(uuids)])
    return {"ok": True}


def more_like_saved(db, lib, set_id: int, limit: int = MAX_RESULTS) -> dict:
    pos, neg = members(db, set_id)
    out = more_like(lib, pos, neg, limit)
    out["members"] = pos
    return out


def find_by_name(db, name: str) -> dict | None:
    """A saved set by name: exact (ignoring case), then the only one that starts with or contains the words."""
    want = " ".join(str(name or "").lower().split())
    want = re.sub(r"^(my|the|our) |\s+set$", "", want).strip("“”\"' ")
    if not want:
        return None
    sets = list_sets(db)
    exact = [s for s in sets if s["name"].lower() == want]
    if exact:
        return exact[0]
    for test in (lambda n: n.startswith(want), lambda n: want in n):
        hits = [s for s in sets if test(s["name"].lower())]
        if len(hits) == 1:
            return hits[0]
    return None


# ---- Suggested Hearts, based on a set or an album -------------------------------------------------

def suggest_like(db, lib, positives: list[str] | None = None, set_id: int | None = None, days: int = 183,
                 per_moment: int = 2, keep_fraction: float = 0.5, limit: int = 600) -> dict:
    """Suggested Hearts ranked by how much each recent photo looks like a set or an album (its photos are
    `positives`), instead of by the keeper score your hearts teach. Same shape as suggest.suggest: recent photos you
    haven't hearted, at most `per_moment` per moment and one per near-duplicate group, the top `keep_fraction`.
    Never a photo already in the set or album, one you said "Not this one" to, or a near-identical shot of one you
    hearted in the same moment (suggest.near_favorites)."""
    neg_u: list[str] = []
    if set_id is not None:
        positives, neg_u = members(db, set_id)
    pos_u = _clean(positives)
    pos = [lib.pos[u] for u in pos_u if u in lib.pos]
    if not pos:
        return {"uuids": [], "count": 0, "error": "esoji hasn't understood any of these photos yet."}
    neg = [lib.pos[u] for u in neg_u if u in lib.pos]
    since = time.time() - days * 86400
    score, closest = set_scores(lib.mat, pos, neg, lib.quality)
    ok = (lib.kind == 0) & (lib.favorite == 0) & (lib.created >= since) & (closest < ALREADY_SIM)
    ok[pos + neg] = False
    lenses = [c for (c,) in db.execute("SELECT DISTINCT context FROM feedback WHERE context LIKE 'lens:%'")]
    never = negatives(db, ["hearts", *lenses])
    cand = [j for j in np.flatnonzero(ok) if lib.ids[j] not in never]
    if not cand:
        return {"uuids": [], "count": 0}
    moment = {}
    ids = [lib.ids[j] for j in cand]
    for i in range(0, len(ids), 900):
        c = ids[i:i + 900]
        moment.update(db.execute(f"SELECT uuid, moment FROM assets WHERE uuid IN ({','.join('?' * len(c))})", c).fetchall())
    taken = {d for d in lib.dup[pos].tolist() if d >= 0}
    from .suggest import near_favorites
    covered = near_favorites(db, [(lib.ids[j], moment.get(lib.ids[j]), int(lib.dup[j]) if lib.dup[j] >= 0 else None) for j in cand])
    per: dict = {}
    picked = []
    for j in sorted(cand, key=lambda j: -score[j]):
        d, m = lib.dup[j], moment.get(lib.ids[j])
        if (d >= 0 and d in taken) or lib.ids[j] in covered:
            continue
        if per.get(m, 0) >= per_moment:
            continue
        if d >= 0:
            taken.add(d)
        per[m] = per.get(m, 0) + 1
        picked.append(lib.ids[j])
    cut = max(1, int(len(picked) * keep_fraction)) if keep_fraction < 1 else len(picked)
    picked = picked[:min(cut, limit)]
    return {"uuids": picked, "count": len(picked)}


def handle(db, lib_fn, action: str, **kw) -> dict:
    """The worker's "sets" op. lib_fn() gives the in-memory library (loaded only when needed)."""
    if action == "like":
        return more_like(lib_fn(), kw.get("positives") or [], kw.get("negatives") or [], int(kw.get("limit") or MAX_RESULTS))
    if action == "like_saved":
        return more_like_saved(db, lib_fn(), int(kw["set"]), int(kw.get("limit") or MAX_RESULTS))
    if action == "list":
        return {"sets": list_sets(db)}
    if action == "create":
        return create(db, kw.get("name", ""), kw.get("positives") or [], kw.get("negatives") or [])
    if action == "rename":
        return rename(db, int(kw["set"]), kw.get("name", ""))
    if action == "delete":
        return delete(db, int(kw["set"]))
    if action == "teach":
        return teach(db, int(kw["set"]), kw.get("uuids") or [], int(kw.get("signal") or 0))
    if action == "suggest":
        sid = kw.get("set")
        return suggest_like(db, lib_fn(), kw.get("positives"), int(sid) if sid is not None else None)
    return {"error": f"unknown sets action {action}"}
