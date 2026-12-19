"""Privacy boundaries, on synthetic data with Claude mocked out (nothing is sent anywhere):
- with Claude off (the default), no feature starts `claude`
- with Claude on but names not allowed, no people's names reach a prompt
- forgetting a photo removes everything derived from it
"""
from __future__ import annotations

import json
import sqlite3
import subprocess
from datetime import datetime

import pytest

from taste import albums, cloud, index, living
from taste.searcheval import planners

PRIVATE = ["Alex Rivera", "Biscuit", "Grandma Rose", "Secret Clinic Visit"]


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    d = index.connect()
    d.execute("INSERT INTO assets(uuid, created, kind, people, places, labels, updated) VALUES ('a', 1, 0, 'Alex Rivera', 'Big Sur', 'beach', 1)")
    return d


@pytest.fixture
def calls(monkeypatch):
    """Every `claude` launch, captured; it replies with a plain JSON result."""
    seen: list[list[str]] = []

    def fake_run(args, **kw):
        seen.append(list(args))
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"result": '{"1": "A Name"}'}), stderr="")

    monkeypatch.setattr(cloud, "claude_path", lambda: "/usr/local/bin/claude")
    monkeypatch.setattr(cloud.subprocess, "run", fake_run)
    return seen


def set_policy(claude: bool | None, names: bool = False):
    p = cloud.policy_path()
    if claude is None:
        p.unlink(missing_ok=True)
    else:
        p.write_text(json.dumps({"claude": claude, "names": names}))


CTX = {"inferred": True, "album_id": "X", "photos": 10, "title": "Secret Clinic Visit",
       "people": ["Alex Rivera", "Grandma Rose"], "scenes": ["Beach"], "places": ["Big Sur"], "years": "2025"}


def run_all_features(db, monkeypatch):
    living.suggested_description(db, dict(CTX))
    fact = {"id": 1, "dates": "Jan 1–3, 2025", "days": 3, "places": ["Big Sur"], "scenes": ["beach"],
            "people": ["Alex Rivera", "Biscuit"], "old": "old", "summary": "s", "start": datetime(2025, 1, 1)}
    db.execute("INSERT INTO plans(id, kind, title, items, created) VALUES (1, 'album', 'old', '[]', 1)")
    monkeypatch.setattr(albums, "_facts", lambda _db, i: fact)
    albums.name_plans(db, [1], owner="Alex Rivera", pet="Biscuit")
    planners.set_people("Alex Rivera", "Biscuit", ["Grandma Rose"])
    planners.ClaudePlanner("sonnet")("beach days with grandma")


@pytest.mark.parametrize("policy", [None, False])
def test_claude_off_means_no_claude_at_all(db, calls, monkeypatch, policy):
    set_policy(policy)
    run_all_features(db, monkeypatch)
    assert calls == []


def test_unreadable_policy_means_off(db, calls, monkeypatch):
    cloud.policy_path().write_text("{not json")
    run_all_features(db, monkeypatch)
    assert calls == []


def test_claude_on_without_names_sends_no_names(db, calls, monkeypatch):
    set_policy(True, names=False)
    run_all_features(db, monkeypatch)
    assert len(calls) == 3
    for args in calls:
        prompt = args[-1]
        for name in ("Alex Rivera", "Biscuit", "Grandma Rose"):
            assert name not in prompt
        # tool-free and nothing saved, no MCP servers from anywhere
        assert "--no-session-persistence" in args and "--strict-mcp-config" in args
        assert args[args.index("--tools") + 1] == ""


def test_names_reach_claude_only_when_allowed(db, calls, monkeypatch):
    set_policy(True, names=True)
    run_all_features(db, monkeypatch)
    assert any("Alex Rivera" in a[-1] for a in calls)


def test_tool_server_refuses_and_aliases(db, monkeypatch):
    from taste import mcp_server
    mcp_server._local_state.db = None
    set_policy(False)
    with pytest.raises(PermissionError):
        mcp_server.library_stats()
    set_policy(True, names=False)
    stats = mcp_server.library_stats()
    assert stats["people"] == {"PERSON_A": 1} and "Alex" not in json.dumps(stats)
    set_policy(True, names=True)
    assert mcp_server.library_stats()["people"] == {"Alex Rivera": 1}


