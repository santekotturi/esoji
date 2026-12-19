"""The tools Library serves to the chat's assistant: Claude Code or Codex (both through an MCP config the app writes),
or Apple Intelligence on this Mac (the app's own MCP client, OnDeviceTools.swift). Only reads the index and writes
proposals.

There is deliberately no apply or undo tool: changing Photos is a button in the app, never the assistant alone.
Every tool checks the user's cloud choice (cloud.py) on each call: with the assistant off it answers nothing, and without
permission to share names it strips people's names from what it returns. The on-device chat (cloud.on_device_chat)
needs no consent and gets real names: its answers never leave the Mac.
"""
from __future__ import annotations

import functools
import json
import threading
from pathlib import Path

from mcp.server.mcpserver import MCPServer

from . import cloud
from . import handles as H
from . import search as S
from .index import connect, now

SANDBOX_PROFILE = Path(__file__).with_name("sandbox.sb")

server = MCPServer(
    "library",
    instructions=(
        "Tools over the user's Photos library index. Use search to filter and rank (it returns a set handle like "
        "S3), describe to inspect a set, show to put a set in the app's grid, and plan_album / plan_hearts to propose "
        "changes the user reviews. Photos are only ever handles (S3, or S3.12 for one photo); people may be aliases "
        "(PERSON_A) and albums are handles (ALBUM_1): use them as given, the app shows the user the real names. "
        "You cannot change Photos yourself."
    ),
)
_local_state = threading.local()

NAME_KEYS = {"people", "not_people", "person", "owner", "pet"}


def _names() -> list[str]:
    try:
        return cloud.library_names()
    except cloud.NamesUnknown as e:      # can't take names out, so answer nothing
        raise PermissionError("esoji couldn't read the People names to keep them private, so it can't answer.") from e


def _outbound(x, names: list[str] | None):
    """Everything a tool returns, on its way to Claude: email addresses and phone numbers out of text, and (unless the
    user allowed sharing names) People names replaced by this conversation's aliases, in name fields and inside
    text (titles, descriptions, summaries). `names` is None when names may be shared."""
    d = db()
    def alias_name(n):
        return H.person(d, n) if isinstance(n, str) and n else n
    def go(v, key=None):
        if key in NAME_KEYS and names is not None:
            if isinstance(v, dict):
                return {alias_name(k): go(x) for k, x in v.items()}
            if isinstance(v, list):
                return [alias_name(x) if isinstance(x, str) else go(x) for x in v]
            if isinstance(v, str):
                return alias_name(v)
        if isinstance(v, dict):
            return {k: go(x, k) for k, x in v.items()}
        if isinstance(v, list):
            return [go(x) for x in v]
        if isinstance(v, str):
            return H.scrub(H.alias_text(d, v, names) if names is not None else v)
        return v
    return go(x)


def _inbound_name(v):
    """A person Claude names (an alias, or a name the user typed) -> the People name."""
    return H.name_for(db(), v) if isinstance(v, str) else v


def _local(text) -> str:
    """Text Claude wrote that esoji stores on this Mac (titles, notes, reasons): aliases back into names."""
    return H.unalias_text(db(), str(text or ""))


def tool(fn):
    """server.tool() behind the user's cloud choice, with everything it returns made safe for Claude (_outbound)."""
    @functools.wraps(fn)
    def guarded(*args, **kwargs):
        local = cloud.on_device_chat()
        if not local and not cloud.allowed():
            raise PermissionError("The assistant is turned off in esoji (Settings > Privacy), so the library can't be read.")
        names = None if local or cloud.names_allowed() else _names()
        return _outbound(fn(*args, **kwargs), names)
    return server.tool()(guarded)


# Upper bounds on what Claude can ask for or hand back, so a confused or injected run can't make huge results or plans.
MAX_SEARCH = 1000      # photos one search returns
MAX_LIST = 5000        # photos in one show, plan or best_per_moment call
MAX_LIVING = 1000      # photos a living album takes at first
MAX_TITLE = 120
MAX_DESCRIBE = 50


