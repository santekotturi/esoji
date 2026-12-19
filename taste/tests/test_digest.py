"""Morning esoji and Weekly esoji on a synthetic library (no Photos, no models, nothing sent anywhere)."""
from __future__ import annotations

import json
from datetime import datetime, timedelta

import numpy as np
import pytest

from taste import digest as D
from taste import index

H = 3600.0
DAY = 86400.0
NOW = datetime(2026, 11, 14, 8, 30).timestamp()        # a Saturday morning
HOME = (37.77, -122.42)                                # San Francisco
AWAY = (34.05, -118.24)                                # Los Angeles, ~560 km away
_n = [0]


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    d = index.connect()
    # a clear home: one photo a day there for 40 days, a while back
    for i in range(40):
        add(d, created=NOW - (20 + i) * DAY, pos=HOME, pct=0.3)
    return d


def rng_vec(seed: int) -> np.ndarray:
    v = np.random.default_rng(seed).standard_normal(768)
    return v / np.linalg.norm(v)


def add(d, created: float, pos=None, pct: float = 0.5, first_seen: float | None = None, moment: int | None = None,
        dup: int | None = None, fav: int = 0, vec: np.ndarray | None = None, places: str | None = None,
        uuid: str | None = None, kind: int = 0) -> str:
    _n[0] += 1
    u = uuid or f"p{_n[0]}"
    d.execute("""INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, width, height, lat, lon, moment, dup_group,
                                    suggest, suggest_pct, places, first_seen, updated)
                 VALUES (?, ?, ?, 0, ?, 4032, 3024, ?, ?, ?, ?, ?, ?, ?, ?, 1)""",
              (u, created, kind, fav, pos[0] if pos else None, pos[1] if pos else None,
               moment if moment is not None else _n[0], dup, pct * 2 - 1, pct, places, first_seen))
    if vec is not None:
        d.execute("INSERT INTO embeddings VALUES (?, 'm', ?)", (u, index.to_blob(vec)))
    return u


def trip(d, photos: int, days: int, end: float, pos=AWAY, pct: float = 0.7) -> list[str]:
    start = end - (days - 1) * DAY - 6 * H
    step = (end - start) / max(1, photos - 1)
    return [add(d, created=start + i * step, pos=(pos[0] + 0.01 * (i % 5), pos[1]), pct=pct, places="Los Angeles|California")
            for i in range(photos)]


# ---- hearts ---------------------------------------------------------------------------------------------------------

def test_hearts_are_capped_and_only_from_the_window(db):
    new = [add(db, created=NOW - 30 * DAY, first_seen=NOW - 2 * H - i, pct=0.7 + i / 200, moment=i) for i in range(40)]
    old = [add(db, created=NOW - 3 * DAY, pct=0.99) for _ in range(10)]            # taken and seen days ago
    hearted = add(db, created=NOW - H, pct=0.99, fav=1)
    rejected = add(db, created=NOW - H, pct=0.99)
    db.execute("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, 'hearts', -1, 1)", (rejected,))

    daily = D.build(db, "daily", "2026-11-14", NOW)
    hs = daily["sections"]["hearts"]
    assert len(hs) == D.DAILY.hearts_cap == 12
    assert set(hs) <= set(new)                 # first_seen in the window counts, even for an older photo
    assert not set(hs) & set(old) and hearted not in hs and rejected not in hs
    assert hs[0] == new[-1]                    # best first

    weekly = D.build(db, "weekly", "2026-11-15", NOW)
    assert len(weekly["sections"]["hearts"]) == D.WEEKLY.hearts_cap == 20      # best of the week


def test_hearts_one_per_moment_unless_exceptional_and_skip_weak(db):
    a = [add(db, created=NOW - H - i, moment=7, pct=p) for i, p in enumerate((0.80, 0.79, 0.78))]
    b = [add(db, created=NOW - 2 * H - i, moment=8, pct=p) for i, p in enumerate((0.95, 0.90))]
    weak = add(db, created=NOW - 3 * H, moment=9, pct=0.4)
    hs = D.build(db, "daily", "2026-11-14", NOW)["sections"]["hearts"]
    assert set(hs) == {a[0], b[0], b[1]} and weak not in hs


