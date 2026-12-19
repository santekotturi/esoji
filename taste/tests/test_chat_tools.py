"""The on-device chat's toolset (chat_tools.py, mcp_server find_photos / when / refine / more) and the engine changes
under it: the avoid hinge, more-like-these (Rocchio), exactly-these removal, paging, whole-word places, dates resolved
by code. Synthetic library with made-up 4-number vectors; the text model is faked (nothing is downloaded or sent)."""
from __future__ import annotations

import sqlite3
from datetime import date, datetime
from pathlib import Path

import numpy as np
import pytest

from taste import chat_tools as T, handles as H, index, search as S
from taste.searcheval import engine

# axes: beach, van, dog, party, and everything else (where "a photo" points, so a real match stands out from it)
AXES = {"beach": 0, "sand": 0, "ocean": 0, "sunset": 0, "van": 1, "vans": 1, "camper": 1, "dog": 2, "puppy": 2,
        "party": 3, "birthday": 3, "cake": 3}


def fake_embed(text):
    v = np.full(5, 0.05, dtype=np.float32)
    hit = False
    for w in str(text).lower().replace(",", " ").split():
        if w in AXES:
            v[AXES[w]] += 1
            hit = True
    if not hit:
        v[4] += 1
    return v / np.linalg.norm(v)


@pytest.fixture(autouse=True)
def fake_text_model(monkeypatch):
    monkeypatch.setattr(engine, "embed_text", fake_embed)
    monkeypatch.setattr(engine, "_generic_vec", None)


def vec(*xs):
    v = np.array(list(xs) + [0.2], dtype=np.float32) + 0.02
    return v / np.linalg.norm(v)


# ---- engine on a tiny in-memory library ----

def tiny(places=None, vecs=None):
    vecs = vecs if vecs is not None else [vec(1, 0, 0, 0), vec(1, 0.2, 0, 0), vec(0.9, 1, 0, 0), vec(0.2, 0, 1, 0),
                                          vec(0, 0, 0, 1), vec(0.8, 0, 0.3, 0)]
    n = len(vecs)
    ids = [f"P{i}" for i in range(n)]
    mat = np.array(vecs, dtype=np.float32)
    places = places or [""] * n
    lib = engine.Library(db=None, ids=ids, mat=mat, created=np.arange(n, dtype=np.float64), kind=np.zeros(n),
                         people=[""] * n, places=places, keeper=np.zeros(n), quality=np.zeros(n),
                         video_score=np.full(n, np.nan), pos={u: i for i, u in enumerate(ids)}, generic_sim=np.zeros(n))
    lib.place_names = {p.lower(): 1 for p in places if p}
    return lib


def test_avoid_is_a_hinge_that_leaves_unlike_photos_alone():
    lib = tiny()
    plain = engine.rank(lib, {"text": "beach", "words": ["zzz"]}, captions=False)
    av = engine.rank(lib, {"text": "beach", "words": ["zzz"], "avoid": ["vans"]}, captions=False)
    # the van photo (P2) goes down; everything else keeps its score and its order
    assert av.ids.index("P2") > plain.ids.index("P2")
    others = [u for u in plain.ids if u != "P2"]
    assert [u for u in av.ids if u != "P2"] == others
    ps, ascore = dict(zip(plain.ids, plain.scores)), dict(zip(av.ids, av.scores))
    assert all(abs(ps[u] - ascore[u]) < 1e-9 for u in others)          # nobody is lifted for being unlike vans
    assert av.avoided >= 1 and "P2" not in av.ids[:av.strong]          # clearly a van: not a strong match any more
    assert "P2" in av.ids                                                # pushed down, never deleted


def test_old_string_avoid_still_works_and_normalizes():
    p = engine.normalize({"text": "beach", "avoid": "vans"})
    assert p["avoid"] == "vans" and p["avoids"] == ["vans"]
    p = engine.normalize({"text": "beach", "avoid": ["vans", "cars", "vans"]})
    assert p["avoids"] == ["vans", "cars"] and p["avoid"] == "vans, cars"
    assert engine.normalize({"text": "beach"})["avoids"] == []
    lib = tiny()
    r = engine.rank(lib, {"text": "beach", "avoid": "vans", "words": ["zzz"]}, captions=False)
    assert r.ids.index("P2") > 2


def test_fan_out_with_avoid():
    lib = tiny()
    r = engine.rank(lib, {"text": "sand", "queries": ["dog", "ocean"], "avoid": ["van"], "words": ["zzz"]}, captions=False)
    assert r.ids.index("P3") < r.ids.index("P2")       # the dog photo lifted by the fan-out, the van pushed down
    assert r.ids[-1] in ("P2", "P4")


