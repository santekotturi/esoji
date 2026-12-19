"""Morning esoji and Weekly esoji: a short digest of what's new, ready to review. Proposals only.

    daily   (default 8:00)            photos esoji first saw since the last morning digest
    weekly  (default Sunday 18:00)    the past week, with more room for albums and memories (more evidence)

Sections, each only when it exists (an empty digest is stored, so the day counts as done, but never notified):
    hearts      the best photos of the window you haven't hearted (the stored suggestion score), one or two per moment
    albums      a trip that has clearly finished, with many photos, away from home, not already an album or a no
    memories    on this day (daily) or this week (weekly) 1+ years ago, only when several very strong, coherent
                shots of one moment exist
    duplicates  copies and bursts among the window's photos (dupes.find), sent to the Duplicates review

Nothing here changes Photos or writes a plan: the app turns a section into a plan when the person opens it, and only
the person's Apply (or, for duplicates, their mouse click on Delete) changes anything. No network, no assistant.

Scheduling is the app's (Services/Digests.swift); `tick` decides what is due: the digest of the current period is
computed once (UNIQUE kind, period) from PREPARE_HOUR on its delivery day, and notified once, at or after its time.

    uv run taste digest --now 1763107200 --daily-on --weekly-on
"""
from __future__ import annotations

import json
import math
import sqlite3
from collections import Counter, defaultdict
from dataclasses import dataclass
from datetime import date, datetime, time as dtime, timedelta

import numpy as np

from .index import load_vectors, tx

DAY = 86400.0
KEEP_DAYS = 120          # digests older than this are deleted (the page keeps about four months of history)
PREPARE_HOUR = 2         # the nightly run may compute a day's digest from 2 am on its delivery day
WEEKLY_LATE_DAYS = 2     # a weekly digest the Mac missed on its day still comes, up to two days late


@dataclass(frozen=True)
class Rules:
    """How much evidence a digest needs. Albums and memories are costly when wrong, so every bar is high on purpose:
    showing nothing beats showing a weak suggestion. The weekly digest sees seven days, so a few bars are lower."""
    window_first_days: float     # window of the very first digest of this kind
    window_max_days: float       # a digest never reaches further back than this (the app was off for weeks)
    hearts_cap: int              # at most this many photos to heart
    heart_min_pct: float         # library percentile of the suggestion score a photo needs to be offered
    second_pct: float            # a second photo of the same moment only above this percentile
    trip_min_photos: int         # a trip of several days needs at least this many photos...
    trip_min_days: int           # ...over at least this many days with photos
    trip_one_day_photos: int     # or this many in a single day (a big day out)
    trip_away_km: float          # each away day's median position at least this far from home
    trip_min_good: int           # distinct good shots (suggest_pct >= TRIP_GOOD_PCT) the album would be made of
    trip_max: int                # albums per digest
    memory_days: int             # 0 = the same calendar day; 3 = the same week (the day +- 3)
    memory_pct: float            # a memory's shots each at or above this library percentile
    memory_min: int              # at least this many distinct (not near-duplicate) such shots of one moment
    memory_max: int              # memories per digest


DAILY = Rules(window_first_days=1, window_max_days=7, hearts_cap=12, heart_min_pct=0.60, second_pct=0.85,
              trip_min_photos=80, trip_min_days=2, trip_one_day_photos=200, trip_away_km=150, trip_min_good=15,
              trip_max=1, memory_days=0, memory_pct=0.92, memory_min=6, memory_max=1)
# Weekly: a week shows a whole trip, so the photo bars drop (still far above an everyday weekend) and a trip only
# needs to be a car ride away; memories may come from any day of the same week, a little less exceptional.
WEEKLY = Rules(window_first_days=7, window_max_days=7, hearts_cap=20, heart_min_pct=0.60, second_pct=0.80,
               trip_min_photos=50, trip_min_days=2, trip_one_day_photos=120, trip_away_km=100, trip_min_good=10,
               trip_max=2, memory_days=3, memory_pct=0.88, memory_min=5, memory_max=1)
RULES = {"daily": DAILY, "weekly": WEEKLY}

