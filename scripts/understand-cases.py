# Writes Core/Tests/EsojiCoreTests/understand.json: understand.quick_plan, parse_dates and engine.merge on a made-up
# library (names only, no photo ids), for UnderstandTests. Run from taste/: uv run python ../scripts/understand-cases.py
import json, sys
from datetime import date
from types import SimpleNamespace
from taste.searcheval.understand import quick_plan, parse_dates
from taste.searcheval.engine import merge
lib = SimpleNamespace(person_names={"Alex Morgan": 40, "Biscuit": 30, "Sam Lee": 12}, place_names={"yosemite national park": 9, "grand canyon": 6, "paris": 7, "lake": 20, "venice": 2}, owner="Alex Morgan", pet="Biscuit")
T = date(2026, 11, 17)
qs = ["dog on the beach", "my cat asleep last summer", "videos of the snow in March", "Christmas 2024 with Sam",
      "sunset in yosemite without people", "best photos from 2023", "me and my dog at the lake", "screenshots of receipts",
      "favorites", "new year's eve 2025 fireworks", "Sam alone yesterday", "this winter", "photos from may 2025",
      "beach, no cars and no people", "last week", "grand canyon hike", "mountain lake", "paris at night", "selfies in june",
      "clips from last month", "nobody in it, foggy forest", "Café au lait", "spring 2022 flowers", "xmas", "this month"]
out = []
for q in qs:
    out.append({"q": q, "plan": quick_plan(lib, q, T), "dates": list(parse_dates(q, T))})
m = merge(quick_plan(lib, "Sam at the beach last summer", T), {"text": "Sam at the beach", "queries": ["a person on a sandy beach"], "date_from": "2026-06-01", "date_to": "2026-08-31"}, "Sam at the beach last summer")
out.append({"merge": m})
m2 = merge(quick_plan(lib, "screenshots of receipts", T), {}, "screenshots of receipts")
out.append({"merge2": m2})
json.dump(out, open("../Core/Tests/EsojiCoreTests/understand.json", "w"), indent=1, ensure_ascii=False)
