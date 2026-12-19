"""One-sentence captions from a local vision model, stored in the index and embedded as text for search.

Runs on this Mac (MLX); thumbnails come from the probe app's local export and never leave the Mac.
Newest first, one per near-duplicate group (the rest of the group share its caption), resumable.

    uv run --extra eval python -m taste.captions --days 183 --model mlx-community/MiniCPM-V-4.7-35B-A3B-4bit
"""
from __future__ import annotations

import argparse
import gc
import os
import re
import subprocess
import time
from pathlib import Path

import numpy as np

from .index import connect, now, to_blob
from .index import private_dir

THUMBS = private_dir("eval") / "thumbs"
PROBE = Path(__file__).resolve().parents[3] / "build" / "LibraryProbe.app"
DOC_PREFIX = "title: none | text: "

# Optional: who's who in your library, e.g. "the owner wears glasses; Biscuit is a golden retriever".
# Set ESOJI_LIBRARY_HINT in your shell; it's yours, so it never lives in the repo.
HINT = os.environ.get("ESOJI_LIBRARY_HINT", "").strip()
PROMPT = ("Describe this photo in one plain sentence of 15 to 30 words: who or what is in it, what they are doing, "
          "where it is, and the light and mood." + (f" In this library: {HINT}. Use those names when you see them." if HINT else ""))

SCHEMA = """
CREATE TABLE IF NOT EXISTS captions (
  uuid    TEXT PRIMARY KEY,
  model   TEXT NOT NULL,
  caption TEXT NOT NULL,
  vec     BLOB,            -- EmbeddingGemma 2 text embedding of the caption (float16)
  created REAL NOT NULL
);
"""


def export(uuids: list[str]) -> None:
    THUMBS.mkdir(parents=True, exist_ok=True)
    need = [u for u in uuids if not (THUMBS / f"{u}.jpg").exists()]
    for i in range(0, len(need), 2000):
        chunk = need[i:i + 2000]
        lst = THUMBS.parent / "need-captions.txt"
        lst.write_text("\n".join(chunk) + "\n")
        subprocess.run(["open", "-W", "-n", str(PROBE), "--args", "--out", str(THUMBS.parent),
                        "--export-thumbs", str(THUMBS), "--uuids", str(lst)], check=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=183)
    ap.add_argument("--model", default="mlx-community/MiniCPM-V-4.7-35B-A3B-4bit")
    ap.add_argument("--max-minutes", type=float, default=240)
    args = ap.parse_args()
    os.environ["HF_HUB_OFFLINE"] = "1"

    db = connect()
    db.executescript(SCHEMA)
    since = time.time() - args.days * 86400
    rows = db.execute("""SELECT uuid, dup_group FROM assets WHERE is_screenshot = 0 AND created >= ?
                         ORDER BY created DESC""", (since,)).fetchall()
    have = {r[0] for r in db.execute("SELECT uuid FROM captions")}
    # one caption per near-duplicate group; the others copy it at the end
    reps, members = {}, {}
    for r in rows:
        key = r["dup_group"] if r["dup_group"] is not None else r["uuid"]
        reps.setdefault(key, r["uuid"])
        members.setdefault(key, []).append(r["uuid"])
    todo = [u for u in reps.values() if u not in have]
    print(f"{len(rows)} items, {len(reps)} distinct shots, {len(todo)} to caption", flush=True)
    export(todo)

    import mlx.core as mx
    from mlx_vlm import apply_chat_template, generate, load
    from PIL import Image

    model, processor = load(args.model)
    t0, done = time.perf_counter(), 0
    try:
        for u in todo:
            f = THUMBS / f"{u}.jpg"
            if not f.exists():
                continue
            msgs = [{"role": "user", "content": PROMPT}]
            prompt = apply_chat_template(processor, model.config, msgs, num_images=1, enable_thinking=False)
            try:
                text = generate(model, processor, prompt, image=[Image.open(f).convert("RGB")], max_tokens=70,
                                temperature=0.0, verbose=False).text
            except Exception as e:  # noqa: BLE001
                print(f"  {u}: {e}", flush=True)
                continue
            text = re.sub(r"<think>.*?</think>", "", text, flags=re.S).strip().split("\n")[0][:400]
            db.execute("INSERT OR REPLACE INTO captions(uuid, model, caption, created) VALUES (?, ?, ?, ?)",
                       (u, args.model.split("/")[-1], text, now()))
            done += 1
            if done % 25 == 0:
                rate = (time.perf_counter() - t0) / done
                print(f"  {done}/{len(todo)} {rate:.2f}s each, ~{rate * (len(todo) - done) / 60:.0f} min left", flush=True)
            if (time.perf_counter() - t0) / 60 > args.max_minutes:
                print("time budget reached; resume later", flush=True)
                break
    finally:
        del model, processor
        gc.collect()
        mx.clear_cache()

    # copy each group's caption to its near-duplicates, then embed every caption that has no vector yet
    for key, us in members.items():
        rep = reps[key]
        c = db.execute("SELECT model, caption FROM captions WHERE uuid = ?", (rep,)).fetchone()
        if c:
            db.executemany("INSERT OR IGNORE INTO captions(uuid, model, caption, created) VALUES (?, ?, ?, ?)",
                           [(x, c[0], c[1], now()) for x in us if x != rep])
    from .embed import load_model
    m = load_model()
    pending = db.execute("SELECT uuid, caption FROM captions WHERE vec IS NULL").fetchall()
    for i in range(0, len(pending), 64):
        chunk = pending[i:i + 64]
        v = np.asarray(m.encode([DOC_PREFIX + r[1] for r in chunk], convert_to_numpy=True, show_progress_bar=False), dtype=np.float32)
        v /= np.maximum(np.linalg.norm(v, axis=1, keepdims=True), 1e-12)
        db.executemany("UPDATE captions SET vec = ? WHERE uuid = ?", [(to_blob(x), r[0]) for x, r in zip(v, chunk)])
    print(f"captioned {done} new shots in {(time.perf_counter() - t0) / 60:.1f} min; embedded {len(pending)} captions", flush=True)


if __name__ == "__main__":
    main()
