"""The on-device chat's own small toolset (mcp_server: find_photos, when, refine, more): esoji's code does the
searching and the model only translates the person's words into a few fields.

- find_photos: fan-out ranking (engine.rank) from up to four short visual phrasings, people, places, a time phrase
  (resolved here, never by the model), things to avoid and a kind. A generous page (PAGE photos) as a set handle.
- when: a time phrase to dates. Relative ones ("last summer", "in June", "yesterday") by rule (understand.parse_dates);
  vague ones ("my vacation", "Hawaii", "Sarah's wedding") by looking through the library's own days and places.
- refine: narrow or reorder a set instead of starting over: less like something (the engine's soft avoid), more like
  chosen photos (Rocchio), only with or without people, a place or time, or exactly these photos removed.
- more: the next page of the same ranking.

When the app passes the person's own words (`request`, on-device chat only), filters the words don't back are dropped
(a small model carries people, places and dates over from earlier turns), and the words' own people, places and dates
fill the gaps. Every answer is small and factual, so the app can write the reply's facts itself.
"""
from __future__ import annotations

import dataclasses
import math
import re
import sqlite3
from collections import Counter, defaultdict
from datetime import date, datetime, timedelta

import numpy as np

from . import handles as H
from . import search as S
from .searcheval import engine
from .searcheval.engine import Library, content_words, stem, whole
from .searcheval.understand import QUALITY

PAGE = 200            # photos per page: recall first, more with `more`
MAX_LOOKS = 4

NEGATED = re.compile(r"\b(no|not|without|except|excluding|exclude|remove|minus|don'?t|do not|dont|less|fewer|skip|"
                     r"get rid of|but no|other than|apart from|besides|aren'?t|isn'?t|wasn'?t|weren'?t)\b", re.I)
_NEG_PHRASE = re.compile(
    r"\b(?:(?:don'?t|dont|do not)\s+(?:want|include|show|need|give)(?:\s+me)?|without|except(?:\s+for)?|excluding|"
    r"exclude|remove|minus|get rid of|other than|apart from|besides|skip|no more|fewer|less|not|no|"
    r"(?:that |which )?(?:aren'?t|isn'?t|wasn'?t|weren'?t))\s+(?P<x>(?:(?!\s(?:in|at|from|on|during|with)\s)[^.,;!?])+)", re.I)
_FILLER = re.compile(r"^(?:(?:any|the|all|more|those|these|of|with|in|at|from|on|photos?|pictures?|pics?|images?|shots?|"
                     r"ones?|that have|that show|showing|which have)\s+)+", re.I)
_TAIL = re.compile(r"\s+(?:please|in (?:them|it)|anymore|any more|photos?|pictures?|pics?|ones?|either|too|thanks?)$", re.I)
_ASK_TAIL = re.compile(r"\s+(?:do|did|have|are|were)\s+(?:i|we|there|you)\b.*$|\s+(?:i|we)\s+(?:have|took|taken)\b.*$", re.I)
_CHATTY = re.compile(r"^(?:(?:can|could|would|will) you\s+|please\s+|how many\s+|are there(?: any)?\s+|do i have(?: any)?\s+|"
                     r"what(?: are)?\s+|which(?: are)?\s+|i want(?: to see)?\s+|i'?d like(?: to see)?\s+|"
                     r"(?:have you |you )?got(?: any)?\s+|any\s+|"
                     r"show(?: me)?\s+|find(?: me)?\s+|get(?: me)?\s+|give me\s+|let'?s see\s+|look for\s+|search(?: for)?\s+|"
                     r"(?:all|some|any|my|the)\s+(?=(?:photos?|pictures?|pics?|images?|videos?)\b)|"
                     r"(?:photos?|pictures?|pics?|images?|shots?)\s+(?:of|from|with)\s+)+", re.I)
EVENT_WORDS = {"wedding", "birthday", "party", "graduation", "christmas", "xmas", "thanksgiving", "halloween", "easter",
               "concert", "festival", "camping", "ski", "skiing", "snowboarding", "reunion", "honeymoon", "anniversary",
               "funeral", "baptism", "shower", "bachelor", "bachelorette", "hike", "hiking", "game", "match", "race",
               "marathon", "picnic", "bbq", "barbecue", "dinner", "trip", "vacation", "holiday", "visit"}
TRIP_WORDS = {"trip", "vacation", "vacations", "holiday", "holidays", "getaway", "visit", "travel", "travels", "journey",
              "roadtrip", "road", "away", "time", "when", "we", "went", "was", "were", "last", "our"}


# ---- the person's words ----------------------------------------------------------------------

def words_of(text: str | None) -> set[str]:
    return {stem(w) for w in re.findall(r"[\w']+", (text or "").lower()) if len(w) >= 3}


def mentioned(value: str, request: str) -> bool:
    """Some 3+ letter word of `value` is in the request (stemmed): the person asked for it in this message."""
    return bool(words_of(value) & words_of(request))


def negations(request: str | None) -> list[str]:
    """What the words say to leave out: "dont include pictures of vans" -> ["vans"]; "without cars or trucks" ->
    ["cars", "trucks"]."""
    out: list[str] = []
    for m in _NEG_PHRASE.finditer(request or ""):
        x = m.group("x")
        for part in re.split(r"\s*(?:,|\band\b|\bor\b|\bnor\b|\bbut\b)\s*", x):
            p = _TAIL.sub("", _FILLER.sub("", part.strip())).strip()
            p = " ".join(p.split()[:4])
            if p and p.lower() not in engine.STOP and len(p) > 1 and p.lower() not in out:
                out.append(p.lower())
    return out


