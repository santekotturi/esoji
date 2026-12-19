"""More suggested albums on request (the + next to Suggested Albums). Each call adds the next batch it hasn't
suggested before; a title you discarded is never suggested again. Nothing changes in Photos until you press
Create Album.

    trips     trip highlights, newest first, a year at a time (each year has its own home base)
    best_of   "Best of 2025" for each year, and the best of each season of the last three years
    themes    living albums for you and your dog in the places you photograph most ("the dog at the beach")
"""
from __future__ import annotations

import time
from datetime import datetime

from . import trips as T
from .index import now

SEASONS = [("Winter", 12, 2), ("Spring", 3, 5), ("Summer", 6, 8), ("Fall", 9, 11)]
THEMES = [("beach", "at the beach"), ("snow", "in the snow"), ("forest", "in the forest"), ("lake", "at the lake"),
          ("mountain", "in the mountains"), ("desert", "in the desert"), ("sunset", "at sunset"),
          ("camping", "camping"), ("hiking", "hiking"), ("city", "in the city"), ("river", "by the river"),
          ("swimming", "swimming"), ("car", "on the road")]


def _exists(db, title: str) -> bool:
    return bool(db.execute("SELECT 1 FROM plans WHERE title = ? UNION SELECT 1 FROM rules WHERE title = ?", (title, title)).fetchone())


def _years(db) -> list[int]:
    lo, hi = db.execute("SELECT MIN(created), MAX(created) FROM assets WHERE is_screenshot = 0").fetchone()
    return list(range(datetime.fromtimestamp(hi).year, datetime.fromtimestamp(lo).year - 1, -1)) if lo else []


def _rows(db, since: float, until: float):
    return db.execute("""SELECT uuid, created, moment, dup_group, suggest, suggest_pct, kind FROM assets
                         WHERE is_screenshot = 0 AND created >= ? AND created <= ? ORDER BY created""",
                      (since, until)).fetchall()


def trips(db, batch: int) -> list[str]:
    made = []
    for y in _years(db):
        r = T.make(db, write=False, since=datetime(y, 1, 1).timestamp(), until=datetime(y, 12, 31, 23, 59).timestamp())
        for c in sorted(r["candidates"], key=lambda c: -c["start"]):
            dates = c["title"].split(" · ", 1)[-1]
            # already suggested (possibly renamed since): its summary starts with the same dates
            if _exists(db, c["title"]) or db.execute("SELECT 1 FROM plans WHERE summary LIKE ?", (dates + ".%",)).fetchone():
                continue
            if T.write_plan(db, c["title"], c["picks"], c["total"],
                            f"Trip highlights: the best one or two shots of each moment, {len(c['picks'])} of {c['total']}.",
                            "Best of its moment on this trip"):
                made.append(c["title"])
            if len(made) >= batch:
                return made
    return made


def best_of(db, batch: int) -> list[str]:
    made = []
    this_year = datetime.now().year
    periods = []
    for y in _years(db):
        if y >= this_year - 2:
            for name, a, b in reversed(SEASONS):
                start = datetime(y - 1 if a > b else y, a, 1)
                end = datetime(y, b, 28, 23, 59) if b == 2 else datetime(y, b + 1, 1) if b < 12 else datetime(y + 1, 1, 1)
                if start.timestamp() < time.time():
                    periods.append((f"{name} {y}", start.timestamp(), min(end.timestamp(), time.time()), 40, 150))
        periods.append((f"Best of {y}", datetime(y, 1, 1).timestamp(), datetime(y, 12, 31, 23, 59).timestamp(), 60, 200))
    for title, a, b, cap, need in periods:
        if _exists(db, title):
            continue
        rs = _rows(db, a, b)
        if len(rs) < need:
            continue
        picks = T.highlights(rs, cap)
        if T.write_plan(db, title, picks, len(rs), f"The best of {title.replace('Best of ', '')}: {len(picks)} of {len(rs)}, "
                        "one or two per moment, in date order.", f"One of your best from {title.replace('Best of ', '')}"):
            made.append(title)
        if len(made) >= batch:
            break
    return made


