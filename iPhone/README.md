# esoji for iPhone and iPad

The app indexes photos on device, in the foreground or overnight while charging.
[Build and install](#build-and-install) with Xcode 27.

**App shell.** The app opens on Home (`Views/HomeView.swift`), large
cards for what's waiting on a decision, each with a peek of its top photos, a live count and one line ("24 · Photos
worth a favorite", "97 · Frees about 1.2 GB"), or "Getting ready" with progress, or "All caught up". Suggested
Favorites opens its swipe deck; Duplicates opens the Duplicates screen (Similar Shots is the line under it); the Taste
Machine strip (picks so far and a learning bar from `Quality.strength`) opens the Taste Machine. Search and Settings are
the glass buttons at the top; a Browse menu at the bottom pushes the Library grid (a filter button switches to
Favorites or Videos), Collections (cards: Favorites and the Taste Machine, then Sets and the person's albums with
folders flattened; then Photos' compact rows for Media Types and Utilities: Duplicates, Similar Shots, Receipts &
Documents) and Find More Like These. One `NavigationStack` (`LibraryModel.path`); Settings opens in a sheet. Each grid's header is Photos': a large title with a subtitle on the row of its
buttons (`Views/TopControls.swift`); what used to be header rows float in one glass card below it
(`Views/Gallery/FloatingStatus.swift`). Galleries are a UICollectionView over a `PHFetchResult` with a
`PHCachingImageManager` (`Views/Gallery`); the viewer pages, zooms, plays videos and shows date and GPS coordinates
under floating glass controls (`Views/Viewer`).

**Decks** (`Views/Deck/CardStack.swift`): one card at a time, swipe right for "yes, do what esoji suggests", left for
"no", or the labelled buttons under the card (no, Undo, yes); Undo takes back the last decision. The component is
generic over the card, the two outcomes (label, symbol, stamp, tint, haptic) and Undo; its doc comment says how to
adopt it. Reduce Motion cross-fades; VoiceOver gets one element with the two outcomes as actions; works in landscape.

**Index (phase 2a).** Each embedder's index is an EsojiCore `IndexStore` (`Application Support/<index|index-coreml>/
index.sqlite`, `schema/index.sql`, float16, keyed by asset UUID, `embeddings.model` = the embedder's signature), owned
by the `LibraryIndex` actor. At first launch the phase 1 files (`vectors.f32`, `ids.txt`) are converted once by
`FlatIndex.migrate` (temp file, verified, then renamed; the old files are left as they are). `assets` rows come from
PhotoKit for every photo and video (`AssetReader`, reconciled at launch and after library changes). Apple Vision's
aesthetics score fills `vision_aesthetic`/`utility` (`Index/PhotoQuality.swift`: new photos from the embedding
thumbnail, older ones in a paced backfill). Each run ends with one ranking pass (`Taste.rank`/`write`, dup groups) over
the search matrix. Search (`Search/`) shows instant results from EsojiCore's quick understanding, then refines them with
Apple Intelligence (`OnDeviceSearch`, on-device model only); `-noAppleIntelligence` as a launch argument tries the
fallback. Both steps live in `Search/SearchPipeline.swift`, which the search benchmark (`-searchEval`,
`Search/SearchEval.swift`, `scripts/search-eval/README.md`) runs too, on public COCO photos in a simulator of its own. Labels, places, people and Photos' own scores stay empty on the phone until sync.

**Taste (phase 2b).** On EsojiCore, as on the Mac (`Taste/`, `Views/Taste/`, `Index/LibraryIndex+Taste.swift`).
**Suggested Favorites** is a deck (`Deck/SuggestedDeck.swift`, `Views/Deck/SuggestedDeckScreen.swift`) over every
current suggestion (lenses, your own words, or "Based on" your favorites, a saved set or an album; the Everything lens
by default; all in the deck's … menu), in an order fixed when it's built ("8 of 412"). Right or Favorite favorites the
photo in Photos (`PhotoActions.setFavorite`, as every heart). Left or "Not this one" is "not now" the first time: the
photo goes to the back of the queue and a `feedback` row in context `suggested-pass` remembers it (nothing that ranks
reads that context, so the Mac's ranking and Core's parity are unchanged); the second time it becomes the "Not this
one" stored as the Mac stores it (`feedback`, context `lens:<lens>`) and isn't suggested again. Passing never changes
the photo, and the deck says so ("Passed · back of the queue · still in your library"). Undo reverses any of these
(unfavorites, or adds the +1 row). At the end of the queue the ranking pass runs at once (`AppModel.rankSoon`, past its
10-minute limit) and a fresh deck is built, or "All Caught Up" says how many were favorited today and offers the Taste
Machine while there are fewer than 50 favorites. See All is the grid of every suggestion with a heart on each
thumbnail. The **Taste Machine** (This or That on the Mac) stores picks in `pairs`, "Both are good" as two keeper
examples (`feedback`, context `this-or-that`) and "Neither is good" as two turn-downs (context `hearts`), as the Mac
(`ThisOrThat` in Core, parity-tested against `living.next_pair` and `approve_pair`). Without Apple's labels the Pets
lens ranks by its descriptions instead of filtering on labels. Find More Like These works from select mode, a photo's
long-press menu, the viewer, an album's … menu and Home's Browse menu; thumbs re-rank the results without moving
what's already on screen, an unsaved set lasts the session, and Save Set… keeps it under Collections › Sets (rename,
delete: index rows only, never photos). Picks, approvals and favorites schedule the ranking pass, which still runs at
most every 10 minutes in the open app (except at the end of a deck).

**Duplicates and Similar Shots** (`Views/Cleanup/`, `Cleanup/CleanupModel.swift`, `Index/LibraryIndex+Cleanup.swift`):
EsojiCore's `Dupes` groups (true copies at similarity ≥ 0.999, never a photo with a video or two burst frames; similar
shots are the rest of a near-duplicate group), the suggested keeper ticked (favorites first, then the largest copy or
the best shot). You can keep another, several or none, compare them full size, dismiss a group (Not Duplicates / Not
Similar: `feedback`, context `dupes:not-duplicates`, as the Mac), and merge one group or all. Merging gives the kept
photo the others' favorite and regular albums and deletes the rest; deleted photos go to Recently Deleted for 30 days,
and the index follows through the library reconcile. **Receipts & Documents** lists `assets.utility = 1` photos
(browse only). Apple Vision can't score photos in the simulator, so `utility` stays empty there.

**Remove a Person** (`Views/People/`, `People/PeopleModel.swift`, `Index/FaceScan.swift`, `Index/LibraryIndex+Faces.swift`,
Core's `Faces`, `PeopleLabels` and `HiddenBatches`): faces found on the phone as the last step of every run,
fingerprinted by FaceNet (`Index/FaceIdentity.swift`; the bundled `FaceModel/FaceNet.mlpackage`, 17 MB: facenet-pytorch's
VGGFace2 Inception-ResNet-v1, MIT, https://github.com/timesler/facenet-pytorch, licences in `FaceModel/LICENSE.md`,
rebuilt by `scripts/convert-face-model.py`), grouped into unnamed people that the person can correct (Same Person,
This Is Me, Hide from This List), reviewed in three sections, then Hide or Delete…. The benchmark is `scripts/face-bench` (public LFW, on the Mac: `swift build -c release
--package-path scripts/face-bench --scratch-path Core/.build/face-bench`). In the simulator FaceNet runs on the CPU,
but Vision's landmarks come back bunched together (so faces are cropped by their box) and its capture quality is 0 or
1; grouping works there, a phone aligns properly. Vision's feature print (without the model) fails in the simulator
on every device and gives one constant vector on the CPU, so there photos with a face stayed unchecked; a phone makes
them. Measured in the simulator: about 68 ms a photo for Vision (detect and print, CPU).

The app changes the library only when a person taps or swipes: Favorite / Unfavorite (a heart, or a right swipe in a
deck and its Undo), Add to Album (existing or new), and Remove a Person's Hide and Unhide, in `Library/PhotoActions.swift`; and a merge in Duplicates or Similar Shots, or Remove a Person's Delete…, in `Library/ConfirmedDelete.swift`. Deleting
needs a tap on Delete in esoji's own confirmation, which says how many photos and videos go and stay; that button alone
makes the `HumanDeleteConfirmation` the delete function requires (bound to exactly those photos, spent once), and iOS
asks again with its own prompt. Nothing else deletes: not select mode, the viewer, search, a launch argument or a
background task (`scripts/check-safety.sh`, section 11). It hides only from Remove a Person, after its confirmation (iOS asks too), and never edits or uploads a photo; Share hands copies to the system share
sheet, and the person picks where they go. Its network use is the model download, iCloud fetches made by PhotoKit
itself, and, only when the person turns on Settings › Places, Apple Maps lookups of a place name they typed (below). It
has no analytics.

**Places.** The phone has GPS for photos but no place names, so "photos from Paris" needs to know where Paris is.
Nothing on the phone guesses: Apple Intelligence only names the place, and its coordinates were removed from its
schema. With Settings › Places › "Look up places with Apple Maps" on (off by default), the place name, and only the
name, goes to Apple through `MKGeocodingRequest` (`Search/PlaceLookup.swift`, the only file that imports MapKit; it
checks the setting itself). The answer (point, radius, "Paris, France") is kept in the index's `meta`
(`place:<name>`) with no expiry; "not found" is kept for an hour, failures not at all. The radius comes from the
result's own extent within bounds per level (`PlaceSearch.radiusKm` in Core: a town 8–50 km, a state 50–300 km, a
country 100–500 km). With the setting off, a place search shows unfiltered results under a notice that offers Turn On.
A place is recognised by rule in the words as typed (a capitalised name after in/from/near/around/at, or "trip to";
`PlaceSearch.names`) and otherwise from the model's reading. No location permission is involved, and photos'
coordinates are never sent or reverse-geocoded (`scripts/check-safety.sh`, section 11). `-placeLookupOffline` as a
launch argument makes the lookup fail as offline, for checking that path.

## Search model

The app uses Core ML on iPhone and iPad and CPU inference in the simulator. It creates 768-dimensional unit
vectors from 512 px aspect-fit PhotoKit thumbnails using 280 image soft tokens. Queries start with
`task: search result | query: `. The index signature stays `embeddinggemma-2-coreml-int8@4a99ef141d68/768/img280`
across delivery methods. The model is about 471 MB unpacked.

On device, Release asks for an on-demand Apple-hosted Background Assets pack when the person chooses Download.
The ModelAssets extension shares an App Group with the app. Debug and simulator builds fetch the pinned files
directly from Hugging Face. All builds reuse a complete existing copy under Application Support/models and
check each file against the sizes and SHA-256 hashes in `ModelSpec.coreML` before loading. The app leaves
Apple-managed files in place and does not copy them into the app container. If no local copy is available,
setup offers Download and Later. A missing model prevents overnight indexing from starting a download.

**Why this conversion.** FluidInference converted EmbeddingGemma 2 to Core ML (`FluidInference/embeddinggemma-2-coreml`
@ `3f978ddf…`). Their conversion keeps fp16 working by dividing each RMSNorm by the row's max-abs value first. Its
functions have fixed shapes, so they stay on the Neural Engine. OpenInfinity quantized those weights to int8 (per output
channel, activations stay fp16) and precompiled them to `.mlmodelc`. That build has a fixed-shape `vision_280`
function, so the Mac's 280-token image budget fits on the Neural Engine with no compromise. Converting it ourselves
would have reproduced the same graph.

**Image path.** `CoreMLEmbedder.prepare` ports mlx-swift-lm's `EmbeddingGemma2ImageProcessor` (sRGB tone curve,
antialiased bicubic a = −0.5, rounding to 8 bits, sides that are multiples of 48 px, at most 2,520 patches). It then
cuts 16 px patches, adds position embeddings and 3×3 pooling weights as in FluidUse's `EmbeddingGemma2Vision`, and
runs `vision_280`. The pooled tokens become `<bos> <|image> tokens <image|> <eos>`, which `embed_512` embeds with mean
pooling. Token rows are int8 × per-row scale × 22.625 (√512 in bf16, as MLX and torch bf16 apply it).

**Licenses.** EmbeddingGemma 2 (Google DeepMind) is Apache 2.0, and its use must follow the
[Gemma Prohibited Use Policy](https://ai.google.dev/gemma/prohibited_use_policy). FluidInference's conversion is
Apache 2.0. OpenInfinity's int8 build is Apache 2.0 (its `LICENSE` is downloaded with the model). The FluidUse reference
code that the image patching follows is Apache 2.0.

## Historical parity measurements

These measurements compared the previous MLX implementation against the Core ML model used today.

**On the iPhone 18 Pro** (100 newest photos, 12 queries, 2026-11-14, thermal fair, charging):

| | MLX bf16, GPU | Core ML int8, Neural Engine |
|---|---|---|
| Image cos (Core ML vs MLX) min / p5 / mean | | 0.9992 / 0.9995 / 0.9997 |
| Query cos min / mean | | 0.9998 / 0.9999 |
| Top-10 overlap mean / min, same top-1 | | 0.98 / 0.90, 12/12 |
| ms per photo | 194 | 402 (prep 7, `vision_280` 367, `embed_512` 34) |
| Query embed | 29 ms | 3 ms |
| Model load | 0.3 s | 55 s (first load; includes the Neural Engine compile) |
| Peak footprint | 1,604 MB | 1,236 MB (measured after MLX was released, so an upper bound) |
| MLComputePlan | | every compute op on the Neural Engine: `vision_280` 2,389, `embed_32/64/512` 3,862 each |

The Neural Engine is about 2× slower per photo than the GPU here. On the Mac it used about 7× less energy per image
(OpenInfinity's measurements), and it is the only option in a background task. At 0.4 s per photo, a 30,000-photo
library takes about 3.5 h of charging time.

Mac checks (M4 Max, macOS 27), on the same 25 COCO val2017 photos as 512 px thumbnails, against the Mac's
sentence-transformers bf16 vectors (`google/embeddinggemma-2` @ `914f7f89`):

| | Image cos min / mean | Query cos min / mean | Top-1 / top-5 agreement |
|---|---|---|---|
| This app's `CoreMLEmbedder` (Swift), Neural Engine | 0.9991 / 0.9996 | 0.9999 / 0.9999 | 8/8 / 100% |
| Same models from Python, GPU | 0.9996 / 0.9998 | 0.9999 / 0.9999 | |

MLComputePlan on the Mac puts every compute op on the Neural Engine: `vision_280` 2,389/2,389 and `embed_32/64/512`
3,862/3,862. On the Mac's Neural Engine, `vision_280` takes 413 ms and `embed_512` 30 ms per photo (the GPU takes
118 ms + 29 ms). The first load compiles each function for the Neural Engine, which took about 50 s on the Mac.

## Overnight indexing

- A `BGProcessingTask` (`com.santekotturi.esoji.index`, background mode `processing`) with
  `requiresExternalPower = true`. Network is allowed but not required, so iCloud-only photos get thumbnails whenever
  there's a connection.
- Indexing requires Photos access and a local Core ML model.
- Each run indexes the whole library, newest first, in batches of 4, and saves after every batch. Before each batch
  it stops if iOS expires the task, if the thermal state is serious or critical, in Low Power Mode, or when the phone
  is unplugged. Then it reschedules: right away after expiry or unplugging, +30 min after thermal, +1 h after Low
  Power Mode or an error. A finished pass checks again after 6 h.
- The request is submitted every time the app goes to the background. With nothing new since the last full pass, it
  is submitted for 6 h later instead.
- Library changes: when a whole-library pass finishes, the app saves PhotoKit's persistent change token. Later runs
  drop deleted photos from the index and only have new photos to embed. While the app is open, a
  `PHPhotoLibraryChangeObserver` does the same. A photo whose thumbnail fails 3 times is skipped from then on.
- Each run's start and end time, photo counts, end reason (`completed`, `expired`, `thermal`, `lowPower`, `unplugged`,
  …), thermal state and battery level go into `Application Support/background-runs.json` (last 30 runs) and
  `Documents/stats.json`. They hold numbers and enums only. The Index screen shows the last run.

**To test:** finish search setup and wait for the first load. Leave **Index overnight** on, then leave the app.
Plug the phone in and lock it. iOS chooses when to start the task, usually after the phone has been idle and charging
for a while, often overnight. To start it right away from Xcode, run the app from Xcode on the phone, pause in the
debugger, and enter:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"com.santekotturi.esoji.index"]
```

Then continue. Before you pause, send the app to the background, so the request has been submitted. `e -l objc --
(void)[[BGTaskScheduler sharedScheduler] _simulateExpirationForTaskWithIdentifier:@"com.santekotturi.esoji.index"]`
tests the expiry path. These are private debugging hooks; the app doesn't use them.

## Build and install

Use Xcode with the iOS 27 SDK, [uv](https://docs.astral.sh/uv/) and Apple silicon. From the repository root, prepare the ignored FaceNet model
for local builds once per checkout. The bootstrap verifies the source and weights by SHA-256 and runs the
six-bit conversion in an isolated environment. It preserves an existing model. K-means conversion
can vary slightly across runs. The project and Swift package lockfile are checked in.

```sh
scripts/bootstrap-face.sh
scripts/check-safety.sh
xcodebuild -project iPhone/Esoji.xcodeproj -scheme Esoji -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/sim build
```

Open the Esoji scheme in Xcode to run on a simulator. For a personal device, set your team, unique bundle IDs
and a shared App Group for both targets in a local copy of `project.yml`, including `BAAppGroupID`, then regenerate.
Use XcodeGen only when changing the project specification. Run `(cd iPhone && xcodegen generate)`
after preparing FaceNet. Keep personal signing changes out of commits. Debug and simulator builds
download the search model directly when requested. Distribution builds need a matching Apple-hosted
asset pack and shared App Group. Keep the official identifiers for App Store builds.