def test_hearts_skip_a_near_identical_shot_of_a_heart_in_its_moment(db):
    v = rng_vec(1)
    add(db, created=NOW - 40 * DAY, moment=7, fav=1, vec=v)                        # hearted long ago, same moment
    twin = add(db, created=NOW - H, moment=7, pct=0.9, vec=v + 0.01 * rng_vec(2))
    other = add(db, created=NOW - H - 1, moment=7, pct=0.8, vec=rng_vec(3))
    elsewhere = add(db, created=NOW - H - 2, moment=8, pct=0.85, vec=v)              # alike, but another moment
    hs = D.build(db, "daily", "2026-11-14", NOW)["sections"]["hearts"]
    assert twin not in hs and other in hs and elsewhere in hs


# ---- albums and memories ----------------------------------------------------------------------------------------------

def test_weak_trip_is_never_suggested(db):
    trip(db, photos=40, days=3, end=NOW - 30 * H)
    assert "albums" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]
    assert "albums" not in D.build(db, "weekly", "2026-11-15", NOW)["sections"]


def test_weekly_finds_a_strong_trip_the_daily_does_not(db):
    ids = trip(db, photos=60, days=3, end=NOW - 30 * H)
    assert "albums" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]       # 60 < 80 photos
    albums = D.build(db, "weekly", "2026-11-15", NOW)["sections"]["albums"]
    assert len(albums) == 1 and set(albums[0]["uuids"]) <= set(ids) and albums[0]["total"] == 60
    assert albums[0]["title"].startswith("Los Angeles")


def test_daily_finds_a_big_finished_trip_but_not_one_still_going(db):
    trip(db, photos=120, days=4, end=NOW - 30 * H)
    assert len(D.build(db, "daily", "2026-11-14", NOW)["sections"]["albums"]) == 1


def test_trip_still_going_is_not_suggested(db):
    trip(db, photos=120, days=4, end=NOW - 5 * H)
    assert "albums" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]
    assert "albums" not in D.build(db, "weekly", "2026-11-15", NOW)["sections"]


def test_trip_near_home_or_without_home_is_not_suggested(db):
    trip(db, photos=150, days=4, end=NOW - 30 * H, pos=(HOME[0] + 0.3, HOME[1]))     # ~35 km away
    assert "albums" not in D.build(db, "weekly", "2026-11-15", NOW)["sections"]
    db.execute("UPDATE assets SET lat = NULL, lon = NULL WHERE created < ?", (NOW - 15 * DAY,))   # no clear home
    trip(db, photos=150, days=4, end=NOW - 30 * H)
    assert D.home(db, NOW) is None
    assert "albums" not in D.build(db, "weekly", "2026-11-15", NOW)["sections"]


def test_trip_already_an_album_or_dismissed_is_not_suggested(db):
    ids = trip(db, photos=120, days=4, end=NOW - 30 * H)
    db.execute("INSERT INTO plans(kind, title, status, items, created) VALUES ('album', 'LA', 'discarded', ?, 1)",
               (json.dumps([{"uuid": u, "confidence": 1, "reason": ""} for u in ids[::2]]),))
    assert "albums" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]


def memory(d, photos: int, pct: float, coherent: bool = True, vectors: bool = True, years: int = 1) -> list[str]:
    t0 = datetime(2026 - years, 11, 14, 14, 0).timestamp()
    base = rng_vec(1)
    out = []
    for i in range(photos):
        v = None
        if vectors:
            v = base + 0.5 * rng_vec(100 + i) if coherent else rng_vec(200 + i)
            v = v / np.linalg.norm(v)
        out.append(add(d, created=t0 + i * 600, pos=(36.27, -121.81), pct=pct, vec=v, places="Big Sur|California"))
    return out


def test_memory_only_on_overwhelming_evidence(db):
    ids = memory(db, photos=8, pct=0.95)
    mems = D.build(db, "daily", "2026-11-14", NOW)["sections"]["memories"]
    assert len(mems) == 1 and set(mems[0]["uuids"]) == set(ids) and mems[0]["key"] == "memory:2025-11-14"


@pytest.mark.parametrize("photos,pct,coherent,vectors", [(4, 0.95, True, True),     # too few
                                                         (8, 0.80, True, True),     # not strong enough
                                                         (8, 0.95, False, True),    # unrelated pictures
                                                         (8, 0.95, True, False)])   # can't tell: no vectors
def test_weak_memories_are_suppressed(db, photos, pct, coherent, vectors):
    memory(db, photos=photos, pct=pct, coherent=coherent, vectors=vectors)
    assert "memories" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]


