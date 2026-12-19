"""Chapters (trips and stays) from time and place, and a highlights album plan for each. Plans only: nothing
changes in Photos until you press Create Album in the app.

There is no fixed home (vanlife), so the timeline is cut into chapters: a day joins the current chapter while
its median position is within MOVE_KM of the chapter's centre; moving further starts a new chapter.

    uv run python -m taste.trips --days 365 --plans
"""
from __future__ import annotations

import argparse
import json
import math
from collections import Counter, defaultdict
from datetime import datetime

import numpy as np

from .index import connect, now

MOVE_KM = 150
MIN_PHOTOS = 80
MAX_HIGHLIGHTS = 60
GENERIC = {"United States", "US", "Canada", "Mexico", "Continental United States", "Northern America", "Americas",
           "Mountain States", "West Coast", "North Pacific Region", "Western United States", "Southwest",
           "Pacific Northwest", "North Pacific Ocean", "Baja California Peninsula", "Tech Coast", "Greater Los Angeles Area"}


def specific(word: str) -> bool:
    w = word.lower()
    return word not in GENERIC and not w.startswith("division no") and "county" not in w and len(word) > 2


def km(a, b):
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return 6371 * 2 * math.asin(math.sqrt(h))


def name_for(places: list[str]) -> str:
    c = Counter()
    for p in places:
        for w in [x for x in (p or "").split("|")[:3] if x and specific(x)]:
            c[w] += 1
    top = [w for w, _ in c.most_common(2)]
    return " & ".join(top) if top else "Trip"


def span(d0: datetime, d1: datetime) -> str:
    if d0.date() == d1.date():
        return d0.strftime("%b %-d, %Y")
    if d0.month == d1.month:
        return f"{d0.strftime('%b %-d')}–{d1.strftime('%-d, %Y')}"
    return f"{d0.strftime('%b %-d')} – {d1.strftime('%b %-d, %Y')}"


def highlights(rs, cap: int):
    """Best of each near-duplicate group, at most two per moment, best first (photos only), then date order."""
    scored = sorted(rs, key=lambda r: -(r["suggest"] if r["suggest"] is not None else -9))
    seen_dup, per_moment, picks = set(), Counter(), []
    for r in scored:
        if r["suggest"] is None or r["kind"] != 0:
            continue
        if r["dup_group"] in seen_dup or per_moment[r["moment"]] >= 2:
            continue
        seen_dup.add(r["dup_group"]); per_moment[r["moment"]] += 1
        picks.append(r)
        if len(picks) >= cap:
            break
    return sorted(picks, key=lambda r: r["created"])


def write_plan(db, title: str, picks, total: int, summary: str, reason: str) -> bool:
    """A proposed album plan, unless one with this title exists (or was discarded: you said no)."""
    if not picks or db.execute("SELECT 1 FROM plans WHERE title = ?", (title,)).fetchone():
        return False
    items = [{"uuid": r["uuid"], "confidence": float(r["suggest_pct"] or 0.5), "reason": reason} for r in picks]
    db.execute("INSERT INTO plans(kind, title, items, left_out, summary, created) VALUES ('album', ?, ?, ?, ?, ?)",
               (title, json.dumps(items),
                json.dumps([{"reason": "near-duplicates and weaker shots of the same moments", "count": total - len(picks)}]),
                summary, now()))
    return True


def make(db, days: int | None = 365, until_days: int = 0, write: bool = True,
         since: float | None = None, until: float | None = None) -> dict:
    """Trip highlight albums for the period. Returns {"trips", "made", "home_base", "candidates"}.
    Home base is the period's most common place, so run a year at a time: home moves (vanlife)."""
    since = since if since is not None else (now() - days * 86400 if days else 0)
    until = until if until is not None else now() - until_days * 86400
    rows = db.execute("""SELECT uuid, created, lat, lon, places, moment, dup_group, suggest, suggest_pct, kind
                         FROM assets WHERE is_screenshot = 0 AND created >= ? AND created <= ? ORDER BY created""",
                      (since, until)).fetchall()
    by_day = defaultdict(list)
    for r in rows:
        by_day[datetime.fromtimestamp(r["created"]).date()].append(r)
    day_pos = {}
    for d, rs in by_day.items():
        pts = [(r["lat"], r["lon"]) for r in rs if r["lat"] is not None]
        if pts:
            day_pos[d] = (float(np.median([p[0] for p in pts])), float(np.median([p[1] for p in pts])))
    trips, cur, centre = [], [], None
    for d in sorted(by_day):
        pos = day_pos.get(d)
        if pos is None:                     # no GPS that day: stays in the current chapter
            if cur:
                cur.append(d)
            continue
        if cur and km(pos, centre) <= MOVE_KM:
            cur.append(d)
            pts = [day_pos[x] for x in cur if x in day_pos]
            centre = (float(np.median([p[0] for p in pts])), float(np.median([p[1] for p in pts])))
        else:
            if cur:
                trips.append(cur)
            cur, centre = [d], pos
    if cur:
        trips.append(cur)

    # merge neighbouring chapters with the same name (a road trip day that crossed a cell boundary)
    named = [(t, name_for([r["places"] for d in t for r in by_day[d]])) for t in trips]
    merged = []
    for t, n in named:
        if merged and merged[-1][1] == n:
            merged[-1] = (merged[-1][0] + t, n)
        else:
            merged.append((t, n))
    # the place you keep coming back to is home base, not a trip
    base = Counter(n for _, n in merged).most_common(1)[0][0] if merged else None
    trips = [t for t, n in merged if n != base]
    made, found, candidates = [], 0, []
    for t in trips:
        rs = [r for d in t for r in by_day[d]]
        if len(rs) < MIN_PHOTOS:
            continue
        found += 1
        d0, d1 = datetime.fromtimestamp(rs[0]["created"]), datetime.fromtimestamp(rs[-1]["created"])
        title = f"{name_for([r['places'] for r in rs])} · {span(d0, d1)}"     # name first, so the sidebar shows it
        picks = highlights(rs, min(MAX_HIGHLIGHTS, max(12, len(rs) // 4)))
        candidates.append({"title": title, "picks": picks, "total": len(rs), "start": rs[0]["created"]})
        if write and write_plan(db, title, picks, len(rs),
                                f"Trip highlights: the best one or two shots of each moment, {len(picks)} of {len(rs)}.",
                                "Best of its moment on this trip"):
            made.append(title)
    return {"trips": found, "made": made, "home_base": base, "candidates": candidates}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=365)
    ap.add_argument("--plans", action="store_true", help="write a highlights album plan per trip")
    a = ap.parse_args()
    r = make(connect(), a.days, write=a.plans)
    print(f"{r['trips']} trips (home base '{r['home_base']}' skipped); wrote {len(r['made'])} album plans")
    for t in r["made"]:
        print("  ", t)


if __name__ == "__main__":
    main()
