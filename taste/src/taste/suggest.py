"""Suggested hearts, steered by a lens: a few text descriptions of what "good" means right now.

Gemma embeds text and images in one space, so a lens needs no training: a photo's lens score is how close it
is to the lens's descriptions minus how close it is to things to avoid. That is mixed with the keeper score
(how much it stands out from its own moment, the way your hearts do) and photo quality (quality.py: Vision's score,
else Photos'). The lens keeps its 0.60; the keeper's share grows with the hearts it learns from (quality.strength),
up to 0.25, and quality has the rest: 0.40 with no hearts, 0.15 with 100 or more. Receipts, documents and other
utility photos are never suggested.
"""
from __future__ import annotations

import sqlite3
import time
from functools import lru_cache

import numpy as np

from .index import load_vectors
from .search import embed_text

AVOID = ["a blurry dark photo", "a cluttered everyday snapshot", "a screenshot, receipt or document"]

LENSES: dict[str, dict] = {
    "nature": {
        "title": "Nature",
        "like": ["a breathtaking landscape photograph", "beautiful nature scenery, mountains, lake, forest, golden hour light",
                 "an award-winning travel photograph", "a stunning ocean coastline at sunset", "wildflowers in an alpine meadow"],
        "avoid": ["a parked car, truck or camper van", "the inside of a vehicle"] + AVOID,
    },
    "people": {
        "title": "People",
        "like": ["a joyful candid photo of friends laughing together", "a beautiful portrait of a person in natural light",
                 "a couple smiling together on a trip", "a family moment full of emotion"],
        "avoid": ["a photo with no people in it", "a parked car, truck or camper van"] + AVOID,
    },
    "pets": {
        "title": "Pets",
        "like": ["a beautiful photo of a dog outdoors", "a happy dog running", "a sweet portrait of a pet in soft light",
                 "a dog with a beautiful view behind it"],
        "avoid": ["a photo with no animals in it"] + AVOID,
        "labels": ["Dog", "Cat", "Canine", "Pet"],
    },
    "adventure": {
        "title": "Adventure",
        "like": ["an epic adventure photo: hiking, climbing, swimming, skiing", "a person on a mountain summit with a huge view",
                 "an action shot outdoors", "jumping into a lake from a rock"],
        "avoid": ["an indoor everyday photo", "a parked car, truck or camper van"] + AVOID,
    },
    "city": {
        "title": "City & Travel",
        "like": ["beautiful street photography in a city", "striking architecture and famous landmarks",
                 "a lively market or cafe scene while travelling", "city lights at night"],
        "avoid": ["a photo of nature with no buildings"] + AVOID,
    },
    "everything": {"title": "Everything", "like": [], "avoid": []},
}

LENS_WEIGHT, KEEPER_WEIGHT = 0.60, 0.25     # the keeper's at full strength (quality.strength)


def weights(strength: float, lens: bool = True) -> dict:
    """The mix for a lens (or for Everything, lens=False: the keeper of its moment and quality only)."""
    if not lens:
        k = 0.7 * strength
        return {"lens": 0.0, "keeper": k, "quality": 1 - k}
    k = KEEPER_WEIGHT * strength
    return {"lens": LENS_WEIGHT, "keeper": k, "quality": 1 - LENS_WEIGHT - k}


@lru_cache(maxsize=256)
def _text(t: str) -> tuple:
    return tuple(embed_text(t).tolist())


def _mean_text(texts: list[str]) -> np.ndarray:
    return np.mean([np.array(_text(t), dtype=np.float32) for t in texts], 0)


def _z(x: np.ndarray) -> np.ndarray:
    x = np.asarray(x, dtype=np.float64)
    if not np.isfinite(x).any():
        return np.zeros_like(x)
    x = np.where(np.isfinite(x), x, np.nanmedian(x))
    return (x - x.mean()) / (x.std() + 1e-9)


