#!/usr/bin/env python3
"""Writes queries.json (kept in the repo; edit this file, not the JSON, then re-run it).

Each query names its type and how its truth is derived from manifest.json (score.py resolves it):
  cats: every listed COCO category is annotated in the photo     any_cats: at least one is
  scene: 2+ of the photo's 5 COCO captions use the scene's words (select.py SCENES)
  not_cats / not_scene: the photo must not have these (exclusions; a top-10 photo that has one is a violation)
  date: [first day, last day] of the assigned capture date        place: the assigned place (GPS within 50 km)
  image: the one COCO photo a caption paraphrase describes        negative: nothing in the set matches
"""
import json
from pathlib import Path

TODAY = "2026-11-15"
Q = []


def q(id, type, text, note, **truth):
    Q.append({"id": id, "type": type, "q": text, "truth": truth, "note": note})


ann = "COCO instance annotations"
for c, text in [("dog", "a dog"), ("cat", "cat"), ("horse", "horses"), ("sheep", "sheep"), ("cow", "cows"),
                ("elephant", "elephant"), ("bear", "a bear"), ("teddy bear", "teddy bear"), ("zebra", "zebras"),
                ("giraffe", "giraffe"), ("bird", "birds"), ("bus", "a bus"), ("train", "train"),
                ("airplane", "airplane"), ("boat", "boats"), ("bicycle", "bicycle"), ("motorcycle", "motorcycle"),
                ("truck", "truck"), ("fire hydrant", "fire hydrant"), ("stop sign", "stop sign"),
                ("umbrella", "umbrellas"), ("kite", "kites"), ("surfboard", "surfboard"), ("skateboard", "skateboard"),
                ("tennis racket", "tennis"), ("frisbee", "frisbee"), ("pizza", "pizza"), ("cake", "cake"),
                ("donut", "donuts"), ("banana", "bananas"), ("broccoli", "broccoli"), ("sandwich", "sandwich"),
                ("hot dog", "hot dog"), ("laptop", "laptop"), ("tv", "a tv"), ("clock", "clock"),
                ("toilet", "toilet"), ("bed", "bed"), ("couch", "couch"), ("refrigerator", "refrigerator"),
                ("vase", "vase"), ("skis", "skiing"), ("snowboard", "snowboarding")]:
    q("obj-" + c.replace(" ", "-"), "object", text, f"photos with a {c} ({ann})", cats=[c])
q("obj-baseball", "object", "baseball", f"baseball bat or glove ({ann})", any_cats=["baseball bat", "baseball glove"])

cap = "2+ of 5 COCO captions"
for s, text in [("beach", "beach"), ("snow", "snow"), ("kitchen", "kitchen"), ("bathroom", "bathroom"),
                ("night", "at night"), ("street", "city street"), ("mountain", "mountains"),
                ("water", "on the water"), ("field", "a grassy field")]:
    q("scene-" + s, "scene", text, f"scene '{s}' ({cap})", scene=s)

for iid, text in [
    (210708, "a big elephant and its baby splashing in a river"),
    (113403, "three stuffed bears tucked under a blanket"),
    (147498, "a flock of birds over an empty beach"),
    (519491, "tall clock tower with a statue on its top"),
    (20107, "an old rusty hydrant in front of a painted wall"),
    (563470, "a woman leaning her head on a baseball bat"),
    (140203, "a woman carrying her dog next to a milk truck"),
    (354753, "cars at a red light at night"),
    (8277, "shredded chicken and broccoli with cheese sauce"),
    (183049, "a bookshelf full of colorful books and binders"),
    (180560, "a woman carrying a cake with lit candles"),
    (445602, "a skier in a white jacket on a snowy slope"),
    (122927, "two pheasants crossing the road"),
    (246454, "a girl crouching to pet two dogs"),
    (555005, "a big dog asleep on a plaid blanket"),
    (145665, "a guy lying down in a parking space"),
    (544052, "action figures riding skateboards"),
]:
    q(f"cap-{iid}", "caption", text, f"paraphrase of COCO {iid}'s captions; that photo should rank first", image=iid)

