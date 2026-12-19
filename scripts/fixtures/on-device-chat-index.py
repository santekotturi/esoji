"""A synthetic photo library for scripts/check-on-device-chat.sh and the chat benchmark (scripts/bench/chat_bench.py):
made-up photos (no images), each with Apple-style labels, places, people, dates, a kind (photo or video), hearts,
bursts of near-duplicates, and an embedding of a one-line description made with esoji's own embedding model
(EmbeddingGemma, from the local cache: nothing is downloaded), so text search ranks them sensibly.

The person is Alex Rivera, who lives in San Francisco (the place on most days) and has a dog, Biscuit (in People, as
Photos lists pets). Trips: Paris (Apr 2025), Maui (Jun 2025), camping at Big Basin (Aug 2025), Jordan's wedding in Napa
(Sep 2025), Tahoe (Dec 2025 and a ski trip in Jan 2026), Big Sur (Jun 2026), Yosemite (Jul 2026), Half Moon Bay and a
Santa Cruz beach day (Jul/Aug 2026). Everything is deterministic (the same rows every time).

Usage: uv run python ../scripts/fixtures/on-device-chat-index.py <folder>
  writes <folder>/index.sqlite and <folder>/truth.json (every photo's ground truth, for scoring).
Touches no photos and not the real index."""
from __future__ import annotations

import json
import os
import random
import sys
from datetime import datetime
from pathlib import Path

folder = Path(sys.argv[1])
os.environ["LIBRARY_INDEX"] = str(folder / "index.sqlite")
os.environ["HF_HUB_OFFLINE"] = "1"

from taste.embed import load_model  # noqa: E402
from taste.index import connect, to_blob  # noqa: E402

A, S, J, M, P, B = "Alex Rivera", "Sam Example", "Jordan Lee", "Maya Rivera", "Priya Shah", "Biscuit"

# A group: photos taken together (a day or a trip). (name, first day, days between photos, places, [variants]);
# a variant: (count, labels, people, description, kind, burst). kind "video" or "photo"; burst: photos in a row
# seconds apart (near-duplicates in one moment). Labels are Apple-style scene words and the ground truth's tags.
GROUPS = [
    ("paris", "2025-04-10", 1, "Paris|France", [
        (4, "city architecture tower", f"{A}|{S}", "the Eiffel Tower over Paris rooftops", "photo", 0),
        (3, "food cafe table", f"{S}", "croissants and coffee at a Paris cafe", "photo", 0),
        (2, "museum art indoor", "", "paintings in a museum gallery", "photo", 0),
        (1, "city river night", f"{A}|{S}", "a river at night with city lights", "video", 0)]),
    ("maui", "2025-06-03", 1, "Maui|Hawaii", [
        (4, "beach ocean palm", f"{A}|{S}", "a tropical beach with palm trees and turquoise water", "photo", 0),
        (3, "beach sunset ocean palm", f"{A}|{S}", "a tropical beach at sunset with palm trees", "photo", 3),
        (2, "snorkeling underwater ocean fish", f"{A}", "snorkeling underwater with fish", "video", 0),
        (1, "food dinner plate", "", "grilled fish dinner at a beach restaurant", "photo", 0)]),
    ("camping", "2025-08-15", 1, "Big Basin", [
        (4, "camping tent forest", f"{A}|{J}|{S}", "a tent among redwood trees", "photo", 0),
        (2, "campfire night forest", f"{J}|{S}", "friends around a campfire at night", "photo", 0)]),
    ("city", "2025-09-18", 1, "San Francisco", [
        (4, "city street building", "", "a busy city street with tall buildings", "photo", 0),
        (2, "bridge city fog", "", "the Golden Gate Bridge in fog", "photo", 0)]),
    ("wedding", "2025-09-27", 0, "Napa", [
        (4, "wedding people dress flowers", f"{J}|{A}|{S}", "a bride and groom at an outdoor wedding", "photo", 4),
        (3, "wedding party dancing night", f"{J}|{S}", "guests dancing at a wedding reception", "photo", 0),
        (1, "wedding cake", "", "a white wedding cake with flowers", "photo", 0)]),
    ("dogpark", "2025-10-04", 6, "San Francisco", [
        (5, "dog grass park", f"{B}", "a dog playing fetch in a grassy park", "photo", 0),
        (1, "dog grass park", f"{B}|{A}", "a dog running in a park", "video", 0)]),
    ("halloween", "2025-10-31", 0, "San Francisco", [
        (4, "costume party night people", f"{M}|{A}", "kids in Halloween costumes at night", "photo", 0)]),
    ("winter", "2025-12-20", 2, "Tahoe", [
        (2, "sunset mountain snow", "", "a pink sunset over snowy mountains", "photo", 0)]),
    ("christmas", "2025-12-25", 0, "Sacramento", [
        (4, "christmas tree family indoor", f"{P}|{A}|{M}", "a family around a christmas tree", "photo", 0),
        (1, "christmas food dinner", f"{P}", "a holiday dinner table", "photo", 0)]),
    ("ski", "2026-01-24", 1, "Tahoe", [
        (4, "snow skiing mountain", f"{A}|{S}", "skiing down a snowy slope", "photo", 0),
        (1, "snow skiing mountain", f"{S}", "skiing down a snowy slope", "video", 0)]),
    ("cat", "2026-02-07", 9, "San Francisco", [
        (3, "cat indoor sofa", "", "a cat sleeping on a sofa", "photo", 0)]),
    ("birthday", "2026-03-14", 0, "San Francisco", [
        (5, "party cake people", f"{S}|{A}|{J}", "a birthday party with a cake and candles", "photo", 3),
        (1, "party cake people", f"{S}", "singing happy birthday", "video", 0)]),
    ("garden", "2026-04-05", 3, "San Francisco", [
        (4, "flowers garden plants", "", "spring flowers in a garden", "photo", 0)]),
    ("portrait", "2026-04-18", 2, "San Francisco", [
        (3, "people portrait woman", f"{J}", "a young woman smiling in a summer dress", "photo", 0)]),
    ("food", "2026-05-09", 5, "San Francisco", [
        (4, "food dinner plate", "", "a plate of pasta on a restaurant table", "photo", 0)]),
    ("graduation", "2026-05-23", 0, "Berkeley", [
        (4, "graduation people gown", f"{M}|{P}|{A}", "a graduate in a cap and gown", "photo", 0)]),
    ("bigsur", "2026-06-20", 1, "Big Sur", [
        (4, "sunset sky ocean cliff", f"{S}", "an orange sunset over the ocean cliffs", "photo", 0),
        (2, "coast cliff ocean road", f"{A}|{S}", "a coastal highway along cliffs", "photo", 0)]),
    ("dogbeach", "2026-07-12", 3, "Half Moon Bay", [
        (5, "dog beach sand ocean", f"{B}|{A}", "a dog running on a sandy beach by the ocean", "photo", 0),
        (1, "dog beach sand ocean", f"{B}", "a dog splashing in the waves", "video", 0)]),
    ("yosemite", "2026-07-20", 1, "Yosemite", [
        (4, "hiking mountain trail", f"{A}|{J}", "hiking on a mountain trail with granite cliffs", "photo", 0),
        (3, "hiking mountain trail", f"{A}", "a hiker alone on a granite trail", "photo", 0),
        (2, "waterfall mountain", f"{A}|{J}", "a tall waterfall in a granite valley", "video", 0)]),
    ("santacruz", "2026-08-02", 0, "Santa Cruz", [
        (6, "beach ocean people swimming", f"{A}|{S}", "friends swimming at a sunny beach", "photo", 0),
        (4, "van vehicle beach", "", "a camper van parked at the beach", "photo", 0)]),
    ("sfdog", "2026-09-12", 1, "San Francisco", [
        (3, "dog city street", f"{B}|{S}", "a dog on a leash on a city sidewalk", "photo", 0)]),
    ("concert", "2026-10-10", 0, "San Francisco", [
        (3, "concert stage lights night", f"{J}|{A}", "a band on stage under colored lights", "photo", 0),
        (2, "concert stage lights night", "", "a crowd at a concert", "video", 0)]),
    ("leaves", "2026-11-06", 1, "San Francisco", [
        (3, "park autumn leaves tree", f"{M}", "a child playing in autumn leaves", "photo", 0)]),
    ("cafe", "2026-11-13", 0, "San Francisco", [
        (3, "coffee cafe table", f"{A}", "a latte on a cafe table", "photo", 0)]),
]