def test_bursts_count_as_one_shot_for_a_memory(db):
    ids = memory(db, photos=8, pct=0.95)
    db.execute(f"UPDATE assets SET dup_group = 5 WHERE uuid IN ({','.join('?' * 4)})", ids[:4])
    assert "memories" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]     # 5 distinct shots < 6


def test_weekly_memory_from_the_same_week(db):
    t0 = datetime(2025, 11, 12, 14, 0).timestamp()        # two days off: not "on this day", but this week
    base = rng_vec(1)
    for i in range(6):
        v = base + 0.5 * rng_vec(300 + i)
        add(db, created=t0 + i * 600, pos=(36.27, -121.81), pct=0.9, vec=v / np.linalg.norm(v))
    assert "memories" not in D.build(db, "daily", "2026-11-14", NOW)["sections"]
    assert len(D.build(db, "weekly", "2026-11-15", NOW)["sections"]["memories"]) == 1


# ---- duplicates -------------------------------------------------------------------------------------------------------

def test_new_duplicates_found_among_window_photos(db):
    v = rng_vec(7)
    a = add(db, created=NOW - H, dup=1, vec=v, moment=50)
    b = add(db, created=NOW - H + 1, dup=1, vec=v, moment=50)
    add(db, created=NOW - 5 * DAY, dup=2, vec=rng_vec(8), moment=51)              # an old pair: not new
    add(db, created=NOW - 5 * DAY + 1, dup=2, vec=rng_vec(8), moment=51)
    dups = D.build(db, "daily", "2026-11-14", NOW)["sections"]["duplicates"]
    assert [set(g["uuids"]) for g in dups] == [{a, b}] and dups[0]["kind"] == "duplicates"


# ---- delivery: empty, once per day, once per week ---------------------------------------------------------------------

def test_empty_digest_sends_no_notification(db):
    s = D.Settings(daily_on=True, weekly_on=True)
    out = D.tick(db, NOW, s)
    assert out["notify"] == [] and [p["kind"] for p in out["prepared"]] == ["daily"]   # Saturday: no weekly due
    assert db.execute("SELECT counts FROM digests").fetchone()[0] == json.dumps(
        {"hearts": 0, "albums": 0, "memories": 0, "duplicates": 0})
    assert D.tick(db, NOW + H, s)["notify"] == [] and db.execute("SELECT COUNT(*) FROM digests").fetchone()[0] == 1


def test_once_per_day(db):
    s = D.Settings(daily_on=True)
    add(db, created=NOW - 7 * H, pct=0.9, places="Secret Place")
    early = NOW - 5 * H                                    # 3:30 am: prepared, not yet delivered
    out = D.tick(db, early, s)
    assert out["prepared"] and out["notify"] == []
    add(db, created=NOW - H, pct=0.95)                     # after it was prepared: tomorrow's
    out = D.tick(db, NOW, s)
    assert out["prepared"] == [] and len(out["notify"]) == 1
    note = out["notify"][0]
    assert note["title"] == "Morning esoji" and note["body"] == "1 to favorite"            # counts only
    assert D.tick(db, NOW + 2 * H, s)["notify"] == []
    tomorrow = D.tick(db, NOW + DAY, s)
    assert tomorrow["notify"][0]["body"] == "1 to favorite" and db.execute("SELECT COUNT(*) FROM digests").fetchone()[0] == 2


def test_once_per_week(db):
    s = D.Settings(weekly_on=True)                        # Sunday 18:00
    for i in range(3):
        add(db, created=NOW - i * DAY, pct=0.9)
    assert D.tick(db, NOW, s) == {"notify": [], "prepared": [], "waiting": []}         # Saturday: last week is gone
    sunday_noon = datetime(2026, 11, 15, 12, 0).timestamp()
    out = D.tick(db, sunday_noon, s)
    assert out["prepared"][0]["period"] == "2026-11-15" and out["notify"] == []
    evening = datetime(2026, 11, 15, 18, 5).timestamp()
    out = D.tick(db, evening, s)
    assert [n["body"].startswith("Your week:") for n in out["notify"]] == [True]
    assert D.tick(db, evening + DAY, s)["notify"] == []                                # Monday
    assert db.execute("SELECT COUNT(*) FROM digests WHERE kind = 'weekly'").fetchone()[0] == 1