def _known(uuids) -> list[str]:
    """The ids that are really in the index, once each, in order, at most MAX_LIST."""
    if not isinstance(uuids, list):
        return []
    want = list(dict.fromkeys(u for u in uuids if isinstance(u, str) and u))[:MAX_LIST]
    found = set()
    for i in range(0, len(want), 900):
        c = want[i:i + 900]
        found.update(r[0] for r in db().execute(f"SELECT uuid FROM assets WHERE uuid IN ({','.join('?' * len(c))})", c))
    return [u for u in want if u in found]


def _photos(refs) -> list[str]:
    """Photos Claude refers to: set handles ("S3") and items ("S3.12"). Raw ids or made-up handles are dropped."""
    return _known(H.resolve(db(), refs))


def _items(items, photos=None) -> list[dict]:
    """Plan items: [{"ref": "S3.12", "confidence", "reason"}] (or `photos`, a whole set, at 0.8). Known photos only,
    once each, at most MAX_LIST, confidence within 0..1, reasons stored with names (not aliases)."""
    by_uuid = {}
    if isinstance(items, list):
        for i in items:
            if not isinstance(i, dict):
                continue
            for u in H.resolve(db(), i.get("ref") or i.get("uuid") or ""):
                by_uuid.setdefault(u, i)
    for u in H.resolve(db(), photos or []):
        by_uuid.setdefault(u, {})
    out = []
    for u in _known(list(by_uuid)):
        i = by_uuid[u]
        try:
            conf = min(1.0, max(0.0, float(i.get("confidence", 0.8))))
        except (TypeError, ValueError):
            conf = 0.8
        out.append({"uuid": u, "confidence": conf, "reason": _local(i.get("reason", ""))[:300]})
    return out


def _title(t) -> str:
    return _local(t).strip()[:MAX_TITLE]


def _set(uuids: list[str]) -> str:
    return H.new_set(db(), uuids)


def db():
    """One connection per thread: the server runs tool calls on worker threads."""
    if getattr(_local_state, "db", None) is None:
        _local_state.db = connect()
    return _local_state.db


@tool
def search(text: str | None = None, date_from: str | None = None, date_to: str | None = None,
           person: str | None = None, label: str | None = None, place: str | None = None,
           favorite: bool | None = None, kind: str | None = None, min_taste_pct: float | None = None,
           include_screenshots: bool = False, sort: str = "auto", limit: int = 200, near: dict | None = None) -> dict:
    """Find photos and videos in the library. Returns a set handle ("S3") for the results, the counts and a summary;
    pass the handle to describe, best_per_moment, show or a plan. Refer to one photo as "S3.12" (its place in the set).

    text: free description matched visually by an image-text model ("a dog on a summit", "running on a trail").
    date_from / date_to: ISO dates (YYYY-MM-DD), inclusive.
    person: a person as library_stats names them (an alias like PERSON_A, or a name).
    label: Apple's own scene/activity words (e.g. "hiking", "dog", "beach").
    place: where the photos were taken, by name: a city, region, country or landmark ("Lisbon", "Yosemite").
    near: {"lat", "lon", "km"}, photos taken within km (1 to 500, default 25) of a point, from the photos' own GPS.
    Use it with the coordinates of a place when place names don't find it (library_stats says how many photos have
    place names and how many have a location).
    favorite: true = favorites only, false = not favorited. kind: "photo" or "video".
    min_taste_pct: 0..1, keep photos at least this far up the user's taste ranking.
    sort: auto | relevance | taste (best first: photo quality, beauty and the user's favorites) | date | date_desc.
    With text and relevance order, "strong" says how many (from the top of the set) clearly match; the rest are
    weaker matches. strong = 0 means nothing in the library clearly fits. limit is at most 1000.
    """
    limit = max(1, min(int(limit or 200), MAX_SEARCH))
    person = _inbound_name(person)
    if text and sort in ("auto", "relevance") and favorite is None and min_taste_pct is None and not include_screenshots \
            and near is None:
        from .searcheval.engine import rank
        plan = {"text": text, "people": [person] if person else [], "labels": [label] if label else [],
                "places": [place] if place else [], "date_from": date_from, "date_to": date_to, "kind": kind}
        r = rank(_lib(), plan, k=limit, captions=True)
        return {"set": _set(r.ids), "count": r.total, "returned": len(r.ids), "strong": r.strong,
                "summary": S.summarize(db(), r.ids[:max(r.strong, 20)])}
    out = S.search(db(), text=text, date_from=date_from, date_to=date_to, person=person, label=label, place=place,
                   favorite=favorite, kind=kind, min_taste_pct=min_taste_pct, include_screenshots=include_screenshots,
                   sort=sort, limit=limit, near=near)
    ids = out.pop("uuids", [])
    return {"set": _set(ids), **out}