rng = random.Random(7)
rows, texts, truth = [], [], []
bursts: dict = {}
moment = 0
for name, first, step, places, variants in GROUPS:
    t0 = datetime.fromisoformat(first + "T11:00:00").timestamp()
    i = 0
    for v, (n, labels, people, about, kind, burst) in enumerate(variants):
        moment += 1
        for k in range(n):
            if not burst or k >= burst:
                moment += 1
            day = i * step
            t = t0 + day * 86400 + i * 900 + (k * 2 if burst and k < burst else 0)
            uuid = f"{name}-{v}{k:02d}"
            taste = rng.uniform(-1, 2)
            fav = 1 if rng.random() < 0.15 else 0
            aesthetic = rng.uniform(0.25, 0.9)
            dup = bursts.setdefault((name, v), len(bursts) + 1) if burst and k < burst else None
            rows.append((uuid, t, 1 if kind == "video" else 0, fav, moment, aesthetic, labels, places, people, taste,
                         60.0 if kind == "video" else None, dup))
            texts.append(f"title: none | text: {about}")
            truth.append({"uuid": uuid, "group": name, "date": datetime.fromtimestamp(t).date().isoformat(),
                          "kind": kind, "tags": labels.split(), "places": [p for p in places.split("|") if p],
                          "people": [p for p in people.split("|") if p], "favorite": fav, "moment": moment,
                          "near_duplicate": bool(dup), "about": about})
            i += 1

db = connect()
db.execute("DELETE FROM assets"); db.execute("DELETE FROM assets_fts"); db.execute("DELETE FROM embeddings")
db.executemany("INSERT INTO assets(uuid, created, kind, favorite, moment, aesthetic, labels, places, people, taste, duration, "
               "dup_group, updated) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)", rows)
order = sorted(range(len(rows)), key=lambda i: rows[i][9])
for pct, i in enumerate(order):
    db.execute("UPDATE assets SET taste_pct = ? WHERE uuid = ?", (pct / (len(rows) - 1), rows[i][0]))
db.executemany("INSERT INTO assets_fts(uuid, labels, places, people) VALUES (?, ?, ?, ?)", [(r[0], r[6], r[7], r[8]) for r in rows])
model = load_model()
vecs = model.encode(texts, convert_to_numpy=True, normalize_embeddings=True, show_progress_bar=False)
db.executemany("INSERT INTO embeddings(uuid, model, vec) VALUES (?, 'synthetic', ?)", [(r[0], to_blob(v)) for r, v in zip(rows, vecs)])
db.commit()
(folder / "truth.json").write_text(json.dumps(truth, indent=0))
print(f"{len(rows)} synthetic photos in {folder / 'index.sqlite'}")
