"""Photo quality, and how the suggestion score mixes it with beauty and the keeper score.

Quality is Apple Vision's aesthetics score (assets.vision_aesthetic, -1..1), computed by the app on this Mac for every
photo (PhotoQuality.swift), so it works without Full Disk Access. Where a photo has no Vision score yet (the app is
still scoring an older library), Photos' own score (assets.aesthetic, only with Full Disk Access) stands in. Each is
standardised over the photos that have it, so the two can share one ranking while the app catches up. Vision's is
preferred even when Photos' is there: everyone gets the same measure, computed the same way, and it agrees with
Photos' score about as well as two such scores can (r 0.65 over 103 photos, Nov 15).

Utility photos (Vision's isUtility: receipts, screenshots, documents, whiteboards) are never suggested as hearts and
never picked as best.

Weights. The keeper score (worker.keeper_direction) is only as good as the hearts it learns from. Tested Nov 15 on a
real library (31k photos, 2k hearts; Photos' score standing in for Vision's), learning the keeper from k random hearts
and scoring the other hearts against the whole library (AUC; 3 draws each):

    hearts known                      5      10     25     50     200
    0.50 beauty/0.35 keeper/0.15 q   .708   .683   .671   .686   .736    (the old fixed mix)
    0.50 beauty/0.50 quality         .710   .710   .710   .710   .709    (no keeper)
    keeper ramped, full at 100       .712   .711   .710   .713   .752    (what this uses)

With few hearts the keeper also decides the subject: from 5 hearts the old mix filled 45% of the top 300 with people
(20% of the library, 28% of the hearts); ramped, 23%. So the keeper's weight grows with what it learns from:
KEEPER_MAX x min(1, teach / KEEPER_FULL), where teach = keeper examples + 3 per This or That pick (worker.PAIR_WEIGHT), and
beauty and quality share the rest equally. No keeper (under MIN_TEACH): 0.50 beauty + 0.50 quality; 100 or more
hearts: 0.325 beauty + 0.35 keeper + 0.325 quality.
"""
from __future__ import annotations

import sqlite3

import numpy as np

MIN_TEACH = 5          # fewer hearts (and picks) than this: no keeper score at all
KEEPER_FULL = 100      # hearts (or 3 per pick) at which the keeper gets its full weight
KEEPER_MAX = 0.35
PAIR_WEIGHT = 3        # as worker.PAIR_WEIGHT: one this-or-that pick teaches like three hearted moments

# what a reason says, by library percentile
SHARP_PCT, GOOD_PCT, KEEPER_PCT, BEAUTY_PCT = 0.85, 0.65, 0.75, 0.85


def teach(hearts: int, pairs: int) -> int:
    return int(hearts) + PAIR_WEIGHT * int(pairs)


def strength(hearts: int, pairs: int = 0) -> float:
    """0..1: how much the keeper score can be trusted, from what it learns from."""
    t = teach(hearts, pairs)
    return 0.0 if t < MIN_TEACH else min(1.0, t / KEEPER_FULL)


def weights(hearts: int, pairs: int = 0) -> dict:
    """The suggestion score's mix (see the module doc)."""
    k = round(KEEPER_MAX * strength(hearts, pairs), 6)
    b = round((1 - k) / 2, 6)
    return {"beauty": b, "keeper": k, "quality": round(1 - k - b, 6)}


def keeper_examples(db: sqlite3.Connection) -> set[str]:
    from .living import PAIR_APPROVAL
    rows = db.execute("""SELECT uuid FROM assets WHERE kind = 0 AND is_screenshot = 0 AND
                         (favorite = 1 OR uuid IN (SELECT uuid FROM feedback WHERE context = ? AND signal = 1))""",
                      (PAIR_APPROVAL,))
    return {r[0] for r in rows}


def library_strength(db: sqlite3.Connection) -> float:
    pairs = db.execute("SELECT COUNT(*) FROM pairs").fetchone()[0]
    return strength(len(keeper_examples(db)), pairs)


def _zf(x) -> np.ndarray:
    """Standardised over the finite values; missing stays NaN."""
    x = np.asarray(x, dtype=np.float64)
    ok = np.isfinite(x)
    out = np.full(len(x), np.nan)
    if ok.sum() >= 2:
        out[ok] = (x[ok] - x[ok].mean()) / (x[ok].std() + 1e-9)
    elif ok.any():
        out[ok] = 0.0
    return out