def themes(db, batch: int, lib) -> list[str]:
    """Living albums: who (you, your dog) x where/what. Only combinations with plenty of strong matches."""
    from .living import create_rule, ensure_columns
    from .searcheval.engine import rank
    import json
    ensure_columns(db)
    who = [p for p in (lib.pet, lib.owner) if p]
    cands = []
    for person in who:
        first = person.split()[0]
        for word, phrase in THEMES:
            title = f"{first} " + " ".join(w if w in ("at", "in", "the", "by", "on") else w.capitalize() for w in phrase.split())
            if _exists(db, title):
                continue
            plan = {"people": [person], "text": f"{word}", "words": [word], "gate_text": word}
            r = rank(lib, plan, k=300, captions=True)
            if r.strong >= 25:
                cands.append((r.strong, title, plan, r.ids[:min(r.strong, 300)]))
    made = []
    for n, title, plan, ids in sorted(cands, reverse=True)[:batch]:
        rid = create_rule(db, title, plan)
        items = [{"uuid": u, "confidence": round(max(0.35, 1 - i / max(len(ids), 1) * 0.6), 2), "reason": f"Matches “{title}”"}
                 for i, u in enumerate(ids)]
        db.execute("INSERT INTO plans(kind, title, items, left_out, summary, created, rule_id, search) VALUES ('album', ?, ?, '[]', ?, ?, ?, ?)",
                   (title, json.dumps(items), f"A living album: {len(ids)} photos now; new matches will be proposed later.",
                    now(), rid, json.dumps(plan)))
        made.append(title)
    return made


def from_prompt(db, lib, text: str, planner=None) -> list[str]:
    """Your own words ("the dog's best beach days") -> one living album of the strong matches, named by you."""
    import json
    from .living import create_rule, ensure_columns
    from .searcheval.engine import merge, rank
    from .searcheval.understand import quick_plan
    ensure_columns(db)
    text = text.strip()
    plan = merge(quick_plan(lib, text), planner(text) if planner else None, text)
    r = rank(lib, plan, k=300, captions=True)
    ids = r.ids[:min(r.strong, 300)]
    if not ids:
        raise ValueError(f"nothing clearly matches “{text}”")
    title = text[:1].upper() + text[1:]
    if _exists(db, title):
        title = f"{title} ({datetime.now().strftime('%b %-d')})"
    rid = create_rule(db, title, plan)
    items = [{"uuid": u, "confidence": round(max(0.35, 1 - i / max(len(ids), 1) * 0.6), 2), "reason": f"Matches “{text}”"}
             for i, u in enumerate(ids)]
    db.execute("INSERT INTO plans(kind, title, items, left_out, summary, created, rule_id, search) VALUES ('album', ?, ?, ?, ?, ?, ?, ?)",
               (title, json.dumps(items), json.dumps([{"reason": "weaker matches", "count": max(0, len(r.ids) - len(ids))}]),
                f"A living album from your words: {len(ids)} strong matches now; new ones will be proposed later.",
                now(), rid, json.dumps(plan)))
    return [title]


def suggest(db, kind: str = "trips", batch: int = 10, lib=None, text: str | None = None, planner=None) -> dict:
    if kind == "prompt":
        try:
            return {"made": from_prompt(db, lib, text or "", planner), "count": 1}
        except ValueError as e:
            return {"made": [], "count": 0, "error": str(e)}
    if kind == "trips":
        made = trips(db, batch)
    elif kind == "best_of":
        made = best_of(db, batch)
    elif kind == "themes":
        made = themes(db, batch, lib)
    else:
        return {"error": f"unknown kind {kind}"}
    if made and kind == "trips":      # "Best of 2025", "Summer 2026" and living albums are already named in words
        ids = [db.execute("SELECT id FROM plans WHERE title = ? ORDER BY id DESC", (t,)).fetchone()[0] for t in made]
        made = list(name_plans(db, ids, owner=(lib.owner if lib else None) or "the owner",
                               pet=(lib.pet if lib else None) or "none").get("names", {}).values()) or made
    return {"made": made, "count": len(made)}


def retitle_trips(db) -> int:
    """Old trip plans were titled "Aug 29–30, 2026 · Place"; put the place first."""
    n = 0
    for pid, title in db.execute("SELECT id, title FROM plans WHERE summary LIKE 'Trip highlights%' AND title LIKE '% · %'").fetchall():
        d, place = title.split(" · ", 1)
        if d[:3] in ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec") and any(c.isdigit() for c in d):
            db.execute("UPDATE plans SET title = ? WHERE id = ?", (f"{place} · {d}", pid)); n += 1
    return n


# ---- natural names --------------------------------------------------------------------------

import json as _json
import re as _re
from collections import Counter as _Counter

_SUFFIX = _re.compile(r"\s*(-\s*Headquarters|National Park|National Forest|National Recreation Area|Provincial Park|"
                      r"State Park|Chapter|Regional District|County|Division No\.? \d+)\b", _re.I)