for id, text, cats in [("dog-person", "a dog and a person", ["dog", "person"]), ("cat-bed", "a cat on a bed", ["cat", "bed"]),
                       ("umbrella-person", "people holding umbrellas", ["umbrella", "person"]),
                       ("horse-person", "a man riding a horse", ["horse", "person"]),
                       ("pizza-person", "people eating pizza", ["pizza", "person"]),
                       ("bus-car", "a bus and cars on the road", ["bus", "car"])]:
    q("multi-" + id, "multi", text, f"every one of {cats} ({ann})", cats=cats)

veh = ["car", "bus", "truck", "motorcycle"]
q("excl-dog-noperson", "exclusion", "dogs without people", "dog, no person", cats=["dog"], not_cats=["person"])
q("excl-street-nocars", "exclusion", "a street with no cars", "street scene, no car/bus/truck/motorcycle", scene="street", not_cats=veh)
q("excl-beach-nopeople", "exclusion", "beach with no people", "beach scene, no person", scene="beach", not_cats=["person"])
q("excl-horse-nopeople", "exclusion", "horses but no people", "horse, no person", cats=["horse"], not_cats=["person"])
q("excl-kitchen-nopeople", "exclusion", "kitchen without people", "kitchen scene, no person", scene="kitchen", not_cats=["person"])
q("excl-pizza-nopeople", "exclusion", "pizza with no people", "pizza, no person", cats=["pizza"], not_cats=["person"])
q("excl-cat-nodog", "exclusion", "cats but no dogs", "cat, no dog", cats=["cat"], not_cats=["dog"])
q("excl-elephant-nopeople", "exclusion", "elephants without people", "elephant, no person", cats=["elephant"], not_cats=["person"])

d = "assigned capture date"
q("date-2025", "date", "2025", f"{d} in 2025", date=["2025-01-01", "2025-12-31"])
q("date-2024", "date", "photos from 2024", f"{d} in 2024", date=["2024-01-01", "2024-12-31"])
q("date-thisyear", "date", "this year", f"{d} from 2026-01-01 to today ({TODAY})", date=["2026-01-01", TODAY])
q("date-lastyear", "date", "last year", f"{d} in 2025", date=["2025-01-01", "2025-12-31"])
q("date-lastsummer", "date", "last summer", f"{d} Jun-Aug 2026", date=["2026-06-01", "2026-08-31"])
q("date-xmas", "date", "christmas 2025", f"{d} 2025-12-20 to 2026-01-01 (the New York trip)", date=["2025-12-20", "2026-01-01"])
q("date-dogs-2025", "date", "dogs in 2025", f"dog and {d} in 2025", cats=["dog"], date=["2025-01-01", "2025-12-31"])
q("date-beach-lastsummer", "date", "beach last summer", f"beach scene, {d} Jun-Aug 2026 (the Barcelona trip)", scene="beach", date=["2026-06-01", "2026-08-31"])
q("date-pizza-thisyear", "date", "pizza this year", f"pizza, {d} in 2026", cats=["pizza"], date=["2026-01-01", TODAY])
q("date-snow-feb2025", "date", "snow in February 2025", f"snow scene, {d} Feb 2025 (the Zermatt trip)", scene="snow", date=["2025-02-01", "2025-02-28"])
q("date-elephant-summer2025", "date", "elephants summer 2025", f"elephant, {d} Jun-Aug 2025 (the Kenya trip)", cats=["elephant"], date=["2025-06-01", "2025-08-31"])
q("date-april2025", "date", "April 2025", f"{d} in April 2025 (the Paris trip)", date=["2025-04-01", "2025-04-30"])

