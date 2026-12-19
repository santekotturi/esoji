"""Remove a Person: everyone in the library, and all the photos of one of them, sorted so you can decide.

Named people come from the index's People names. Someone without a name: describe them, tick a few photos they
are in, and esoji ranks every face it found by how closely it matches theirs (faces: Apple Vision, on this Mac).
Nothing here changes Photos: hiding and deleting are buttons in the app, deleting only after your mouse click.
"""
from __future__ import annotations

import numpy as np

from .searcheval.engine import Library, rank

PERSON_WORDS = ("people", "person", "adult", "child", "selfie", "portrait", "man", "woman", "face", "baby", "teen")


def _names(s: str) -> list[str]:
    return [p for p in (s or "").split("|") if p]


def everyone(db, lib: Library) -> dict:
    """[{name, count, cover}] most photographed first; you (the owner) are left out."""
    out = []
    for name, n in sorted(lib.person_names.items(), key=lambda x: -x[1]):
        if name == lib.owner:
            continue
        # cover: a photo of just them, the best-looking one
        solo = [i for i, p in enumerate(lib.people) if _names(p) == [name]]
        pool = solo or [i for i, p in enumerate(lib.people) if name in _names(p)]
        if not pool:
            continue
        best = max(pool, key=lambda i: (lib.quality[i] if np.isfinite(lib.quality[i]) else 0))
        out.append({"name": name, "count": int(n), "cover": lib.ids[best], "pet": name == lib.pet})
    return {"people": out, "owner": lib.owner}


def photos_of(db, lib: Library, name: str) -> dict:
    """All photos and videos with `name`, newest first: just them, them with you, and group photos."""
    alone, with_you, group = [], [], []
    order = np.argsort(-lib.created)
    for i in order:
        ns = _names(lib.people[i])
        if name not in ns:
            continue
        others = [x for x in ns if x != name]
        if not others:
            alone.append(lib.ids[i])
        elif others == [lib.owner]:
            with_you.append(lib.ids[i])
        else:
            group.append(lib.ids[i])
    # untagged photos whose faces match their tagged ones best (examples: up to 12 photos of just them)
    maybe = []
    if alone:
        m = face_matches(db, lib, alone[:12], limit=120, exclude=alone + with_you + group)
        maybe = m["uuids"][min(12, len(alone)):][:60]
    return {"name": name, "alone": alone, "with_you": with_you, "group": group, "maybe": maybe}


_faces: dict = {}


def _face_index(db):
    """(uuids, face idx, areas, [F,768] unit vectors) for every face found, cached until the count changes."""
    # only faces of photos still in the index (hidden or deleted photos' faces are pruned, and never used here)
    n = db.execute("SELECT COUNT(*), COALESCE(MAX(f.rowid), 0) FROM faces f JOIN assets a USING (uuid)").fetchone()
    n = (n[0], n[1])
    if _faces.get("n") != n:
        rows = db.execute("SELECT f.uuid, f.idx, f.w, f.h, f.vec FROM faces f JOIN assets a USING (uuid)").fetchall()
        mat = (np.frombuffer(b"".join(r["vec"] for r in rows), dtype=np.float16).reshape(len(rows), -1).astype(np.float32)
               if rows else np.zeros((0, 768), dtype=np.float32))
        _faces.update(n=n, uuids=np.array([r["uuid"] for r in rows]), area=np.array([(r["w"] or 0) * (r["h"] or 0) for r in rows]),
                      mat=mat)
    return _faces


def _example_faces(F, examples: list[str]) -> list[int]:
    """One face per example photo: the one most like the faces in the other examples (or the largest)."""
    per = [np.flatnonzero(F["uuids"] == u) for u in examples]
    per = [p for p in per if len(p)]
    if not per:
        return []
    chosen = []
    for k, idxs in enumerate(per):
        if len(idxs) == 1:
            chosen.append(int(idxs[0])); continue
        others = np.concatenate([p for j, p in enumerate(per) if j != k]) if len(per) > 1 else np.array([], dtype=int)
        if len(others):
            sims = F["mat"][idxs] @ F["mat"][others].T
            chosen.append(int(idxs[np.argmax(sims.max(1))]))
        else:
            chosen.append(int(idxs[np.argmax(F["area"][idxs])]))
    return chosen


def face_matches(db, lib: Library, examples: list[str], limit: int = 600, exclude: list[str] | None = None) -> dict:
    """Photos ranked by how closely their faces match the faces in `examples` (best match first). Ranking only:
    you review before anything changes (tested: from 5 examples, 86% of the top 25 were the right person)."""
    F = _face_index(db)
    ex = _example_faces(F, examples)
    if not ex:
        return {"uuids": [], "scores": [], "note": "No faces found in those photos yet (faces are still being found)."}
    S = F["mat"] @ F["mat"][ex].T
    k = min(3, len(ex))
    score = np.sort(S, axis=1)[:, -k:].mean(1)
    best: dict = {}
    for u, sc in zip(F["uuids"], score):
        if sc > best.get(u, -9):
            best[u] = float(sc)
    skip = set(examples) | set(exclude or [])
    ranked = sorted((u for u in best if u not in skip), key=lambda u: -best[u])[:limit]
    return {"uuids": list(examples) + ranked, "scores": [1.0] * len(examples) + [round(best[u], 3) for u in ranked]}


def candidates(db, lib: Library, text: str, k: int = 60) -> dict:
    """Someone without a name: photos that fit the description, for you to tick the ones they're in."""
    r = rank(lib, {"text": text, "words": ["__none__"]}, k=k * 4, captions=True)
    labels = {u: (l or "").lower() for u, l in db.execute(
        f"SELECT uuid, labels FROM assets WHERE uuid IN ({','.join('?' * len(r.ids))})", r.ids)} if r.ids else {}
    with_faces = {u for u, in db.execute("SELECT uuid FROM faces_scanned WHERE n > 0")}
    has_people = [u for u in r.ids if u in with_faces or any(w in labels.get(u, "") for w in PERSON_WORDS)
                  or lib.people[lib.pos[u]]]
    pick = (has_people or r.ids)[:k]
    return {"uuids": pick}
