"""Places in the chat's tools: library_stats says how much of the library has places, and search can find photos by
the photos' own GPS (near), so "an album of my photos from Lisbon" works even when the index has no place names
(those need Full Disk Access). Synthetic index; nothing leaves the Mac."""
from __future__ import annotations

import json

import pytest

from taste import index, mcp_server
from taste import search as S

LISBON = (38.7223, -9.1393)
PORTO = (41.1579, -8.6291)


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    d = index.connect()
    rows = [("lis1", 1, *LISBON, "Lisbon|Portugal"), ("lis2", 2, 38.75, -9.15, ""),         # 3 km away, no name
            ("porto", 3, *PORTO, "Porto|Portugal"), ("nowhere", 4, None, None, ""), ("null_island", 5, 0.0, 0.0, "")]
    for u, t, lat, lon, places in rows:
        d.execute("INSERT INTO assets(uuid, created, kind, lat, lon, places, people) VALUES (?, ?, 0, ?, ?, ?, '')",
                  (u, t, lat, lon, places))
    (tmp_path / "cloud.json").write_text(json.dumps({"provider": "claude", "claude": True, "names": False}))
    mcp_server._local_state.db = None
    yield d
    mcp_server._local_state.db = None


def test_near_finds_photos_by_gps_within_the_radius(db):
    out = S.search(db, near={"lat": LISBON[0], "lon": LISBON[1], "km": 10})
    assert set(out["uuids"]) == {"lis1", "lis2"}                  # Porto is 270 km away; no location never matches
    wide = S.search(db, near={"lat": LISBON[0], "lon": LISBON[1], "km": 400})
    assert set(wide["uuids"]) == {"lis1", "lis2", "porto"}


def test_near_is_never_finer_than_a_kilometre_and_rejects_nonsense():
    assert S.near_box({"lat": 1, "lon": 2, "km": 0.001}) == (1.0, 2.0, S.MIN_NEAR_KM)
    assert S.near_box({"lat": 1, "lon": 2, "km": 10_000}) == (1.0, 2.0, S.MAX_NEAR_KM)
    assert S.near_box({"lat": 1, "lon": 2})[2] == 25
    assert S.near_box({"lat": 91, "lon": 0}) is None
    assert S.near_box({"lat": "x", "lon": 0}) is None
    assert S.near_box("Lisbon") is None


def test_search_tool_takes_near_and_returns_a_set(db):
    r = mcp_server.search(near={"lat": LISBON[0], "lon": LISBON[1], "km": 10})
    assert r["count"] == 2 and r["set"].startswith("S")


def test_library_stats_reports_places(db):
    stats = mcp_server.library_stats()
    p = stats["places"]
    assert p["with_place_names"] == 2 and p["with_location"] == 3          # (0, 0) isn't a location
    assert {x["place"] for x in p["top_places"]} == {"Lisbon", "Portugal", "Porto"}
    assert "note" not in p


def test_library_stats_says_what_to_do_without_place_names(db):
    db.execute("UPDATE assets SET places = ''")
    p = mcp_server.library_stats()["places"]
    assert p["with_place_names"] == 0 and "near" in p["note"]


def test_tool_descriptions_make_places_clear():
    tools = {t.name: t.description for t in mcp_server.server._tool_manager.list_tools()} \
        if hasattr(mcp_server.server, "_tool_manager") else None
    if tools is None:
        pytest.skip("tool listing not available in this mcp version")
    assert "place" in tools["search"] and "near" in tools["search"]
    assert "places" in tools["find_photos"] and "places" in tools["library_stats"]
