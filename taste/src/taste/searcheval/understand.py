"""Quick understanding: turn a query into a search plan with rules and the library's own names, no language model.

Runs on every keystroke, so it must take a millisecond. It recognises:
    people   names in Photos People ("Biscuit"), "me" / "I" (the person most often in your photos),
             "my dog" / "the dog" (the one named pet: a person whose photos are mostly labelled Dog)
    places   place names the library knows ("Yosemite", "Grand Canyon"), longest match first
    dates    years, months, seasons, "last summer", "last year", "this month", "yesterday", Christmas, New Year
    kind     video(s)/clip(s), screenshot(s), photo(s)
    quality  good / best / favorite-worthy / frame
What's left is what it should look like (text). A query that was only a time or a place becomes a pure filter.
The planner (Qwen on this Mac, or Claude) refines this later for harder requests.
"""
from __future__ import annotations

import calendar
import re
from datetime import date, timedelta

from .engine import Library, STOP, content_words

MONTHS = {m.lower(): i for i, m in enumerate(calendar.month_name) if m}
MONTHS.update({m.lower(): i for i, m in enumerate(calendar.month_abbr) if m})
MONTHS.pop("may", None)   # "may" is usually a verb; "May 2026" still works through the year rule below
SEASONS = {"spring": (3, 5), "summer": (6, 8), "fall": (9, 11), "autumn": (9, 11), "winter": (12, 2)}
QUALITY = re.compile(r"\b(good|great|best|nicest|beautiful|stunning|amazing|favou?rites?|frame[- ]?worthy|frame|keepers?)\b")
KIND = {"video": "video", "videos": "video", "clip": "video", "clips": "video", "footage": "video",
        "screenshot": "screenshot", "screenshots": "screenshot", "photo": "photo", "photos": "photo"}
ME = {"me", "myself", "selfie", "selfies"}
GENERIC_PLACE_WORDS = {"lake", "beach", "river", "mountain", "mountains", "park", "forest", "desert", "ocean", "sea",
                       "home", "city", "island", "bay", "valley", "canyon", "creek", "falls", "trail", "road", "camp",
                       "united states", "us", "canada", "mexico", "america", "north", "south", "east", "west"}


def _month_range(y: int, m: int) -> tuple[date, date]:
    return date(y, m, 1), date(y, m, calendar.monthrange(y, m)[1])


def local_today() -> date:
    """Today, or ESOJI_TODAY (YYYY-MM-DD) when a benchmark pins it so relative dates mean the same on every run
    (scripts/bench/chat_bench.py; the app never sets it)."""
    import os
    v = os.environ.get("ESOJI_TODAY")
    try:
        return date.fromisoformat(v) if v else date.today()
    except ValueError:
        return date.today()