def _names_in(v):
    return [_inbound_name(x) for x in v] if isinstance(v, list) else _inbound_name(v)


def _texts_in(v):
    return [_local(x) for x in v] if isinstance(v, list) else (_local(v) if isinstance(v, str) else v)


@tool
def find_photos(looks: list[str] | str | None = None, people: list[str] | str | None = None,
                places: list[str] | str | None = None, when: str | None = None, avoid: list[str] | str | None = None,
                kind: str | None = None, date_from: str | None = None, date_to: str | None = None,
                request: str | None = None) -> dict:
    """Find photos, recall first: up to 200 ranked (more with `more`), as a set handle ("S3") with how many clearly
    match and a few sample words. looks: up to 4 short ways to say what the photos show ("dog on a beach").
    people: names. places: where the photos were taken, by name ("Lisbon", "Yosemite", "Hawaii"). when: a time phrase, resolved by esoji ("last summer", "my Hawaii trip", "2025-06-03 to
    2025-06-10"). avoid: things the photos shouldn't show (pushed down, not removed). kind: "photo" or "video".
    request: the user's own words, when you have them (filters they don't mention are dropped)."""
    from . import chat_tools as T
    out = T.find(db(), _lib(), looks=_texts_in(looks), people=_names_in(people), places=places, when_=when,
                 avoid=_texts_in(avoid), kind=kind, request=_local(request) if request else None,
                 date_from=date_from, date_to=date_to)
    if out.get("unmatched_places"):         # a place no photo is named after: its coordinates may still find it
        out["note"] = ("No photo carries that place name. If you know where it is, try search(near={lat, lon, km}): "
                       "it uses the photos' own GPS.")
    return out


@tool
def when(phrase: str) -> dict:
    """What a time phrase means in this library, with dates worked out by esoji: "last summer", "in June",
    "yesterday" by rule; "my vacation", "Hawaii", "Sarah's wedding" from the library's own days and places. Returns up
    to 3 candidates, best first: {"from", "to", "label", "count"}."""
    from . import chat_tools as T
    p = str(phrase or "").strip()
    if H.SET.match(p):              # "when was that": the photos on screen (the chat passes their set)
        return T.span_of(_lib(), H.set_uuids(db(), p)[:50])
    return T.when(_lib(), _local(phrase))


@tool
def refine(photos: str, less_like: list[str] | str | None = None, more_like: list[str] | str | None = None,
           remove: list[str] | str | None = None, keep_people: list[str] | str | None = None,
           drop_people: list[str] | str | None = None, places: list[str] | str | None = None, when: str | None = None,
           request: str | None = None) -> dict:
    """Narrow or reorder a set (photos: "S3") instead of searching again; returns a new set. less_like: things to push
    down ("vans"). more_like: refs or a set of photos to find more like ("S3.0", "S3.4"). remove: refs to take out,
    exactly those. keep_people / drop_people: only with / without these people. places, when: narrow to a place or
    time. request: the user's own words, when you have them."""
    from . import chat_tools as T
    return T.refine(db(), _lib(), str(photos or "").strip(), less_like=_texts_in(less_like), more_like=more_like,
                    remove=remove, keep_people=_names_in(keep_people), drop_people=_names_in(drop_people),
                    places=places, when_=when, request=_local(request) if request else None)


