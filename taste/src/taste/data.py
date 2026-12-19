"""Load Apple's per-asset scores (exported by LibraryProbe --export-scores) and group assets into moments."""
from __future__ import annotations

from pathlib import Path

import numpy as np
import pandas as pd

SCORE_PREFIXES = ("asset_", "computed_", "media_")
EXTRA_FEATURES = ["face_count", "named_face_count", "is_burst"]
SCREENSHOT_SUBTYPE = 10
# Photos raises these once you heart a photo (every heart has curation >= 0.75), so they leak the label.
LEAKY = {"asset_curationscore", "asset_highlightvisibilityscore", "asset_promotionscore"}
MOMENT_GAP_S = 30 * 60  # a new moment starts after 30 minutes without a photo


def load(csv: Path) -> pd.DataFrame:
    df = pd.read_csv(csv)
    df["favorite"] = df["favorite"].fillna(0).astype(int)
    df["is_burst"] = df["burst_uuid"].notna().astype(int)
    return df


def score_columns(df: pd.DataFrame) -> list[str]:
    """Apple score columns that carry signal (not constant, not mostly empty)."""
    cols = [c for c in df.columns if c.startswith(SCORE_PREFIXES) and c not in LEAKY]
    keep = []
    for c in cols:
        s = pd.to_numeric(df[c], errors="coerce")
        if s.notna().mean() > 0.5 and s.nunique(dropna=True) > 5:
            keep.append(c)
    return keep


def photos(df: pd.DataFrame) -> pd.DataFrame:
    """Still photos Apple has analysed, screenshots left out (the PRD's training set)."""
    m = (df["kind"] == 0) & (df["kind_subtype"] != SCREENSHOT_SUBTYPE) & df["computed_welltimedshotscore"].notna()
    return df[m].copy()


def assign_moments(df: pd.DataFrame, gap_s: float = MOMENT_GAP_S) -> pd.DataFrame:
    """Moment id per asset: consecutive photos (by capture time) with no gap longer than gap_s."""
    df = df.sort_values("created_unix").copy()
    t = df["created_unix"].to_numpy(dtype=float)
    new = np.concatenate([[True], np.diff(t) > gap_s])
    df["moment"] = np.cumsum(new) - 1
    return df


def features(df: pd.DataFrame, cols: list[str]) -> np.ndarray:
    """Feature matrix; missing scores become the column median (from df itself)."""
    X = df[cols].apply(pd.to_numeric, errors="coerce")
    return X.fillna(X.median()).to_numpy(dtype=np.float64)