def parse_dates(q: str, today: date | None = None) -> tuple[str | None, str | None, str]:
    """(date_from, date_to, query with the date words removed)."""
    t = today or local_today()
    s = q.lower()
    span = None

    def take(pattern: str):
        nonlocal s
        m = re.search(pattern, s)
        if m:
            s = (s[:m.start()] + " " + s[m.end():]).strip()
        return m

    if m := take(r"\b(christmas|xmas)\s*(\d{4})?\b"):
        y = int(m.group(2)) if m.group(2) else (t.year if t >= date(t.year, 12, 20) else t.year - 1)
        span = (date(y, 12, 20), date(y + 1, 1, 1))
    elif m := take(r"\bnew year'?s?( eve)?\s*(\d{4})?\b"):
        y = int(m.group(2)) if m.group(2) else (t.year if t.month == 12 else t.year)
        span = (date(y - 1, 12, 30), date(y, 1, 2)) if m.group(2) else (date(t.year - 1, 12, 30), date(t.year, 1, 2))
    elif m := take(r"\b(last|this|past)\s+(spring|summer|fall|autumn|winter)\b"):
        a, b = SEASONS[m.group(2)]
        if m.group(1) == "this":
            y = t.year if b > a else (t.year if t.month == 12 else t.year - 1)
        elif b > a:   # the most recent one that has ended
            y = t.year if t.month > b else t.year - 1
        else:         # winter: Dec of y to Feb of y+1
            y = t.year - 1 if t.month >= 3 else t.year - 2
        span = (date(y, a, 1), _month_range(y + (1 if b < a else 0), b)[1])
    elif m := take(r"\b(spring|summer|fall|autumn|winter)\s+(?:of\s+)?(\d{4})\b"):
        a, b = SEASONS[m.group(1)]
        y = int(m.group(2))
        span = (date(y, a, 1), _month_range(y + (1 if b < a else 0), b)[1])
    elif m := take(r"\b(" + "|".join(sorted(MONTHS, key=len, reverse=True)) + r"|may)\s+(?:of\s+)?(\d{4})\b"):
        mo = MONTHS.get(m.group(1), 5)
        span = _month_range(int(m.group(2)), mo)
    elif m := take(r"\b(?:in\s+)?(" + "|".join(sorted(MONTHS, key=len, reverse=True)) + r")\b"):
        mo = MONTHS[m.group(1)]
        y = t.year if mo <= t.month else t.year - 1     # the most recent one
        span = _month_range(y, mo)
    elif m := take(r"\blast year\b"):
        span = (date(t.year - 1, 1, 1), date(t.year - 1, 12, 31))
    elif m := take(r"\bthis year\b"):
        span = (date(t.year, 1, 1), t)
    elif m := take(r"\blast month\b"):
        first = t.replace(day=1) - timedelta(days=1)
        span = _month_range(first.year, first.month)
    elif m := take(r"\bthis month\b"):
        span = (t.replace(day=1), t)
    elif m := take(r"\b(last|past) week\b"):
        span = (t - timedelta(days=7), t)
    elif m := take(r"\byesterday\b"):
        span = (t - timedelta(days=1), t - timedelta(days=1))
    elif m := take(r"\btoday\b"):
        span = (t, t)
    elif m := take(r"\b(?:in\s+)?((?:19|20)\d{2})\b"):
        y = int(m.group(1))
        span = (date(y, 1, 1), date(y, 12, 31))
    s = re.sub(r"\b(from|during|in|on|of)\s*$", "", s).strip()
    if not span:
        return None, None, q
    return span[0].isoformat(), span[1].isoformat(), s


_DICT: set[str] | None = None


def _common_words() -> set[str]:
    """Lowercase dictionary words ("golden", "lake"): never treated as a place on their own. Proper nouns are
    capitalised in the dictionary, so "Venice" and "Yosemite" still count."""
    global _DICT
    if _DICT is None:
        try:
            _DICT = {w.strip() for w in open("/usr/share/dict/words") if w[:1].islower()}
        except OSError:
            _DICT = set()
        _DICT |= GENERIC_PLACE_WORDS
    return _DICT


_PLACE_INDEX: dict[int, dict[str, list[tuple[str, str]]]] = {}


def _place_index(lib: Library) -> dict[str, list[tuple[str, str]]]:
    """first word -> [(phrase to look for, place filter)], longest phrase first. Built once per library.
    A multi-word place is also findable by its first word when that word isn't a common word ("yosemite")."""
    key = id(lib)
    if key not in _PLACE_INDEX:
        common = _common_words()
        idx: dict[str, list[tuple[str, str]]] = {}
        for name, n in lib.place_names.items():
            if n < 3 or len(name) < 3:
                continue
            ws = name.split()
            if len(ws) == 1 and (name in common or n < 5):
                continue
            idx.setdefault(ws[0], []).append((name, name))
            if len(ws) > 1 and ws[0] not in common and len(ws[0]) >= 4:
                idx.setdefault(ws[0], []).append((ws[0], ws[0]))
        for v in idx.values():
            v.sort(key=lambda x: -len(x[0]))
        _PLACE_INDEX.clear()
        _PLACE_INDEX[key] = idx
    return _PLACE_INDEX[key]