def visual_words(request: str, drop: list[str]) -> str | None:
    """The request without chatty words, the time phrase and what to leave out: the words as typed lead the search."""
    from .searcheval.understand import parse_dates
    s = _NEG_PHRASE.sub(" ", parse_dates(request)[2])       # what's left out first, then the filters' words
    for d in drop:
        if d:
            s = re.sub(r"(?<![\w])" + re.escape(d) + r"(?![\w])", " ", s, flags=re.I)
    s = re.sub(r"[?!.]+", " ", s)
    s = re.sub(r"\s*\b(please|thanks|thank you)\b\s*", " ", s, flags=re.I)
    s = re.sub(r"^\s*(?:make|create|build|start)\s+(?:me\s+)?(?:an?\s+)?(?:new\s+)?album\s+(?:of|with|from|for)\s+", "", s, flags=re.I)
    s = re.sub(r"^\s*(?:please\s+)?(?:heart|favou?rite|fave)\s+(?:(?:all|the|my|these|those)\s+)*", "", s, flags=re.I)
    s = QUALITY.sub(" ", s)
    for slang, word in SLANG.items():
        s = re.sub(rf"\b{slang}\b", word, s, flags=re.I)
    s = re.sub(r"(?<![\w])'s\b", " ", s)
    s = re.sub(r"\b(?:that i |we |i )?(?:taken|took|shot|snapped|captured)\b(?=\s+(?:in|at|on|during|from|of)\b|\s*$)", " ", s, flags=re.I)
    s = re.sub(r"\b(sexy|hot|cute|nice|cool|awesome|lovely|gorgeous|epic|amazing)\s+(?=\w)", " ", s, flags=re.I)
    s = re.sub(r"^\s*(?:(?:we|i)\s+(?:totally\s+)?(?:killed it|crushed it|had (?:a blast|fun|a great time)))\s+", "", s, flags=re.I)
    s = _CHATTY.sub("", _ASK_TAIL.sub("", s.strip())).strip(" ,")
    s = re.sub(r"\b(?:photos?|pictures?|pics?|images?|shots?|videos?|clips?|footage)\b", " ", s, flags=re.I)
    s = re.sub(r"\s+", " ", s).strip(" ,")
    s = re.sub(r"^(of|from|with)\s+", "", s, flags=re.I)
    for _ in range(3):
        s = re.sub(r"\s*\b(from|during|in|on|of|at|with|the|my|our|but|and|that|which|everything|anything)\s*$", "", s.strip(), flags=re.I).strip(" ,")
    s = re.sub(r"^(?:everything|anything|all)\s+(?:from|in|at)\s+", "", s, flags=re.I)
    if (h := HOLIDAY.search(request)) and h.group(0).lower() not in s.lower():
        s = (s + " " + h.group(0)).strip()       # "photos from Christmas": the dates, and what Christmas looks like
    return re.sub(r"\s+", " ", s) if content_words(s) else None


SLANG = {"b-?days?": "birthday", "doggos?": "dog", "puppers?": "dog", "pupper": "dog", "kitties": "cats", "kitty": "cat",
         "selfies?": "selfie", "vids?": "video", "pix": "photos"}
HOLIDAY = re.compile(r"\b(christmas|xmas|halloween|thanksgiving|easter|hanukkah|diwali|new year'?s?(?: eve)?)\b", re.I)
FAVORITE = re.compile(r"\b(hearted|hearts|favou?rited|favou?rites?|faved|faves|loved|starred)\b", re.I)
NOBODY = re.compile(r"\b(?:without|no|not any)\s+(?:people|persons?|humans?|one)\b|\b(?:nobody|no-one)\b|\bempty\b", re.I)
NOT_VIDEO = re.compile(r"\b(?:no|not|without|except(?: for)?|excluding|minus|but not)\s+(?:the\s+|any\s+)?(?:videos?|clips?)\b|"
                       r"\b(?:only|just)\s+(?:the\s+)?(?:photos?|pictures?|stills?)\b", re.I)
ONLY_VIDEO = re.compile(r"\b(?:only|just)\s+(?:the\s+)?(?:videos?|clips?|footage)\b|\bvideos?\s+only\b", re.I)
WIDER_PEOPLE = re.compile(r"\b(not just|everyone|everybody|anyone|anybody|all people|whoever)\b", re.I)
WIDER_PLACES = re.compile(r"\b(anywhere|everywhere|any place|all places)\b", re.I)
WIDER_DATES = re.compile(r"\b(any ?time|all dates|any date|ever)\b", re.I)
BRING_BACK = re.compile(r"\b(?:bring|put|add)\s+(?:back\s+)?(?:the\s+)?(?P<x>[\w ]+?)\s+back\b|"
                        r"\b(?:bring|put|add)\s+back\s+(?:the\s+)?(?P<y>[\w ]+)|\b(?:include|show)\s+(?:the\s+)?(?P<z>[\w ]+?)\s+again\b", re.I)
KIN = ["my mom", "my mum", "my mother", "my dad", "my father", "my sister", "my brother", "my wife", "my husband", "my son",
       "my daughter", "my grandma", "my grandpa", "my aunt", "my uncle", "my cousin", "my friend", "my partner",
       "my girlfriend", "my boyfriend", "my kid", "my kids", "mom", "mum", "mother", "dad", "father", "sister", "brother",
       "wife", "husband", "grandma", "grandpa", "partner", "girlfriend", "boyfriend"]
NARROW = re.compile(r"\b(just|only|the ones|ones with|those with|which (?:have|show)|that (?:have|show))\b", re.I)


THAT_TIME = re.compile(r"\b(?:that|this|the same)\s+(?:trip|day|time|weekend|vacation|holiday|week|visit)\b|\bback then\b|\bfrom then\b", re.I)


HARD_NOT = re.compile(r"\b(without|no|not|except|excluding|exclude|don'?t|dont|do not|minus|remove|skip|other than|aren'?t|isn'?t)\b", re.I)


def labelled_out(lib: Library, terms: list[str], request: str | None) -> list[str]:
    """Photos whose scene words name something the person said to leave out ("without vans": the ones Apple labelled
    van), to take out entirely rather than push down. Only for a plain "without"/"no" (not "fewer" or "less") and
    one- or two-word things."""
    if not request or not HARD_NOT.search(request):
        return []
    out: set[str] = set()
    for t in terms:
        cw = content_words(t)
        if 0 < len(cw) <= 2:
            cov = lib.coverage(cw)
            out |= {lib.ids[i] for i in np.flatnonzero(cov >= 1.0)}
    return sorted(out)


