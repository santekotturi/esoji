"""What Claude sees in place of private things, per chat conversation.

Claude never gets a photo's permanent id: a search hands it a set handle ("S3"), and it refers to one photo by its
place in a set ("S3.12"). Unless the person chose to share names, People names become aliases ("PERSON_A") in
everything that goes to Claude, and back into names in what esoji stores and shows. Albums are "ALBUM_1".

The mapping lives only in the local index (chat_handles), keyed by the app's conversation key (ESOJI_CONVERSATION,
set by the app for each chat), so the same person or photo gets a different handle in another conversation.
Aliases still say "the same person is in these photos": this is pseudonymisation, not anonymity.
"""
from __future__ import annotations

import json
import os
import re
import sqlite3
import time

SET = re.compile(r"^S(\d+)$")
ITEM = re.compile(r"^S(\d+)\.(\d+)$")
ALIAS = re.compile(r"\b(PERSON_[A-Z]{1,2}|ALBUM_\d+)\b")

EMAIL = re.compile(r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+")
# phone shapes (555 123 4567, (555) 123-4567, +1 555.123.4567, +44 20 7946 0958), not dates or counts
PHONE = re.compile(r"(?<![\w+])(?:\+\d{1,3}[\s.-]?)?(?:\(\d{2,4}\)|\d{2,4})[\s.-]\d{3,4}[\s.-]\d{3,4}(?![\w])")


_TABLE = """CREATE TABLE IF NOT EXISTS chat_handles (conv TEXT NOT NULL, handle TEXT NOT NULL, kind TEXT NOT NULL,
    value TEXT NOT NULL, created REAL NOT NULL, PRIMARY KEY (conv, handle));
CREATE INDEX IF NOT EXISTS chat_handles_value ON chat_handles(conv, kind, value);"""
_ready: set[int] = set()


def _ensure(db: sqlite3.Connection) -> None:
    """The table, even when the index was opened with an older schema file (an app that hasn't restarted since an
    update hands the tool server its own copy): without it every search would fail."""
    if id(db) not in _ready:
        db.executescript(_TABLE)
        _ready.add(id(db))


def conv() -> str:
    return os.environ.get("ESOJI_CONVERSATION") or "default"


def _letters(n: int) -> str:
    """0 -> A, 25 -> Z, 26 -> AA."""
    s = ""
    n += 1
    while n:
        n, r = divmod(n - 1, 26)
        s = chr(65 + r) + s
    return s


def _get(db: sqlite3.Connection, kind: str, value: str) -> str | None:
    _ensure(db)
    r = db.execute("SELECT handle FROM chat_handles WHERE conv = ? AND kind = ? AND value = ?", (conv(), kind, value)).fetchone()
    return r[0] if r else None


def _value(db: sqlite3.Connection, handle: str, kind: str) -> str | None:
    _ensure(db)
    r = db.execute("SELECT value FROM chat_handles WHERE conv = ? AND handle = ? AND kind = ?", (conv(), handle, kind)).fetchone()
    return r[0] if r else None


def _count(db: sqlite3.Connection, kind: str) -> int:
    _ensure(db)
    return db.execute("SELECT COUNT(*) FROM chat_handles WHERE conv = ? AND kind = ?", (conv(), kind)).fetchone()[0]


def _put(db: sqlite3.Connection, handle: str, kind: str, value: str) -> None:
    _ensure(db)
    db.execute("INSERT OR IGNORE INTO chat_handles(conv, handle, kind, value, created) VALUES (?, ?, ?, ?, ?)",
               (conv(), handle, kind, value, time.time()))


# ---- sets of photos ----

def new_set(db: sqlite3.Connection, uuids: list[str]) -> str:
    """A handle for these photos, in this order."""
    _ensure(db)
    n, value = _count(db, "set") + 1, json.dumps(list(uuids))
    while True:
        # Two searches in one turn can both count the same number of sets. The insert says who got the handle; the
        # other takes the next one, so a handle never names another search's photos.
        cur = db.execute("INSERT OR IGNORE INTO chat_handles(conv, handle, kind, value, created) VALUES (?, ?, 'set', ?, ?)",
                         (conv(), f"S{n}", value, time.time()))
        if cur.rowcount == 1:
            return f"S{n}"
        n += 1


def set_uuids(db: sqlite3.Connection, handle: str) -> list[str]:
    v = _value(db, str(handle or "").strip(), "set")
    return [u for u in json.loads(v) if u] if v else []


def resolve(db: sqlite3.Connection, refs) -> list[str]:
    """Photo ids for set handles ("S3", every photo in it) and items ("S3.12"), in order, once each. Anything else
    (a made-up handle, a raw id Claude guessed) resolves to nothing."""
    if isinstance(refs, str):
        refs = [refs]
    if not isinstance(refs, list):
        return []
    out: list[str] = []
    cache: dict[str, list] = {}
    for r in refs:
        r = str(r or "").strip()
        if SET.match(r):
            out += set_uuids(db, r)
        elif m := ITEM.match(r):
            h = f"S{m.group(1)}"
            if h not in cache:
                v = _value(db, h, "set")
                cache[h] = json.loads(v) if v else []
            i = int(m.group(2))
            if i < len(cache[h]) and cache[h][i]:
                out.append(cache[h][i])
    return list(dict.fromkeys(out))


def set_plan(db: sqlite3.Connection, handle: str, plan: dict) -> None:
    """How a set was ranked (the engine plan and how far down it has been handed out), so the on-device chat can page
    through it (more) and refine it instead of starting over. Local only, like the set itself."""
    _put(db, f"{handle}:plan", "plan", json.dumps(plan))


def plan_of(db: sqlite3.Connection, handle: str) -> dict | None:
    v = _value(db, f"{str(handle or '').strip()}:plan", "plan")
    return json.loads(v) if v else None


def item_refs(db: sqlite3.Connection, handle: str, start: int = 0, count: int = 20) -> list[tuple[str, str]]:
    """(ref, uuid) for a slice of a set, skipping photos that have since gone."""
    v = _value(db, handle, "set")
    ids = json.loads(v) if v else []
    return [(f"{handle}.{i}", u) for i, u in enumerate(ids) if u][start:start + count]


# ---- albums ----

def album(db: sqlite3.Connection, album_id: str) -> str:
    h = _get(db, "album", album_id)
    if not h:
        h = f"ALBUM_{_count(db, 'album') + 1}"
        _put(db, h, "album", album_id)
    return h


def album_id(db: sqlite3.Connection, handle: str) -> str | None:
    return _value(db, str(handle or "").strip(), "album")


# ---- people ----

def person(db: sqlite3.Connection, name: str) -> str:
    h = _get(db, "person", name)
    if not h:
        h = f"PERSON_{_letters(_count(db, 'person'))}"
        _put(db, h, "person", name)
    return h


def name_for(db: sqlite3.Connection, handle_or_name):
    """A name back from an alias; anything else as it was (a name the user typed, or None)."""
    if not isinstance(handle_or_name, str):
        return handle_or_name
    return _value(db, handle_or_name.strip(), "person") or handle_or_name


def _full_names(names: list[str]) -> dict[str, str]:
    """Every way a People name appears (full name, and first name when it's unambiguous) -> the full name."""
    names = {n for n in names if n}
    # a lone first name that belongs to one full name (lists often carry both) isn't a person of its own
    full = sorted({n for n in names if not (" " not in n and sum(1 for o in names if " " in o and o.split()[0] == n) == 1)},
                  key=len, reverse=True)
    out = {n: n for n in full}
    firsts: dict[str, set] = {}
    for n in full:
        if " " in n and len(n.split()[0]) >= 3:
            firsts.setdefault(n.split()[0], set()).add(n)
    for f, owners in firsts.items():
        if f not in out and len(owners) == 1:
            out[f] = next(iter(owners))
    return out


def alias_text(db: sqlite3.Connection, text: str, names: list[str]) -> str:
    """People names in the text replaced by this conversation's aliases. Whole words, exact capitalisation."""
    if not text or not names:
        return text
    variants = _full_names(names)
    pattern = re.compile(r"(?<![\w])(" + "|".join(re.escape(v) for v in sorted(variants, key=len, reverse=True)) + r")(?='s|(?![\w]))")
    return pattern.sub(lambda m: person(db, variants[m.group(1)]), text)


def unalias_text(db: sqlite3.Connection, text: str) -> str:
    """Aliases back into names (what esoji stores and shows on this Mac)."""
    if not isinstance(text, str) or not text:
        return text
    return ALIAS.sub(lambda m: (_value(db, m.group(1), "person") if m.group(1).startswith("PERSON_") else None) or m.group(1), text)


def scrub(text: str) -> str:
    """Email addresses and phone numbers out of text going to Claude (found in album descriptions, notes)."""
    if not isinstance(text, str) or not text:
        return text
    return PHONE.sub("[phone]", EMAIL.sub("[email]", text))


class Aliases:
    """Aliases for one request that isn't a chat (the search box asking Claude how to read a query): kept in memory,
    gone after the request, so nothing links one search to another."""

    def __init__(self, names: list[str]):
        self.variants = _full_names(names)
        self.by_name: dict[str, str] = {}
        self.pattern = re.compile(r"(?<![\w])(" + "|".join(re.escape(v) for v in sorted(self.variants, key=len, reverse=True)) + r")(?='s|(?![\w]))") if self.variants else None

    def name(self, full: str) -> str:
        if full not in self.by_name:
            self.by_name[full] = f"PERSON_{_letters(len(self.by_name))}"
        return self.by_name[full]

    def text(self, t: str) -> str:
        if not t or not self.pattern:
            return t
        return self.pattern.sub(lambda m: self.name(self.variants[m.group(1)]), t)

    def back(self, x):
        """Aliases in a reply (strings, lists, dicts) back into names."""
        rev = {a: n for n, a in self.by_name.items()}
        def go(v):
            if isinstance(v, str):
                return ALIAS.sub(lambda m: rev.get(m.group(1), m.group(1)), v)
            if isinstance(v, list):
                return [go(i) for i in v]
            if isinstance(v, dict):
                return {k: go(i) for k, i in v.items()}
            return v
        return go(x)