def _uuid_tables(d: sqlite3.Connection) -> set[str]:
    out = set()
    for (t,) in d.execute("SELECT name FROM sqlite_master WHERE type IN ('table') AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'assets_fts_%'"):
        cols = {r[1] for r in d.execute(f"PRAGMA table_info({t})")}
        if cols & {"uuid", "winner", "loser"}:
            out.add(t)
    return out


def test_every_photo_table_is_pruned(db):
    assert _uuid_tables(db) - {"assets"} == set(index.PER_PHOTO)


def test_forget_removes_everything_derived(db):
    d = db
    d.execute("INSERT INTO assets(uuid, created, kind, updated) VALUES ('keep', 2, 0, 1)")
    for u in ("a", "keep"):
        d.execute("INSERT INTO embeddings VALUES (?, 'm', x'00')", (u,))
        d.execute("INSERT INTO faces(uuid, idx, vec) VALUES (?, 0, x'00')", (u,))
        d.execute("INSERT INTO faces_scanned VALUES (?, 1)", (u,))
        d.execute("INSERT INTO album_members VALUES ('alb', ?)", (u,))
        d.execute("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, 'c', 1, 1)", (u,))
        d.execute("INSERT INTO assets_fts(uuid, labels, places, people) VALUES (?, '', '', 'Alex Rivera')", (u,))
    d.execute("INSERT INTO pairs(winner, loser, created) VALUES ('a', 'keep', 1)")
    d.execute("INSERT INTO views(title, uuids, created) VALUES ('v', '[\"a\", \"keep\"]', 1)")
    d.execute("INSERT INTO plans(kind, title, items, created) VALUES ('album', 'p', ?, 1)",
              (json.dumps([{"uuid": "a", "reason": "Alex"}, {"uuid": "keep"}]),))

    index.forget(d, ["a"])

    for t, cols in index.PER_PHOTO.items():
        for c in (cols if isinstance(cols, tuple) else (cols,)):
            assert d.execute(f"SELECT COUNT(*) FROM {t} WHERE {c} = 'a'").fetchone()[0] == 0, t
    assert d.execute("SELECT COUNT(*) FROM faces WHERE uuid = 'keep'").fetchone()[0] == 1
    assert json.loads(d.execute("SELECT uuids FROM views").fetchone()[0]) == ["keep"]
    assert d.execute("SELECT COUNT(*) FROM plans").fetchone()[0] == 0       # an unapproved proposal that lost a photo goes (F-02)


# ---- follow-up review cases (F-01..F-03): names inside text, cached lines, leftover prose, live caches ----

def test_names_inside_text_are_replaced_when_names_are_off(db, calls, monkeypatch):
    from taste import mcp_server
    set_policy(True, names=False)
    fake = {"title": "Alex Album", "inferred": "Alex Rivera · Beach · Big Sur · 2025", "description": "Alex Rivera holiday",
            "people": ["Alex Rivera"], "scenes": ["Beach"], "places": ["Big Sur"], "years": "2025"}
    monkeypatch.setattr(living, "album_context", lambda *a, **k: dict(fake))
    monkeypatch.setattr(mcp_server, "_lib", lambda: None)
    mcp_server._local_state.db = None
    from taste import handles
    db.execute("INSERT INTO album_members VALUES ('X', 'a')")
    h = handles.album(mcp_server.db(), "X")
    out = json.dumps(mcp_server.album_context(h), ensure_ascii=False)
    assert "Alex" not in out and "PERSON_A · Beach · Big Sur · 2025" in out and '"X"' not in out
    set_policy(True, names=True)
    assert "Alex Rivera" in json.dumps(mcp_server.album_context(h))