@tool
def more(photos: str) -> dict:
    """The next 200 photos of a set's ranking (photos: a set from find_photos, refine or more), as a new set."""
    from . import chat_tools as T
    return T.more(db(), _lib(), str(photos or "").strip())


@tool
def more_like_set(name: str) -> dict:
    """More photos like one of the user's saved sets in esoji's sidebar (name: what the user calls it, "my Landscapes
    set" -> "Landscapes"): every other photo ranked by how much it looks like the set's photos, as a new set handle.
    When no saved set has that name, lists the names there are."""
    from . import sets as SS
    found = SS.find_by_name(db(), _local(name))
    if not found:
        return {"error": "no saved set by that name", "saved_sets": [s["name"] for s in SS.list_sets(db())]}
    r = SS.more_like_saved(db(), _lib(), found["id"])
    if not r["uuids"]:
        return {"error": r.get("error") or "nothing else looks like that set yet", "name": found["name"]}
    return {"set": _set(r["uuids"]), "count": r["count"], "strong": r["strong"], "name": found["name"],
            "set_size": found["count"]}


@tool
def describe(photos: str, start: int = 0, count: int = 20) -> dict:
    """Details for photos in a set, `count` at a time (at most 50) from `start`: the day, photo or video, heart (a favorite),
    scene words, places, people, taste percentile and moment (photos in the same moment were taken together).
    Each comes with its ref ("S3.12") for show and plans."""
    h = str(photos or "").split(".")[0]
    rows = H.item_refs(db(), h, max(0, int(start or 0)), max(1, min(int(count or 20), MAX_DESCRIBE)))
    details = {d["uuid"]: d for d in S.describe(db(), [u for _, u in rows])}
    items = []
    for ref, u in rows:
        d = details.get(u)
        if not d:
            continue
        items.append({"ref": ref, "date": (d.get("date") or "")[:10] or None, "kind": d["kind"], "heart": d["heart"],
                      "labels": d["labels"][:10], "places": [p for p in d["places"] if p][:2], "people": d["people"],
                      "taste_pct": d["taste_pct"], "moment": d["moment"]})
    return {"set": h, "items": items}


@tool
def best_per_moment(photos: str | list[str], per_moment: int = 1, max_total: int | None = None, max_per_day: int | None = None) -> dict:
    """Keep the best photo(s) of each moment (moments are runs of photos with no 30-minute gap) from a set (or a list
    of refs), by the suggestion score: photo quality (sharp, well exposed, well composed), beauty, and how the user's
    favorites stand out (counted only as far as there are enough favorites). Every moment of the set keeps a photo, so the
    set's subject stays what was asked. Collapses bursts and near-duplicates; never keeps receipts, documents or
    screenshots. Optionally cap the total and the number per calendar day. Returns a new set handle, best first, with
    `why`: a few words per kept photo (first 40) you can quote."""
    from datetime import datetime

    from . import quality as Q
    uuids = _photos(photos)
    per_moment = max(1, min(int(per_moment or 1), 20))
    rows = Q.best_first(db(), uuids)
    per_m, per_d, keep = {}, {}, []
    for r in rows:
        m = r["moment"]
        d = datetime.fromtimestamp(r["created"]).date() if r["created"] else None
        if per_m.get(m, 0) >= per_moment or (max_per_day and per_d.get(d, 0) >= max_per_day):
            continue
        per_m[m] = per_m.get(m, 0) + 1
        per_d[d] = per_d.get(d, 0) + 1
        keep.append(r["uuid"])
        if max_total and len(keep) >= max_total:
            break
    h = _set(keep)
    out = {"set": h, "count": len(keep), "from": len(uuids), "why": _why(h, keep, "the best of its moment")}
    if len(rows) < len(uuids):
        out["left_out"] = {"documents, receipts or screenshots": len(uuids) - len(rows)}
    return out