def negated_names(lib: Library, request: str) -> list[str]:
    """People the words leave out: "hikes but not with Jordan", "photos of Sam without Alex"."""
    low = request.lower()
    out = []
    for full in lib.person_names:
        for form in {full.lower(), full.split()[0].lower()}:
            if len(form) >= 3 and re.search(r"\b(?:without|no|not|except(?: for)?|minus|excluding|but not|other than)\s+(?:with\s+|the\s+|any\s+)?(?:\w+\s+and\s+)?"
                                             + re.escape(form) + r"\b", low):
                out.append(full)
                break
    return out


def known_place(lib: Library, p: str) -> bool:
    return any(whole(p).search(x) for x in lib.place_names) if p and len(p) >= 3 else False


def when_words(lib: Library, phrase: str) -> list[str]:
    """The words of a time phrase that are about when or where (dates, trip words, places, people), not what the photos
    show: "sunsets in Big Sur" -> ["in", "Big", "Sur"]; "my camping trip" -> ["my", "trip"] ("camping" stays a look)."""
    from .searcheval.understand import parse_dates
    rest = parse_dates(phrase)[2].lower()
    rest_words = set(re.findall(r"[\w']+", rest))
    out = []
    for w in re.findall(r"[\w']+", phrase):
        lw = w.lower()
        if (lw not in rest_words or lw in TRIP_WORDS or lw in engine.STOP or known_place(lib, lw)
                or any(lw in p.lower().split() for p in lib.person_names) or lw.rstrip("'s") in {p.split()[0].lower() for p in lib.person_names}):
            out.append(w)
    return out


def backs_when(when_: str, request: str) -> bool:
    """The time phrase the model gave is in the words: shares a word that isn't a trip word ("my Hawaii trip" for
    "the ski trip" doesn't), or is a date."""
    if _ISO.search(when_):          # dates copied from an earlier answer: when the words have a date, or point back to one
        return bool(re.search(r"\d", request) or THAT_TIME.search(request))
    trip = r"\b(trip|vacation|holiday|getaway|weekend)\b"
    if re.search(trip, when_, re.I) and not re.search(trip, request, re.I) and not THAT_TIME.search(request):
        return False                # "my city trip" for "only in the city"
    return bool((words_of(when_) - {stem(w) for w in TRIP_WORDS}) & words_of(request))


def _for_quick(request: str) -> str:
    """The words for quick understanding without chat phrasing: "show me", "give me" and "can you find me" aren't the
    person asking to be in the photos."""
    return re.sub(r"\b(show|give|find|get|send|let)\s+me\b", r"\1", request, flags=re.I)


def resolve_people(lib: Library, names: list[str]) -> tuple[list[str], list[str]]:
    """Names as the person wrote them ("Sam") -> People names ("Sam Example"); and the ones no one in People has."""
    found, unknown = [], []
    for n in names:
        nl = (n or "").strip().lower()
        if not nl:
            continue
        hit = [p for p in lib.person_names if p.lower() == nl] or \
              [p for p in lib.person_names if p.split()[0].lower() == nl] or \
              [p for p in lib.person_names if whole(nl).search(p)]
        if hit:
            best = max(hit, key=lambda p: lib.person_names[p])
            if best not in found:
                found.append(best)
        else:
            unknown.append(n.strip())
    return found, unknown


# ---- dates -----------------------------------------------------------------------------------

def _d(t: float) -> date:
    return datetime.fromtimestamp(t).date()


def span_label(a: str | date, b: str | date) -> str:
    """"Jun 3–10, 2025", "Jun 28 – Jul 2, 2025", "Dec 20, 2025 – Jan 1, 2026", "Jun 3, 2025"."""
    a = date.fromisoformat(a) if isinstance(a, str) else a
    b = date.fromisoformat(b) if isinstance(b, str) else b
    if a == b:
        return f"{a:%b} {a.day}, {a.year}"
    if a.year != b.year:
        return f"{a:%b} {a.day}, {a.year} – {b:%b} {b.day}, {b.year}"
    if a.month == b.month:
        return f"{a:%b} {a.day}–{b.day}, {a.year}"
    return f"{a:%b} {a.day} – {b:%b} {b.day}, {a.year}"


def _count(lib: Library, a: str, b: str) -> int:
    t0 = datetime.fromisoformat(a).timestamp()
    t1 = datetime.fromisoformat(b).replace(hour=23, minute=59, second=59).timestamp()
    return int(((lib.created >= t0) & (lib.created <= t1)).sum())


_ISO = re.compile(r"(\d{4}-\d{2}-\d{2})(?:\s*(?:to|–|—|-|\.\.|until|through)\s*(\d{4}-\d{2}-\d{2}))?")


def when(lib: Library, phrase: str | None, today: date | None = None, limit: int = 3) -> dict:
    """{"kind": "dates" | "trips" | "none", "candidates": [{"from", "to", "label", "count"}]}: what a time phrase means
    in this library, best first. Relative phrases are resolved by rule; anything else by the library's own days."""
    from .searcheval.understand import parse_dates
    phrase = (phrase or "").strip()
    if not phrase:
        return {"kind": "none", "candidates": []}
    if m := _ISO.search(phrase):
        a, b = m.group(1), m.group(2) or m.group(1)
        a, b = min(a, b), max(a, b)
        return {"kind": "dates", "candidates": [{"from": a, "to": b, "label": span_label(a, b), "count": _count(lib, a, b)}]}
    from .searcheval.understand import local_today
    t = today or local_today()
    if m := re.fullmatch(r"(?:in |last |this )?may(?: (\d{4}))?", phrase.lower()):    # "may" is left to the year rule there
        y = int(m.group(1)) if m.group(1) else (t.year if t.month >= 5 else t.year - 1)
        a, b = f"{y}-05-01", f"{y}-05-31"
        return {"kind": "dates", "candidates": [{"from": a, "to": b, "label": span_label(a, b), "count": _count(lib, a, b)}]}
    a, b, rest = parse_dates(phrase, today)
    rest_words = [w for w in content_words(rest) if w not in TRIP_WORDS]
    if a and not rest_words:
        return {"kind": "dates", "candidates": [{"from": a, "to": b, "label": span_label(a, b), "count": _count(lib, a, b)}]}
    found = trips(lib, rest if a else phrase, within=(a, b) if a else None, limit=limit)
    if not found and a:
        return {"kind": "dates", "candidates": [{"from": a, "to": b, "label": span_label(a, b), "count": _count(lib, a, b)}]}
    return {"kind": "trips" if found else "none", "candidates": found}