def combined(vision, photos) -> np.ndarray:
    """Quality, standardised: Vision's score where there is one, else Photos' own; NaN where neither."""
    zv, zp = _zf(vision), _zf(photos)
    return np.where(np.isfinite(zv), zv, zp)


def _col(rows, key) -> np.ndarray:
    return np.array([r[key] if r[key] is not None else np.nan for r in rows], dtype=np.float64)


def of_rows(rows) -> np.ndarray:
    """combined() for rows with vision_aesthetic and aesthetic."""
    return combined(_col(rows, "vision_aesthetic"), _col(rows, "aesthetic"))


def percentile(x: np.ndarray) -> np.ndarray:
    """Percentile within x (NaN stays NaN)."""
    out = np.full(len(x), np.nan)
    ok = np.flatnonzero(np.isfinite(x))
    if len(ok):
        out[ok] = x[ok].argsort().argsort() / max(len(ok) - 1, 1)
    return out


def library_percentiles(db: sqlite3.Connection) -> dict[str, tuple[float, float]]:
    """uuid -> (quality percentile, beauty percentile) among the library's photos; NaN where unknown."""
    rows = db.execute("SELECT uuid, vision_aesthetic, aesthetic, beauty FROM assets "
                      "WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0").fetchall()
    q, b = percentile(of_rows(rows)), percentile(_col(rows, "beauty"))
    return {r["uuid"]: (q[i], b[i]) for i, r in enumerate(rows)}


def reason(quality_pct: float | None, keeper_pct: float | None, beauty_pct: float | None, keeper_on: bool,
           fallback: str = "one of the better shots") -> str:
    """A few words on why a photo was picked, for the assistant to quote: from Vision's score, the keeper score
    (only when there are enough hearts to mean something) and beauty."""
    bits = []
    if quality_pct is not None and np.isfinite(quality_pct):
        if quality_pct >= SHARP_PCT:
            bits.append("sharp, well composed")
        elif quality_pct >= GOOD_PCT:
            bits.append("well made")
    if keeper_on and keeper_pct is not None and np.isfinite(keeper_pct) and keeper_pct >= KEEPER_PCT:
        bits.append("like your favorites")
    if beauty_pct is not None and np.isfinite(beauty_pct) and beauty_pct >= BEAUTY_PCT:
        bits.append("a beautiful scene")
    return "; ".join(bits[:2]) or fallback


def _rows(db: sqlite3.Connection, uuids: list[str], cols: str) -> list:
    out = []
    for i in range(0, len(uuids), 900):
        c = uuids[i:i + 900]
        out += db.execute(f"SELECT uuid, {cols} FROM assets WHERE uuid IN ({','.join('?' * len(c))})", c).fetchall()
    return out


def reasons(db: sqlite3.Connection, uuids: list[str], fallback: str = "one of the better shots") -> dict[str, str]:
    """uuid -> reason (see reason()) for these photos."""
    if not uuids:
        return {}
    pct = library_percentiles(db)
    on = library_strength(db) > 0
    out = {}
    for r in _rows(db, uuids, "taste_pct"):
        q, b = pct.get(r["uuid"], (np.nan, np.nan))
        out[r["uuid"]] = reason(q, r["taste_pct"], b, on, fallback)
    return out


def utility(db: sqlite3.Connection, uuids: list[str]) -> set[str]:
    """The ones Vision marked as utility (receipts, screenshots, documents, whiteboards)."""
    return {r["uuid"] for r in _rows(db, uuids, "utility") if r["utility"]}


def best_first(db: sqlite3.Connection, uuids: list[str]) -> list:
    """Rows (uuid, moment, created, score) for these photos, best first by the suggestion score, utility photos left
    out. A photo not ranked yet (no suggestion score) goes by its quality alone, as a new library's score would."""
    rows = [r for r in _rows(db, uuids, "moment, created, suggest, vision_aesthetic, aesthetic, utility") if not r["utility"]]
    q = of_rows(rows)
    out = []
    for i, r in enumerate(rows):
        s = r["suggest"] if r["suggest"] is not None else (0.5 * q[i] if np.isfinite(q[i]) else -1e9)
        out.append({"uuid": r["uuid"], "moment": r["moment"], "created": r["created"], "score": float(s)})
    out.sort(key=lambda x: -x["score"])
    return out
