"""Search the index: cheap filters first (SQL + Apple's words), then Gemma text-to-image similarity, then taste."""
from __future__ import annotations

import json
import math
import re
import sqlite3
from collections import Counter
from datetime import datetime

import numpy as np

from .index import load_vectors

QUERY_PREFIX = "task: search result | query: "

_text_model = None


_cache: dict[str, np.ndarray] = {}


def embed_text(text: str) -> np.ndarray:
    """Query embedding, cached (as-you-type search asks for the same words again and again)."""
    if text in _cache:
        return _cache[text]
    v = _embed_text(text)
    if len(_cache) > 2000:
        _cache.clear()
    _cache[text] = v
    return v


def _embed_text(text: str) -> np.ndarray:
    global _text_model
    if _text_model is None:
        from .embed import load_model
        _text_model = load_model()
    v = np.asarray(_text_model.encode([QUERY_PREFIX + text], convert_to_numpy=True, show_progress_bar=False)[0], dtype=np.float32)
    return v / max(np.linalg.norm(v), 1e-12)


def _ts(d: str | None, end: bool = False) -> float | None:
    if not d:
        return None
    t = datetime.fromisoformat(d)
    if end and len(d) <= 10:
        t = t.replace(hour=23, minute=59, second=59)
    return t.timestamp()


def _fts_query(words: str) -> str:
    toks = [t for t in re.findall(r"[\w']+", words.lower()) if len(t) > 1]
    return " OR ".join(f'"{t}"*' for t in toks)


def _fts_phrase(words: str) -> str:
    """A place as a phrase of whole words: "San Francisco" never matches "Santa Cruz" (no prefixes, no OR)."""
    toks = [t for t in re.findall(r"[\w']+", words.lower()) if t]
    return '"' + " ".join(t.replace('"', "") for t in toks) + '"' if toks else ""


def search(db: sqlite3.Connection, text: str | None = None, date_from: str | None = None, date_to: str | None = None,
           person: str | None = None, label: str | None = None, place: str | None = None,
           favorite: bool | None = None, kind: str | None = None, min_taste_pct: float | None = None,
           include_screenshots: bool = False, sort: str = "auto", limit: int = 200, near: dict | None = None) -> dict:
    """Returns {"uuids": [...], "count": n, "summary": {...}}. sort: auto | relevance | taste | date | date_desc.
    near: {"lat", "lon", "km"}, photos taken within km of that point (from the photos' own GPS, so it works without
    place names)."""
    where, args = ["1=1"], []
    if (box := near_box(near)) is not None:
        lat, lon, km = box
        dlat, dlon = km / 111.0, km / (111.0 * max(0.01, math.cos(math.radians(lat))))
        where.append("a.lat BETWEEN ? AND ? AND a.lon BETWEEN ? AND ?")
        args += [lat - dlat, lat + dlat, lon - dlon, lon + dlon]
    if not include_screenshots:
        where.append("a.is_screenshot = 0")
    if (t := _ts(date_from)) is not None:
        where.append("a.created >= ?"); args.append(t)
    if (t := _ts(date_to, end=True)) is not None:
        where.append("a.created <= ?"); args.append(t)
    if favorite is not None:
        where.append("a.favorite = ?"); args.append(1 if favorite else 0)
    if kind in ("photo", "video"):
        where.append("a.kind = ?"); args.append(0 if kind == "photo" else 1)
    if min_taste_pct is not None:
        # the taste ranking, or the suggestion score's while there are too few hearts for one (quality.py)
        where.append("COALESCE(a.taste_pct, a.suggest_pct) >= ?"); args.append(min_taste_pct)
    if person:
        where.append("a.people LIKE ?"); args.append(f"%{person}%")
    for col, val in (("labels", label), ("places", place)):
        if val:
            q = _fts_query(val) if col == "labels" else _fts_phrase(val)
            if q:
                where.append(f"a.uuid IN (SELECT uuid FROM assets_fts WHERE {col} MATCH ?)"); args.append(q)

    rows = db.execute(f"SELECT a.uuid, a.created, a.taste, a.suggest, a.labels, a.places, a.lat, a.lon, a.people FROM assets a WHERE {' AND '.join(where)}", args).fetchall()
    if box is not None:          # the box's corners are further than km: keep the circle
        rows = [r for r in rows if km_between(box[0], box[1], r["lat"], r["lon"]) <= box[2]]
    if person:      # LIKE also finds "Dan" inside "Jordan": keep whole names and whole words of a name
        from .searcheval.engine import named
        rows = [r for r in rows if named(person, r["people"])]
    uuids = [r["uuid"] for r in rows]
    info = {r["uuid"]: r for r in rows}
    rel: dict[str, float] = {}

    if text and uuids:
        ids, mat = load_vectors(db, uuids)
        if len(ids):
            sim = mat @ embed_text(text)
            # Apple's own words are a strong extra hint when they match the request.
            q = _fts_query(text)
            hits = set()
            if q:
                hits = {r[0] for r in db.execute("SELECT uuid FROM assets_fts WHERE assets_fts MATCH ?", (q,)).fetchall()}
            for u, s in zip(ids, sim):
                rel[u] = float(s) + (0.05 if u in hits else 0.0)
            # keep the clearly relevant part: above the 90th percentile of similarity, or Apple-labelled
            cut = float(np.percentile(sim, 90)) if len(sim) > 50 else -1
            uuids = [u for u in ids if rel[u] >= cut or u in hits]

    if sort == "auto":
        sort = "relevance" if rel else "date_desc"
    if sort == "relevance" and rel:
        uuids.sort(key=lambda u: -rel.get(u, -1))
    elif sort == "taste":     # best first: the suggestion score (quality, beauty, and the hearts' keeper score)
        uuids.sort(key=lambda u: -(info[u]["suggest"] if info[u]["suggest"] is not None else -1e9))
    elif sort == "date":
        uuids.sort(key=lambda u: info[u]["created"] or 0)
    else:
        uuids.sort(key=lambda u: -(info[u]["created"] or 0))

    count = len(uuids)
    top = uuids[:limit]
    return {"uuids": top, "count": count, "returned": len(top), "summary": summarize(db, top)}


