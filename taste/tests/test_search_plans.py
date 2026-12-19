"""The search box with search understanding: the same words reuse the earlier understanding (same results),
Refine Again asks the planner anew, and a planner that failed isn't remembered."""
import sqlite3
from pathlib import Path
from types import SimpleNamespace

from taste import worker
from taste.searcheval import engine, understand

SCHEMA = Path(__file__).resolve().parents[2] / "schema" / "index.sql"


def setup(monkeypatch, answers):
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.executescript(SCHEMA.read_text())
    calls = []

    def planner(text):
        calls.append(text)
        return answers.pop(0)

    monkeypatch.setattr(worker, "_library", lambda db: object())
    monkeypatch.setattr(worker, "_planner", lambda name: planner)
    monkeypatch.setattr(understand, "quick_plan", lambda lib, text: {"text": text})
    monkeypatch.setattr(engine, "merge", lambda quick, planned, text: dict(planned or {}, query=text))
    monkeypatch.setattr(engine, "rank", lambda lib, plan, k, captions: SimpleNamespace(ids=[plan.get("text")], strong=1, total=1, seek={}))
    return db, calls


def test_same_words_reuse_the_understanding(monkeypatch):
    db, calls = setup(monkeypatch, [{"text": "sunset alpenglow"}, {"text": "different take"}])
    a = worker.plan_search(db, "Sunset on  mountain tops", planner="claude")
    b = worker.plan_search(db, "sunset on mountain tops", planner="claude")
    assert len(calls) == 1
    assert a["uuids"] == b["uuids"] == ["sunset alpenglow"]
    assert a["remembered"] is None and b["remembered"] is not None


def test_refine_again_asks_anew_and_replaces(monkeypatch):
    db, calls = setup(monkeypatch, [{"text": "first"}, {"text": "second"}])
    worker.plan_search(db, "dog at the beach", planner="local")
    r = worker.plan_search(db, "dog at the beach", planner="local", fresh=True)
    assert len(calls) == 2 and r["uuids"] == ["second"]
    assert worker.plan_search(db, "dog at the beach", planner="local")["uuids"] == ["second"]
    assert len(calls) == 2


def test_failed_planner_is_not_remembered(monkeypatch):
    db, calls = setup(monkeypatch, [{}, {"text": "worked"}])
    worker.plan_search(db, "snow", planner="claude")
    assert worker.plan_search(db, "snow", planner="claude")["uuids"] == ["worked"]
    assert len(calls) == 2


# ---- planner "apple": the app's on-device model makes the plan, the worker remembers and runs it ----

def test_apple_plan_comes_from_the_app_and_is_remembered(monkeypatch):
    db, calls = setup(monkeypatch, [])
    assert worker.plan_search(db, "beach but no people", planner="apple") == {"need_plan": True}
    plan = {"text": "beach but no people", "queries": ["empty sandy beach", "quiet shoreline"], "avoid": "people"}
    a = worker.plan_search(db, "beach but no people", planner="apple", plan=plan)
    assert a["uuids"] == ["beach but no people"] and a["remembered"] is None
    b = worker.plan_search(db, "Beach but  no people", planner="apple")
    assert b["remembered"] is not None and b["plan"]["queries"] == plan["queries"]
    assert calls == []          # the worker never runs a model for "apple"


def test_apple_refine_again_needs_a_new_plan_and_replaces(monkeypatch):
    db, _ = setup(monkeypatch, [])
    worker.plan_search(db, "snow", planner="apple", plan={"text": "snow", "queries": ["first"]})
    assert worker.plan_search(db, "snow", planner="apple", fresh=True) == {"need_plan": True}
    worker.plan_search(db, "snow", planner="apple", fresh=True, plan={"text": "snow", "queries": ["second"]})
    assert worker.plan_search(db, "snow", planner="apple")["plan"]["queries"] == ["second"]


def test_a_plan_sent_for_another_planner_is_ignored(monkeypatch):
    db, calls = setup(monkeypatch, [{"text": "from claude"}])
    r = worker.plan_search(db, "snow", planner="claude", plan={"text": "injected"})
    assert r["uuids"] == ["from claude"] and calls == ["snow"]


def test_apple_people_only_from_this_library(monkeypatch):
    db, _ = setup(monkeypatch, [])
    monkeypatch.setattr(worker, "_library", lambda db: SimpleNamespace(person_names={"Alex Rivera": 40}))
    r = worker.plan_search(db, "alex and sam in yosemite", planner="apple",
                           plan={"text": "alex and sam in yosemite", "people": ["Alex", "Sam"]})
    assert r["plan"]["people"] == ["Alex"]
    stored = db.execute("SELECT plan FROM search_plans WHERE planner = 'apple'").fetchone()[0]
    assert '"Sam"' in stored      # remembered as made; filtered when run


# ---- fan-out ranking on a tiny synthetic library ----

import numpy as np

VECS = {"dog on a summit": [1, 0, 0], "dog on a mountain top": [0, 1, 0], "hiking dog above the clouds": [0.6, 0.8, 0],
        "a city street": [0, 0, 1]}


def tiny_library():
    ids = ["A", "B", "C", "D"]
    mat = np.array([[1, 0, 0], [0, 1, 0], [0, 0, 1], [0.5, 0.5, 0.7]], dtype=np.float32)
    mat /= np.linalg.norm(mat, axis=1, keepdims=True)
    n = len(ids)
    return engine.Library(db=None, ids=ids, mat=mat, created=np.arange(n, dtype=np.float64), kind=np.zeros(n),
                          people=[""] * n, places=[""] * n, keeper=np.zeros(n), quality=np.zeros(n),
                          video_score=np.full(n, np.nan), generic_sim=np.zeros(n))


def fake_embed(text):
    v = np.array(VECS.get(text, [0.3, 0.3, 0.3]), dtype=np.float32)
    return v / np.linalg.norm(v)


def test_fan_out_lifts_photos_an_alternative_phrasing_matches(monkeypatch):
    monkeypatch.setattr(engine, "embed_text", fake_embed)
    lib = tiny_library()
    plain = engine.rank(lib, {"text": "dog on a summit", "words": ["zzz"]}, captions=False)
    fan = {"text": "dog on a summit", "words": ["zzz"],
           "queries": ["dog on a mountain top", "Dog on a summit", "hiking dog above the clouds", "dog on a mountain top"]}
    a = engine.rank(lib, fan, captions=False)
    b = engine.rank(lib, dict(fan), captions=False)
    assert a.ids == b.ids and a.scores == b.scores          # deterministic
    assert a.ids[0] == "A"                                   # the words as typed still lead
    assert a.ids.index("B") < plain.ids.index("B")           # the mountain-top photo rises
    assert engine.normalize(fan)["queries"] == ["dog on a mountain top", "hiking dog above the clouds"]


def test_plans_from_before_fan_out_rank_as_before(monkeypatch):
    monkeypatch.setattr(engine, "embed_text", fake_embed)
    lib = tiny_library()
    old = {"text": "dog on a summit", "labels": [], "people": [], "words": ["zzz"]}       # no "queries" key
    r = engine.rank(lib, old, captions=False)
    assert r.ids == engine.rank(lib, dict(old, queries=[]), captions=False).ids
    assert r.ids[0] == "A"
    assert engine.normalize(old)["queries"] == []


def test_more_than_four_alternatives_are_capped(monkeypatch):
    qs = [f"phrase {i}" for i in range(8)]
    assert engine.normalize({"text": "x", "queries": qs})["queries"] == qs[:engine.MAX_ALTERNATES]