def span_of(lib: Library, ids: list[str]) -> dict:
    """When these photos were taken, as when() answers: their days, a run of days at a time (most photos first)."""
    sel = np.zeros(len(lib.ids), dtype=bool)
    for u in ids:
        if (i := lib.pos.get(u)) is not None:
            sel[i] = True
    out = []
    for r in sorted(_runs(lib, sel), key=lambda r: -len(r["ix"]))[:3]:
        name = " & ".join([p for p, _ in Counter(p for i in r["ix"] for p in (lib.places[i] or "").split("|")[:2] if p).most_common(2)])
        a, b = r["from"].isoformat(), r["to"].isoformat()
        out.append({"from": a, "to": b, "label": (f"{name} · " if name else "") + span_label(a, b), "count": len(r["ix"])})
    return {"kind": "dates" if out else "none", "candidates": out}


def _runs(lib: Library, sel: np.ndarray) -> list[dict]:
    """The library's days as runs: consecutive days (a gap of at most one day) at home, or away at the same place.
    Home is the place on the most days. Each run: first and last day, photo positions, places, people."""
    if not sel.any():
        return []
    pos = np.flatnonzero(sel)
    pos = pos[np.argsort(lib.created[pos])]
    days: dict[date, list[int]] = defaultdict(list)
    for i in pos:
        days[_d(lib.created[i])].append(int(i))

    def places_of(ix):
        c = Counter()
        for i in ix:
            for p in (lib.places[i] or "").split("|")[:3]:
                if p:
                    c[p] += 1
        return c
    day_place = {d: places_of(ix) for d, ix in days.items()}
    on_days = Counter(p for c in day_place.values() for p in c)
    home = on_days.most_common(1)[0][0] if on_days and on_days.most_common(1)[0][1] > max(3, len(days) * 0.25) else None
    runs: list[dict] = []
    for d in sorted(days):
        top = {p for p, _ in day_place[d].most_common(3)}
        away = bool(top) and home not in top
        r = runs[-1] if runs else None
        if r and (d - r["to"]).days <= 2 and r["away"] == away and (not away or not r["top"] or (top & r["top"]) or not top):
            r["to"] = d
            r["ix"] += days[d]
            r["top"] |= top
        else:
            runs.append({"from": d, "to": d, "ix": list(days[d]), "away": away, "top": set(top)})
    return runs


def trips(lib: Library, phrase: str, within: tuple[str, str] | None = None, limit: int = 3) -> list[dict]:
    """Runs of days that fit a vague time phrase ("my vacation", "Hawaii", "Sarah's wedding", "the ski trip"), best
    first: a place or person it names must be there, other words count by labels and by what the photos look like."""
    from .searcheval.understand import find_places
    sel = np.ones(len(lib.ids), dtype=bool)
    if within:
        sel &= lib.created >= datetime.fromisoformat(within[0]).timestamp()
        sel &= lib.created <= datetime.fromisoformat(within[1]).replace(hour=23, minute=59, second=59).timestamp()
    runs = _runs(lib, sel)
    if not runs:
        return []
    low = phrase.lower()
    places = find_places(lib, low)
    for w in re.findall(r"[\w']+", low):        # a single known place word ("hawaii", "tahoe") the index lists
        if len(w) >= 4 and w not in TRIP_WORDS and w not in places and any(whole(w).search(p) for p in lib.place_names):
            places.append(w)
    people, _ = resolve_people(lib, [w for w in re.findall(r"[A-Za-z][\w]+", phrase.replace("'s", "")) if len(w) >= 3
                                     and w.lower() not in engine.STOP and w.lower() not in TRIP_WORDS
                                     and not any(whole(w).search(p) for p in places)])
    people = [p for p in people if any(whole(w).search(p) for w in re.findall(r"[\w]+", low) if len(w) >= 3)]
    rest = low
    for x in places + [w for p in people for w in p.lower().split()]:
        rest = re.sub(r"(?<![\w])" + re.escape(x.lower()) + r"('s)?(?![\w])", " ", rest)
    rest_words = [w for w in content_words(rest) if w not in TRIP_WORDS]
    vis = None
    if rest_words:
        q = engine.embed_text(" ".join(rest_words))
        vis = engine._z(lib.mat @ q)
    trip_like = bool(words_of(phrase) & {stem(w) for w in TRIP_WORDS - {"time", "when", "we", "went", "was", "were", "last", "our"}})
    if not (places or people or trip_like or set(rest_words) & {stem(w) for w in EVENT_WORDS}):
        return []           # "hot girl" isn't a time: only places, people, trips and events are looked up
    scored = []
    for r in runs:
        ix = np.array(r["ix"])
        s, ok = 0.0, True
        if places:
            frac = float(np.mean([any(whole(p).search(lib.places[i]) for p in places) for i in ix]))
            ok &= frac > 0
            s += 3 * frac
        for p in people:
            frac = float(np.mean([p in (lib.people[i] or "").split("|") for i in ix]))
            ok &= frac > 0
            s += 2 * frac
        if rest_words:
            cov = lib.coverage(rest_words)[ix]
            v = np.sort(vis[ix])[-5:].mean()
            s += 1.5 * float(cov.mean()) + 0.5 * float(v)
        if trip_like or not (places or people or rest_words):
            s += (1.0 if r["away"] else 0.0) + 0.3 * min(3, (r["to"] - r["from"]).days)
        s += 0.15 * math.log(len(ix) + 1)
        if ok:
            scored.append((s, r))
    scored.sort(key=lambda x: -x[0])
    out = []
    for s, r in scored[:limit]:
        name = " & ".join([p for p, _ in Counter(p for i in r["ix"] for p in (lib.places[i] or "").split("|")[:2] if p).most_common(2)])
        a, b = r["from"].isoformat(), r["to"].isoformat()
        out.append({"from": a, "to": b, "label": (f"{name} · " if name else "") + span_label(a, b), "count": len(r["ix"])})
    return out