def test_more_like_these_ranks_by_the_chosen_photos():
    lib = tiny()
    r = engine.rank(lib, {"like": ["P3"]}, captions=False)       # the dog photo
    assert r.ids[0] == "P3" and r.ids[1] == "P5"                  # then the beach-with-dog photo
    assert r.strong >= 1


def test_exclude_and_within():
    lib = tiny()
    r = engine.rank(lib, {"text": "beach", "exclude": ["P0", "P1"], "words": ["zzz"]}, captions=False)
    assert "P0" not in r.ids and "P1" not in r.ids and len(r.ids) == 4
    r = engine.rank(lib, {"within": ["P4", "P1", "P3"]}, captions=False)
    assert r.ids == ["P4", "P1", "P3"]                             # nothing ranks them: kept as they were


def test_place_matches_whole_words_not_prefixes():
    places = ["San Francisco|California", "Santa Cruz|California", "South San Francisco|California", "Sandpoint",
              "Big Sur", "Big Sur"]
    lib = tiny(places=places)
    m = lib.place_mask(["san francisco"])
    assert list(m) == [True, False, True, False, False, False]
    assert list(lib.place_mask(["santa"])) == [False, True, False, False, False, False]
    assert not lib.place_mask(["sand"]).any()                        # not Sandpoint
    assert engine.resolve_places(lib, ["San Francisco"]) == ["san francisco"]
    r = engine.rank(lib, {"places": ["San Francisco"]}, captions=False)
    assert set(r.ids) == {"P0", "P2"}                                # one or two photos still filter
    r = engine.rank(lib, {"places": ["Hawaii"], "text": "beach", "words": ["zzz"]}, captions=False)
    assert len(r.ids) == 6 and r.unmatched_places == ["Hawaii"]      # an unknown place doesn't empty the result


