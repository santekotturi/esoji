#!/usr/bin/env python3
"""One-time: choose the benchmark's ~500 COCO val2017 photos and assign each a capture date and (for some) GPS.

Reads the official COCO 2017 annotations (instances_val2017.json, captions_val2017.json) and writes manifest.json,
which is what gets committed. fetch.py then needs only the manifest. Re-running gives the same choice (seeded), but the
manifest in the repo is the source of truth: don't re-run unless you mean to change the benchmark (and re-baseline).

Usage: python3 -I scripts/search-eval/select.py <dir with instances_val2017.json and captions_val2017.json>
"""
import collections
import datetime as dt
import json
import random
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PRIMARY = 0.04          # a category is "primary" in a photo when its largest instance covers 4%+ of the picture

# Things the benchmark asks for that must be absent: any photo whose captions mention one is never chosen.
ABSENT = r"\b(submarine|leopard|firework|kangaroo|lighthouse|volcano|scuba|jellyfish|violin|rocket|penguin|camel|chess|balloon|tiger|lion|piano|castle|waterfall|snowman|guitar|pumpkin|wedding|tractor|canoe|kayak|aquarium|octopus|dolphin|whale|shark|flamingo|parrot|owl|wolf|deer|monkey|panda)"

CATEGORIES = ["dog", "cat", "horse", "sheep", "cow", "elephant", "bear", "zebra", "giraffe", "bird", "teddy bear",
              "car", "bus", "train", "airplane", "boat", "bicycle", "motorcycle", "truck", "fire hydrant", "stop sign",
              "traffic light", "bench", "umbrella", "kite", "surfboard", "skis", "snowboard", "skateboard",
              "tennis racket", "baseball bat", "frisbee", "pizza", "cake", "donut", "banana", "broccoli", "sandwich",
              "hot dog", "laptop", "tv", "clock", "toilet", "bed", "couch", "refrigerator", "cell phone", "vase"]

# scene words, matched in captions; a photo "is" the scene when 2+ of its 5 captions say so
SCENES = {
    "beach": r"\b(beach|shore|seaside|sandy)\b",
    "snow": r"\b(snow|snowy|ski slope|skiing)\b",
    "kitchen": r"\bkitchen",
    "bathroom": r"\b(bathroom|restroom)",
    "night": r"\b(night|nighttime|at dusk|dark sky|lit up)\b",
    "street": r"\b(street|road|intersection|avenue|city)\b",
    "mountain": r"\b(mountain|mountains|hillside)\b",
    "water": r"\b(lake|river|ocean|sea|water)\b",
    "field": r"\b(field|grassy|pasture|meadow)\b",
}

PLACES = {   # name: (lat, lon, jitter km)
    "San Francisco": (37.7749, -122.4194, 5.0),
    "Tokyo": (35.6762, 139.6503, 4.0),
    "Zermatt": (46.0207, 7.7491, 1.5),
    "Paris": (48.8566, 2.3522, 3.0),
    "Nairobi": (-1.3200, 36.8300, 8.0),
    "New York": (40.7580, -73.9855, 3.0),
    "Barcelona": (41.3874, 2.1686, 3.0),
}

# Trips: a burst of photos within a few days at one place, chosen for what they show.
TRIPS = [
    ("Tokyo", "2024-10-08", 6, 24, lambda im: im["scene"].get("street") or hasany(im, "bus", "train", "traffic light", "bicycle")),
    ("Zermatt", "2025-02-10", 5, 18, lambda im: im["scene"].get("snow") or hasany(im, "skis", "snowboard")),
    ("Paris", "2025-04-18", 5, 24, lambda im: hasany(im, "clock", "bench", "cake", "sandwich", "bicycle", "umbrella") and not hasany(im, "skis", "snowboard", "elephant", "giraffe", "zebra")),
    ("Nairobi", "2025-08-03", 6, 20, lambda im: hasany(im, "elephant", "giraffe", "zebra")),
    ("New York", "2025-12-20", 7, 24, lambda im: hasany(im, "car", "bus", "truck", "pizza", "hot dog", "traffic light", "fire hydrant") and not im["scene"].get("snow") and not im["scene"].get("beach")),
    ("Barcelona", "2026-07-12", 6, 24, lambda im: im["scene"].get("beach") or hasany(im, "surfboard", "boat", "kite")),
]
HOME = "San Francisco"
HOME_GPS_SHARE = 0.3
SPAN = ("2023-12-01", "2026-11-14")       # everything else: spread over these ~3 years
TODAY = "2026-11-15"                      # the benchmark's fixed "today" (queries.json repeats it)