# ---- searching -------------------------------------------------------------------------------

def _clean_list(v) -> list[str]:
    if v is None:
        return []
    if isinstance(v, str):
        v = [x for x in re.split(r"\s*,\s*", v)] if "," in v else [v]
    return [str(x).strip() for x in v if x and str(x).strip() and str(x).strip().lower() not in ("null", "none")]


def _samples(db: sqlite3.Connection, ids: list[str]) -> list[str]:
    """A few words for each of the first photos: what's in it and where ("beach ocean · Santa Cruz")."""
    out = []
    for d in S.describe(db, ids[:5]):
        bits = [" ".join(w for w in d["labels"][:2] if w)]
        if d["places"] and d["places"][0]:
            bits.append(d["places"][0])
        s = " · ".join(b for b in bits if b)
        if s:
            out.append(s)
    return out


def _finish(db: sqlite3.Connection, lib: Library, plan: dict, r, offset: int = 0, extra: dict | None = None) -> dict:
    ids = r.ids[offset:]
    h = H.new_set(db, ids)
    H.set_plan(db, h, {"plan": plan, "shown": offset + len(ids)})
    strong = max(0, r.strong - offset)
    out = {"set": h, "count": len(ids), "strong": min(strong, len(ids)), "total": r.total,
           "more": r.total > offset + len(ids)}
    if plan.get("avoids"):
        out["moved_down"] = r.avoided
        out["avoid"] = plan["avoids"]
    if plan.get("people"):
        out["people"] = plan["people"]
    if r.unmatched_places:
        out["unmatched_places"] = r.unmatched_places
    out["samples"] = _samples(db, ids[:max(1, min(5, strong or 5))])
    return out | (extra or {})