def _why(handle: str, uuids: list[str], fallback: str, limit: int = 40) -> dict:
    """{"S3.0": "sharp, well composed", ...}: why each of the first `limit` photos of a set was picked (quality.reason)."""
    from . import quality as Q
    why = Q.reasons(db(), uuids[:limit], fallback)
    return {f"{handle}.{i}": why[u] for i, u in enumerate(uuids[:limit]) if u in why}


@tool
def suggest_hearts(lens: str = "nature", prompt: str | None = None, days: int = 183, per_moment: int = 2) -> dict:
    """Recent photos the user hasn't favorited that are most worth favoriting: the best of each moment under a lens.
    lens: nature | people | pets | adventure | city | everything. prompt: the user's own words, e.g.
    "moody fog over mountains" (replaces the lens). days: how far back. Returns a set handle, best first, with `why`:
    a few words per photo (first 40) you can quote. Pair with show, then plan_hearts (keep a batch near 5% of the
    period's photos)."""
    from .suggest import suggest
    out = suggest(db(), lens=lens, prompt=prompt, days=days, per_moment=per_moment)
    uuids = out.pop("uuids", [])
    h = _set(uuids)
    return {"set": h, **out, "why": _why(h, uuids, "one of the best of its moment")}


@tool
def show(photos: str | list[str], title: str, note: str | None = None) -> dict:
    """Put photos in the app's grid, in this order, under a title: a set handle ("S3") or a list of refs
    (["S3.0", "S3.4"]). Use it whenever you talk about a set. At most 5000."""
    keep = _photos(photos)
    asked = len(photos) if isinstance(photos, list) else len(keep)
    cur = db().execute("INSERT INTO views(title, uuids, note, created) VALUES (?, ?, ?, ?)",
                       (_title(title), json.dumps(keep), _local(note)[:500] or None, now()))
    return {"view_id": cur.lastrowid, "shown": len(keep)} | ({"dropped": asked - len(keep)} if len(keep) < asked else {})


def _plan(kind: str, title: str, items, photos, left_out: list[dict] | None, summary: str | None) -> dict:
    from . import quality as Q
    clean = _items(items, photos)
    if not clean:
        return {"error": "none of those photos are in the library; use set handles and refs from search"}
    left_out = [{"reason": _local(x.get("reason", ""))[:300], "count": x.get("count")} for x in (left_out or []) if isinstance(x, dict)][:20]
    if kind == "hearts":       # receipts, documents and screenshots are never proposed as hearts
        util = Q.utility(db(), [i["uuid"] for i in clean])
        if util:
            clean = [i for i in clean if i["uuid"] not in util]
            left_out.append({"reason": "documents, receipts or screenshots", "count": len(util)})
            if not clean:
                return {"error": "those are all documents, receipts or screenshots, which esoji doesn't favorite"}
    # an item without a reason gets what its quality says (only when it says something)
    missing = [i["uuid"] for i in clean if not i["reason"]]
    if missing:
        why = Q.reasons(db(), missing, fallback="")
        for i in clean:
            if not i["reason"]:
                i["reason"] = why.get(i["uuid"], "")
    cur = db().execute("INSERT INTO plans(kind, title, items, left_out, summary, created) VALUES (?, ?, ?, ?, ?, ?)",
                       (kind, _title(title), json.dumps(clean), json.dumps(left_out), _local(summary)[:1000] or None, now()))
    return {"plan_id": cur.lastrowid, "items": len(clean), "status": "proposed",
            "next": "The user reviews this plan in the app and presses Apply. Tell them it is ready for review."}