def find_places(lib: Library, text: str) -> list[str]:
    idx = _place_index(lib)
    found = []
    for w in dict.fromkeys(re.findall(r"[\w']+", text)):
        for phrase, filt in idx.get(w, []):
            if re.search(r"(?<![\w])" + re.escape(phrase) + r"(?![\w])", text):
                if filt not in found:
                    found.append(filt)
                text = re.sub(r"(?<![\w])" + re.escape(phrase) + r"(?![\w])", " ", text)
                break
    return found


def quick_plan(lib: Library, q: str, today: date | None = None) -> dict:
    plan: dict = {}
    d0, d1, rest = parse_dates(q, today)
    if d0:
        plan["date_from"], plan["date_to"] = d0, d1
    s = " " + rest.lower() + " "

    # kind
    for w, k in KIND.items():
        if re.search(rf"\b{w}\b", s):
            if k != "photo" or "video" not in s:
                plan["kind"] = k
            if k != "photo":
                s = re.sub(rf"\b{w}\b", " ", s)
            break

    # people: Photos names (first names work too), "me", "my dog"
    people = []
    for full in sorted(lib.person_names, key=lambda p: -lib.person_names[p]):
        first = full.split()[0].lower()
        for form in (full.lower(), first):
            if len(form) >= 3 and re.search(rf"\b{re.escape(form)}\b", s):
                people.append(full)
                s = re.sub(rf"\b{re.escape(form)}('s)?\b", " ", s)
                break
    if lib.pet and re.search(r"\b(my|the|our) (dog|pup|puppy|doggo)\b", s):
        if lib.pet not in people:
            people.append(lib.pet)
        s = re.sub(r"\b(my|the|our) (dog|pup|puppy|doggo)\b", " dog ", s)
    if lib.owner and any(re.search(rf"\b{w}\b", s) for w in ME):
        if lib.owner not in people:
            people.append(lib.owner)
        if "selfie" not in s:
            for w in ME:
                s = re.sub(rf"\b{w}\b", " ", s)
    if people:
        plan["people"] = people
    if re.search(r"\b(alone|on (his|her|their) own|by (himself|herself|itself))\b", s) and lib.owner and lib.owner not in people:
        plan["not_people"] = [lib.owner]
        s = re.sub(r"\b(alone|on (his|her|their) own|by (himself|herself|itself))\b", " ", s)

    # places the library knows (skip generic words like "beach", which are better matched visually)
    places = find_places(lib, s)
    if places:
        plan["places"] = places
        for p in places:
            s = re.sub(r"(?<![\w])" + re.escape(p) + r"(?![\w])", " ", s)

    # negation: "no people", "without cars", "no one in it"
    s = re.sub(r"\b(no one|nobody|no-one)( in it| around)?\b", " no people ", s)
    m = re.search(r"\b(?:no|without|not)\s+([\w ]+?)(?=\s*(?:,|$|\band\b|\bbut\b|\bwith\b))", s.strip())
    if m:
        plan["avoid"] = m.group(1).strip()
        s = s.replace(m.group(0), " ")
        s = re.sub(r"\bbut\b", " ", s)

    if QUALITY.search(s):
        plan["quality"] = True
    text = re.sub(r"\s+", " ", s).strip(" ,.")
    words = [w for w in content_words(text) if not QUALITY.fullmatch(w)]
    if words:
        plan["text"] = text
        plan["words"] = words
    elif not plan.get("people") and not plan.get("places") and not d0 and not plan.get("kind") and not plan.get("quality"):
        plan["text"] = q          # nothing recognised at all: search for the words as typed
        plan["words"] = content_words(q)
    if d0 and not words:
        plan["quality"] = True    # "Christmas 2025": the best of that time first
    return plan