def find(db: sqlite3.Connection, lib: Library, looks=None, people=None, places=None, when_: str | None = None,
         avoid=None, kind: str | None = None, request: str | None = None, date_from: str | None = None,
         date_to: str | None = None, today: date | None = None) -> dict:
    """find_photos. With `request` (the person's own words), filters they don't back are dropped and theirs fill gaps:
    names and places they leave out ("not with Jordan", "aren't in Hawaii", "except the videos", "without people")
    become filters that leave those photos out, "favorites" or "hearted" keeps favorited photos, and a place the library doesn't have
    stays part of what the photos should show ("the golden gate bridge")."""
    from .searcheval.understand import quick_plan
    looks, people, places, avoid = _clean_list(looks), _clean_list(people), _clean_list(places), _clean_list(avoid)
    kind = kind if kind in ("photo", "video") else None
    dropped: list[str] = []
    quick: dict = {}
    not_people: list[str] = []
    not_places: list[str] = []
    favorite = nobody = False
    owner_event = None
    if request:
        quick = quick_plan(lib, _for_quick(request), today)
        for name, vals in (("people", people), ("places", places)):
            keep = [v for v in vals if mentioned(v, request)]
            dropped += [v for v in vals if v not in keep]
            vals[:] = keep
        if when_ and not backs_when(when_, request):
            dropped.append(when_); when_ = None
        if when_:               # "Maui wedding" for "show me the wedding": a place or name the words don't have goes
            ws = re.findall(r"[\w']+", when_)
            kept = [w for w in ws if mentioned(w, request) or not (known_place(lib, w) or resolve_people(lib, [w])[0])]
            if len(kept) < len(ws):
                dropped.append(when_)
                when_ = " ".join(kept) if content_words(" ".join(kept)) else None
        owner_event = re.search(r"\b(\w+)'s\s+(?:b-?day|birthday|wedding|party|graduation|shower|engagement|retirement|funeral|concert|game|recital)\b", request, re.I)
        if owner_event and not resolve_people(lib, [owner_event.group(1)])[0]:
            owner_event = None
        if owner_event and not when_:
            when_ = owner_event.group(0)              # "Jordan's wedding": esoji looks up the day
        if owner_event:
            people = [p for p in people if not mentioned(p, owner_event.group(1))]
        if not when_ and re.search(r"\b(trip|vacation|holiday|getaway|honeymoon|weekend away)\b", request, re.I):
            when_ = visual_words(request, []) or request          # "the ski trip": esoji looks the trip up
        if (date_from or date_to) and not re.search(r"\d{4}", request) and not quick.get("date_from"):
            date_from = date_to = None
        neg = NEGATED.search(request)
        if avoid and not neg:
            dropped += avoid; avoid = []
        if neg and not avoid:
            avoid = negations(request)
        low = request.lower()
        not_people = negated_names(lib, request)
        nobody = bool(NOBODY.search(request))
        favorite = bool(FAVORITE.search(request)) and not re.search(r"^\s*(?:please\s+)?(?:heart|favou?rite|fave)\b|\balbum\b", request, re.I)
        if NOT_VIDEO.search(request):
            kind = "photo"
        elif kind == "video" and not re.search(r"\b(videos?|clips?|footage|movies?)\b", low):
            kind = None
        elif kind == "photo" and not re.search(r"\b(only|just)\s+(photos?|pictures?|stills?)\b|\b(no|not|without)\s+videos?\b", low):
            kind = None
        kind = kind or (quick.get("kind") if quick.get("kind") in ("video",) else None)
        # what the words leave out: a person, a place, videos or people at all are filters, not things to look less like
        rest = []
        for a in avoid:
            if any(mentioned(a, p) for p in not_people) or a.lower() in ("people", "persons", "anyone", "one", "videos", "video", "clips"):
                continue
            if known_place(lib, a):
                not_places.append(a)
                continue
            rest.append(a)
        avoid = rest
    found_people, unknown = resolve_people(lib, people)
    if request:             # "my dog" as a person: say "no one named" only for a name typed with a capital
        unknown = [u for u in unknown if re.search(r"(?<![\w])" + re.escape(u[:1].upper() + u[1:]) + r"(?![\w])", request)]
    for p in quick.get("people") or []:
        if p not in found_people and not (request and owner_event and mentioned(p, owner_event.group(1))):
            found_people.append(p)
    found_people = [p for p in found_people if p not in not_people]
    places = list(dict.fromkeys(places + [p for p in quick.get("places") or [] if not any(whole(p).search(x) for x in places)]))
    if request:
        for m in re.finditer(r"\b[A-Z][a-z]+(?:\s+[A-Z][a-z]+){0,2}\b", request):
            n = m.group(0)
            if known_place(lib, n) and n.lower() in lib.place_names and not any(mentioned(n, x) for x in places + not_places) \
                    and not resolve_people(lib, [n])[0]:
                places.append(n)
    places = [p for p in places if not any(mentioned(p, x) for x in not_places)]
    unmatched = [p for p in places if not known_place(lib, p)]
    places = [p for p in places if p not in unmatched]
    # a place no photo has: said only when the person typed it as a name ("Tokyo"), otherwise it's what to look for
    unmatched_note = [p for p in unmatched if request and re.search(r"(?<![\w])" + re.escape(p[:1].upper() + p[1:]) + r"(?![\w])", request)]
    resolved = None
    cands: list[dict] = []
    if when_:
        w = when(lib, when_, today)
        cands = w["candidates"] if w["kind"] == "trips" else []
        if w["candidates"]:
            resolved = w["candidates"][0] | {"phrase": when_, "others": len(w["candidates"]) - 1}
            date_from, date_to = resolved["from"], resolved["to"]
        elif re.search(r"\b(trip|vacation|holiday|when|time|day|week|month|year|summer|winter|spring|fall|autumn)\b|\d{4}", when_, re.I):
            resolved = {"phrase": when_, "unresolved": True}
        else:
            dropped.append(when_); when_ = None        # "sunsets anywhere" isn't a time
    elif not (date_from or date_to) and quick.get("date_from"):
        date_from, date_to = quick["date_from"], quick["date_to"]
    if date_from and not resolved:
        resolved = {"from": date_from, "to": date_to or date_from, "label": span_label(date_from, date_to or date_from)}
    seen, alts = set(), []
    for l in looks:
        t = l.strip(" .,!?")
        if t and t.lower() not in seen:
            seen.add(t.lower()); alts.append(t)
    drop = (when_words(lib, when_) if when_ else []) + avoid + not_places + places + [w for p in found_people + not_people for w in p.split()]
    if found_people:
        drop += KIN             # "my mom Priya": Priya is who; "my mom" isn't what the photo shows
    if nobody:
        drop += ["people", "nobody", "no one"]
    if favorite:
        drop += [m.group(0) for m in FAVORITE.finditer(request or "")]
    text = visual_words(request, drop) if request else None
    filters = found_people or places or date_from or kind or favorite or not_people or not_places or nobody or avoid
    if request and not text and filters:
        alts = []           # "Sam last summer": a pure filter; the model's phrasings would only re-say the filters
    elif not text:
        text = alts[0] if alts else None
    alts = [a for a in alts if a.lower() != (text or "").lower() and not (unmatched and a.lower() in [u.lower() for u in unmatched] and text)][:MAX_LOOKS]
    if not text and not alts and not filters:
        return {"error": "say what the photos show, who is in them, where or when"}
    gone = labelled_out(lib, avoid, request)
    plan = engine.normalize({"text": text, "queries": alts, "people": found_people, "places": places,
                             "date_from": date_from, "date_to": date_to, "avoid": avoid, "kind": kind,
                             "quality": bool(quick.get("quality")), "not_people": not_people, "not_places": not_places,
                             "favorite": favorite, "nobody": nobody, "exclude": gone})
    r = engine.rank(lib, plan, k=PAGE, captions=True)
    beyond = words_of(text) - words_of(when_ or "") - {stem(w) for w in TRIP_WORDS}     # the person's words, not the model's
    if len(cands) > 1 and (text or alts) and beyond:
        # "the sunset at the beach from my vacation": of the trips it could be, the one whose best photos look most
        # like what's asked (raw similarity: z-scores within each trip can't be compared across trips). Not when the
        # look is the trip itself ("the camping trip"): then the trip lookup's own order stands.
        sim = np.max([lib.mat @ engine.embed_text(t) for t in [text] + alts if t], axis=0)
        def fit(c):
            t0 = datetime.fromisoformat(c["from"]).timestamp()
            t1 = datetime.fromisoformat(c["to"]).replace(hour=23, minute=59, second=59).timestamp()
            m = (lib.created >= t0) & (lib.created <= t1)
            return float(np.sort(sim[m])[-3:].mean()) if m.any() else -9.0
        c = max(cands, key=fit)
        if c is not cands[0]:
            plan = dict(plan, date_from=c["from"], date_to=c["to"])
            r = engine.rank(lib, plan, k=PAGE, captions=True)
            resolved = c | {"phrase": when_, "others": len(cands) - 1}
    extra: dict = {"text": text or (alts[0] if alts else None)}
    if kind:
        extra["kind"] = kind
    if resolved:
        extra["dates"] = resolved
    if found_people:
        extra["people"] = found_people
    if not_people:
        extra["not_people"] = not_people
    if not_places:
        extra["not_places"] = not_places
    if favorite:
        extra["favorite"] = True
    if nobody:
        extra["nobody"] = True
    if unknown:
        extra["unknown_people"] = unknown
    if plan["places"]:
        extra["places"] = plan["places"]
    if dropped:
        extra["ignored"] = dropped
    if gone:
        extra["left_out"] = len(gone)
    out = _finish(db, lib, plan, r, extra=extra)
    if unmatched_note:
        out["unmatched_places"] = unmatched_note
    return out