MIN_NEAR_KM = 1.0       # no finer than this: a search can't pin down where a photo was taken to the metre
MAX_NEAR_KM = 500.0


def near_box(near) -> tuple[float, float, float] | None:
    """{"lat", "lon", "km"} as (lat, lon, km), km kept within MIN_NEAR_KM..MAX_NEAR_KM (25 when missing). None when
    it isn't a point on Earth."""
    if not isinstance(near, dict):
        return None
    try:
        lat, lon = float(near.get("lat")), float(near.get("lon"))
        km = float(near.get("km") or 25)
    except (TypeError, ValueError):
        return None
    if not (-90 <= lat <= 90 and -180 <= lon <= 180) or math.isnan(km):
        return None
    return lat, lon, min(MAX_NEAR_KM, max(MIN_NEAR_KM, km))


def km_between(lat1: float, lon1: float, lat2: float | None, lon2: float | None) -> float:
    """Great-circle distance in km (infinite when a point is missing)."""
    if lat2 is None or lon2 is None:
        return math.inf
    p1, p2 = math.radians(lat1), math.radians(lat2)
    a = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(lon2 - lon1) / 2) ** 2
    return 2 * 6371.0 * math.asin(min(1.0, math.sqrt(a)))


def places_overview(db: sqlite3.Connection, top: int = 12) -> dict:
    """How much of the library has places: photos with Apple's place names, with GPS, and the most common names."""
    one = lambda q: db.execute(q).fetchone()[0]
    counts: Counter = Counter()
    for (p,) in db.execute("SELECT places FROM assets WHERE places IS NOT NULL AND places != ''"):
        counts.update(x for x in p.split("|")[:3] if x)
    return {"with_place_names": one("SELECT COUNT(*) FROM assets WHERE places IS NOT NULL AND places != ''"),
            "with_location": one("SELECT COUNT(*) FROM assets WHERE lat IS NOT NULL AND lon IS NOT NULL AND NOT (lat = 0 AND lon = 0)"),
            "top_places": [{"place": p, "photos": n} for p, n in counts.most_common(top)]}


def summarize(db: sqlite3.Connection, uuids: list[str]) -> dict:
    if not uuids:
        return {}
    rows = []
    for i in range(0, len(uuids), 900):
        c = uuids[i:i + 900]
        rows += db.execute(f"SELECT created, favorite, labels, places, people, kind FROM assets WHERE uuid IN ({','.join('?' * len(c))})", c).fetchall()
    dates = sorted(r["created"] for r in rows if r["created"])
    words, places, people = Counter(), Counter(), Counter()
    for r in rows:
        words.update((r["labels"] or "").split(" ")[:15])
        places.update(p for p in (r["places"] or "").split("|")[:3] if p)
        people.update(p for p in (r["people"] or "").split("|") if p)
    words.pop("", None)
    f = lambda t: datetime.fromtimestamp(t).strftime("%Y-%m-%d")
    return {
        "date_range": [f(dates[0]), f(dates[-1])] if dates else None,
        "hearts": sum(r["favorite"] for r in rows),
        "videos": sum(r["kind"] == 1 for r in rows),
        "top_labels": [w for w, _ in words.most_common(12)],
        "top_places": [w for w, _ in places.most_common(6)],
        "people": dict(people.most_common(5)),
    }


def describe(db: sqlite3.Connection, uuids: list[str]) -> list[dict]:
    out = []
    for u in uuids[:50]:
        r = db.execute("SELECT * FROM assets WHERE uuid = ?", (u,)).fetchone()
        if not r:
            continue
        out.append({
            "uuid": u, "date": datetime.fromtimestamp(r["created"]).isoformat(timespec="minutes") if r["created"] else None,
            "kind": "video" if r["kind"] == 1 else "photo", "heart": bool(r["favorite"]),
            "labels": (r["labels"] or "").split(" ")[:20], "places": (r["places"] or "").split("|")[:4],
            "people": [p for p in (r["people"] or "").split("|") if p], "taste_pct": r["taste_pct"],
            "aesthetic": r["aesthetic"], "moment": r["moment"],
            # No GPS coordinates: this goes to the chat model. Place names are enough to talk about a photo.
        })
    return out


def json_dumps(o) -> str:
    return json.dumps(o, ensure_ascii=False)