def near_favorites(db: sqlite3.Connection, cands: list[tuple[str, int | None, int | None]]) -> set[str]:
    """The candidates (uuid, moment, dup_group) a hearted photo of the same moment already covers: in its
    near-duplicate group, or as alike as a Similar Shot (worker.DUP_SIMILARITY). Only the same moment is compared,
    since a look-alike from another day is a different photo. A filter, not a rejection: nothing is written, and the
    photo comes back if the heart is taken off."""
    from .worker import DUP_SIMILARITY
    by_moment: dict[int, list] = {}
    for u, m, d in cands:
        if m is not None:
            by_moment.setdefault(m, []).append((u, d))
    favs: dict[int, list] = {}
    ms = list(by_moment)
    for i in range(0, len(ms), 900):
        c = ms[i:i + 900]
        for u, m, d in db.execute(f"SELECT uuid, moment, dup_group FROM assets WHERE favorite = 1 AND kind = 0 "
                                  f"AND moment IN ({','.join('?' * len(c))})", c):
            favs.setdefault(m, []).append((u, d))
    if not favs:
        return set()
    ids, mat = load_vectors(db, [u for m in favs for u, _ in favs[m] + by_moment[m]])
    pos = {u: i for i, u in enumerate(ids)}
    out = set()
    for m, fs in favs.items():
        groups = {d for _, d in fs if d is not None}
        F = mat[[pos[u] for u, _ in fs if u in pos]]
        for u, d in by_moment[m]:
            if (d is not None and d in groups) or (u in pos and len(F) and float((F @ mat[pos[u]]).max()) >= DUP_SIMILARITY):
                out.add(u)
    return out


def suggest(db: sqlite3.Connection, lens: str = "nature", prompt: str | None = None, days: int = 183,
            per_moment: int = 2, keep_fraction: float = 0.5, limit: int = 600) -> dict:
    """Recent photos you haven't hearted, best `per_moment` of each moment under the lens, ranked, never a
    near-identical shot of one you hearted in the same moment (near_favorites). `prompt` (your own words) replaces the lens's descriptions. Returns {"uuids", "count", "lens"}."""
    from . import quality as Q
    since = time.time() - days * 86400
    rows = db.execute(
        "SELECT uuid, moment, taste, aesthetic, vision_aesthetic, labels, dup_group FROM assets "
        "WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0 AND created >= ?", (since,)).fetchall()
    spec = LENSES.get(lens, LENSES["nature"])
    if spec.get("labels") and not prompt:
        rows = [r for r in rows if any(w in (r["labels"] or "") for w in spec["labels"])]
    meta = {r["uuid"]: r for r in rows}
    ids, mat = load_vectors(db, list(meta))
    if not ids:
        return {"uuids": [], "count": 0, "lens": lens}

    like = [prompt] if prompt else spec["like"]
    avoid = AVOID if prompt else spec["avoid"]
    keeper = np.array([meta[u]["taste"] if meta[u]["taste"] is not None else np.nan for u in ids])
    quality = Q.of_rows([meta[u] for u in ids])
    w = weights(Q.library_strength(db) if np.isfinite(keeper).any() else 0.0, lens=bool(like))
    score = w["keeper"] * _z(keeper) + w["quality"] * _z(quality)
    if like:
        lens_score = mat @ _mean_text(like) - (mat @ _mean_text(avoid) if avoid else 0)
        score = score + w["lens"] * _z(lens_score)
    # (Everything: the keeper of its moment and quality, quality alone while there are too few hearts)

    # "Not this one" is for good: a photo you rejected in any lens (or unticked in a hearts plan) is never suggested
    # again. Its look-alikes are pushed down only in the lens where you said it, since a photo that's wrong for
    # "people" can still be right for "nature".
    from .living import negatives
    lenses = [c for (c,) in db.execute("SELECT DISTINCT context FROM feedback WHERE context LIKE 'lens:%'")]
    never = negatives(db, ["hearts", *lenses])
    here = negatives(db, ["hearts", f"lens:{lens}"])
    if here:
        _, nm = load_vectors(db, list(here))
        if len(nm) >= 3:
            score = score - 0.6 * _z((mat @ nm.T).max(1))
    if never:
        score = np.where(np.array([u in never for u in ids]), -1e9, score)

    # A near-identical shot of a photo you hearted in the same moment isn't offered (hearts don't use up the moment's slots)
    covered = near_favorites(db, [(u, meta[u]["moment"], meta[u]["dup_group"]) for u in ids])

    # best of each near-duplicate group, best per moment, then keep the top part of what is left
    order = np.argsort(-score)
    seen: dict[int, int] = {}
    dup_seen: set = set()
    picked = []
    for i in order:
        if ids[i] in never or ids[i] in covered:
            continue
        m = meta[ids[i]]["moment"]
        d = meta[ids[i]]["dup_group"]
        if d is not None and d in dup_seen:
            continue
        if seen.get(m, 0) < per_moment:
            if d is not None:
                dup_seen.add(d)
            seen[m] = seen.get(m, 0) + 1
            picked.append(i)
    cut = max(1, int(len(picked) * keep_fraction)) if keep_fraction < 1 else len(picked)
    picked = picked[:min(cut, limit)]
    return {"uuids": [ids[i] for i in picked], "count": len(picked), "lens": lens, "prompt": prompt}
