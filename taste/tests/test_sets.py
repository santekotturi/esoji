"""Find More Like These and saved sets (taste/sets.py), on a synthetic library of made-up vectors: a mixed set finds
more of each kind, turned-down photos push their look-alikes down, the set's own photos and near-copies never come
back, and saved sets live in the feedback table (so hiding a photo takes it out of every set)."""
from __future__ import annotations

import time

import numpy as np
import pytest

from taste import index, sets
from taste.searcheval import engine

# axes: dog on a summit, sunset, car, everything else
DOG, SUNSET, CAR = 0, 1, 2


def vec(*xs, noise=0.0, seed=0):
    v = np.array(list(xs) + [0.3] + [0.0] * 12, dtype=np.float64) + 0.02
    if noise:
        v = v + np.random.default_rng(seed).normal(0, noise, len(v))
    return (v / np.linalg.norm(v)).astype(np.float32)


def library(items: dict[str, np.ndarray], dup: dict[str, int] | None = None, favorite: set[str] = frozenset(),
            created: float | None = None):
    ids = list(items)
    n = len(ids)
    dup = dup or {}
    return engine.Library(db=None, ids=ids, mat=np.array([items[u] for u in ids]), kind=np.zeros(n),
                          created=np.full(n, created or time.time()), people=[""] * n, places=[""] * n,
                          keeper=np.zeros(n), quality=np.full(n, np.nan), favorite=np.array([u in favorite for u in ids], dtype=float),
                          dup=np.array([dup.get(u, -1) for u in ids], dtype=float), pos={u: i for i, u in enumerate(ids)})


def mixed_library(n_each=8):
    items = {}
    for i in range(n_each):
        items[f"dog{i}"] = vec(1, 0, 0, noise=0.12, seed=i)
        items[f"sun{i}"] = vec(0, 1, 0, noise=0.12, seed=100 + i)
        items[f"car{i}"] = vec(0, 0, 1, noise=0.12, seed=200 + i)
        items[f"blend{i}"] = vec(0.7, 0.7, 0, noise=0.12, seed=300 + i)      # half dog, half sunset: neither really
        items[f"other{i}"] = vec(0, 0, 0, noise=0.3, seed=400 + i)
    return items


def test_mixed_small_set_finds_more_of_both_kinds():
    lib = library(mixed_library())
    r = sets.more_like(lib, ["dog0", "dog1", "sun0", "sun1"])
    top = r["uuids"][:8]
    assert sum(u.startswith("dog") for u in top) >= 3 and sum(u.startswith("sun") for u in top) >= 3, top
    assert not any(u.startswith("blend") for u in top[:6]), top      # not the average of the two
    assert not any(u.startswith(("car", "other")) for u in top), top


def test_mixed_large_set_still_finds_both():
    items = mixed_library(n_each=30)
    lib = library(items)
    members = [f"dog{i}" for i in range(12)] + [f"sun{i}" for i in range(12)]
    r = sets.more_like(lib, members)
    top = r["uuids"][:20]
    assert sum(u.startswith("dog") for u in top) >= 6 and sum(u.startswith("sun") for u in top) >= 6, top
    assert not any(u.startswith(("car", "other")) for u in top), top


def test_turned_down_photos_push_their_look_alikes_down():
    items = mixed_library()
    for i in range(3):
        items[f"dogcar{i}"] = vec(1, 0, 0.75, noise=0.08, seed=500 + i)     # dog photos taken from the car
    lib = library(items)
    before = sets.more_like(lib, ["dog0", "dog1"])["uuids"]
    after = sets.more_like(lib, ["dog0", "dog1"], ["dogcar0"])["uuids"]
    assert "dogcar0" not in after
    for u in ("dogcar1", "dogcar2"):
        assert after.index(u) > before.index(u)
        assert after.index(u) > max(after.index(f"dog{i}") for i in range(2, 8))


def test_set_photos_and_their_near_copies_never_come_back():
    items = mixed_library()
    items["dog0_burst"] = items["dog0"].copy()              # a near-identical frame
    items["dog1_twin"] = vec(1, 0, 0, noise=0.2, seed=999)  # same near-duplicate group as dog1, but not that alike
    lib = library(items, dup={"dog1": 7, "dog1_twin": 7})
    got = sets.more_like(lib, ["dog0", "dog1"], ["dog2"])["uuids"]
    for u in ("dog0", "dog1", "dog2", "dog0_burst", "dog1_twin"):
        assert u not in got