def test_prompt_names_replaced_but_typed_words_kept(db, calls):
    set_policy(True, names=False)
    cloud.run_assistant("Album: Alex Rivera's trip. Query: Alex at the beach", "test", typed="Alex at the beach")
    sent = calls[-1][-1]
    assert "Alex Rivera" not in sent and "someone trip" in sent and "Query: Alex at the beach" in sent


def test_nothing_sent_when_names_cannot_be_read(db, calls, monkeypatch):
    set_policy(True, names=False)
    cloud._names.clear()
    monkeypatch.setattr(cloud, "index_path", lambda: cloud.Path("/nonexistent/index.sqlite"))
    monkeypatch.setattr(cloud, "policy_path", lambda: index.index_path().parent / "cloud.json")
    assert cloud.run_assistant("Alex Rivera", "test") is None
    assert calls == []


def test_cached_line_with_names_is_not_reused_without_names(db, calls):
    set_policy(True, names=True)
    calls_before = len(calls)
    living.suggested_description(db, dict(CTX))           # cached under the names choice
    set_policy(True, names=False)
    living.suggested_description(db, dict(CTX))           # must ask again (without names), not reuse
    assert len(calls) == calls_before + 2
    assert "Alex Rivera" not in calls[-1][-1]


def test_prune_removes_generated_text_about_gone_photos(db):
    d = db
    d.execute("INSERT INTO assets(uuid, created, kind, updated) VALUES ('keep', 2, 0, 1)")
    d.execute("INSERT INTO album_members VALUES ('alb', 'a')")
    d.execute("INSERT INTO meta VALUES ('album_suggestion:alb:3:names', 'Alex Rivera clinic visit')")
    d.execute("INSERT INTO meta VALUES ('album_suggestion:other:3:names', 'unrelated')")
    d.execute("INSERT INTO views(title, uuids, note, created) VALUES ('Alex Rivera clinic visit', '[\"a\"]', 'Alex', 1)")
    d.execute("INSERT INTO plans(kind, title, items, summary, created) VALUES ('album', 'Alex visit', ?, 'Alex Rivera clinic visit', 1)",
              (json.dumps([{"uuid": "a"}]),))
    d.execute("INSERT INTO plans(kind, title, items, summary, status, created) VALUES ('album', 'Made', ?, 's', 'applied', 1)",
              (json.dumps([{"uuid": "a"}, {"uuid": "keep"}]),))
    g0 = index.privacy_generation(d)
    index.forget(d, ["a"])
    assert d.execute("SELECT COUNT(*) FROM views").fetchone()[0] == 0
    assert [r[0] for r in d.execute("SELECT title FROM plans")] == ["Made"]      # applied albums stay (they exist in Photos)
    assert d.execute("SELECT COUNT(*) FROM meta WHERE k LIKE 'album_suggestion:alb:%'").fetchone()[0] == 0
    assert d.execute("SELECT COUNT(*) FROM meta WHERE k LIKE 'album_suggestion:other:%'").fetchone()[0] == 1
    assert index.privacy_generation(d) == g0 + 1


def test_worker_reloads_library_when_data_is_cleared(db, monkeypatch):
    from taste import worker
    from taste.searcheval import engine
    loads = []
    monkeypatch.setattr(engine.Library, "load", classmethod(lambda cls, d, **k: loads.append(1) or object()))
    monkeypatch.setattr(worker, "_lib", None)
    worker._library(db)
    worker._library(db)
    assert len(loads) == 1                                   # same data: cached
    db.execute("UPDATE assets SET people = NULL")            # Full Disk Access data cleared (counts unchanged)
    index.bump_privacy_generation(db)
    worker._library(db)
    assert len(loads) == 2


def test_not_this_one_is_for_good_in_every_lens(db):
    """'Not this one' under one lens keeps the photo out of every suggested-likes lens."""
    import time as _t
    import numpy as np
    from taste import suggest as sg
    now_ = _t.time()
    for i in range(6):
        u = f"p{i}"
        db.execute("INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, moment, taste, updated) VALUES (?, ?, 0, 0, 0, ?, ?, 1)",
                   (u, now_ - i, i, 0.9 - i * 0.1))
        v = np.zeros(768, dtype=np.float16); v[i] = 1
        db.execute("INSERT INTO embeddings VALUES (?, ?, ?)", (u, index.MODEL_TAG, v.tobytes()))
    assert "p0" in sg.suggest(db, lens="everything", keep_fraction=1)["uuids"]
    living.reject(db, ["p0"], "lens:people")          # said in another lens
    assert "p0" not in sg.suggest(db, lens="everything", keep_fraction=1)["uuids"]


