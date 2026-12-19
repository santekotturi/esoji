#!/usr/bin/env python3
"""Downloads the benchmark's photos (manifest.json) from images.cocodataset.org into the cache and checks each one's
SHA-256. Only COCO's image server is contacted, with a plain request (no cookies, nothing about this project).

  python3 -I scripts/search-eval/fetch.py            # download what's missing, verify all
  python3 -I scripts/search-eval/fetch.py --record   # first time only: write missing checksums into the manifest

Cache: ~/Library/Caches/esoji-search-eval/originals/ (override with ESOJI_SEARCH_EVAL_CACHE).
"""
import concurrent.futures as cf
import hashlib
import json
import os
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CACHE = Path(os.environ.get("ESOJI_SEARCH_EVAL_CACHE", Path.home() / "Library/Caches/esoji-search-eval"))


def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def get(e, out):
    p = out / e["file"]
    if not p.exists():
        if not e["url"].startswith("http://images.cocodataset.org/"):
            raise SystemExit(f"refusing a URL outside images.cocodataset.org: {e['url']}")
        tmp = p.with_suffix(".part")
        req = urllib.request.Request(e["url"], headers={"User-Agent": "Python-urllib"})
        with urllib.request.urlopen(req, timeout=60) as r, open(tmp, "wb") as f:
            f.write(r.read())
        tmp.rename(p)
    return e["id"], sha256(p)


def main():
    record = "--record" in sys.argv
    mp = HERE / "manifest.json"
    m = json.load(open(mp))
    out = CACHE / "originals"
    out.mkdir(parents=True, exist_ok=True)
    with cf.ThreadPoolExecutor(8) as ex:
        sums = dict(ex.map(lambda e: get(e, out), m["images"]))
    bad, added = [], 0
    for e in m["images"]:
        if not e.get("sha256"):
            if record:
                e["sha256"] = sums[e["id"]]
                added += 1
            else:
                bad.append(f"{e['file']}: no checksum in the manifest (run with --record once)")
        elif e["sha256"] != sums[e["id"]]:
            bad.append(f"{e['file']}: SHA-256 {sums[e['id']]} != manifest {e['sha256']}")
    if added:
        with open(mp, "w") as f:
            json.dump(m, f, indent=1, ensure_ascii=False)
            f.write("\n")
        print(f"recorded {added} checksums in {mp}")
    if bad:
        print("\n".join(bad[:20]), file=sys.stderr)
        raise SystemExit(f"{len(bad)} photos failed verification (delete them from {out} to download again)")
    print(f"{len(m['images'])} photos verified in {out}")


if __name__ == "__main__":
    main()
