"""Photo quality without Full Disk Access (quality.py, worker.rank, suggest.py, the chat's "best" tools): Vision's score
as the quality term, utility photos never suggested or picked as best, suggestions from the first day (no hearts), and
a reason per pick. Synthetic library with made-up 4-number vectors; the text model is faked."""
from __future__ import annotations

import json

import numpy as np
import pytest

from taste import cloud, index, living, mcp_server, quality as Q, search, suggest as SG, worker
from taste.searcheval import engine

# axes: scenery (the beauty prompts), clutter (the "not beautiful" prompts), people, everything else
SCENE, CLUTTER = np.array([1, 0, 0, 0.1], dtype=np.float32), np.array([0, 1, 0, 0.1], dtype=np.float32)


def fake_embed(text):
    if text in worker.BEAUTY_POSITIVE:
        v = SCENE
    elif text in worker.BEAUTY_NEGATIVE:
        v = CLUTTER
    else:
        v = np.array([0, 0, 0, 1], dtype=np.float32)
    return v / np.linalg.norm(v)


def vec(*xs):
    v = np.array(xs, dtype=np.float32) + 0.05
    return v / np.linalg.norm(v)


# uuid, moment, seconds into the moment, vector, Vision score, utility, heart
PHOTOS = [
    ("sharp-view", 1, 0, vec(1, 0, 0, 0.2), 0.9, 0, 0),
    ("soft-view", 1, 20, vec(1, 0, 0, 0.21), -0.4, 0, 0),     # same shot as sharp-view, a blurry take
    ("people-1", 1, 300, vec(0.2, 0, 1, 0.2), 0.3, 0, 0),
    ("receipt", 2, 0, vec(0, 1, 0, 0.2), 0.99, 1, 0),           # Vision loves it, but it's a receipt
    ("street", 2, 200, vec(0.3, 0.3, 0.3, 0.3), 0.5, 0, 0),
    ("dark", 2, 400, vec(0, 0.8, 0.2, 0.3), -0.8, 0, 0),
    ("lake", 3, 0, vec(0.9, 0, 0.1, 0.3), 0.6, 0, 0),
    ("friends", 3, 100, vec(0.1, 0, 1, 0.3), 0.7, 0, 0),
]
T0 = 1_760_000_000


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    monkeypatch.setenv("ESOJI_CONVERSATION", "c1")
    monkeypatch.setattr(search, "embed_text", fake_embed)
    monkeypatch.setattr(SG, "embed_text", fake_embed)
    SG._text.cache_clear()
    monkeypatch.setattr(engine, "embed_text", fake_embed)
    monkeypatch.setattr(engine, "_generic_vec", None)
    d = index.connect()
    for u, m, dt, v, q, util, heart in PHOTOS:
        d.execute("INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, moment, vision_aesthetic, utility, updated) "
                  "VALUES (?, ?, 0, 0, ?, ?, ?, ?, 1)", (u, T0 + m * 10_000 + dt, heart, m, q, util))
        d.execute("INSERT INTO embeddings(uuid, model, vec) VALUES (?, 'test', ?)", (u, index.to_blob(v)))
    cloud.policy_path().write_text(json.dumps({"claude": True, "names": True}))
    mcp_server._local_state.db = None
    yield d
    mcp_server._local_state.db = None


def col(db, c):
    return {r["uuid"]: r[c] for r in db.execute(f"SELECT uuid, {c} FROM assets")}


# ---- weights ----

def test_keeper_weight_grows_with_hearts_and_beauty_and_quality_share_the_rest():
    assert Q.weights(0) == {"beauty": 0.5, "keeper": 0.0, "quality": 0.5}
    assert Q.weights(4)["keeper"] == 0                           # too few to learn from
    assert Q.weights(50)["keeper"] == pytest.approx(0.175)
    assert Q.weights(100) == Q.weights(5000) == {"beauty": 0.325, "keeper": 0.35, "quality": 0.325}
    assert Q.weights(10, pairs=10)["keeper"] == pytest.approx(0.35 * 40 / 100)   # a This or That pick counts three
    for h in (0, 7, 60, 300):
        assert sum(Q.weights(h).values()) == pytest.approx(1)


