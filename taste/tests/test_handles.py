"""Claude works with handles, not the library's private details (handles.py, mcp_server.py):
- photos are set handles ("S3") and refs ("S3.12"), never their permanent ids
- People names become aliases (PERSON_A) going out, and names again in what esoji stores
- handles and aliases belong to one conversation
- the search box's request to Claude uses aliases for that request only
- email addresses and phone numbers don't go out
Synthetic data; Claude is mocked (nothing is sent anywhere)."""
from __future__ import annotations

import json
import subprocess

import pytest

from taste import cloud, handles as H, index, mcp_server
from taste.searcheval import planners

IDS = ["SECRET-UUID-1", "SECRET-UUID-2", "SECRET-UUID-3"]


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    monkeypatch.setenv("ESOJI_CONVERSATION", "c1")
    d = index.connect()
    d.executemany("INSERT INTO assets(uuid, created, kind, people, places, labels, updated) VALUES (?, ?, 0, ?, 'Big Sur|Monterey|Carmel', 'beach dog', 1)",
                  [(IDS[0], 1754000000, "Alex Rivera"), (IDS[1], 1754003600, "Grandma Rose|Alex Rivera"), (IDS[2], 1754007200, "")])
    cloud.policy_path().write_text(json.dumps({"claude": True, "names": False}))
    cloud._names.clear()
    mcp_server._local_state.db = None
    yield d
    mcp_server._local_state.db = None


def test_search_and_describe_never_send_photo_ids(db):
    found = mcp_server.search(sort="date")
    out = json.dumps(found) + json.dumps(mcp_server.describe(found["set"]))
    assert found["set"] == "S1" and not any(u in out for u in IDS)
    items = mcp_server.describe(found["set"])["items"]
    assert [i["ref"] for i in items] == ["S1.0", "S1.1", "S1.2"]
    assert all(len(i["date"]) == 10 for i in items)                 # the day, not the minute
    assert all(len(i["places"]) <= 2 for i in items)
    assert "Alex" not in out and "PERSON_A" in out


def test_refs_resolve_locally_and_titles_are_stored_with_names(db):
    s = mcp_server.search(sort="date")["set"]
    stats = mcp_server.library_stats()
    alex = next(a for a, n in stats["people"].items() if n == 2)
    mcp_server.show([f"{s}.1", f"{s}.0"], f"Beach with {alex}")
    view = db.execute("SELECT title, uuids FROM views ORDER BY id DESC LIMIT 1").fetchone()
    assert json.loads(view["uuids"]) == [IDS[1], IDS[0]] and view["title"] == "Beach with Alex Rivera"
    hits = mcp_server.search(person=alex, sort="date")
    assert hits["count"] == 2                                         # an alias works as a search filter


def test_handles_belong_to_one_conversation(db, monkeypatch):
    s = mcp_server.search(sort="date")["set"]                         # in c1, Alex is mentioned first
    rose_in_c1 = H.person(mcp_server.db(), "Grandma Rose")
    monkeypatch.setenv("ESOJI_CONVERSATION", "c2")
    assert mcp_server.show(s, "elsewhere")["shown"] == 0              # another conversation's set means nothing here
    assert H.person(mcp_server.db(), "Grandma Rose") == "PERSON_A" != rose_in_c1   # same person, another alias
    assert H.name_for(mcp_server.db(), rose_in_c1) != "Grandma Rose"   # c1's alias doesn't resolve in c2


def test_text_going_out_is_aliased_and_scrubbed(db):
    d = mcp_server.db()
    out = mcp_server._outbound({"summary": "Alex's trip with Grandma Rose, call 555 123 4567 or alex@example.com",
                                "people": {"Alex Rivera": 2}}, cloud.library_names())
    text = json.dumps(out)
    assert "Alex" not in text and "Rose" not in text and "555" not in text and "example.com" not in text
    assert H.unalias_text(d, out["summary"]).startswith("Alex Rivera's trip with Grandma Rose")
    assert H.scrub("Aug 21–30, 2026 · 2026-08-21") == "Aug 21–30, 2026 · 2026-08-21"


def test_names_allowed_sends_names_but_still_no_ids(db):
    cloud.policy_path().write_text(json.dumps({"claude": True, "names": True}))
    found = mcp_server.search(sort="date")
    out = json.dumps(mcp_server.describe(found["set"]))
    assert "Alex Rivera" in out and not any(u in out for u in IDS)


def test_search_box_request_uses_aliases_for_that_request_only(db, monkeypatch):
    sent = []

    def fake_run(args, **kw):
        sent.append(args[-1])
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"result": '{"people": ["PERSON_A"], "text": "PERSON_A on a beach"}'}), stderr="")

    monkeypatch.setattr(cloud, "claude_path", lambda: "/usr/local/bin/claude")
    monkeypatch.setattr(cloud.subprocess, "run", fake_run)
    planners.set_people("Alex Rivera", None, ["Grandma Rose"])
    plan = planners.ClaudePlanner()("Alex at the beach")
    assert "Alex" not in sent[-1] and "Rose" not in sent[-1] and "PERSON_A" in sent[-1]
    assert plan["people"] == ["Alex Rivera"] and plan["text"] == "Alex Rivera on a beach"
    assert db.execute("SELECT COUNT(*) FROM chat_handles").fetchone()[0] == 0     # nothing kept from a search


def test_a_gone_photo_leaves_a_hole_so_refs_never_shift(db):
    s = H.new_set(mcp_server.db(), IDS)
    index.forget(db, [IDS[1]])
    assert H.resolve(mcp_server.db(), [f"{s}.1"]) == [] and H.resolve(mcp_server.db(), [f"{s}.2"]) == [IDS[2]]


def test_works_with_an_index_opened_by_an_older_schema(db):
    db.execute("DROP TABLE chat_handles")               # an app that hasn't restarted since the update
    H._ready.clear()
    assert mcp_server.search(sort="date")["set"] == "S1"


def test_chat_title_is_short_and_only_with_claude_on(db, monkeypatch):
    from taste import worker
    sent = []

    def fake_run(args, **kw):
        sent.append(args)
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"result": '"Alpine Peaks at Sunset."'}), stderr="")

    monkeypatch.setattr(cloud, "claude_path", lambda: "/usr/local/bin/claude")
    monkeypatch.setattr(cloud.subprocess, "run", fake_run)
    assert worker.chat_title("more alpine mountains with PERSON_A")["title"] == "Alpine Peaks at Sunset"
    assert "haiku" in sent[-1] and "--no-session-persistence" in sent[-1]
    cloud.policy_path().write_text(json.dumps({"claude": False}))
    assert worker.chat_title("anything")["title"] is None and len(sent) == 1