@tool
def plan_album(title: str, items: list[dict] | None = None, photos: str | None = None, left_out: list[dict] | None = None,
               summary: str | None = None) -> dict:
    """Propose an album (created inside the "esoji" folder in Photos when the user applies it).
    items: [{"ref": "S3.12", "confidence" 0..1, "reason"}], or photos: a whole set handle ("S3").
    Take the members from what the user asked for (a place, a trip, a time, a theme: find_photos, when, search), not
    from taste or quality; to trim a big set, best_per_moment keeps every moment and only picks the better shot within
    it. left_out: [{"reason", "count"}] for what you excluded and why. Name albums like "Jul 4 · Joss Mountain"."""
    return _plan("album", title, items, photos, left_out, summary)


@tool
def plan_hearts(title: str, items: list[dict] | None = None, photos: str | None = None, left_out: list[dict] | None = None,
                summary: str | None = None) -> dict:
    """Propose favoriting photos. Favorites sync to every device, so keep batches modest (about 5% of a period).
    items: [{"ref": "S3.12", "confidence" 0..1, "reason"}], or photos: a whole set handle ("S3"). Documents, receipts
    and screenshots are left out."""
    return _plan("hearts", title, items, photos, left_out, summary)


_lib_cache: dict = {}


def _lib():
    from .searcheval.engine import Library
    from .index import privacy_generation
    n = (db().execute("SELECT COUNT(*) FROM embeddings").fetchone()[0], privacy_generation(db()))
    if _lib_cache.get("n") != n:
        _lib_cache.update(n=n, lib=Library.load(db()))
    return _lib_cache["lib"]


@tool
def plan_living_album(title: str, search: dict, max_items: int = 300) -> dict:
    """Propose an album that keeps itself up to date (a "living album"). Use it for albums defined by what is in the
    photos ("the dog at the beach"), and call it once per album for a series ("dog albums: beach, forest, car, snow").
    search: a search plan, all keys optional:
      {"text": what matching photos look like, "people": ["PERSON_A"], "not_people": [], "places": ["Big Sur"],
       "date_from": "YYYY-MM-DD", "date_to": "YYYY-MM-DD", "kind": "photo"|"video", "avoid": "people",
       "labels": ["Beach"], "quality": false, "words": ["beach"]}
    Takes the strong matches now (review in the app as usual); later, new matching photos are proposed for review
    under Living Albums. Nothing changes in Photos until the user applies it."""
    from .living import create_rule, ensure_columns
    from .searcheval.engine import normalize, rank
    max_items = max(1, min(int(max_items or 300), MAX_LIVING))
    title = _title(title)
    d = db()
    ensure_columns(d)
    search = dict(search or {}) if isinstance(search, dict) else {}
    for k in ("people", "not_people"):
        if isinstance(search.get(k), list):
            search[k] = [_inbound_name(x) for x in search[k]]
    for k in ("text", "avoid"):
        if isinstance(search.get(k), str):
            search[k] = _local(search[k])
    plan = normalize(search)
    r = rank(_lib(), plan, k=max_items, captions=True)
    ids = r.ids[:min(r.strong, max_items)]
    if not ids:
        return {"error": "nothing clearly matches that search; loosen it (fewer filters, broader text)", "weaker": len(r.ids)}
    items = [{"uuid": u, "confidence": round(max(0.35, 1 - i / max(len(ids), 1) * 0.6), 2), "reason": f"Matches “{title}”"}
             for i, u in enumerate(ids)]
    rid = create_rule(d, title, plan)
    cur = d.execute("INSERT INTO plans(kind, title, items, left_out, summary, created, rule_id, search) VALUES ('album', ?, ?, ?, ?, ?, ?, ?)",
                    (title, json.dumps(items), json.dumps([{"reason": "weaker matches", "count": max(0, len(r.ids) - len(ids))}]),
                     f"A living album: {len(ids)} strong matches now; new matches will be proposed for review later.",
                     now(), rid, json.dumps(plan)))
    return {"plan_id": cur.lastrowid, "rule_id": rid, "items": len(ids), "status": "proposed",
            "next": "The user reviews this plan in the app and presses Create Album."}