def test_weekly_missed_on_sunday_comes_monday_once(db):
    s = D.Settings(weekly_on=True)
    add(db, created=NOW, pct=0.9)
    monday = datetime(2026, 11, 16, 9, 0).timestamp()      # the Mac was off all Sunday
    assert len(D.tick(db, monday, s)["notify"]) == 1
    assert D.tick(db, monday + H, s)["notify"] == []
    assert D.tick(db, datetime(2026, 11, 19, 9, 0).timestamp(), s)["prepared"] == []   # Thursday: nothing due


def test_waits_for_the_index_and_off_means_nothing(db):
    add(db, created=NOW - H, pct=0.9)
    assert D.tick(db, NOW, D.Settings(daily_on=True), prepare_now=False) == {"notify": [], "prepared": [], "waiting": ["daily"]}
    assert D.tick(db, NOW, D.Settings()) == {"notify": [], "prepared": [], "waiting": []}
    assert db.execute("SELECT COUNT(*) FROM digests").fetchone()[0] == 0


def test_current_period():
    s = D.Settings()
    assert D.current_period("daily", datetime(2026, 11, 14, 1, 0).timestamp(), s) is None    # before 2 am
    assert D.current_period("daily", NOW, s)[0] == "2026-11-14"
    assert D.current_period("weekly", NOW, s) is None
    assert D.current_period("weekly", datetime(2026, 11, 15, 2, 0).timestamp(), s)[0] == "2026-11-15"
    assert D.current_period("weekly", datetime(2026, 11, 17, 23, 0).timestamp(), s)[0] == "2026-11-15"
    assert D.current_period("weekly", datetime(2026, 11, 18, 0, 1).timestamp(), s) is None


def test_window_continues_from_the_last_digest(db):
    s = D.Settings(daily_on=True)
    D.tick(db, NOW, s)
    D.tick(db, NOW + DAY, s)
    a, b = db.execute("SELECT since, until FROM digests ORDER BY period").fetchall()
    assert b["since"] == a["until"]
    D.tick(db, NOW + 20 * DAY, s)                           # the app was off for weeks: at most 7 days back
    c = db.execute("SELECT since, until FROM digests ORDER BY period DESC").fetchone()
    assert c["until"] - c["since"] == pytest.approx(7 * DAY)


def test_old_digests_are_deleted(db):
    s = D.Settings(daily_on=True)
    D.tick(db, NOW, s)
    D.tick(db, NOW + (D.KEEP_DAYS + 1) * DAY, s)
    assert [r[0] for r in db.execute("SELECT period FROM digests")] == [
        (datetime.fromtimestamp(NOW) + timedelta(days=D.KEEP_DAYS + 1)).date().isoformat()]


def test_lock_screen_text_is_counts_only(db):
    trip(db, photos=120, days=4, end=NOW - 30 * H)
    memory(db, photos=8, pct=0.95)
    add(db, created=NOW - H, pct=0.95, places="Secret Clinic")
    db.execute("UPDATE assets SET people = 'Alex Rivera'")
    out = D.tick(db, NOW, D.Settings(daily_on=True))
    note = out["notify"][0]
    assert note == {"id": note["id"], "kind": "daily", "period": "2026-11-14", "title": "Morning esoji",
                    "body": "1 to favorite · 1 new album · a memory"}


# ---- forget means forget ----------------------------------------------------------------------------------------------

def test_prune_removes_hidden_photos_from_stored_digests(db):
    hs = [add(db, created=NOW - H - i, pct=0.9) for i in range(3)]
    trip_ids = trip(db, photos=120, days=4, end=NOW - 30 * H)
    v = rng_vec(9)
    pair = [add(db, created=NOW - 2 * H, dup=3, vec=v), add(db, created=NOW - 2 * H + 1, dup=3, vec=v)]
    D.tick(db, NOW, D.Settings(daily_on=True))
    sec = json.loads(db.execute("SELECT sections FROM digests").fetchone()[0])
    assert set(hs) <= set(sec["hearts"]) and sec["albums"] and sec["duplicates"]

    index.forget(db, [hs[0], trip_ids[-1], pair[1]])       # the app hid them

    row = db.execute("SELECT sections, counts FROM digests").fetchone()
    sec = json.loads(row["sections"])
    flat = json.dumps(sec)
    assert hs[0] not in flat and trip_ids[-1] not in flat and pair[1] not in flat
    assert "albums" not in sec and "duplicates" not in sec           # a set that lost a photo goes; a pair of one too
    assert "Los Angeles" not in flat
    assert json.loads(row["counts"]) == D.counts(sec)
