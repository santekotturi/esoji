"""Whole-clip video embeddings: 8 evenly spaced frames per clip, embedded together by EmbeddingGemma 2
(one video input), replacing the single cover-frame embedding. Local only.

    uv run python -m taste.video --days 183
"""
from __future__ import annotations

import argparse
import os
import subprocess
import time
from pathlib import Path

import numpy as np

from .index import connect, to_blob
from .index import private_dir

FRAMES = 8
DIR = private_dir("eval") / "frames"
PROBE = Path(__file__).resolve().parents[3] / "build" / "LibraryProbe.app"
TAG = f"embeddinggemma-2/video{FRAMES}"
SHORT_SIDE = 448


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=183)
    a = ap.parse_args()
    os.environ["HF_HUB_OFFLINE"] = "1"
    db = connect()
    since = time.time() - a.days * 86400
    vids = [r[0] for r in db.execute("""SELECT a.uuid FROM assets a LEFT JOIN embeddings e USING(uuid)
                                        WHERE a.kind = 1 AND a.created >= ? AND (e.model IS NULL OR e.model != ?)
                                        ORDER BY a.created DESC""", (since, TAG))]
    print(f"{len(vids)} videos to embed from {FRAMES} frames", flush=True)
    if not vids:
        return
    DIR.mkdir(parents=True, exist_ok=True)
    lst = DIR.parent / "videos.txt"
    lst.write_text("\n".join(vids) + "\n")
    t0 = time.perf_counter()
    subprocess.run(["open", "-W", "-n", str(PROBE), "--args", "--out", str(DIR.parent), "--export-frames", str(DIR),
                    "--uuids", str(lst), "--frames", str(FRAMES)], check=True)
    print(f"frames exported in {(time.perf_counter() - t0) / 60:.1f} min", flush=True)

    from PIL import Image
    from .embed import load_model
    m = load_model()
    done, t1 = 0, time.perf_counter()
    for u in vids:
        files = [DIR / f"{u}_{i}.jpg" for i in range(FRAMES)]
        if not all(f.exists() for f in files):
            continue
        imgs = [Image.open(f).convert("RGB") for f in files]
        w, h = imgs[0].size
        s = SHORT_SIDE / min(w, h)
        size = (max(2, round(w * s)), max(2, round(h * s)))
        frames = np.stack([np.asarray(im.resize(size)) for im in imgs])
        v = np.asarray(m.encode([{"video": frames}], convert_to_numpy=True, show_progress_bar=False)[0], dtype=np.float32)
        v /= max(np.linalg.norm(v), 1e-12)
        if np.isnan(v).any():
            continue
        db.execute("INSERT OR REPLACE INTO embeddings(uuid, model, vec) VALUES (?, ?, ?)", (u, TAG, to_blob(v)))
        done += 1
        if done % 25 == 0:
            print(f"  {done}/{len(vids)} {(time.perf_counter() - t1) / done:.2f}s each", flush=True)
    print(f"embedded {done}/{len(vids)} videos from {FRAMES} frames", flush=True)


if __name__ == "__main__":
    main()