def test_one_result_per_near_duplicate_group():
    items = mixed_library()
    lib = library(items, dup={"dog3": 4, "dog4": 4, "dog5": 4})
    got = sets.more_like(lib, ["dog0"])["uuids"]
    assert sum(u in got for u in ("dog3", "dog4", "dog5")) == 1


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    d = index.connect()
    t = time.time()
    for i, u in enumerate(mixed_library()):
        d.execute("INSERT INTO assets(uuid, created, kind, moment, updated) VALUES (?, ?, 0, ?, 1)", (u, t - i, i))
    return d


def test_saved_set_lives_in_feedback_and_learns(db):
    s = sets.create(db, "  Summit   dogs ", ["dog0", "dog1", "dog1"], ["car0"])
    sid = s["set"]
    assert s["name"] == "Summit dogs" and s["count"] == 2
    assert sets.members(db, sid) == (["dog0", "dog1"], ["car0"])
    sets.teach(db, sid, ["dog2"], 1)
    sets.teach(db, sid, ["dog1"], -1)                        # changed its mind: the latest signal wins
    assert sets.members(db, sid) == (["dog0", "dog2"], ["dog1", "car0"])
    assert sets.list_sets(db) == [{"id": sid, "name": "Summit dogs", "count": 2, "created": pytest.approx(time.time(), abs=60)}]
    lib = library(mixed_library())
    r = sets.more_like_saved(db, lib, sid)
    assert r["members"] == ["dog0", "dog2"] and not {"dog0", "dog1", "dog2", "car0"} & set(r["uuids"])
    assert sets.find_by_name(db, "summit dogs set")["id"] == sid and sets.find_by_name(db, "dogs")["id"] == sid
    sets.rename(db, sid, "Dogs up high")
    assert sets.list_sets(db)[0]["name"] == "Dogs up high"
    sets.delete(db, sid)
    assert sets.list_sets(db) == []
    assert db.execute("SELECT COUNT(*) FROM feedback WHERE context = ?", (f"set:{sid}",)).fetchone()[0] == 0


def test_hiding_a_photo_takes_it_out_of_every_set(db):
    sid = sets.create(db, "Dogs", ["dog0", "dog1"], ["car0"])["set"]
    index.forget(db, ["dog1", "car0"])
    assert sets.members(db, sid) == (["dog0"], [])
    assert sets.list_sets(db)[0]["name"] == "Dogs"           # your words stay until you delete the set or Erase


def test_suggestions_based_on_a_set_skip_hearted_and_set_photos(db):
    items = mixed_library()
    lib = library(items, favorite={"dog2"})
    sid = sets.create(db, "Dogs", ["dog0", "dog1"])["set"]
    from taste import living
    living.reject(db, ["dog3"], "lens:nature")               # "Not this one" is for good
    got = sets.suggest_like(db, lib, set_id=sid, keep_fraction=1)["uuids"]
    assert got[0].startswith("dog")
    for u in ("dog0", "dog1", "dog2", "dog3"):
        assert u not in got
    album = sets.suggest_like(db, lib, positives=["sun0", "sun1"], keep_fraction=1)["uuids"]
    assert album[0].startswith("sun") and "sun0" not in album


def test_chat_tool_finds_more_like_a_saved_set(db):
    import json
    from taste import cloud, handles, mcp_server
    for u, v in mixed_library().items():
        db.execute("INSERT INTO embeddings VALUES (?, ?, ?)", (u, index.MODEL_TAG, v.astype(np.float16).tobytes()))
    sets.create(db, "Landscapes", ["sun0", "sun1"])
    cloud.policy_path().write_text(json.dumps({"provider": "claude", "claude": True, "names": True}))
    mcp_server._local_state.db = None
    mcp_server._lib_cache.clear()
    r = mcp_server.more_like_set("my landscapes set")
    assert r["name"] == "Landscapes" and r["set"].startswith("S")
    got = handles.resolve(mcp_server.db(), [r["set"]])
    assert got[0].startswith("sun") and "sun0" not in got
    assert mcp_server.more_like_set("beaches")["saved_sets"] == ["Landscapes"]