def test_prune_drops_generated_text_when_any_photo_of_a_set_goes(db):
    d = db
    d.execute("INSERT INTO assets(uuid, created, kind, updated) VALUES ('keep', 2, 0, 1)")
    d.execute("INSERT INTO views(title, uuids, note, created) VALUES ('Alex Rivera clinic visit', '[\"a\", \"keep\"]', 'Alex Rivera medical appointment', 1)")
    d.execute("INSERT INTO plans(kind, title, items, summary, created) VALUES ('album', 'Alex visit', ?, 'Alex Rivera medical appointment', 1)",
              (json.dumps([{"uuid": "a"}, {"uuid": "keep"}]),))
    d.execute("INSERT INTO plans(kind, title, items, summary, status, created) VALUES ('album', 'Made', ?, 's', 'applied', 1)",
              (json.dumps([{"uuid": "a"}, {"uuid": "keep"}]),))
    index.forget(d, ["a"])
    view = d.execute("SELECT title, note, uuids FROM views").fetchone()
    assert view[0] == "Photos from a chat" and view[1] is None and json.loads(view[2]) == ["keep"]
    assert d.execute("SELECT COUNT(*) FROM plans WHERE status = 'proposed'").fetchone()[0] == 0
    made = d.execute("SELECT title, items FROM plans WHERE status = 'applied'").fetchone()
    assert made[0] == "Made" and [i["uuid"] for i in json.loads(made[1])] == ["keep"]       # approved albums keep their names


def test_names_stay_hidden_after_their_photos_or_people_data_go(db, calls):
    """F-01: the names to hide outlive the photos and the cleared Photos-database data."""
    set_policy(True, names=False)
    cloud._names.clear()
    assert cloud.redact("Alex Rivera clinic visit") == "someone clinic visit"
    index.forget(db, ["a"])                                              # the only photo of Alex
    db.execute("UPDATE assets SET people = NULL")                        # and Photos' database data cleared
    index.bump_privacy_generation(db)
    cloud._names.clear()
    assert cloud.redact("Alex Rivera clinic visit") == "someone clinic visit"
    cloud.run_assistant("Album: Alex Rivera clinic visit", "test")
    assert "Alex" not in calls[-1][-1]


def test_known_names_fill_from_any_writer(db):
    db.execute("INSERT INTO assets(uuid, created, kind, people, updated) VALUES ('b', 1, 0, 'Grandma Rose|Biscuit', 1)")
    db.execute("UPDATE assets SET people = 'Sam \"Q\" Lee' WHERE uuid = 'b'")
    names = {r[0] for r in db.execute("SELECT name FROM known_names")}
    assert {"Alex Rivera", "Grandma Rose", "Biscuit", 'Sam "Q" Lee'} <= names


def test_known_names_never_block_indexing(db):
    """The app saves photos with an upsert; its DO UPDATE overrides a trigger's OR IGNORE, so the name triggers must
    never conflict (the v1 triggers failed every update of an already indexed photo)."""
    up = ("INSERT INTO assets(uuid, created, kind, people, updated) VALUES (?, 1, 0, ?, 1) "
          "ON CONFLICT(uuid) DO UPDATE SET people = excluded.people, updated = excluded.updated")
    db.execute(up, ("a", "Alex Rivera"))                       # 'a' exists: the update path, Alex already known
    db.execute(up, ("a", "Alex Rivera|Alex Rivera|Biscuit"))
    db.execute(up, ("b", "Biscuit"))                           # a new photo with a known name
    assert {r[0] for r in db.execute("SELECT name FROM known_names")} >= {"Alex Rivera", "Biscuit"}