def test_vision_score_is_preferred_and_photos_score_fills_in():
    vision = np.array([0.9, np.nan, -0.5, np.nan])
    photos = np.array([0.1, 0.8, 0.9, np.nan])                   # Photos' own score (Full Disk Access)
    q = Q.combined(vision, photos)
    assert q[0] > 0 > q[2]                                       # Vision's order where it has a score
    assert np.isfinite(q[1]) and np.isnan(q[3])                  # Photos' fills in; neither: unknown


# ---- ranking ----

def test_rank_with_no_hearts_still_suggests_by_beauty_and_quality(db):
    out = worker.rank()
    assert out["ranked"] == len(PHOTOS) and out["keeper"] is False
    assert out["weights"] == {"beauty": 0.5, "keeper": 0.0, "quality": 0.5}
    taste, sug = col(db, "taste"), col(db, "suggest")
    assert all(v is None for v in taste.values())                # no keeper score without hearts
    assert sug["sharp-view"] > sug["soft-view"]                  # same view: the sharp take wins on quality
    assert sug["sharp-view"] == max(v for v in sug.values() if v is not None)
    assert sug["dark"] == min(v for v in sug.values() if v is not None)
    assert json.loads(db.execute("SELECT v FROM meta WHERE k = 'suggest_weights'").fetchone()[0])["keeper"] == 0
    # near-duplicates are grouped even before there are hearts (This or That needs them)
    g = col(db, "dup_group")
    assert g["sharp-view"] == g["soft-view"]


def test_utility_photos_are_never_suggested(db):
    worker.rank()
    assert col(db, "suggest")["receipt"] is None and col(db, "suggest_pct")["receipt"] is None
    pcts = [v for v in col(db, "suggest_pct").values() if v is not None]
    assert max(pcts) == 1.0 and len(pcts) == len(PHOTOS) - 1
    picked = SG.suggest(db, lens="everything", keep_fraction=1, days=100_000)["uuids"]
    assert "receipt" not in picked and picked
    picked = SG.suggest(db, lens="nature", keep_fraction=1, days=100_000)["uuids"]
    assert "receipt" not in picked and picked


def test_everything_lens_goes_by_quality_while_there_are_no_hearts(db):
    worker.rank()
    picked = SG.suggest(db, lens="everything", keep_fraction=1, per_moment=1, days=100_000)["uuids"]
    assert picked[0] == "sharp-view"                             # the best Vision score that isn't a receipt
    assert "soft-view" not in picked                             # one per moment


def test_a_near_identical_shot_of_a_heart_in_its_moment_is_not_suggested(db):
    def picked():
        return SG.suggest(db, lens="everything", keep_fraction=1, days=100_000)["uuids"]

    assert {"lake", "friends"} <= set(picked())
    db.execute("UPDATE assets SET favorite = 1 WHERE uuid = 'sharp-view'")      # moment 1 now has 2 photos for 2 slots
    got = picked()
    assert "soft-view" not in got                    # as alike as a Similar Shot to the heart in its moment
    assert "people-1" in got                         # a different-looking photo of that moment still is
    v = {u: index.load_vectors(db, [u])[1][0] for u in ("sharp-view", "lake")}
    assert v["sharp-view"] @ v["lake"] >= worker.DUP_SIMILARITY and "lake" in got   # alike, but another moment

    db.execute("UPDATE assets SET dup_group = 7 WHERE uuid IN ('lake', 'friends')")
    db.execute("UPDATE assets SET favorite = 1 WHERE uuid = 'lake'")
    assert "friends" not in picked()                 # in the heart's near-duplicate group
    assert db.execute("SELECT COUNT(*) FROM feedback").fetchone()[0] == 0   # a filter, not a rejection

    db.execute("UPDATE assets SET favorite = 0")
    db.execute("UPDATE assets SET favorite = 1 WHERE uuid = 'people-1'")
    assert "soft-view" in picked()                   # back once the heart is off (people-1: so moment 1 has room)


def test_rank_with_hearts_turns_the_keeper_on(db):
    db.execute("UPDATE assets SET favorite = 1 WHERE uuid IN ('people-1', 'friends', 'street', 'lake', 'sharp-view')")
    out = worker.rank()
    assert out["keeper"] is True and 0 < out["weights"]["keeper"] < 0.35
    assert all(v is not None for v in col(db, "taste").values())


def test_this_or_that_has_pairs_before_there_are_hearts(db):
    worker.rank()
    p = living.next_pair(db, days=100_000)["pair"]
    assert p and set(p) == {"sharp-view", "soft-view"}