def _album(handle) -> str | None:
    """The user's album behind a handle ("ALBUM_1", given in the conversation), if it's one esoji knows."""
    a = H.album_id(db(), handle)
    return a if a and _known_album(a) else None


@tool
def album_context(album: str) -> dict:
    """What one of the user's albums is about (album: its handle, like "ALBUM_1", from the conversation): its photo
    count, the people, scene words, places and years that characterise it (inferred from metadata), and the
    description the user saved for it, if any."""
    from .living import album_context as ctx
    a = _album(album)
    if not a:
        return UNKNOWN_ALBUM
    c = ctx(db(), _lib(), a)
    c["album"] = album
    c.pop("album_id", None)
    return c


def _known_album(album_id: str) -> bool:
    """An album esoji has seen in the user's My Albums (the app records its photos when it's opened) or made itself.
    Claude can only propose additions to these; the app checks again in Photos before adding anything."""
    d = db()
    return bool(d.execute("SELECT 1 FROM album_members WHERE album_id = ? LIMIT 1", (album_id,)).fetchone()
                or d.execute("SELECT 1 FROM rules WHERE album_local_id = ? AND status != 'deleted' LIMIT 1", (album_id,)).fetchone())


UNKNOWN_ALBUM = {"error": "that isn't one of the user's albums; use the album handle from the conversation (like ALBUM_1)"}


@tool
def suggest_for_album(album: str, title: str, description: str | None = None) -> dict:
    """Propose photos to add to one of the user's albums (album: its handle, like "ALBUM_1"): photos that look like
    the album's own photos (and match the description, if given), as a plan the user reviews. Nothing is added
    until they press Add. Returns the plan id and how many photos it proposes."""
    from .living import suggest_for_album as s4a
    a = _album(album)
    if not a:
        return UNKNOWN_ALBUM
    out = s4a(db(), _lib(), a, _title(title), None, _local(description) or None)
    out.pop("album_id", None)
    out.pop("uuids", None)
    return out


@tool
def plan_add_to_album(album: str, title: str, items: list[dict] | None = None, photos: str | None = None,
                      summary: str | None = None) -> dict:
    """Propose adding photos you found with search to one of the user's albums (album: its handle, like "ALBUM_1").
    items: [{"ref": "S3.12", "confidence", "reason"}], or photos: a whole set handle. The user reviews and presses
    Add; nothing changes until then."""
    from .living import album_rule, create_rule, ensure_columns
    d = db()
    ensure_columns(d)
    a = _album(album)
    if not a:
        return UNKNOWN_ALBUM
    clean = _items(items, photos)
    if not clean:
        return {"error": "none of those photos are in the library; use set handles and refs from search"}
    r = album_rule(d, a)
    rid = r["id"] if r else create_rule(d, _title(title), {"like_album": True}, album_local_id=a)
    cur = d.execute("INSERT INTO plans(kind, title, items, left_out, summary, created, rule_id) VALUES ('album', ?, ?, '[]', ?, ?, ?)",
                    (f"Add to {_title(title)}", json.dumps(clean), _local(summary)[:1000] or None, now(), rid))
    return {"plan_id": cur.lastrowid, "items": len(clean), "status": "proposed"}


@tool
def library_stats() -> dict:
    """Size of the index (assets, hearts: the favorites, how much is understood, date range), the people in it (the 15 who are in
    the most photos, with how many) and its places: how many photos have Apple's place names, how many have a GPS
    location, and the most common place names. People appear as aliases (PERSON_A) unless the user shares names; use
    them as they are in search and plans, and the app shows the user the real names. The first is usually the user."""
    d = db()
    one = lambda q: d.execute(q).fetchone()[0]
    people = {}
    for (p,) in d.execute("SELECT people FROM assets WHERE people IS NOT NULL AND people != ''"):
        for n in p.split("|"):
            people[n] = people.get(n, 0) + 1
    top = dict(sorted(people.items(), key=lambda x: -x[1])[:15])
    return {"assets": one("SELECT COUNT(*) FROM assets"), "hearts": one("SELECT COUNT(*) FROM assets WHERE favorite = 1"),
            "embedded": one("SELECT COUNT(*) FROM embeddings"), "ranked": one("SELECT COUNT(*) FROM assets WHERE taste IS NOT NULL"),
            "first": one("SELECT date(MIN(created), 'unixepoch') FROM assets"), "last": one("SELECT date(MAX(created), 'unixepoch') FROM assets"),
            "people": top, "places": _places_overview(d)}


