"""What a friend's first day depends on:
- "Duplicates" (the tier Merge All deletes from) holds saved copies only: never frames of a burst, shots taken a
  second apart, or a photo with a video of the same scene
- a library with few or no hearts still gets suggestion scores and duplicate groups
- a request that fails is answered with its id, so the app stops waiting
- two searches made at once never share a set handle
- a People name matches whole names, not letters inside another name
Synthetic data only."""
from __future__ import annotations

import io
import json
import sqlite3
import threading

import numpy as np
import pytest

from taste import dupes, handles as H, index, worker
from taste.searcheval.engine import named

DIM = 768


def unit(v):
    return v / np.linalg.norm(v)


def near(v, sim, rng):
    """A unit vector at this cosine similarity to v."""
    r = rng.standard_normal(DIM)
    r = unit(r - (r @ v) * v)
    return sim * v + np.sqrt(1 - sim * sim) * r


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    monkeypatch.setenv("ESOJI_CONVERSATION", "c1")
    return index.connect()


def add(db, uuid, vec, created=1754000000.0, kind=0, group=1, burst=None, favorite=0, moment=1, size=(4032, 3024)):
    db.execute("""INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, width, height, burst, moment, dup_group, updated)
                  VALUES (?, ?, ?, 0, ?, ?, ?, ?, ?, ?, 1)""", (uuid, created, kind, favorite, *size, burst, moment, group))
    db.execute("INSERT INTO embeddings(uuid, model, vec) VALUES (?, ?, ?)", (uuid, index.MODEL_TAG, index.to_blob(vec)))


def groups(db, kind):
    return [sorted(g["uuids"]) for g in dupes.find(db, kind)["groups"]]


def test_a_saved_copy_is_a_duplicate(db):
    v = unit(np.random.default_rng(1).standard_normal(DIM))
    add(db, "original", v)
    add(db, "copy", v, size=(2016, 1512))          # the same picture saved smaller
    assert groups(db, "duplicates") == [["copy", "original"]]


def test_burst_frames_and_quick_shots_are_similar_not_duplicates(db):
    rng = np.random.default_rng(2)
    v = unit(rng.standard_normal(DIM))
    # one burst, frames a tenth of a second apart, as alike as real burst frames get
    add(db, "burst1", v, created=100.0, burst="B", group=1)
    add(db, "burst2", near(v, 0.9995, rng), created=100.1, burst="B", group=1)
    # two taps a second apart: the same size, very alike, different pictures
    w = unit(rng.standard_normal(DIM))
    add(db, "tap1", w, created=200.0, group=2)
    add(db, "tap2", near(w, 0.993, rng), created=201.0, group=2)
    assert groups(db, "duplicates") == []
    assert groups(db, "similar") == [["tap1", "tap2"], ["burst1", "burst2"]]


def test_a_photo_and_a_video_are_never_duplicates(db):
    v = unit(np.random.default_rng(3).standard_normal(DIM))
    add(db, "photo", v, kind=0)
    add(db, "video", v, kind=1)
    assert groups(db, "duplicates") == []


def test_burst_frames_are_not_joined_through_a_copy_of_both(db):
    v = unit(np.random.default_rng(6).standard_normal(DIM))
    add(db, "burst1", v, created=100.0, burst="B")
    add(db, "burst2", v, created=100.1, burst="B")
    add(db, "saved", v, created=100.2)                              # a saved copy, identical to both frames
    found = groups(db, "duplicates")
    assert len(found) == 1 and len(found[0]) == 2 and "saved" in found[0]


def test_every_photo_in_a_duplicate_group_is_a_copy_of_every_other(db):
    rng = np.random.default_rng(7)
    v = unit(rng.standard_normal(DIM))
    middle = near(v, 0.9995, rng)
    far = unit(2 * (middle @ v) * middle - v)                       # as close to middle as v is, on the other side
    assert far @ middle >= 0.9992 and far @ v < 0.9985
    add(db, "a", v, created=100.0)
    add(db, "b", middle, created=101.0)
    add(db, "c", far, created=102.0)
    for g in dupes.find(db, "duplicates")["groups"]:
        assert not {"a", "c"} <= set(g["uuids"])


@pytest.fixture
def no_model(monkeypatch):
    from taste import search
    rng = np.random.default_rng(9)
    monkeypatch.setattr(search, "embed_text", lambda text: unit(rng.standard_normal(DIM)))


@pytest.mark.parametrize("hearts", [0, 2])
def test_a_library_with_few_hearts_still_gets_scores_and_duplicate_groups(db, no_model, hearts):
    rng = np.random.default_rng(4)
    v = unit(rng.standard_normal(DIM))
    add(db, "a", v, created=100.0, favorite=1 if hearts else 0)
    add(db, "a-copy", v, created=101.0, group=None)
    for i in range(6):
        add(db, f"p{i}", unit(rng.standard_normal(DIM)), created=1000.0 * (i + 2), moment=i + 2, group=None,
            favorite=1 if i < hearts - 1 else 0)
    out = worker.rank()
    assert out["ranked"] == 8 and out["keeper"] is False
    db = index.connect()
    assert db.execute("SELECT COUNT(*) FROM assets WHERE suggest IS NOT NULL AND suggest_pct IS NOT NULL").fetchone()[0] == 8
    assert db.execute("SELECT COUNT(*) FROM assets WHERE taste IS NOT NULL").fetchone()[0] == 0
    assert groups(db, "duplicates") == [["a", "a-copy"]]            # grouped by this run, not left empty


def test_hearts_that_are_each_alone_in_their_moment_do_not_break_ranking(db, no_model):
    rng = np.random.default_rng(5)
    for i in range(6):                                              # six hearts, nothing unhearted beside any of them
        add(db, f"h{i}", unit(rng.standard_normal(DIM)), created=1000.0 * i, moment=i, favorite=1, group=None)
    out = worker.rank()
    assert out["ranked"] == 6 and out["hearts"] == 6 and out["keeper"] is False


def test_a_failed_request_is_answered_with_its_id(db, monkeypatch, capsys):
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"id": 7, "op": "similar", "uuid": "nope", "bogus": 1}) + "\n"
                                                 + json.dumps({"id": 8, "op": "no such op"}) + "\n"))
    worker.query_server()
    lines = [json.loads(x) for x in capsys.readouterr().out.splitlines()]
    assert lines[0] == {"ready": True}
    assert lines[1]["id"] == 7 and lines[1]["error"]
    assert lines[2]["id"] == 8 and lines[2]["error"]


def test_searches_at_the_same_time_get_their_own_handles(db, tmp_path):
    H.new_set(db, ["x"])                                            # makes the table

    def search(n, out):
        d = sqlite3.connect(tmp_path / "index.sqlite", timeout=30, isolation_level=None)
        out[n] = [H.new_set(d, [f"photo-{n}-{i}"]) for i in range(40)]

    out: dict = {}
    threads = [threading.Thread(target=search, args=(n, out)) for n in range(4)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    made = [h for hs in out.values() for h in hs]
    assert len(made) == len(set(made)) == 160
    for n, hs in out.items():
        assert [H.set_uuids(db, h) for h in hs] == [[f"photo-{n}-{i}"] for i in range(40)]


def test_a_name_matches_whole_names_only():
    assert named("Dan", "Dan Example|Sky Example")
    assert named("dan example", "Dan Example")
    assert named("Jordan", "Jordan")
    assert not named("Dan", "Jordan Example")
    assert not named("Ann", "Joanna|Hannah Example")
    assert not named("Dan", "") and not named("", "Dan") and not named("Dan", None)