# Trips (both kinds)
TRIP_LOOKBACK_DAYS = 14    # a trip that finished in the window may have started this long before it
TRIP_QUIET_H = 24          # finished = no photo on the trip for this long, by the end of the window
TRIP_MAX_GAP_DAYS = 2      # days without photos inside a trip (a hike, a travel day)
TRIP_GPS_SHARE = 0.5       # at least half its photos need a location, or "away from home" isn't proven
TRIP_AWAY_SHARE = 0.8      # and at least 80% of those must be far from home
TRIP_GOOD_PCT = 0.6
KNOWN_OVERLAP = 0.3        # an album plan (any status: made, proposed, discarded) or Photos album holding this much of
                           # the trip, or an earlier digest that offered it, means it's known: never offered again
# Home: the place with the most photo days in the last HOME_LOOKBACK_DAYS. No clear home (vanlife, no locations)
# means no trip suggestions at all, rather than calling every day a trip.
HOME_LOOKBACK_DAYS = 120
HOME_CELL_DEG = 0.5        # ~50 km grid cells
HOME_MIN_DAYS = 10
HOME_MIN_SHARE = 0.25
# Memories
MEMORY_MAX_YEARS = 30
MEMORY_SPAN_H = 12         # one moment: the strong shots within 12 hours of each other...
MEMORY_KM = 30             # ...within 30 km (when most have a location)...
MEMORY_SIM = 0.5           # ...and alike: mean pairwise image similarity (unit vectors) at least this; no vectors = no
MEMORY_PICKS = 12


# ---- the window ---------------------------------------------------------------------------------------------------

def _previous(db, kind: str, period: str):
    return db.execute("SELECT * FROM digests WHERE kind = ? AND period < ? ORDER BY period DESC LIMIT 1",
                      (kind, period)).fetchone()


def window(db, kind: str, period: str, now: float) -> tuple[float, float]:
    """(since, until]: from the last digest of this kind (or the first window), never more than window_max_days."""
    r = RULES[kind]
    prev = _previous(db, kind, period)
    since = prev["until"] if prev else now - r.window_first_days * DAY
    return max(since, now - r.window_max_days * DAY), now


def _window_rows(db, since: float, until: float):
    # first_seen: when esoji first saw it, so a photo taken last night that arrived from iCloud this morning is new
    # today. NULL (the first read of a library, or older indexes) falls back to when it was taken.
    return db.execute("""SELECT uuid, created, kind, favorite, is_screenshot, moment, dup_group, suggest, suggest_pct
                         FROM assets WHERE COALESCE(first_seen, created) > ? AND COALESCE(first_seen, created) <= ?""",
                      (since, until)).fetchall()


# ---- hearts -------------------------------------------------------------------------------------------------------

def hearts(db, rows, r: Rules) -> list[str]:
    """Best not-yet-hearted photos of the window: best of each near-duplicate group, one per moment (a second only
    when it is exceptional), above heart_min_pct, at most hearts_cap. Photos you rejected or already have in a hearts
    plan are never offered, nor a near-identical shot of one you hearted in the same moment."""
    from .living import negatives
    lenses = [c for (c,) in db.execute("SELECT DISTINCT context FROM feedback WHERE context LIKE 'lens:%'")]
    never = negatives(db, ["hearts", *lenses])
    planned = {u for (u,) in db.execute("""SELECT json_extract(j.value, '$.uuid') FROM plans, json_each(plans.items) j
                                           WHERE plans.kind = 'hearts'""")}
    cands = [x for x in rows if x["kind"] == 0 and not x["is_screenshot"] and not x["favorite"]
             and x["suggest"] is not None and (x["suggest_pct"] or 0) >= r.heart_min_pct
             and x["uuid"] not in never and x["uuid"] not in planned]
    from .suggest import near_favorites
    covered = near_favorites(db, [(x["uuid"], x["moment"], x["dup_group"]) for x in cands])
    cands = [x for x in cands if x["uuid"] not in covered]
    cands.sort(key=lambda x: -x["suggest"])
    per_moment, dups, out = Counter(), set(), []
    for x in cands:
        d, m = x["dup_group"], x["moment"]
        if d is not None and d in dups:
            continue
        if per_moment[m] >= 2 or (per_moment[m] == 1 and x["suggest_pct"] < r.second_pct):
            continue
        per_moment[m] += 1
        if d is not None:
            dups.add(d)
        out.append(x["uuid"])
        if len(out) >= r.hearts_cap:
            break
    return out