def _places_overview(d) -> dict:
    """Places, and what to do when photos have a location but no place names (esoji reads Apple's place names from
    the Photos database, which needs Full Disk Access)."""
    out = S.places_overview(d)
    if not out["with_place_names"]:
        out["note"] = ("No place names in this index (esoji reads them from Photos with Full Disk Access, which may be "
                       "off). " + ("Search by coordinates instead: search(near={lat, lon, km})."
                                   if out["with_location"] else "No photo has a location either."))
    return out


def _can_ask_resolver() -> bool:
    """True when this process can reach macOS's resolver (mDNSResponder's socket)."""
    import socket
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(1)
    try:
        s.connect("/var/run/mDNSResponder")
        return True
    except PermissionError:
        return False
    except OSError as e:
        import errno
        return e.errno not in (errno.EPERM, errno.EACCES, errno.ENOENT)
    finally:
        s.close()


def confinement_problem() -> str | None:
    """None when this process is inside esoji's sandbox (sandbox.sb): it can't open a network connection or write a
    file in the home folder. Otherwise what isn't blocked. Checks without sending anything anywhere: the network probe
    is to a closed port on this Mac, which the sandbox refuses before any packet goes out."""
    import errno
    import os
    import socket
    problems = []
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(1)
    try:
        s.connect(("127.0.0.1", 9))
        problems.append("network")
    except PermissionError:
        pass
    except OSError as e:
        if e.errno not in (errno.EPERM, errno.EACCES):
            problems.append("network")
    finally:
        s.close()
    # A name lookup leaves through macOS's resolver, not a socket of ours: ".invalid" never resolves (RFC 2606) and
    # is answered on this Mac, so the only question is whether the sandbox let us ask.
    if _can_ask_resolver():
        problems.append("name lookups")
    probe = Path.home() / f".esoji-sandbox-check-{os.getpid()}"
    try:
        probe.open("x").close()
        probe.unlink()
        problems.append("file writes")
    except PermissionError:
        pass
    except OSError:
        problems.append("file writes")
    return ", ".join(problems) + " not blocked" if problems else None


def sandboxed_command(index: Path) -> list[str]:
    """The command that runs this server inside its sandbox, for an index file named index.sqlite. The app builds the
    same command itself (AgentSandbox.swift) from the copy of sandbox.sb in its bundle; this one is for developer tools
    and tests."""
    import os
    import sys
    real = lambda p: os.path.realpath(p)
    project = Path(__file__).resolve().parents[2]          # taste/
    user_temp = real(os.environ.get("TMPDIR", "/tmp")).rstrip("/")
    return ["/usr/bin/sandbox-exec", "-p", SANDBOX_PROFILE.read_text(), "-D", f"HOME={real(Path.home())}",
            "-D", f"SUPPORT={real(index.parent)}", "-D", f"PROJECT={real(project)}", "-D", f"USERTMP={user_temp}",
            str(Path(sys.prefix) / "bin" / "taste"), "mcp"]


def main() -> None:
    """Serves only from inside the sandbox it's started in (sandbox.sb); anywhere else it refuses."""
    import sys
    problem = confinement_problem()
    if problem:
        print(f"esoji tool server: refusing to start outside its sandbox ({problem})", file=sys.stderr, flush=True)
        sys.exit(78)
    server.run()