def bring_back(request: str) -> list[str]:
    """What the words ask to have back: "bring back the vans", "put the vans back", "show the dogs again"."""
    out = []
    for m in BRING_BACK.finditer(request or ""):
        x = next(g for g in (m.group("x"), m.group("y"), m.group("z")) if g)
        x = _TAIL.sub("", _FILLER.sub("", x.strip())).strip()
        if x and x.lower() not in engine.STOP:
            out.append(x.lower())
    return out


def refine(db: sqlite3.Connection, lib: Library, set_handle: str, less_like=None, more_like=None, remove=None,
           keep_people=None, drop_people=None, places=None, when_: str | None = None, request: str | None = None,
           today: date | None = None) -> dict:
    """refine: the set's own ranking with changes, as a new set (the old one stays). With the person's words: "just the
    food" narrows to what they name, "just the videos" to videos, "everyone" / "anywhere" drop the people or place
    filter, and "bring back the vans" undoes leaving the vans out."""
    from .searcheval.understand import parse_dates, quick_plan
    base = H.plan_of(db, set_handle)
    if base:
        plan = dict(base["plan"])
    else:
        ids = H.set_uuids(db, set_handle)
        if not ids:
            return {"error": f"there's no set {set_handle}; use one from find_photos"}
        plan = engine.normalize({"within": ids})
    less, keep, drop, places = _clean_list(less_like), _clean_list(keep_people), _clean_list(drop_people), _clean_list(places)
    changes: dict = {}
    back: list[str] = []
    only = None
    if request:
        back = bring_back(request)
        if not NEGATED.search(request):
            less = [x for x in less if mentioned(x, request)]
        elif not less:
            less = negations(request)
        less = [x for x in less if not any(mentioned(x, b) for b in back)]
        negated = set(negated_names(lib, request))
        keep = [p for p in keep + drop if mentioned(p, request)]
        drop = []
        places = [p for p in places if mentioned(p, request)]
        if when_ and not backs_when(when_, request):
            when_ = None
        from .searcheval.understand import find_places
        if when_ and not (parse_dates(when_, today)[0] or _ISO.search(when_) or find_places(lib, when_.lower())
                          or re.search(r"\b(trip|vacation|holiday|getaway|weekend)\b", when_, re.I) or HOLIDAY.search(when_)):
            when_ = None              # "only in the city" isn't a time
        q = quick_plan(lib, _for_quick(request), today)
        for p in q.get("people") or []:
            if p not in keep:
                keep.append(p)
        kp_all, unknown_names = resolve_people(lib, keep)
        drop = [p for p in kp_all if p in negated]
        less = [x for x in less if not any(mentioned(x, p) for p in kp_all)]     # "without Jordan" is a filter
        for u in unknown_names:          # "drop_people: van": a small model's way of saying less like vans
            if NEGATED.search(request) and not any(mentioned(u, l) for l in less):
                less.append(u)
        keep = [p for p in kp_all if p not in negated] + [
            u for u in unknown_names if not NEGATED.search(request)
            and re.search(r"(?<![\w])" + re.escape(u[:1].upper() + u[1:]) + r"(?![\w])", request)]
        if not when_ and q.get("date_from"):
            when_ = f"{q['date_from']} to {q['date_to']}"
        places += [p for p in q.get("places") or [] if p not in [x.lower() for x in places]]
        # what's left a person names to narrow to: "just the food", "only the birthday", "only in the city"
        if NARROW.search(request) and not back:
            words = re.sub(NARROW, " ", request)
            drop_words = [w for p in kp_all for w in p.split()] + places + less + [m.group(0) for m in FAVORITE.finditer(request)]
            v = visual_words(words, drop_words + [w for p in kp_all for w in p.lower().split()])
            v = re.sub(r"\b(?:videos?|clips?|footage|ones?|those|these|them|some|people|everyone)\b", " ", v or "", flags=re.I)
            v = re.sub(r"\s+", " ", v).strip()
            v = re.sub(r"^(?:(?:now|actually|okay|ok|and|also|then|so|the|in|at|from|with|of|a|an)\s+)+", "", v, flags=re.I).strip()
            if v and content_words(v) and not known_place(lib, v):
                only = v
        if WIDER_PEOPLE.search(request) or WIDER_PLACES.search(request) or WIDER_DATES.search(request):
            only = None         # "now everyone, not just Sam" widens; nothing in it is a look
            less = [x for x in less if not re.search(r"\bjust\b", x) and not any(mentioned(x, p) for p in lib.person_names)]
        if WIDER_PEOPLE.search(request) and plan.get("people"):
            changes["wider"] = (changes.get("wider") or []) + ["people"]
            plan["people"] = []
            keep = []
        if WIDER_PLACES.search(request) and plan.get("places"):
            changes["wider"] = (changes.get("wider") or []) + ["places"]
            plan["places"] = []
            places = []
        if WIDER_DATES.search(request) and plan.get("date_from"):
            changes["wider"] = (changes.get("wider") or []) + ["dates"]
            plan["date_from"] = plan["date_to"] = None
            when_ = None
        if ONLY_VIDEO.search(request):
            plan["kind"] = "video"; changes["kind"] = "video"
        elif NOT_VIDEO.search(request):
            plan["kind"] = "photo"; changes["kind"] = "photo"
        if FAVORITE.search(request) and not plan.get("favorite"):
            plan["favorite"] = True; changes["favorite"] = True
        if NOBODY.search(request):
            plan["nobody"] = True; changes["nobody"] = True
            less = [x for x in less if x.lower() not in ("people", "persons", "anyone", "one")]
    if when_ and not parse_dates(when_, today)[0] and not _ISO.search(when_):
        from .searcheval.understand import find_places
        if (fp := find_places(lib, when_.lower())):      # "just the ones from Half Moon Bay" as a time: it's a place
            places += [p for p in fp if p not in [x.lower() for x in places]]
            when_ = None
    kp, unknown = resolve_people(lib, keep)
    dp, not_people = resolve_people(lib, drop)
    for x in not_people:          # "drop_people: van": a small model's way of saying less like vans
        if x.lower() not in [l.lower() for l in less] and not any(mentioned(x, l) for l in less):
            less.append(x)
    like = [u for u in H.resolve(db, _clean_list(more_like))]
    gone = [u for u in H.resolve(db, _clean_list(remove))]
    if back:
        before = list(plan.get("avoids") or [])
        plan["avoids"] = [a for a in before if not any(mentioned(a, b) for b in back)]
        plan["avoid"] = ", ".join(plan["avoids"]) or None
        returned = [a for a in before if a not in plan["avoids"]]
        np_before = list(plan.get("not_people") or [])
        plan["not_people"] = [p for p in np_before if not any(mentioned(p, b) for b in back)]
        returned += [p for p in np_before if p not in plan["not_people"]]
        if returned:
            changes["back"] = returned
            back_ids = set(labelled_out(lib, returned, "without"))
            plan["exclude"] = [u for u in plan.get("exclude") or [] if u not in back_ids]
    if less:
        plan["avoids"] = list(dict.fromkeys((plan.get("avoids") or []) + less))
        plan["avoid"] = ", ".join(plan["avoids"])
        changes["less"] = less
        if (out := labelled_out(lib, less, request)):
            plan["exclude"] = list(dict.fromkeys((plan.get("exclude") or []) + out))
            changes["left_out"] = len(out)
    if kp:
        plan["people"] = list(dict.fromkeys((plan.get("people") or []) + kp)); changes["with"] = kp
    if dp:
        plan["not_people"] = list(dict.fromkeys((plan.get("not_people") or []) + dp)); changes["without"] = dp
        plan["people"] = [p for p in plan.get("people") or [] if p not in dp]
    if places:
        known = [p for p in places if known_place(lib, p)]
        if known:
            plan["places"] = known; changes["places"] = known
        else:
            only = " ".join(x for x in [only] + places if x)
            places = []
    if only:
        plan["text"] = f"{plan['text']} {only}" if plan.get("text") and only.lower() not in plan["text"].lower() else (plan.get("text") or only)
        if plan.get("text") != only and only.lower() not in (base or {}).get("plan", {}).get("text", "").lower():
            plan["queries"] = [only]
        changes["only"] = only
    if when_:
        w = when(lib, when_, today)
        if w["candidates"]:
            c = w["candidates"][0]
            a, b = c["from"], c["to"]
            if plan.get("date_from") and plan.get("date_to"):       # narrow, never widen
                a, b = max(a, plan["date_from"]), min(b, plan["date_to"])
            plan["date_from"], plan["date_to"] = a, b
            changes["dates"] = {"from": a, "to": b, "label": span_label(a, b) if a <= b else "no days in common"}
    if like:
        plan["like"] = list(dict.fromkeys((plan.get("like") or []) + like)); changes["like"] = len(like)
    if gone:
        plan["exclude"] = list(dict.fromkeys((plan.get("exclude") or []) + gone)); changes["removed"] = len(gone)
    if unknown:
        changes["unknown_people"] = unknown
    if not (less or kp or dp or places or "dates" in changes or like or gone or only or changes.get("back")
            or changes.get("wider") or changes.get("kind") or changes.get("favorite") or changes.get("nobody")):
        return {"error": "nothing to change: give less_like, more_like, remove, keep_people, drop_people, places or when",
                **({"unknown_people": changes["unknown_people"]} if changes.get("unknown_people") else {})}
    plan = engine.normalize(plan)
    r = engine.rank(lib, plan, k=PAGE, captions=True)
    if only:
        # "just the food": only the photos that show it: the ones whose scene words say so when some do (Apple's
        # labels), else the clear matches. Later changes stay within them.
        cov = lib.coverage(content_words(only))
        labelled = [u for u in r.ids if cov[lib.pos[u]] > 0]
        if base and base["plan"].get("text"):       # within what the earlier search clearly found ("dogs" → "only in the city")
            r0 = engine.rank(lib, engine.normalize(base["plan"]), k=PAGE, captions=True)
            clear = set(r0.ids[:r0.strong]) if r0.strong else set()
            labelled = [u for u in labelled if u in clear] if clear and any(u in clear for u in labelled) else labelled
        keep = labelled if labelled else (r.ids[:r.strong] if 0 < r.strong < len(r.ids) else None)
        if keep and len(keep) < len(r.ids):
            r = dataclasses.replace(r, ids=keep, total=len(keep), strong=min(r.strong, len(keep)) or len(keep))
            plan["within"] = list(keep)
    return _finish(db, lib, plan, r, extra={"from_set": set_handle, "changes": changes})


def more(db: sqlite3.Connection, lib: Library, set_handle: str) -> dict:
    """more: the next PAGE photos of the same ranking, as a new set."""
    base = H.plan_of(db, set_handle)
    if not base:
        return {"error": f"{set_handle} has no more pages; use a set from find_photos or refine"}
    plan, shown = base["plan"], int(base.get("shown") or 0)
    r = engine.rank(lib, plan, k=shown + PAGE, captions=True)
    if len(r.ids) <= shown:
        return {"set": None, "count": 0, "total": r.total, "more": False, "from_set": set_handle, "after": shown}
    return _finish(db, lib, plan, r, offset=shown, extra={"from_set": set_handle, "after": shown})