# ---- albums: finished trips ---------------------------------------------------------------------------------------

def _km(a, b) -> float:
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return 6371 * 2 * math.asin(math.sqrt(min(1.0, h)))


def _median(pts):
    return (float(np.median([p[0] for p in pts])), float(np.median([p[1] for p in pts])))


def home(db, until: float):
    """(lat, lon) of the place with the most photo days lately, or None when no place clearly is home."""
    rows = db.execute("SELECT created, lat, lon FROM assets WHERE lat IS NOT NULL AND lon IS NOT NULL AND created > ? AND created <= ?",
                      (until - HOME_LOOKBACK_DAYS * DAY, until)).fetchall()
    days = defaultdict(list)
    for x in rows:
        days[date.fromtimestamp(x["created"])].append((x["lat"], x["lon"]))
    if not days:
        return None
    pos = {d: _median(p) for d, p in days.items()}
    cells = defaultdict(list)
    for d, p in pos.items():
        cells[(round(p[0] / HOME_CELL_DEG), round(p[1] / HOME_CELL_DEG))].append(p)
    best = max(cells.values(), key=len)
    if len(best) < HOME_MIN_DAYS or len(best) / len(pos) < HOME_MIN_SHARE:
        return None
    return _median(best)


def _known(db) -> set[str]:
    """Photos already in an album, an album suggestion (made, proposed, undone or discarded), or offered as an album
    or memory by an earlier digest."""
    out = {u for (u,) in db.execute("""SELECT json_extract(j.value, '$.uuid') FROM plans, json_each(plans.items) j
                                       WHERE plans.kind = 'album'""")}
    out |= {u for (u,) in db.execute("SELECT uuid FROM album_members")}
    for (s,) in db.execute("SELECT sections FROM digests"):
        sec = json.loads(s or "{}")
        for item in sec.get("albums", []) + sec.get("memories", []):
            out |= set(item.get("uuids", [])) | set(item.get("all", []))
    return out


