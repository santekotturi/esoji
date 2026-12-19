#!/bin/zsh
# The iPhone search benchmark, end to end (README.md next to this file):
# fetch + verify the COCO photos, stamp dates/GPS, create/boot the "esoji eval" simulator, build, install, import,
# index with the app's own Core ML embedder, run every query through the search screen's code (instant, then refined
# with Apple Intelligence N times), copy the results and the finished index back, replay on the Mac (swift test),
# score, print the report. Re-runs skip what's done (downloads, stamping, import, indexed photos).
#
#   scripts/search-eval/run.sh             everything
#   scripts/search-eval/run.sh --runs 1    one refined run instead of 3
#   scripts/search-eval/run.sh --fast      no simulator: replay the cached index on the Mac and score (seconds)
#   scripts/search-eval/run.sh --no-places Settings › Places as the simulator has it (else on: asks Apple Maps)
#
# Never touches a physical device, the Mac's own photo index, or any simulator but "esoji eval". Its only network use
# besides the photo download is the app's Apple Maps lookup of the benchmark's place names (public city names).
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
here=$root/scripts/search-eval
cache=${ESOJI_SEARCH_EVAL_CACHE:-$HOME/Library/Caches/esoji-search-eval}
bundle=com.santekotturi.esoji
name="esoji eval"
runs=3
fast=0
no_places=0
while (( $# )); do
  case $1 in
    --runs) runs=$2; shift 2 ;;
    --fast) fast=1; shift ;;
    --no-places) no_places=1; shift ;;
    *) echo "usage: run.sh [--runs N] [--fast] [--no-places]"; exit 2 ;;
  esac
done
mkdir -p $cache
log() { print -P "%F{cyan}[search-eval $(date +%H:%M:%S)]%f $*"; }
t_start=$(date +%s)

replay_and_score() {
  log "replaying on the Mac (swift test --filter SearchEvalTests)"
  (cd $root/Core && ESOJI_SEARCH_EVAL_CACHE=$cache swift test --filter SearchEvalTests 2>&1 | grep -E "SEARCHEVAL|error|failed|passed|skipped" | tail -8)
  log "scoring"
  python3 -I $here/score.py --cache $cache --json $cache/scores.json | tee $cache/report.md
  log "report: $cache/report.md ($(( $(date +%s) - t_start )) s in all)"
}

if (( fast )); then
  [[ -f $cache/index.sqlite && -f $cache/results.json ]] || { echo "no cached run in $cache: run without --fast first"; exit 1; }
  replay_and_score
  exit 0
fi

# 1. Photos
log "fetching and verifying photos"
python3 -I $here/fetch.py
xcrun swift $here/stamp.swift $here/manifest.json $cache/originals $cache/import

# 2. Simulator (its own device, so other simulators are left alone)
udid=$(xcrun simctl list devices -j | python3 -I -c "
import json, sys
d = json.load(sys.stdin)['devices']
print(next((x['udid'] for rt, xs in d.items() for x in xs if x['name'] == '$name' and x['isAvailable']), ''))")
if [[ -z $udid ]]; then
  runtime=$(xcrun simctl list runtimes -j | python3 -I -c "
import json, sys
rs = [r for r in json.load(sys.stdin)['runtimes'] if r['isAvailable'] and r['platform'] == 'iOS' and r['version'].startswith('27.0')]
print(rs[0]['identifier'] if rs else '')")
  [[ -n $runtime ]] || { echo "no iOS 27.0 simulator runtime"; exit 1; }
  udid=$(xcrun simctl create "$name" "iPhone 18 Pro" $runtime)
  log "created simulator $udid"
fi
state=$(xcrun simctl list devices | grep $udid || true)
[[ $state == *Booted* ]] || xcrun simctl boot $udid
xcrun simctl bootstatus $udid -b > /dev/null

# 3. Build and install
log "building for the simulator"
(cd $root/iPhone && xcodegen generate > /dev/null && xcodebuild -project Esoji.xcodeproj -scheme Esoji \
  -configuration Release -destination "id=$udid" -derivedDataPath build/sim -skipPackagePluginValidation \
  -skipMacroValidation build 2>&1 | grep -E "error:|BUILD" | tail -5)
xcrun simctl install $udid $root/iPhone/build/sim/Build/Products/Release-iphonesimulator/Esoji.app
xcrun simctl privacy $udid grant photos $bundle
data=$(xcrun simctl get_app_container $udid $bundle data)

# 4. The Core ML model: copied from another simulator's container when one has it (saves the 470 MB download)
model="$data/Library/Application Support/models/embeddinggemma-2-coreml-int8-4a99ef141d68"
if [[ ! -f "$model/config.json" ]]; then
  src=$(find $HOME/Library/Developer/CoreSimulator/Devices -maxdepth 10 -type d -path "*Application Support/models/embeddinggemma-2-coreml-int8-4a99ef141d68" 2>/dev/null | grep -v $udid | head -1 || true)
  if [[ -n $src ]]; then
    log "copying the Core ML model from another simulator"
    mkdir -p "$data/Library/Application Support/models" && cp -R "$src" "$data/Library/Application Support/models/"
  else
    log "the app will download the Core ML model (about 470 MB) on first launch"
  fi
fi

# 5. Import (once per simulator)
if [[ ! -f $cache/imported-$udid ]]; then
  log "importing $(ls $cache/import/*.jpg | wc -l | tr -d ' ') photos"
  xcrun simctl addmedia $udid $cache/import/*.jpg
  touch $cache/imported-$udid
fi

# 6. Index and run the queries in the app (pace.json: no rest between batches)
mkdir -p $data/Documents/search-eval
print '{"coolRest": 0}' > $data/Documents/pace.json
cp $here/queries.json $data/Documents/search-eval/queries.json
rm -f $data/Documents/search-eval/done.json
xcrun simctl terminate $udid $bundle 2>/dev/null || true
log "launching: index, then $(python3 -I -c "import json;print(len(json.load(open('$here/queries.json'))['queries']))") queries (instant + $runs refined)"
# -placeLookup YES: Settings › Places on for this launch (UserDefaults' argument domain), so place queries ask Apple
# Maps live; the app also scores each one as with the setting off. --no-places leaves the setting as it is.
places=(-placeLookup YES); (( no_places )) && places=()
xcrun simctl launch $udid $bundle -searchEval queries.json -searchEvalRuns $runs $places > /dev/null
deadline=$(( $(date +%s) + 4 * 3600 ))
while [[ ! -f $data/Documents/search-eval/done.json ]]; do
  (( $(date +%s) < deadline )) || { echo "timed out"; exit 1; }
  sleep 30
  n=$(sqlite3 "file:$data/Library/Application Support/index-coreml/index.sqlite?mode=ro" "select count(*) from embeddings" 2>/dev/null || echo "?")
  log "indexed $n photos$( [[ -f $data/Documents/search-eval/results.json ]] && echo ', running queries' )"
done
python3 -I -c "import json,sys; d=json.load(open('$data/Documents/search-eval/done.json')); sys.exit(0 if d['ok'] else 'app: ' + str(d['error']))"

# 7. Results and the finished index back to the cache
cp $data/Documents/search-eval/results.json $data/Documents/search-eval/vectors.json $cache/
rm -f $cache/index.sqlite $cache/index.sqlite-shm $cache/index.sqlite-wal
sqlite3 "file:$data/Library/Application Support/index-coreml/index.sqlite?mode=ro" ".backup '$cache/index.sqlite'"
sqlite3 $cache/index.sqlite "PRAGMA journal_mode=DELETE" > /dev/null    # a plain file: the Mac opens it read-only
replay_and_score