def hasany(im, *cats):
    return any(c in im["cats"] for c in cats)


def main(src):
    inst = json.load(open(Path(src) / "instances_val2017.json"))
    caps = json.load(open(Path(src) / "captions_val2017.json"))
    names = {c["id"]: c["name"] for c in inst["categories"]}
    images = {i["id"]: i for i in inst["images"]}
    captions = collections.defaultdict(list)
    for c in caps["annotations"]:
        captions[c["image_id"]].append(" ".join(c["caption"].split()))
    cats = collections.defaultdict(dict)       # image -> category -> largest instance's share of the picture
    counts = collections.defaultdict(collections.Counter)
    for a in inst["annotations"]:
        im = images[a["image_id"]]
        n = names[a["category_id"]]
        frac = a["area"] / (im["width"] * im["height"])
        cats[a["image_id"]][n] = max(cats[a["image_id"]].get(n, 0), frac)
        counts[a["image_id"]][n] += 1

    pool = {}
    for iid, im in images.items():
        text = " ".join(captions[iid]).lower()
        if re.search(ABSENT, text):
            continue
        scene = {s: sum(1 for c in captions[iid] if re.search(p, c.lower())) >= 2 for s, p in SCENES.items()}
        pool[iid] = {"id": iid, "cats": cats.get(iid, {}), "scene": {k: v for k, v in scene.items() if v}}

    rng = random.Random(2017)
    order = sorted(pool)
    rng.shuffle(order)
    chosen = []
    chosen_set = set()

    def fill(pred, want):
        have = sum(1 for i in chosen if pred(pool[i]))
        for iid in order:
            if have >= want:
                return
            if iid in chosen_set or not pred(pool[iid]):
                continue
            chosen.append(iid)
            chosen_set.add(iid)
            have += 1

    def primary(c):
        return lambda im: im["cats"].get(c, 0) >= PRIMARY

    def no(*cs):
        return lambda im: not any(c in im["cats"] for c in cs)

    def both(*preds):
        return lambda im: all(p(im) for p in preds)

    small = {"skis", "snowboard", "baseball bat", "frisbee", "kite", "traffic light", "cell phone", "tennis racket"}
    for c in CATEGORIES:     # small things are rarely 4% of the picture: any instance counts for those
        fill(primary(c) if c not in small else (lambda im, c=c: c in im["cats"]), 8)
    for s, n in [("beach", 10), ("snow", 16), ("kitchen", 8), ("bathroom", 6), ("night", 8), ("street", 10),
                 ("mountain", 6), ("water", 8), ("field", 6)]:
        fill(lambda im, s=s: im["scene"].get(s), n)
    vehicles = ("car", "bus", "truck", "motorcycle")
    combos = [
        (both(primary("dog"), lambda im: "person" in im["cats"]), 6),
        (both(primary("dog"), no("person")), 10),
        (both(primary("cat"), no("person", "dog")), 8),
        (both(primary("horse"), lambda im: "person" in im["cats"]), 5),
        (both(primary("horse"), no("person")), 6),
        (both(lambda im: im["scene"].get("beach"), no("person")), 6),
        (both(lambda im: im["scene"].get("street"), no(*vehicles)), 8),
        (both(lambda im: im["scene"].get("street"), lambda im: "car" in im["cats"]), 8),
        (both(lambda im: im["scene"].get("kitchen"), no("person")), 6),
        (both(primary("umbrella"), lambda im: "person" in im["cats"]), 5),
        (both(primary("cat"), lambda im: "bed" in im["cats"]), 4),
        (both(primary("pizza"), lambda im: "person" in im["cats"]), 4),
        (both(primary("pizza"), no("person")), 6),
        (both(primary("elephant"), no("person")), 6),
        (both(primary("bus"), lambda im: im["scene"].get("night")), 2),
    ]
    for pred, n in combos:
        fill(pred, n)
    fill(lambda im: True, 500)       # distractors up to 500
    chosen = chosen[:500]

    # dates and places
    def day(s):
        return dt.date.fromisoformat(s)

    when, where = {}, {}
    left = sorted(chosen)
    rng2 = random.Random(27)
    rng2.shuffle(left)
    for place, start, days, n, pred in TRIPS:
        picks = [i for i in left if pred({**pool[i], "cats": pool[i]["cats"]})][:n]
        for k, iid in enumerate(picks):
            d = day(start) + dt.timedelta(days=k * days // max(len(picks), 1))
            when[iid] = dt.datetime.combine(d, dt.time(9 + rng2.randrange(10), rng2.randrange(60), rng2.randrange(60)))
            where[iid] = place
        left = [i for i in left if i not in picks]
    a, b = day(SPAN[0]), day(SPAN[1])
    for iid in left:
        d = a + dt.timedelta(days=rng2.randrange((b - a).days + 1))
        when[iid] = dt.datetime.combine(d, dt.time(9 + rng2.randrange(10), rng2.randrange(60), rng2.randrange(60)))
        if rng2.random() < HOME_GPS_SHARE:
            where[iid] = HOME

    lic = {l["id"]: l for l in inst["licenses"]}
    out = []
    for iid in sorted(chosen):
        im = images[iid]
        e = {
            "id": iid,
            "file": im["file_name"],
            "url": im["coco_url"],
            "flickr_url": im.get("flickr_url"),
            "license": lic[im["license"]]["name"],
            "width": im["width"], "height": im["height"],
            "date": when[iid].isoformat(timespec="seconds"),
            "categories": {c: round(f, 4) for c, f in sorted(pool[iid]["cats"].items())},
            "counts": dict(sorted(counts[iid].items())),
            "scenes": sorted(pool[iid]["scene"]),
            "captions": captions[iid],
        }
        if iid in where:
            lat, lon, km = PLACES[where[iid]]
            # deterministic jitter within km of the centre
            r = random.Random(iid)
            dy, dx = (r.random() * 2 - 1) * km / 111.0, (r.random() * 2 - 1) * km / (111.0 * max(0.2, abs(__import__("math").cos(lat * 3.14159 / 180))))
            e["place"] = where[iid]
            e["lat"], e["lon"] = round(lat + dy * 0.7, 5), round(lon + dx * 0.7, 5)
        out.append(e)

    old = {}
    mp = HERE / "manifest.json"
    if mp.exists():
        old = {e["id"]: e.get("sha256") for e in json.load(open(mp))["images"]}
    for e in out:
        if old.get(e["id"]):
            e["sha256"] = old[e["id"]]
    manifest = {
        "about": "esoji iPhone search benchmark: COCO val2017 photos with assigned capture dates and GPS. "
                 "Images are not in the repo; scripts/search-eval/fetch.py downloads them from images.cocodataset.org "
                 "and checks each SHA-256.",
        "attribution": "Images: COCO 2017 validation set (cocodataset.org), Flickr photos under the Creative Commons "
                       "licenses named per image (see license and flickr_url). Captions and object categories: COCO "
                       "annotations, CC BY 4.0, (c) COCO Consortium. Dates, places and GPS are made up for this benchmark.",
        "today": TODAY,
        "primary_share": PRIMARY,
        "places": {k: {"lat": v[0], "lon": v[1], "jitter_km": v[2]} for k, v in PLACES.items()},
        "trips": [{"place": t[0], "start": t[1], "days": t[2]} for t in TRIPS],
        "images": out,
    }
    with open(mp, "w") as f:
        json.dump(manifest, f, indent=1, ensure_ascii=False)
        f.write("\n")
    c = collections.Counter(e.get("place") for e in out)
    print(f"{len(out)} photos; places {dict(c)}")
    for cat in CATEGORIES + ["person"]:
        n = sum(1 for e in out if cat in e["categories"])
        p = sum(1 for e in out if e["categories"].get(cat, 0) >= PRIMARY)
        print(f"  {cat}: {n} ({p} primary)", end="")
    print()
    print({s: sum(1 for e in out if s in e["scenes"]) for s in SCENES})


if __name__ == "__main__":
    main(sys.argv[1])