p = "assigned GPS"
q("place-paris", "place", "photos from Paris", f"{p} in Paris", place="Paris")
q("place-tokyo", "place", "Tokyo", f"{p} in Tokyo", place="Tokyo")
q("place-newyork", "place", "our trip to New York", f"{p} in New York", place="New York")
q("place-barcelona-beach", "place", "beach in Barcelona", f"beach scene and {p} in Barcelona", place="Barcelona", scene="beach")
q("place-zermatt-snow", "place", "snow in Zermatt", f"snow scene and {p} in Zermatt", place="Zermatt", scene="snow")
q("place-kenya", "place", "safari in Kenya", f"{p} near Nairobi (the safari photos)", place="Nairobi")
q("place-sf", "place", "San Francisco", f"{p} in San Francisco (home)", place="San Francisco")
q("place-london", "place", "photos from London", "no photo was taken in London: the place mustn't empty or fake a result", place_absent="London")
# Added with the Apple Maps lookup (docs/evals/iphone-places-2026-11-17.md): a country, a small town with an object, a
# misspelling, places with no photos (one ambiguous), places with an object and with a date, and a place the date rules
# out.
q("place-japan", "place", "photos from Japan", f"a country: {p} in Japan (every one is in Tokyo)", place="Tokyo")
q("place-zermatt-skis", "place", "skiing in Zermatt", f"a small town and an object: skis and {p} in Zermatt", place="Zermatt", cats=["skis"])
q("place-barcelna", "place", "photos from Barcelna", f"misspelt: {p} in Barcelona", place="Barcelona")
q("place-hallstatt", "place", "photos from Hallstatt", "a small town with no photos: mustn't empty or fake a result", place_absent="Hallstatt")
q("place-venice", "place", "photos from Venice", "ambiguous (Italy, or Venice in Los Angeles) and no photos either way", place_absent="Venice")
q("place-pizza-newyork", "place", "pizza in New York", f"pizza and {p} in New York", place="New York", cats=["pizza"])
q("place-elephants-kenya", "place", "elephants in Kenya", f"elephants and {p} near Nairobi", place="Nairobi", cats=["elephant"])
q("place-paris-april", "place", "photos from Paris in April 2025", f"{p} in Paris and {d} in April 2025", place="Paris", date=["2025-04-01", "2025-04-30"])
q("place-tokyo-lastyear", "place", "photos from Tokyo last year", "Tokyo photos are all from 2024: the place and the date together match nothing, so the place mustn't empty the result", place_absent="Tokyo")

neg = "absent: no chosen photo's captions mention it (select.py ABSENT)"
for id, text in [("submarine", "a submarine"), ("snowleopard", "snow leopard"), ("fireworks", "fireworks over a city"),
                 ("kangaroo", "kangaroo"), ("lighthouse", "a lighthouse"), ("volcano", "volcano"),
                 ("scuba", "scuba diver"), ("jellyfish", "jellyfish"), ("violin", "someone playing the violin"),
                 ("rocket", "rocket launch"), ("penguin", "penguins"), ("camel", "a camel in the desert")]:
    q("neg-" + id, "negative", text, neg, negative=True)

food = ["pizza", "cake", "donut", "sandwich", "broccoli", "hot dog", "banana"]
for id, text, truth in [("doggo", "doggo", {"cats": ["dog"]}), ("giraffs", "giraffs", {"cats": ["giraffe"]}),
                        ("piza", "piza", {"cats": ["pizza"]}), ("kitty", "pics of my kitty", {"cats": ["cat"]}),
                        ("elephants-saw", "that time we saw the elephants", {"cats": ["elephant"]}),
                        ("surfing", "someone surfing a big wave", {"cats": ["surfboard"]}),
                        ("skatebording", "skatebording", {"cats": ["skateboard"]}),
                        ("doubledecker", "the red double decker bus", {"cats": ["bus"]}),
                        ("food-long", "show me all the photos with food on a plate", {"any_cats": food}),
                        ("stopsign-long", "can you find the picture of the stop sign", {"cats": ["stop sign"]})]:
    q("talk-" + id, "colloquial", text, "typo, slang or a long sentence; truth as for the plain query", **truth)

out = {"today": TODAY, "refine_runs": 3, "queries": Q}
path = Path(__file__).resolve().parent / "queries.json"
path.write_text(json.dumps(out, indent=1) + "\n")
print(f"{len(Q)} queries -> {path}")