def trips(db, since: float, until: float, r: Rules) -> list[dict]:
    """Trips that finished in this window (their last photo plus TRIP_QUIET_H falls in it) and clear every bar."""
    from .trips import highlights, name_for, span
    h = home(db, until)
    if h is None:
        return []
    rows = db.execute("""SELECT uuid, created, lat, lon, places, moment, dup_group, suggest, suggest_pct, kind
                         FROM assets WHERE is_screenshot = 0 AND created > ? AND created <= ? ORDER BY created""",
                      (since - TRIP_LOOKBACK_DAYS * DAY, until)).fetchall()
    by_day = defaultdict(list)
    for x in rows:
        by_day[date.fromtimestamp(x["created"])].append(x)
    status = {}
    for d, rs in by_day.items():
        pts = [(x["lat"], x["lon"]) for x in rs if x["lat"] is not None and x["lon"] is not None]
        status[d] = None if not pts else ("away" if _km(_median(pts), h) >= r.trip_away_km else "home")

    runs, cur, last_away = [], [], None

    def close():
        nonlocal cur
        while cur and status[cur[-1]] is None:      # days without a location at the end may be back home
            cur.pop()
        if cur:
            runs.append(cur)
        cur = []

    for d in sorted(by_day):
        st = status[d]
        if st == "away":
            if cur and (d - last_away).days - 1 > TRIP_MAX_GAP_DAYS:
                close()
            cur.append(d)
            last_away = d
        elif st == "home":
            close()
        elif cur:
            cur.append(d)
    close()

    known = _known(db)
    found = []
    for days in runs:
        rs = [x for d in days for x in by_day[d]]
        end = rs[-1]["created"]
        if not (until - end >= TRIP_QUIET_H * 3600 and since < end + TRIP_QUIET_H * 3600):
            continue                                   # still going, or it finished before this window
        gps = [x for x in rs if x["lat"] is not None and x["lon"] is not None]
        if len(gps) < TRIP_GPS_SHARE * len(rs):
            continue
        if sum(_km((x["lat"], x["lon"]), h) >= r.trip_away_km for x in gps) < TRIP_AWAY_SHARE * len(gps):
            continue
        n_days = len({date.fromtimestamp(x["created"]) for x in rs})
        if not ((n_days >= r.trip_min_days and len(rs) >= r.trip_min_photos) or len(rs) >= r.trip_one_day_photos):
            continue
        good = {x["dup_group"] if x["dup_group"] is not None else x["uuid"] for x in rs
                if x["kind"] == 0 and (x["suggest_pct"] or 0) >= TRIP_GOOD_PCT}
        if len(good) < r.trip_min_good:
            continue
        picks = highlights(rs, min(60, max(12, len(rs) // 4)))
        all_ids = {x["uuid"] for x in rs}
        pick_ids = [x["uuid"] for x in picks]
        if (len(all_ids & known) >= KNOWN_OVERLAP * len(all_ids)
                or len(set(pick_ids) & known) >= KNOWN_OVERLAP * max(1, len(pick_ids))):
            continue
        d0, d1 = datetime.fromtimestamp(rs[0]["created"]), datetime.fromtimestamp(end)
        found.append({"title": f"{name_for([x['places'] for x in rs])} · {span(d0, d1)}", "uuids": pick_ids,
                      "all": sorted(all_ids), "total": len(rs), "days": n_days, "start": rs[0]["created"], "end": end,
                      "key": f"trip:{d0.date().isoformat()}"})
    found.sort(key=lambda t: -t["total"])
    return found[:r.trip_max]


# ---- memories -----------------------------------------------------------------------------------------------------

def _coherent(db, rs) -> bool:
    ts = [x["created"] for x in rs]
    if max(ts) - min(ts) > MEMORY_SPAN_H * 3600:
        return False
    gps = [(x["lat"], x["lon"]) for x in rs if x["lat"] is not None and x["lon"] is not None]
    if len(gps) >= len(rs) / 2:
        c = _median(gps)
        if max(_km(p, c) for p in gps) > MEMORY_KM:
            return False
    ids, mat = load_vectors(db, [x["uuid"] for x in rs])
    if len(ids) < max(2, 0.8 * len(rs)):
        return False
    s = mat @ mat.T
    n = len(ids)
    return float((s.sum() - np.trace(s)) / (n * (n - 1))) >= MEMORY_SIM


def memories(db, until: float, r: Rules) -> list[dict]:
    """On this day (or week) in earlier years, only when one day holds memory_min distinct very strong shots of one
    coherent moment. Each day is offered once, ever."""
    from .trips import name_for
    offered = set()
    for (s,) in db.execute("SELECT sections FROM digests"):
        offered |= {m.get("key") for m in json.loads(s or "{}").get("memories", [])}
    today = date.fromtimestamp(until)
    cands = []
    for y in range(1, MEMORY_MAX_YEARS + 1):
        try:
            center = today.replace(year=today.year - y)
        except ValueError:                              # Feb 29
            continue
        lo = datetime.combine(center - timedelta(days=r.memory_days), dtime.min).timestamp()
        hi = datetime.combine(center + timedelta(days=r.memory_days), dtime.max).timestamp()
        rows = db.execute("""SELECT uuid, created, lat, lon, places, dup_group, suggest, suggest_pct FROM assets
                             WHERE kind = 0 AND is_screenshot = 0 AND suggest IS NOT NULL AND suggest_pct >= ?
                               AND created >= ? AND created <= ? ORDER BY suggest DESC""",
                          (r.memory_pct, lo, hi)).fetchall()
        by_day = defaultdict(list)
        for x in rows:
            by_day[date.fromtimestamp(x["created"])].append(x)
        for d, rs in by_day.items():
            seen, distinct = set(), []
            for x in rs:                                # best of each near-duplicate group: a burst is one shot
                g = x["dup_group"] if x["dup_group"] is not None else x["uuid"]
                if g not in seen:
                    seen.add(g)
                    distinct.append(x)
            key = f"memory:{d.isoformat()}"
            if len(distinct) < r.memory_min or key in offered or not _coherent(db, distinct):
                continue
            picks = sorted(distinct[:MEMORY_PICKS], key=lambda x: x["created"])
            name = name_for([x["places"] for x in picks])
            when = datetime.fromtimestamp(picks[0]["created"]).strftime("%b %-d, %Y")
            lead = "On this day" if r.memory_days == 0 else f"This week in {d.year}"
            cands.append({"title": f"{lead} · {when}" if name == "Trip" else f"{name} · {when}",
                          "uuids": [x["uuid"] for x in picks], "years": y, "key": key,
                          "score": float(sum(x["suggest"] for x in distinct))})
    cands.sort(key=lambda m: -m["score"])
    return cands[:r.memory_max]


# ---- duplicates ---------------------------------------------------------------------------------------------------

def duplicates(db, uuids: set[str]) -> list[dict]:
    """Copies, then bursts and retakes, with at least one photo from the window (the Duplicates review's own groups)."""
    from .dupes import find
    out = []
    for kind in ("duplicates", "similar"):
        for g in find(db, kind, limit=100_000)["groups"]:
            if uuids & set(g["uuids"]):
                out.append({"uuids": g["uuids"], "keep": g["keep"], "kind": kind})
    return out


# ---- the digest ---------------------------------------------------------------------------------------------------

def counts(sections: dict) -> dict:
    return {"hearts": len(sections.get("hearts", [])), "albums": len(sections.get("albums", [])),
            "memories": len(sections.get("memories", [])), "duplicates": len(sections.get("duplicates", []))}


def _n(k: int, one: str, many: str) -> str:
    return one if k == 1 else f"{k} {many}"


def notification(kind: str, c: dict) -> dict | None:
    """Counts only: no names, places or photo content on the lock screen. None for an empty digest."""
    parts = []
    if kind == "daily":
        if c["hearts"]:
            parts.append(f"{c['hearts']} to favorite")
        if c["albums"]:
            parts.append(_n(c["albums"], "1 new album", "new albums"))
    else:
        if c["hearts"]:
            parts.append(_n(c["hearts"], "1 favorite", "favorites"))
        if c["albums"]:
            parts.append(_n(c["albums"], "1 album", "albums"))
    if c["memories"]:
        parts.append(_n(c["memories"], "a memory", "memories"))
    if c["duplicates"]:
        parts.append(_n(c["duplicates"], "1 duplicate", "duplicates"))
    if not parts:
        return None
    body = " · ".join(parts)
    return {"title": "Morning esoji" if kind == "daily" else "Weekly esoji",
            "body": body if kind == "daily" else f"Your week: {body}"}


def build(db, kind: str, period: str, now: float) -> dict:
    """Compute the digest for this period (does not store it)."""
    r = RULES[kind]
    since, until = window(db, kind, period, now)
    rows = _window_rows(db, since, until)
    sections = {"hearts": hearts(db, rows, r), "albums": trips(db, since, until, r),
                "memories": memories(db, until, r), "duplicates": duplicates(db, {x["uuid"] for x in rows})}
    sections = {k: v for k, v in sections.items() if v}       # only sections that exist
    return {"kind": kind, "period": period, "since": since, "until": until, "sections": sections, "counts": counts(sections)}


def get(db, kind: str, period: str):
    return db.execute("SELECT * FROM digests WHERE kind = ? AND period = ?", (kind, period)).fetchone()


def prepare(db, kind: str, period: str, now: float) -> sqlite3.Row:
    """The digest of this period: computed and stored the first time, the stored one after that (once per period)."""
    have = get(db, kind, period)
    if have:
        return have
    d = build(db, kind, period, now)
    with tx(db):
        db.execute("""INSERT OR IGNORE INTO digests(kind, period, since, until, sections, counts, created)
                      VALUES (?, ?, ?, ?, ?, ?, ?)""",
                   (kind, period, d["since"], d["until"], json.dumps(d["sections"]), json.dumps(d["counts"]), now))
    return get(db, kind, period)


# ---- when ---------------------------------------------------------------------------------------------------------

@dataclass
class Settings:
    daily_on: bool = False
    daily_at: tuple[int, int] = (8, 0)
    weekly_on: bool = False
    weekly_day: int = 6               # Python weekday: Monday 0 ... Sunday 6
    weekly_at: tuple[int, int] = (18, 0)


def _at(d: date, hm: tuple[int, int]) -> float:
    return datetime.combine(d, dtime(hm[0], hm[1])).timestamp()


def current_period(kind: str, now: float, s: Settings) -> tuple[str, float, float] | None:
    """(period, deliver_at, prepare_from) of the delivery day being prepared or delivered now, or None. A daily digest
    lives from PREPARE_HOUR to the end of its day; a weekly one until WEEKLY_LATE_DAYS after its day, so a Mac that
    was off on Sunday still gets it on Monday, but a missed week is skipped rather than sent the day before the next."""
    at = s.daily_at if kind == "daily" else s.weekly_at
    first = min((PREPARE_HOUR, 0), at)
    today = date.fromtimestamp(now)
    for back in range(0, WEEKLY_LATE_DAYS + 1 if kind == "weekly" else 1):
        d = today - timedelta(days=back)
        if kind == "weekly" and d.weekday() != s.weekly_day:
            continue
        if _at(d, first) <= now:
            return d.isoformat(), _at(d, at), _at(d, first)
    return None


def tick(db, now: float, s: Settings, prepare_now: bool = True) -> dict:
    """What's due now. Computes the current period's digest if it isn't yet (when prepare_now: the app passes False
    until its index is up to date, and gets the kinds `waiting` for that), and returns the notifications to post,
    each marked sent so it goes out once. An empty digest is stored but never notified."""
    out = {"notify": [], "prepared": [], "waiting": []}
    with tx(db):
        db.execute("DELETE FROM digests WHERE created < ?", (now - KEEP_DAYS * DAY,))
    for kind, on in (("daily", s.daily_on), ("weekly", s.weekly_on)):
        if not on:
            continue
        cur = current_period(kind, now, s)
        if cur is None:
            continue
        period, deliver_at, _ = cur
        row = get(db, kind, period)
        if row is None:
            if not prepare_now:
                out["waiting"].append(kind)
                continue
            row = prepare(db, kind, period, now)
            out["prepared"].append({"kind": kind, "period": period, "counts": json.loads(row["counts"])})
        if row["notified"] is None and now >= deliver_at:
            note = notification(kind, json.loads(row["counts"]))
            if note:
                db.execute("UPDATE digests SET notified = ? WHERE id = ? AND notified IS NULL", (now, row["id"]))
                out["notify"].append({"id": row["id"], "kind": kind, "period": period, **note})
    return out


# ---- forget means forget ------------------------------------------------------------------------------------------

def prune_digests(db) -> int:
    """Called inside index.prune's transaction. Photos no longer in `assets` leave every digest: from hearts and
    duplicate groups (a group left with one photo goes); an album or memory that lost any photo goes entirely, since
    its title (a place, a date) was written about that set. Returns how many digests changed."""
    rows = db.execute("SELECT id, sections FROM digests").fetchall()
    if not rows:
        return 0
    refs = set()
    parsed = {}
    for r in rows:
        sec = json.loads(r["sections"] or "{}")
        parsed[r["id"]] = sec
        refs |= set(sec.get("hearts", []))
        for k in ("albums", "memories", "duplicates"):
            for item in sec.get(k, []):
                refs |= set(item.get("uuids", [])) | set(item.get("all", []))
    present = set()
    refs = list(refs)
    for i in range(0, len(refs), 900):
        chunk = refs[i:i + 900]
        present |= {u for (u,) in db.execute(f"SELECT uuid FROM assets WHERE uuid IN ({','.join('?' * len(chunk))})", chunk)}
    changed = 0
    for did, sec in parsed.items():
        new = {}
        if sec.get("hearts"):
            new["hearts"] = [u for u in sec["hearts"] if u in present]
        for k in ("albums", "memories"):
            new[k] = [m for m in sec.get(k, []) if all(u in present for u in m.get("uuids", []) + m.get("all", []))]
        dups = []
        for g in sec.get("duplicates", []):
            us = [u for u in g["uuids"] if u in present]
            if len(us) >= 2:
                dups.append({**g, "uuids": us, "keep": g["keep"] if g["keep"] in us else us[0]})
        new["duplicates"] = dups
        new = {k: v for k, v in new.items() if v}
        if new != sec:
            db.execute("UPDATE digests SET sections = ?, counts = ? WHERE id = ?", (json.dumps(new), json.dumps(counts(new)), did))
            changed += 1
    return changed