NAME_PROMPT = """You name photo albums for a personal photo library. For each album below you get only metadata:
dates, place names, Apple's scene words and People names (the owner is "{owner}"; their dog, if any, is "{pet}").
Give each a short, natural album title of 2 to 5 words, the way a person would name it: e.g. "Grand Canyon Sunrise",
"A Week in Yosemite", "Christmas in Tahoe", "Desert Winter", "The Dog at the Beach". No dates unless they make
the name (a holiday, a season or a year when places repeat). Titles must all be different.
Reply with JSON only: {{"<id>": "<title>", ...}}

Albums:
{albums}"""


def clean_place(p: str) -> str:
    return _SUFFIX.sub("", p or "").strip(" -&")


def _facts(db, plan_id: int) -> dict | None:
    p = db.execute("SELECT id, title, items, summary FROM plans WHERE id = ?", (plan_id,)).fetchone()
    if not p:
        return None
    us = [i["uuid"] for i in _json.loads(p["items"])]
    if not us:
        return None
    q = ",".join("?" * len(us))
    rows = db.execute(f"SELECT created, places, labels, people FROM assets WHERE uuid IN ({q})", us).fetchall()
    if not rows:
        return None
    places, labels, people = _Counter(), _Counter(), _Counter()
    for r in rows:
        places.update(set(clean_place(x) for x in (r["places"] or "").split("|")[:4] if x and len(x) > 2))
        labels.update((r["labels"] or "").split(" ")[:12])
        people.update(x for x in (r["people"] or "").split("|") if x)
    labels.pop("", None)
    ts = sorted(r["created"] for r in rows if r["created"])
    d0, d1 = datetime.fromtimestamp(ts[0]), datetime.fromtimestamp(ts[-1])
    return {"id": plan_id, "old": p["title"], "summary": p["summary"] or "", "start": d0, "end": d1,
            "dates": T.span(d0, d1), "days": (d1.date() - d0.date()).days + 1,
            "places": [x for x, _ in places.most_common(6) if x not in T.GENERIC][:5],
            "scenes": [x for x, _ in labels.most_common(10)], "people": [x for x, _ in people.most_common(3)]}


def _rule_name(f: dict) -> str:
    place = f["places"][0] if f["places"] else "Trip"
    if f["days"] >= 6:
        return f"A Week in {place}" if f["days"] <= 9 else f"{place}, {f['start'].strftime('%B %Y')}"
    if f["days"] >= 2:
        return f"{place} Getaway"
    return f"A Day in {place}"


def name_plans(db, plan_ids: list[int], owner: str = "the owner", pet: str = "their dog") -> dict:
    """Give these album plans natural names: Claude from metadata only when the user turned Claude on (cloud.py),
    without people's names unless allowed; a rule on this Mac otherwise. The dates move to the front of the summary."""
    from . import cloud
    facts = [f for f in (_facts(db, i) for i in plan_ids) if f]
    if not facts:
        return {"named": 0}
    names: dict = {}
    share = cloud.names_allowed()
    if not share:
        owner, pet = "the owner", "their dog"
    lines = "\n".join(f'{f["id"]}: {f["dates"]} ({f["days"]} days) · places: {", ".join(f["places"]) or "unknown"} · '
                      f'scenes: {", ".join(f["scenes"][:8])}' + (f' · people: {", ".join(f["people"])}' if share and f["people"] else "")
                      for f in facts)
    reply = cloud.run_assistant(NAME_PROMPT.format(owner=owner, pet=pet, albums=lines), purpose="album names", tier="smart")
    if reply:
        try:
            text = reply.get("result") or ""
            m = _re.search(r"\{.*\}", text, _re.S)
            names = {int(k): str(v).strip() for k, v in _json.loads(m.group(0)).items()} if m else {}
        except (ValueError, AttributeError):   # fall back to the rule
            names = {}
    taken = {t for t, in db.execute("SELECT title FROM plans")} | {t for t, in db.execute("SELECT title FROM rules")}
    out = {}
    for f in facts:
        name = (names.get(f["id"]) or _rule_name(f))[:60]
        taken.discard(f["old"])
        if name in taken:
            name = f"{name} ({f['start'].year})"
        taken.add(name)
        summary = f["summary"]
        if not summary.startswith(f["dates"]):
            summary = f"{f['dates']}. {summary}"
        db.execute("UPDATE plans SET title = ?, summary = ? WHERE id = ?", (name, summary, f["id"]))
        out[f["id"]] = name
    return {"named": len(out), "names": out, "by": "claude" if names else "rule"}
