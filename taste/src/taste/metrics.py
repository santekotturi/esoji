"""Checks from the PRD: does a score pick your favorite out of its own moment?"""
from __future__ import annotations

import numpy as np
from sklearn.metrics import roc_auc_score


def _mixed_moments(moment: np.ndarray, y: np.ndarray):
    """Yield index arrays of moments holding at least one favorite and one non-favorite."""
    order = np.argsort(moment, kind="stable")
    m_sorted = moment[order]
    starts = np.flatnonzero(np.concatenate([[True], m_sorted[1:] != m_sorted[:-1]]))
    for idx in np.split(order, starts[1:]):
        ys = y[idx]
        if 0 < ys.sum() < len(ys):
            yield idx


def within_moment_auc(score: np.ndarray, y: np.ndarray, moment: np.ndarray) -> float:
    """Chance a favorite outscores a non-favorite from the same moment (pairs pooled over moments). 0.5 = chance."""
    wins = ties = pairs = 0.0
    for idx in _mixed_moments(moment, y):
        s, ys = score[idx], y[idx]
        pos, neg = s[ys == 1], s[ys == 0]
        diff = pos[:, None] - neg[None, :]
        wins += (diff > 0).sum()
        ties += (diff == 0).sum()
        pairs += diff.size
    return float((wins + 0.5 * ties) / pairs) if pairs else float("nan")


def top1_rate(score: np.ndarray, y: np.ndarray, moment: np.ndarray, min_size: int = 3) -> tuple[float, float, int]:
    """In moments of at least min_size with a favorite: how often the top-scored photo is a favorite.

    Returns (rate, random-pick baseline, number of moments).
    """
    hits, base, n = 0.0, 0.0, 0
    for idx in _mixed_moments(moment, y):
        if len(idx) < min_size:
            continue
        hits += y[idx[np.argmax(score[idx])]]
        base += y[idx].mean()
        n += 1
    return (hits / n, base / n, n) if n else (float("nan"), float("nan"), 0)


def global_auc(score: np.ndarray, y: np.ndarray) -> float:
    return float(roc_auc_score(y, score))


def summary(score: np.ndarray, y: np.ndarray, moment: np.ndarray) -> dict:
    t1, base, n = top1_rate(score, y, moment)
    return {
        "auc_vs_library": global_auc(score, y),
        "auc_vs_same_moment": within_moment_auc(score, y, moment),
        "top1_in_moment": t1,
        "top1_random": base,
        "moments": n,
    }
