"""Text in photos and screenshots, read by Apple Vision on this Mac (probe app, --ocr-out). Nothing leaves the Mac.

Fills the `ocr` table: one row per looked-at image; empty text = looked, found none. Images only in iCloud are
skipped (no download) and get no row, so a later run retries them. Resumable: assets with a row are skipped.

    uv run python -m taste.ocr                       # all screenshots, then photos newest first
    uv run python -m taste.ocr --screenshots-only
    uv run python -m taste.ocr --text-photos-only    # all screenshots + photos whose Apple labels suggest text
    uv run python -m taste.ocr --days 30 --limit 300
"""
from __future__ import annotations

import argparse
import json
import subprocess
import time
from pathlib import Path

from .index import connect
from .moments import write_tx
from .index import private_dir

WORK = private_dir("ocr")
PROBE = Path(__file__).resolve().parents[3] / "build" / "LibraryProbe.app"
CHUNK = 2000
TEXT_LABELS = ["Text", "Document", "Sign", "Poster", "Menu", "Book", "Receipt", "Screenshot", "Whiteboard",
               "Handwriting", "Ticket", "Map", "Signage", "Paper", "Letter", "Calendar", "Newspaper", "Magazine",
               "Chart", "Diagram", "Label", "Billboard", "Banner", "Placard", "Note", "Card", "Envelope", "Brochure"]


HUNG = WORK / "hung.txt"  # images Vision hung on; skipped in later runs


def hung() -> set[str]:
    return set(HUNG.read_text().split()) if HUNG.exists() else set()


def candidates(db, days: int | None, screenshots_only: bool, text_photos_only: bool) -> list[str]:
    since = time.time() - days * 86400 if days else 0
    base = "SELECT a.uuid FROM assets a LEFT JOIN ocr o USING(uuid) WHERE a.kind = 0 AND o.uuid IS NULL AND a.created >= ?"
    shots = [r[0] for r in db.execute(base + " AND a.is_screenshot = 1 ORDER BY a.created DESC", (since,))]
    if screenshots_only:
        return shots
    q, args = base + " AND a.is_screenshot = 0", [since]
    if text_photos_only:
        q += " AND (" + " OR ".join("(' ' || a.labels || ' ') LIKE ?" for _ in TEXT_LABELS) + ")"
        args += [f"% {w} %" for w in TEXT_LABELS]
    photos = [r[0] for r in db.execute(q + " ORDER BY a.created DESC", args)]
    skip = hung()
    return [u for u in shots + photos if u not in skip]


def run_probe(uuids: list[str], level: str, workers: int) -> dict[str, str]:
    WORK.mkdir(parents=True, exist_ok=True)
    lst, out = WORK / "uuids.txt", WORK / "ocr.jsonl"
    lst.write_text("\n".join(uuids) + "\n")
    out.unlink(missing_ok=True)
    p = subprocess.Popen(["open", "-W", "-n", str(PROBE), "--args", "--out", str(WORK), "--ocr-out", str(out),
                          "--uuids", str(lst), "--ocr-level", level, "--workers", str(workers)])
    try:
        p.wait(timeout=max(300, 0.5 * len(uuids)))  # normal is ~0.05 s per image
    except subprocess.TimeoutExpired:  # stuck probe: keep what it wrote, the rest is retried next chunk/run
        print("  probe timed out; killing it", flush=True)
        subprocess.run(["pkill", "-f", f"LibraryProbe.*--ocr-out {out}"])
        p.wait()
    got, stuck = {}, []
    if out.exists():
        for line in out.read_text().splitlines():
            try:
                r = json.loads(line)
                if r.get("hung"):
                    stuck.append(r["uuid"])
                else:
                    got[r["uuid"]] = r["text"]
            except (ValueError, KeyError):
                pass
        out.unlink()
    if stuck:
        WORK.mkdir(parents=True, exist_ok=True)
        with HUNG.open("a") as f:
            f.write("\n".join(stuck) + "\n")
    return got, stuck


def read_chunk(uuids: list[str], level: str, workers: int) -> dict[str, str]:
    """Runs the probe until the chunk is done; after a Vision hang it restarts on what is left."""
    got: dict[str, str] = {}
    left = uuids
    while left:
        g, stuck = run_probe(left, level, workers)
        got.update(g)
        if not stuck:
            break
        print(f"  Vision hung on {stuck[0]}; restarting on the rest", flush=True)
        done = set(got) | set(stuck)
        left = [u for u in left if u not in done]
    return got


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int)
    ap.add_argument("--limit", type=int)
    ap.add_argument("--screenshots-only", action="store_true")
    ap.add_argument("--text-photos-only", action="store_true", help="photos only when Apple labels suggest text")
    ap.add_argument("--level", choices=["fast", "accurate"], default="accurate", help="for photos; screenshots always accurate")
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--chunk", type=int, default=CHUNK)
    a = ap.parse_args()
    db = connect()
    todo = candidates(db, a.days, a.screenshots_only, a.text_photos_only)
    if a.limit:
        todo = todo[:a.limit]
    print(f"{len(todo)} images to read", flush=True)
    t0, done, texts, missing = time.perf_counter(), 0, 0, 0
    for i in range(0, len(todo), a.chunk):
        chunk = todo[i:i + a.chunk]
        got = read_chunk(chunk, a.level, a.workers)
        now = time.time()
        write_tx(db, lambda: db.executemany("INSERT OR REPLACE INTO ocr(uuid, text, created) VALUES (?, ?, ?)",
                                            [(u, t, now) for u, t in got.items()]))
        done += len(got); texts += sum(1 for t in got.values() if t); missing += len(chunk) - len(got)
        dt = time.perf_counter() - t0
        print(f"  {i + len(chunk)}/{len(todo)}: read {done}, {texts} with text, {missing} not on this Mac; "
              f"{dt / max(i + len(chunk), 1):.3f}s per image", flush=True)
    print(f"done: {done} read ({texts} with text), {missing} skipped, {time.perf_counter() - t0:.0f}s", flush=True)


if __name__ == "__main__":
    main()