def test_search_place_filter_is_a_phrase(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    d = index.connect()
    rows = [("A", "San Francisco|California"), ("B", "Santa Cruz|California"), ("C", "South San Francisco")]
    d.executemany("INSERT INTO assets(uuid, created, kind, places, updated) VALUES (?, 1754000000, 0, ?, 1)", rows)
    d.executemany("INSERT INTO assets_fts(uuid, labels, places, people) VALUES (?, '', ?, '')", rows)
    assert set(S.search(d, place="San Francisco", sort="date")["uuids"]) == {"A", "C"}
    assert S.search(d, place="Santa Cruz", sort="date")["uuids"] == ["B"]


# ---- the tools on a synthetic index ----

TODAY = date(2026, 11, 14)


def ts(day, hour=12):
    return datetime.fromisoformat(f"{day}T{hour:02d}:00:00").timestamp()


@pytest.fixture
def lib(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    monkeypatch.setenv("ESOJI_CONVERSATION", "c1")
    d = index.connect()
    rows = []
    # home: Oakland, a photo or two most days over two months
    for i in range(40):
        day = date.fromordinal(date(2026, 4, 1).toordinal() + i)
        rows.append((f"home-{i}", ts(day.isoformat()), "Oakland|California", "Alex Rivera", "garden lawn", vec(0.1, 0, 1, 0)))
    # Hawaii trip: beach photos, some with a camper van
    for i in range(12):
        day = f"2026-06-0{3 + i // 3}"
        v = vec(1, 0.9, 0, 0) if i % 4 == 0 else vec(1, 0.05 * (i % 3), 0, 0)
        rows.append((f"hawaii-{i}", ts(day, 9 + i % 3), "Maui|Hawaii", "Alex Rivera|Sam Example" if i < 6 else "Alex Rivera",
                     "beach ocean sand", v))
    # Sam's birthday at home, last summer
    for i in range(5):
        rows.append((f"party-{i}", ts("2026-07-18", 18), "Oakland|California", "Sam Example|Alex Rivera", "party cake", vec(0, 0, 0, 1)))
    # San Francisco and Santa Cruz day trips
    rows.append(("sf-0", ts("2026-08-20"), "San Francisco|California", "", "city street", vec(0.2, 0, 0, 0.1)))
    rows.append(("sc-0", ts("2026-08-25"), "Santa Cruz|California", "", "beach boardwalk", vec(1, 0, 0, 0.1)))
    d.executemany("INSERT INTO assets(uuid, created, kind, places, people, labels, updated) VALUES (?, ?, 0, ?, ?, ?, 1)",
                  [r[:5] for r in rows])
    d.executemany("INSERT INTO assets_fts(uuid, labels, places, people) VALUES (?, ?, ?, ?)",
                  [(r[0], r[4], r[2], r[3]) for r in rows])
    d.executemany("INSERT INTO embeddings(uuid, model, vec) VALUES (?, 'fake', ?)", [(r[0], index.to_blob(r[5])) for r in rows])
    return d, engine.Library.load(d)


def test_when_relative_phrases_by_rule(lib):
    _, L = lib
    c = T.when(L, "last summer", TODAY)["candidates"][0]
    assert (c["from"], c["to"]) == ("2026-06-01", "2026-08-31") and c["count"] == 19
    assert T.when(L, "yesterday", TODAY)["candidates"][0]["from"] == "2026-11-13"
    c = T.when(L, "in June", TODAY)["candidates"][0]
    assert (c["from"], c["to"], c["label"]) == ("2026-06-01", "2026-06-30", "Jun 1–30, 2026")
    c = T.when(L, "2025-06-03 to 2025-06-10", TODAY)["candidates"][0]
    assert c["label"] == "Jun 3–10, 2025"


def test_when_finds_trips_and_events_in_the_library(lib):
    _, L = lib
    c = T.when(L, "Hawaii", TODAY)["candidates"]
    assert c[0]["from"] == "2026-06-03" and c[0]["to"] == "2026-06-06" and c[0]["count"] == 12
    assert "Maui" in c[0]["label"]
    v = T.when(L, "my vacation", TODAY)["candidates"]
    assert v[0]["from"] == "2026-06-03"                       # away from home, several days
    b = T.when(L, "Sam's birthday party", TODAY)["candidates"]
    assert b[0]["from"] == b[0]["to"] == "2026-07-18"
    assert T.when(L, "my trip to Atlantis", TODAY)["kind"] in ("trips", "none")


def test_find_photos_fan_out_avoid_and_grounded_summary(lib):
    d, L = lib
    r = T.find(d, L, looks=["beach", "ocean waves"], avoid=["vans"], request="beach photos without vans", today=TODAY)
    assert r["set"] == "S1" and r["count"] > 0 and r["moved_down"] >= 1 and r["avoid"] == ["vans"]
    ids = H.set_uuids(d, r["set"])
    vans = {f"hawaii-{i}" for i in (0, 4, 8)}
    assert not (set(ids[:r["strong"]]) & vans) and vans <= set(ids)      # down, not gone
    assert len(r["samples"]) <= 5


def test_find_photos_drops_filters_the_words_dont_mention(lib):
    d, L = lib
    # carried over from an earlier turn: Sam, Hawaii, last summer, avoid "people"
    r = T.find(d, L, looks=["dog"], people=["Sam"], places=["Hawaii"], when_="last summer", avoid=["people"],
               kind="video", request="pictures of my dog", today=TODAY)
    assert set(r["ignored"]) == {"Sam", "Hawaii", "last summer", "people"}
    assert "dates" not in r and "people" not in r and "moved_down" not in r


def test_find_photos_resolves_when_in_code(lib):
    d, L = lib
    r = T.find(d, L, looks=["sunset at the beach"], when_="my vacation", request="photos of the sunset at the beach from my vacation", today=TODAY)
    assert r["dates"]["from"] == "2026-06-03" and r["dates"]["to"] == "2026-06-06"
    assert all(u.startswith("hawaii") for u in H.set_uuids(d, r["set"]))


def test_find_photos_from_the_words_alone(lib):
    d, L = lib
    r = T.find(d, L, request="beach", today=TODAY)                 # the guardrail fallback: no model at all
    ids = H.set_uuids(d, r["set"])
    assert r["count"] > 0 and (ids[0].startswith("hawaii") or ids[0] == "sc-0")


def test_place_san_francisco_is_not_santa_cruz(lib):
    d, L = lib
    r = T.find(d, L, places=["San Francisco"], request="photos in San Francisco", today=TODAY)
    assert H.set_uuids(d, r["set"]) == ["sf-0"]


def test_refine_narrows_instead_of_starting_over(lib):
    d, L = lib
    first = T.find(d, L, looks=["beach"], request="pictures of the beach", today=TODAY)
    # "dont include pictures of vans": less like vans, same ranking otherwise
    r = T.refine(d, L, first["set"], request="dont include pictures of vans", today=TODAY)
    assert r["from_set"] == first["set"] and r["avoid"] == ["vans"] and r["moved_down"] >= 1
    ids = H.set_uuids(d, r["set"])
    assert set(ids) == set(H.set_uuids(d, first["set"]))        # same photos, reordered
    # "now just the ones with Sam": only Sam, still without vans up top
    r2 = T.refine(d, L, r["set"], keep_people=["Sam"], request="now just the ones with Sam", today=TODAY)
    ids2 = H.set_uuids(d, r2["set"])
    assert r2["changes"]["with"] == ["Sam Example"] and ids2 and all("Sam Example" in L.people[L.pos[u]] for u in ids2)
    assert r2["avoid"] == ["vans"]                               # the earlier refinement stays


def test_refine_more_like_and_remove_exactly(lib):
    d, L = lib
    first = T.find(d, L, looks=["beach"], request="beach", today=TODAY)
    ids = H.set_uuids(d, first["set"])
    van = next(i for i, u in enumerate(ids) if u == "hawaii-0")
    r = T.refine(d, L, first["set"], more_like=[f"{first['set']}.{van}"], request="more like this one", today=TODAY)
    top = H.set_uuids(d, r["set"])[:3]
    assert "hawaii-0" in top and ("hawaii-4" in top or "hawaii-8" in top)        # the other van photos come up
    r = T.refine(d, L, first["set"], remove=[f"{first['set']}.0", f"{first['set']}.1"], request="remove those two", today=TODAY)
    left = H.set_uuids(d, r["set"])
    assert ids[0] not in left and ids[1] not in left and r["changes"]["removed"] == 2
    assert set(left) == set(ids) - {ids[0], ids[1]}


def test_refine_needs_a_change(lib):
    d, L = lib
    first = T.find(d, L, request="beach", today=TODAY)
    assert "error" in T.refine(d, L, first["set"], request="hmm", today=TODAY)
    assert "error" in T.refine(d, L, "S99", less_like=["vans"])


def test_more_pages_through_the_same_ranking(lib, monkeypatch):
    d, L = lib
    monkeypatch.setattr(T, "PAGE", 10)
    first = T.find(d, L, request="dog", today=TODAY)
    assert first["count"] == 10 and first["more"]
    nxt = T.more(d, L, first["set"])
    a, b = H.set_uuids(d, first["set"]), H.set_uuids(d, nxt["set"])
    assert len(b) == 10 and not set(a) & set(b) and nxt["after"] == 10
    full = engine.rank(L, H.plan_of(d, first["set"])["plan"], k=20).ids
    assert a + b == full
    third = T.more(d, L, nxt["set"])
    assert not set(H.set_uuids(d, third["set"])) & (set(a) | set(b))


def test_negations_from_the_words():
    assert T.negations("dont include pictures of vans") == ["vans"]
    assert T.negations("without cars or trucks please") == ["cars", "trucks"]
    assert T.negations("no people") == ["people"]
    assert T.negations("now just the ones with Sam") == []


def test_a_place_given_as_when_narrows_by_place(lib):
    d, L = lib
    first = T.find(d, L, looks=["beach"], request="beach", today=TODAY)
    r = T.refine(d, L, first["set"], when_="Maui", request="just the ones from Maui", today=TODAY)
    assert r["changes"]["places"] and all(u.startswith("hawaii") for u in H.set_uuids(d, r["set"]))


def test_words_that_arent_a_time_get_no_dates(lib):
    _, L = lib
    assert T.when(L, "hot girl", TODAY) == {"kind": "none", "candidates": []}
    c = T.when(L, "May", TODAY)["candidates"][0]
    assert (c["from"], c["to"]) == ("2026-05-01", "2026-05-31")


def test_no_one_named_only_for_names_typed_as_names(lib):
    d, L = lib
    assert "unknown_people" not in T.find(d, L, people=["dog"], request="pictures of my dog", today=TODAY)
    assert T.find(d, L, people=["Zed"], request="photos of Zed", today=TODAY)["unknown_people"] == ["Zed"]


# ---- the person's words decide (chat benchmark rounds 2-3, docs/evals/2026-11-15-on-device-chat-vs-claude.md) ----

def test_negated_people_and_places_are_filters_not_looks(lib):
    d, L = lib
    r = T.find(d, L, people=["Sam"], request="beach photos but not with Sam", today=TODAY)
    ids = H.set_uuids(d, r["set"])
    assert r["not_people"] == ["Sam Example"] and "people" not in r
    assert ids and not any("Sam Example" in L.people[L.pos[u]] for u in ids)
    r = T.find(d, L, avoid=["Hawaii"], request="beach photos that aren't in Hawaii", today=TODAY)
    assert r["not_places"] == ["Hawaii"] and not any("Maui" in L.places[L.pos[u]] for u in H.set_uuids(d, r["set"]))


def test_a_when_the_words_dont_back_is_dropped(lib):
    d, L = lib
    # dates copied from an earlier answer, a trip the person didn't name
    r = T.find(d, L, when_="2026-06-03 to 2026-06-06", request="party photos", today=TODAY)
    assert "dates" not in r and "2026-06-03 to 2026-06-06" in r["ignored"]
    r = T.find(d, L, when_="my Hawaii trip", request="the party trip", today=TODAY)
    assert "my Hawaii trip" in r.get("ignored", [])


def test_possessive_event_is_the_day_not_a_person_filter(lib):
    d, L = lib
    r = T.find(d, L, people=["Sam"], request="Sam's birthday", today=TODAY)
    assert "people" not in r and r["dates"]["from"] == "2026-07-18"


def test_refine_people_follow_the_words_not_the_model(lib):
    d, L = lib
    first = T.find(d, L, looks=["beach"], request="beach", today=TODAY)
    r = T.refine(d, L, first["set"], drop_people=["Sam"], request="just Sam", today=TODAY)      # the model's slip
    assert r["changes"]["with"] == ["Sam Example"] and "without" not in r["changes"]
    r = T.refine(d, L, first["set"], keep_people=["Sam"], request="without Sam", today=TODAY)
    assert r["changes"]["without"] == ["Sam Example"] and "less" not in r["changes"]


def test_refine_widens_and_brings_back(lib):
    d, L = lib
    first = T.find(d, L, looks=["beach"], request="beach photos with Sam", today=TODAY)
    assert first["people"] == ["Sam Example"]
    r = T.refine(d, L, first["set"], keep_people=["Sam"], request="now everyone, not just Sam", today=TODAY)
    assert r["changes"]["wider"] == ["people"] and not r.get("people")
    no_vans = T.refine(d, L, r["set"], request="without vans", today=TODAY)
    back = T.refine(d, L, no_vans["set"], request="actually bring back the vans", today=TODAY)
    assert back["changes"]["back"] == ["vans"] and not back.get("avoid")


def test_refine_kind_and_only_from_the_words(lib):
    d, L = lib
    first = T.find(d, L, request="photos from Oakland", today=TODAY)
    r = T.refine(d, L, first["set"], when_="Oakland", request="just the party", today=TODAY)
    ids = H.set_uuids(d, r["set"])
    assert r["changes"]["only"] == "party" and ids and all(u.startswith("party-") for u in ids)
    r = T.refine(d, L, first["set"], request="just the videos", today=TODAY)
    assert r["changes"]["kind"] == "video"


def test_kind_and_favorite_alone_are_searches(lib):
    d, L = lib
    assert "error" not in T.find(d, L, kind="video", request="show me videos", today=TODAY)
    r = T.find(d, L, request="my favorite photos", when_="my favorite", today=TODAY)
    assert r["favorite"] is True and "dates" not in r


def test_favorites_and_hearts_are_both_understood():
    for w in ("my favorites", "favorited photos", "my faves", "hearted photos", "my hearts"):
        assert T.FAVORITE.search(w), w
    assert not T.FAVORITE.search("heart them")      # an action, not a filter


def test_a_place_the_library_doesnt_have_stays_a_look(lib):
    d, L = lib
    r = T.find(d, L, places=["golden gate bridge"], request="the golden gate bridge", today=TODAY)
    assert "places" not in r and "unmatched_places" not in r and "golden gate bridge" in (r["text"] or "").lower()
    r = T.find(d, L, places=["Tokyo"], request="photos from Tokyo", today=TODAY)
    assert r["unmatched_places"] == ["Tokyo"]


def test_dates_from_an_earlier_answer_only_when_the_words_point_back(lib):
    d, L = lib
    r = T.find(d, L, when_="2026-06-03 to 2026-06-06", request="photos from that trip", today=TODAY)
    assert r["dates"]["from"] == "2026-06-03"
    r = T.find(d, L, when_="my beach trip", request="only the beach", today=TODAY)
    assert "dates" not in r


def test_without_a_labelled_thing_leaves_it_out_and_bring_back_returns_it(lib):
    d, L = lib
    r = T.find(d, L, request="photos without party", today=TODAY)
    ids = H.set_uuids(d, r["set"])
    assert r["left_out"] == 5 and not any(u.startswith("party-") for u in ids)
    first = T.find(d, L, request="photos from Oakland", today=TODAY)
    out = T.refine(d, L, first["set"], request="no party", today=TODAY)
    assert out["changes"]["left_out"] == 5
    back = T.refine(d, L, out["set"], request="bring back the party", today=TODAY)
    assert any(u.startswith("party-") for u in H.set_uuids(d, back["set"]))
    fewer = T.refine(d, L, first["set"], request="fewer party", today=TODAY)       # "fewer" only pushes down
    assert "left_out" not in fewer["changes"]