def test_neither_excludes_both_photos_without_teaching_a_winner(db):
    worker.rank()
    pair = living.next_pair(db, days=100_000)["pair"]
    assert set(pair) == {"sharp-view", "soft-view"}

    assert worker.living(db, "reject", uuids=pair, context="hearts") == {"ok": True, "rejected": 2}

    assert db.execute("SELECT COUNT(*) FROM pairs").fetchone()[0] == 0
    assert living.next_pair(db, days=100_000)["pair"] is None
    suggestions = SG.suggest(db, lens="everything", keep_fraction=1, days=100_000)["uuids"]
    assert suggestions and not set(pair).intersection(suggestions)


def test_both_good_teaches_two_keepers_without_favoriting_or_picking_a_winner(db):
    worker.rank()
    pair = living.next_pair(db, days=100_000)["pair"]
    db.execute("UPDATE assets SET favorite = 1 WHERE uuid IN ('lake', 'friends', 'street')")

    assert worker.living(db, "approve_pair", uuids=pair)["ok"]

    assert Q.keeper_examples(db) == {*pair, "lake", "friends", "street"}
    assert living.next_pair(db, days=100_000)["pair"] is None
    assert db.execute("SELECT COUNT(*) FROM pairs").fetchone()[0] == 0
    assert db.execute("SELECT COUNT(*) FROM assets WHERE favorite = 1").fetchone()[0] == 3
    assert worker.rank()["keeper"] is True


# ---- reasons and the chat's "best" ----

def test_reason_words():
    assert Q.reason(0.9, 0.8, 0.2, keeper_on=True) == "sharp, well composed; like your favorites"
    assert Q.reason(0.9, 0.8, 0.2, keeper_on=False) == "sharp, well composed"   # no hearts: no "like your hearts"
    assert Q.reason(0.7, None, 0.95, keeper_on=False) == "well made; a beautiful scene"
    assert Q.reason(0.1, 0.1, 0.1, keeper_on=True, fallback="the best of its moment") == "the best of its moment"


def test_best_per_moment_uses_the_suggestion_score_and_skips_utility(db):
    worker.rank()
    # a high keeper (taste) score alone doesn't make a blurry take the best of its moment any more
    db.execute("UPDATE assets SET taste = 99 WHERE uuid = 'soft-view'")
    s = mcp_server.search(sort="date")["set"]
    out = mcp_server.best_per_moment(s)
    kept = index.connect().execute("SELECT value FROM chat_handles WHERE handle = ?", (out["set"],)).fetchone()[0]
    kept = json.loads(kept)
    assert "sharp-view" in kept and "soft-view" not in kept and "receipt" not in kept
    assert len(kept) == 3                                        # every moment keeps a photo
    assert out["left_out"] == {"documents, receipts or screenshots": 1}
    assert set(out["why"]) == {f"{out['set']}.{i}" for i in range(3)}
    assert out["why"][f"{out['set']}.{kept.index('sharp-view')}"].startswith("sharp, well composed")


def test_suggest_hearts_gives_reasons(db):
    worker.rank()
    out = mcp_server.suggest_hearts(lens="everything", days=100_000)
    assert out["count"] > 0 and out["why"]
    assert all(isinstance(w, str) and w for w in out["why"].values())


def test_hearts_plans_leave_out_utility_and_get_reasons(db):
    worker.rank()
    s = mcp_server.search(sort="date")["set"]
    out = mcp_server.plan_hearts("Hearts", photos=s)
    plan = db.execute("SELECT items, left_out FROM plans WHERE id = ?", (out["plan_id"],)).fetchone()
    items = json.loads(plan["items"])
    assert "receipt" not in {i["uuid"] for i in items} and out["items"] == len(PHOTOS) - 1
    assert {"reason": "documents, receipts or screenshots", "count": 1} in json.loads(plan["left_out"])
    assert next(i for i in items if i["uuid"] == "sharp-view")["reason"].startswith("sharp, well composed")
    # an album is about what was asked: it keeps what it was given, utility included
    out = mcp_server.plan_album("Everything", photos=s)
    assert out["items"] == len(PHOTOS)


def test_search_best_of_never_puts_a_receipt_among_the_best(db):
    worker.rank()
    lib = engine.Library.load(db)
    assert lib.keeper_strength == 0
    r = engine.rank(lib, {"quality": True}, captions=False)
    assert "receipt" not in r.ids[:r.strong] and r.ids[-1] == "receipt"
    assert r.ids[0] == "sharp-view"
