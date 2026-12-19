# iPhone search benchmark

Known-image search for the iPhone app: 500 public COCO val2017 photos with known contents, 135 queries with expected
answers, and a harness that runs the app's own search code on them in the iOS Simulator and scores it. Public data
only: no owner photos and no real index are involved.

```sh
scripts/search-eval/run.sh            # everything, from a clean machine (about an hour the first time; see below)
scripts/search-eval/run.sh --runs 1   # one Apple Intelligence run instead of 3
scripts/search-eval/run.sh --fast     # no simulator: replay the cached index on the Mac and score (about 6 s)
scripts/search-eval/run.sh --no-places  # leave Settings › Places as the simulator has it (default: on for the run)
```

Needs Xcode with the iOS 27.0 simulator runtime, `xcodegen`, `python3` (standard library only) and `sqlite3`.

## What it does

1. `fetch.py` downloads the photos named in `manifest.json` from images.cocodataset.org into
   `~/Library/Caches/esoji-search-eval/originals/` and checks each SHA-256. `stamp.swift` copies them to `import/` as
   `coco-<id>.jpg` with the manifest's capture date and GPS written into the EXIF (ImageIO, image data untouched).
2. It creates and boots its own simulator, "esoji eval" (iPhone 18 Pro, iOS 27.0), and leaves the others alone. It
   builds and installs the app, grants Photos access and imports the photos (`simctl addmedia`, once). The Core ML
   model is copied from another simulator's app container if one has it; otherwise the app downloads it (470 MB).
3. It launches the app with `-searchEval queries.json -searchEvalRuns N`. The app (`iPhone/Esoji/Search/
   SearchEval.swift`) indexes every photo with its own embedder. Then it runs each query through `SearchPipeline`,
   the code the search screen runs: first the instant path (deterministic), then N runs refined by Apple
   Intelligence, recording the model's plan. It writes `Documents/search-eval/results.json` (ranked uuids, scores,
   strong count, plans, timings), `vectors.json` (every query vector used) and `done.json`. The harness only reads
   Photos and the index (`scripts/check-safety.sh`, section 11).
   Place queries are scored three ways. The app runs with `-placeLookup YES` (Settings › Places on for that launch),
   so each place name is looked up live with Apple Maps (the benchmark's only network use besides the photos; only
   public city names are sent); every query that names a place also runs as with the setting off (`instant_off`,
   `refined_off`: no lookup, no filter, the notice). The answers go to results.json's `places`, never into the
   simulator's index.
4. The results and a copy of the finished `index.sqlite` go to the cache. The Mac replay applies the recorded Apple
   Maps answers, so place queries replay without network. `Core/Tests/EsojiCoreTests/
   SearchEvalTests.swift` replays the instant path and the recorded refined plans on the Mac with the stored vectors.
   It checks that they rank as in the simulator and writes `core-results.json` and `margins.json`, which hold each
   photo's margin over the generic "a photo" texts, for the strong-match sweep.
5. `score.py` prints the report (also saved to `report.md` in the cache).

Re-runs skip what's done: downloads, stamping, the import (a marker per simulator) and photos already indexed.

**Timing** (M4 Max, measured): indexing in the simulator runs Core ML on the CPU at 5 to 7 s per photo, so 54 min
for the 506 photos the first time. With everything indexed, a re-run takes 5.5 min with `--runs 1` and 25 min with 3
runs (instant path 57 ms a query; Apple Intelligence 2 to 3 s a query). `--fast` takes 6 s. The search screen asks the
model with greedy sampling, so the 3 runs gave identical plans; `--runs 1` is enough unless that changes.

## Files

- `manifest.json`: the 500 photos (COCO id, URL, Flickr URL, license, SHA-256, size), their COCO categories (largest
  instance's share of the picture), captions and scene words, and the made-up capture date and place/GPS. Images are
  never committed. COCO photos are Flickr images under mixed Creative Commons licenses (named per image), and the
  annotations are CC BY 4.0.
- `select.py`: how the photos were chosen (one-time; needs the official annotations zip). It took 8+ photos per
  category for 48 categories, scenes from captions (beach, snow, kitchen, night…), combinations for exclusions (dogs
  with and without people, streets with and without cars…) and look-alikes (bear and teddy bear, dog and hot dog,
  horse/cow/sheep, bus/truck/train, skis/snowboard, laptop/tv, couch/bed, cake/donut). It never chose a photo whose
  captions mention what the negative queries ask for. Dates span Dec 2023 to Nov 2026, with six trips (Tokyo
  Oct 2024, Zermatt Feb 2025, Paris Apr 2025, Kenya Aug 2025, New York Christmas 2025, Barcelona Jul 2026) and 30% of
  the other photos at home in San Francisco.
- `make_queries.py` → `queries.json`: each query with its type and how its truth is derived (see the docstring).
  "Today" is pinned to 2026-11-15: the app's quick understanding and Apple Intelligence's instructions both use it.
- `score.py`: the metrics, explained at its top.

## Not covered

Favorites (the app only favorites from a person's tap, and the benchmark doesn't drive the UI), videos (the phone
doesn't embed them yet), People and Apple's place names and labels (not on the phone), screenshots, Vision quality
scores (Vision's aesthetics request fails in the simulator, so "best first" orders by nothing), and the MLX embedder
(not in the simulator; Core ML int8 vectors match it at cosine ≥ 0.999).
