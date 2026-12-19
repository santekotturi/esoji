"""Video moments: every 3 s window of a clip becomes a segment (two close frames, t and t + 0.2 s, embedded together
by EmbeddingGemma 2 as one video input), with picture-quality and motion signals. Local only; frames are deleted
after embedding.

Fills `segments` (kind 'frames'), `video_stats`, and replaces the clip's row in `embeddings` with the unit-length
mean of its segments (model tag TAG), which "more like this" and the main search use.

    uv run python -m taste.moments --days 365          # resumable: skips videos that already have segments
    uv run python -m taste.moments --limit 20
    uv run python -m taste.moments --rescore           # only recompute video_stats from stored segments

Signals per segment (frame a resized to 160 px wide; momentfinder's definitions):
  sharp  Laplacian variance of the gray frame        luma  mean gray 0..255
  flare  share of gray pixels >= 250                 motion mean abs gray diff a->b on 32x32 (0..255)
  shake  phase-correlation global shift a->b, px at 160 px width (one 0.2 s step, so it includes fast pans)

Best segment for a query, per video (what the app should do for "lands on the right second"):
  SELECT uuid, t0, t1, vec FROM segments WHERE kind = 'frames' AND uuid IN (...); score = vec . query; max per uuid.
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import shutil
import subprocess
import threading
import time
from pathlib import Path

import numpy as np

from .index import connect, to_blob
from .index import private_dir

EVERY = 3.0
TAG = "embeddinggemma-2/segments3"
WORK = private_dir("moments")
PROBE = Path(__file__).resolve().parents[3] / "build" / "LibraryProbe.app"
QUERY_PREFIX = "task: search result | query: "
SIGNAL_WIDTH = 160
CURVE = 32

# Segment flags. Momentfinder's starting points (blur < 30, dark < 40, flare > 0.25, shake RMS > 2 px) flagged 1%, 5%,
# 0% and 44% of this library's segments (5,942 segments, last 365 days), so they were re-set to flag roughly the worst
# 15-20% each. Measured percentiles: sharp p15 371 / p20 528; luma p5 42 / p10 56; flare p90 0.005 / p95 0.0125;
# shake p80 6.9 / p85 9.4 px (one 0.2 s step, so fast pans count too). Changing them only needs `--rescore`.
BLUR_SHARP_MAX = 400.0   # ~16% of segments
DARK_LUMA_MAX = 60.0     # ~11%
FLARE_FRAC_MIN = 0.02    # ~4%   (dark or flare = badly exposed, ~15%)
SHAKE_PX_MAX = 8.0       # ~17%

# "Good video" score: weighted sum of standardised parts, then standardised again. Weights:
#   Apple media_videoscore 0.20, media_autoplaysuggestionscore 0.10  (Apple's own judgement of the clip)
#   beauty 0.25        (same prompts as photos; what the user's taste leans to)
#   sharp 0.10, steady 0.10, exposure 0.10  (shares of good segments)
#   lively 0.10        (median motion vs the library's 20th percentile, capped at 1: penalises near-still clips)
#   length 0.05        (0 for 5-90 s, falling off for shorter or much longer clips)
WEIGHTS = {"videoscore": 0.20, "autoplay": 0.10, "beauty": 0.25, "sharp": 0.10, "steady": 0.10,
           "exposure": 0.10, "lively": 0.10, "length": 0.05}



def write_tx(db, fn, tries: int = 40, wait: float = 15.0):
    """Runs fn() in one write transaction, retrying while another process (the app, the worker) holds the lock."""
    import sqlite3
    for i in range(tries):
        try:
            db.execute("BEGIN IMMEDIATE")
        except sqlite3.OperationalError as e:
            if "locked" not in str(e) and "busy" not in str(e):
                raise
            print(f"  db busy, retrying in {wait:.0f}s", flush=True)
            time.sleep(wait)
            continue
        try:
            r = fn()
            db.execute("COMMIT")
            return r
        except BaseException:
            db.execute("ROLLBACK")
            raise
    raise RuntimeError("database stayed locked")


# ---------- signals ----------

def _gray(rgb: np.ndarray) -> np.ndarray:
    f = rgb.astype(np.float32)
    return 0.299 * f[..., 0] + 0.587 * f[..., 1] + 0.114 * f[..., 2]


def signals(a: np.ndarray, b: np.ndarray) -> dict:
    import cv2
    h, w = a.shape[:2]
    size = (SIGNAL_WIDTH, max(2, round(h * SIGNAL_WIDTH / w)))
    ga = _gray(cv2.resize(a, size, interpolation=cv2.INTER_AREA))
    gb = _gray(cv2.resize(b, size, interpolation=cv2.INTER_AREA))
    ga8 = np.clip(ga, 0, 255).astype(np.uint8)
    sa = cv2.resize(ga, (CURVE, CURVE), interpolation=cv2.INTER_AREA)
    sb = cv2.resize(gb, (CURVE, CURVE), interpolation=cv2.INTER_AREA)
    win = cv2.createHanningWindow((size[0], size[1]), cv2.CV_32F)
    (dx, dy), _ = cv2.phaseCorrelate(ga, gb, win)
    return {"sharp": float(cv2.Laplacian(ga8, cv2.CV_64F).var()), "luma": float(ga.mean()),
            "flare": float((ga8 >= 250).mean()), "motion": float(np.abs(sa - sb).mean()),
            "shake": float(np.hypot(dx, dy))}


# ---------- export (probe app) ----------

def export(uuids: list[str], out: Path) -> None:
    shutil.rmtree(out, ignore_errors=True)  # leftovers of a failed earlier chunk
    out.mkdir(parents=True, exist_ok=True)
    lst = out / "uuids.txt"
    lst.write_text("\n".join(uuids) + "\n")
    subprocess.run(["open", "-W", "-n", str(PROBE), "--args", "--out", str(WORK), "--export-segments", str(out),
                    "--uuids", str(lst), "--every", str(EVERY), "--parallel", "3"], check=True)


def producer(chunks: list[list[str]], q: queue.Queue) -> None:
    for i, c in enumerate(chunks):
        d = WORK / f"chunk{i % 3}"
        try:
            export(c, d)
        except Exception as e:  # noqa: BLE001
            print(f"  export failed for chunk {i}: {e}", flush=True)
        q.put((c, d))
    q.put(None)


# ---------- embedding ----------

class Model:
    def __init__(self):
        from .embed import load_model
        self.m = load_model()
        pos = self.text(_beauty()[0]).mean(0)
        neg = self.text(_beauty()[1]).mean(0)
        self.beauty_dir = (pos - neg).astype(np.float32)

    def _l2(self, x):
        x = np.asarray(x, dtype=np.float32)
        return x / np.maximum(np.linalg.norm(x, axis=-1, keepdims=True), 1e-12)

    def text(self, texts: list[str]) -> np.ndarray:
        return self._l2(self.m.encode([QUERY_PREFIX + t for t in texts], convert_to_numpy=True, show_progress_bar=False))

    def pairs(self, pairs: list[np.ndarray], batch: int) -> np.ndarray:
        return self._l2(self.m.encode([{"video": p} for p in pairs], batch_size=batch, convert_to_numpy=True,
                                      show_progress_bar=False))


def _beauty():
    import ast
    src = (Path(__file__).parent / "worker.py").read_text()  # reuse worker.py's prompts without importing it
    tree = ast.parse(src)
    vals = {}
    for n in tree.body:
        if isinstance(n, ast.Assign) and isinstance(n.targets[0], ast.Name) and n.targets[0].id in ("BEAUTY_POSITIVE", "BEAUTY_NEGATIVE"):
            vals[n.targets[0].id] = ast.literal_eval(n.value)
    return vals["BEAUTY_POSITIVE"], vals["BEAUTY_NEGATIVE"]


def load_pair(d: Path, uuid: str, t0: float) -> np.ndarray | None:
    from PIL import Image
    ms = int(round(t0 * 1000))
    fa, fb = d / f"{uuid}_{ms}_a.jpg", d / f"{uuid}_{ms}_b.jpg"
    if not (fa.exists() and fb.exists()):
        return None
    a = np.asarray(Image.open(fa).convert("RGB"))
    b = Image.open(fb).convert("RGB")
    if b.size != (a.shape[1], a.shape[0]):
        b = b.resize((a.shape[1], a.shape[0]))
    return np.stack([a, np.asarray(b)])


def process_chunk(db, model: Model, uuids: list[str], d: Path, batch: int) -> tuple[int, float, list[str]]:
    """Embeds every exported clip in the chunk. Returns (videos done, footage seconds, failed uuids)."""
    done, footage, failed = 0, 0.0, []
    for u in uuids:
        side = d / f"{u}.json"
        if not side.exists():
            failed.append(u)
            continue
        meta = json.loads(side.read_text())
        segs, pairs = [], []
        for s in meta["segments"]:
            p = load_pair(d, u, s["t0"])
            if p is not None:
                segs.append(s); pairs.append(p)
        if not pairs:
            failed.append(u)
            _cleanup(d, u)
            continue
        vecs = model.pairs(pairs, batch)
        ok = ~np.isnan(vecs).any(axis=1)
        if not ok.any():
            failed.append(u)
            _cleanup(d, u)
            continue
        rows = []
        for s, p, v, good in zip(segs, pairs, vecs, ok):
            if not good:
                continue
            sg = signals(p[0], p[1])
            rows.append((u, "frames", s["t0"], s["t1"], to_blob(v), sg["sharp"], sg["luma"], sg["flare"], sg["motion"], sg["shake"]))
        mean = vecs[ok].mean(0)
        mean /= max(np.linalg.norm(mean), 1e-12)
        beauty = float((vecs[ok] @ model.beauty_dir).mean())
        def save():
            db.execute("DELETE FROM segments WHERE uuid = ? AND kind = 'frames'", (u,))
            db.executemany("INSERT INTO segments(uuid, kind, t0, t1, vec, sharp, luma, flare, motion, shake) "
                           "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", rows)
            db.execute("INSERT OR REPLACE INTO embeddings(uuid, model, vec) VALUES (?, ?, ?)", (u, TAG, to_blob(mean)))
            db.execute("INSERT INTO video_stats(uuid, segments, beauty, updated) VALUES (?, ?, ?, ?) "
                       "ON CONFLICT(uuid) DO UPDATE SET segments = excluded.segments, beauty = excluded.beauty, updated = excluded.updated",
                       (u, len(rows), beauty, time.time()))
        write_tx(db, save)
        done += 1
        footage += float(meta.get("duration") or 0)
        _cleanup(d, u)
    return done, footage, failed


def _cleanup(d: Path, u: str) -> None:
    for f in d.glob(f"{u}_*.jpg"):
        f.unlink(missing_ok=True)
    (d / f"{u}.json").unlink(missing_ok=True)


# ---------- per-video stats and score ----------

def _z(x) -> np.ndarray:
    x = np.asarray(x, dtype=np.float64)
    if not np.isfinite(x).any():
        return np.zeros_like(x)
    x = np.where(np.isfinite(x), x, np.nanmedian(x))
    return (x - x.mean()) / (x.std() + 1e-9)


def _length_pref(d: np.ndarray) -> np.ndarray:
    d = np.nan_to_num(np.asarray(d, dtype=np.float64), nan=10.0)
    short = np.clip((d - 5) / 4, -1, 0)                    # 1 s -> -1, 5 s -> 0
    long = -np.clip(np.log2(np.maximum(d, 1) / 90), 0, 1)  # 90 s -> 0, 180 s+ -> -1
    return short + long


def rescore(db) -> dict:
    """Recomputes shares, median motion, peak_t, score and pct for every video with frame segments."""
    import pandas as pd
    seg = pd.read_sql_query("SELECT uuid, t0, t1, sharp, luma, flare, motion, shake FROM segments WHERE kind = 'frames'", db)
    if seg.empty:
        return {"videos": 0}
    seg["blurry"] = seg.sharp < BLUR_SHARP_MAX
    seg["shaky"] = seg.shake > SHAKE_PX_MAX
    seg["badexp"] = (seg.luma < DARK_LUMA_MAX) | (seg.flare > FLARE_FRAC_MIN)
    seg["good"] = ~(seg.blurry | seg.shaky | seg.badexp)
    rows = []
    for u, g in seg.groupby("uuid", sort=False):
        good = g[g.good]
        pool = good if len(good) else g
        mo = pool.motion.to_numpy()
        if len(mo) and mo.max() > 1.5 * max(np.median(mo), 1e-6) and mo.max() > 1.0:
            r = pool.iloc[int(mo.argmax())]
            peak = float((r.t0 + r.t1) / 2)
        else:  # flat: the middle of the clip
            peak = float((g.t0.min() + g.t1.max()) / 2)
        rows.append((u, len(g), 1 - g.blurry.mean(), 1 - g.shaky.mean(), 1 - g.badexp.mean(), float(g.motion.median()), peak))
    st = pd.DataFrame(rows, columns=["uuid", "segments", "sharp", "steady", "exposure", "motion", "peak_t"])
    meta = pd.read_sql_query("SELECT v.uuid, v.beauty, a.duration, a.scores FROM video_stats v JOIN assets a USING(uuid)", db)
    st = st.merge(meta, on="uuid", how="left")

    def score_of(js, k):
        try:
            v = json.loads(js or "{}").get(k)
            return float(v) if v is not None and v >= 0 else np.nan
        except (ValueError, TypeError):
            return np.nan
    st["videoscore"] = [score_of(s, "media_videoscore") for s in st.scores]
    st["autoplay"] = [score_of(s, "media_autoplaysuggestionscore") for s in st.scores]
    q20 = max(float(np.quantile(st.motion, 0.2)), 0.05)
    st["lively"] = np.clip(st.motion / q20, 0, 1)
    st["length"] = _length_pref(st.duration.to_numpy())
    mix = sum(w * _z(st[k]) for k, w in WEIGHTS.items())
    st["score"] = _z(mix)
    st["pct"] = st.score.to_numpy().argsort().argsort() / max(len(st) - 1, 1)
    write_tx(db, lambda: db.executemany("UPDATE video_stats SET segments = ?, sharp = ?, steady = ?, exposure = ?, motion = ?, peak_t = ?, "
                   "score = ?, pct = ?, updated = ? WHERE uuid = ?",
                   [(int(r.segments), float(r.sharp), float(r.steady), float(r.exposure), float(r.motion), float(r.peak_t),
                     float(r.score), float(r.pct), time.time(), r.uuid) for r in st.itertuples()]))
    return {"videos": len(st), "segments": len(seg), "flagged": {k: round(float(seg[k].mean()), 3) for k in ("blurry", "shaky", "badexp")},
            "lively_q20": round(q20, 2)}


# ---------- sound ----------

AUDIO_WIN, AUDIO_HOP, AUDIO_RATE = 30.0, 25.0, 16000
SILENT_RMS = 1e-3  # full-scale RMS below this over the whole clip = no usable sound


def audio_windows(dur: float) -> list[tuple[float, float]]:
    """30 s windows every 25 s; a clip of 30 s or less is one window; a tail under 5 s is folded away."""
    out, t0 = [], 0.0
    while True:
        t1 = min(t0 + AUDIO_WIN, dur)
        out.append((t0, t1))
        if t1 >= dur or dur - (t0 + AUDIO_HOP) < 5:
            break
        t0 += AUDIO_HOP
    return out


def export_audio(uuids: list[str], out: Path) -> None:
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True, exist_ok=True)
    lst = out / "uuids.txt"
    lst.write_text("\n".join(uuids) + "\n")
    subprocess.run(["open", "-W", "-n", str(PROBE), "--args", "--out", str(WORK), "--export-audio", str(out),
                    "--uuids", str(lst), "--parallel", "3"], check=True)


def audio_producer(chunks: list[list[str]], q: queue.Queue) -> None:
    for i, c in enumerate(chunks):
        d = WORK / f"audio{i % 3}"
        try:
            export_audio(c, d)
        except Exception as e:  # noqa: BLE001
            print(f"  audio export failed for chunk {i}: {e}", flush=True)
        q.put((c, d))
    q.put(None)


def read_wav(p: Path) -> np.ndarray:
    import wave
    with wave.open(str(p)) as w:
        assert w.getframerate() == AUDIO_RATE and w.getnchannels() == 1 and w.getsampwidth() == 2
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0


def process_audio_chunk(db, model: Model, uuids: list[str], d: Path) -> tuple[int, float, int, list[str]]:
    """Returns (videos done, sound seconds, videos without sound, failed uuids)."""
    done, secs, silent, failed = 0, 0.0, 0, []
    for u in uuids:
        wav, none = d / f"{u}.wav", d / f"{u}.noaudio"
        if none.exists() or (wav.exists() and wav.stat().st_size <= 44):
            write_tx(db, lambda: db.execute("INSERT INTO video_stats(uuid, has_audio, updated) VALUES (?, 0, ?) "
                                            "ON CONFLICT(uuid) DO UPDATE SET has_audio = 0", (u, time.time())))
            silent += 1; none.unlink(missing_ok=True); wav.unlink(missing_ok=True)
            continue
        if not wav.exists():
            failed.append(u)
            continue
        x = read_wav(wav)
        wav.unlink()
        dur = len(x) / AUDIO_RATE
        has = float(np.sqrt(np.mean(x ** 2))) >= SILENT_RMS if len(x) else False
        wins = audio_windows(dur) if has else []
        rows = []
        if wins:
            inputs = [{"audio": x[int(t0 * AUDIO_RATE):int(t1 * AUDIO_RATE)]} for t0, t1 in wins]
            vecs = model._l2(model.m.encode(inputs, batch_size=4, convert_to_numpy=True, show_progress_bar=False))
            rows = [(u, "audio", t0, t1, to_blob(v)) for (t0, t1), v in zip(wins, vecs) if not np.isnan(v).any()]
        def save():
            db.execute("DELETE FROM segments WHERE uuid = ? AND kind = 'audio'", (u,))
            db.executemany("INSERT INTO segments(uuid, kind, t0, t1, vec) VALUES (?, ?, ?, ?, ?)", rows)
            db.execute("INSERT INTO video_stats(uuid, has_audio, updated) VALUES (?, ?, ?) "
                       "ON CONFLICT(uuid) DO UPDATE SET has_audio = excluded.has_audio", (u, int(bool(rows)), time.time()))
        write_tx(db, save)
        done += 1; secs += dur; silent += 0 if rows else 1
    return done, secs, silent, failed


def run_audio(db, vids: list[str], chunk: int) -> None:
    chunks = [vids[i:i + chunk] for i in range(0, len(vids), chunk)]
    q: queue.Queue = queue.Queue(maxsize=1)
    threading.Thread(target=audio_producer, args=(chunks, q), daemon=True).start()
    model = Model()
    t0 = time.perf_counter()
    done = secs = silent = fails = seen = 0
    while (item := q.get()) is not None:
        c, d = item
        k, s_, si, failed = process_audio_chunk(db, model, c, d)
        done += k; secs += s_; silent += si; fails += len(failed)
        wall = time.perf_counter() - t0
        seen += len(c)
        print(f"  audio {seen}/{len(vids)}"
              f" ({silent} without sound, {fails} failed), {secs / 60:.1f} sound min; "
              f"{wall / max(secs / 60, 1e-9):.1f}s per sound minute", flush=True)
    print(f"audio done: {done} videos, {silent} without sound, {fails} failed, {secs / 60:.1f} min in {(time.perf_counter() - t0) / 60:.1f} min", flush=True)


# ---------- main ----------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, help="only videos from the last N days (default: all, newest first)")
    ap.add_argument("--limit", type=int)
    ap.add_argument("--chunk", type=int, default=12, help="videos per probe export")
    ap.add_argument("--batch", type=int, default=8, help="segments per model call")
    ap.add_argument("--rescore", action="store_true")
    ap.add_argument("--audio", action="store_true", help="index sound (kind 'audio') instead of pictures")
    a = ap.parse_args()
    os.environ["HF_HUB_OFFLINE"] = "1"
    db = connect()
    if a.rescore:
        print(rescore(db), flush=True)
        return
    since = time.time() - a.days * 86400 if a.days else 0
    if a.audio:
        vids = [r[0] for r in db.execute("""SELECT a.uuid FROM assets a LEFT JOIN video_stats v USING(uuid)
                                            WHERE a.kind = 1 AND a.created >= ? AND v.has_audio IS NULL
                                            ORDER BY a.created DESC""", (since,))]
        vids = vids[:a.limit] if a.limit else vids
        print(f"{len(vids)} videos to index for sound", flush=True)
        if vids:
            WORK.mkdir(parents=True, exist_ok=True)
            run_audio(db, vids, a.chunk)
        return
    vids = [r[0] for r in db.execute("""SELECT a.uuid FROM assets a WHERE a.kind = 1 AND a.created >= ?
                                        AND NOT EXISTS (SELECT 1 FROM segments s WHERE s.uuid = a.uuid AND s.kind = 'frames')
                                        ORDER BY a.created DESC""", (since,))]
    if a.limit:
        vids = vids[:a.limit]
    total_min = sum(r[0] or 0 for r in db.execute(
        f"SELECT duration FROM assets WHERE uuid IN ({','.join('?' * len(vids))})", vids)) / 60 if vids and len(vids) < 30000 else 0
    print(f"{len(vids)} videos to index ({total_min:.0f} min of footage)", flush=True)
    if not vids:
        return
    WORK.mkdir(parents=True, exist_ok=True)
    chunks = [vids[i:i + a.chunk] for i in range(0, len(vids), a.chunk)]
    q: queue.Queue = queue.Queue(maxsize=1)  # export one chunk ahead of the embedding
    threading.Thread(target=producer, args=(chunks, q), daemon=True).start()
    model = Model()
    t0 = time.perf_counter()
    done = footage = fails = 0
    embed_secs = 0.0
    n = 0
    while (item := q.get()) is not None:
        c, d = item
        te = time.perf_counter()
        k, f, failed = process_chunk(db, model, c, d, a.batch)
        embed_secs += time.perf_counter() - te
        done += k; footage += f; fails += len(failed); n += 1
        wall = time.perf_counter() - t0
        print(f"  {done + fails}/{len(vids)} videos ({done} ok, {fails} failed), {footage / 60:.1f} footage min; "
              f"{wall / max(footage / 60, 1e-9):.1f}s wall and {embed_secs / max(footage / 60, 1e-9):.1f}s embedding "
              f"per footage minute", flush=True)
        if n % 10 == 0:
            rescore(db)
    print("rescore:", rescore(db), flush=True)
    print(f"done: {done} videos, {fails} failed, {footage / 60:.1f} footage min in {(time.perf_counter() - t0) / 60:.1f} min", flush=True)


if __name__ == "__main__":
    main()
