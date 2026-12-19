import numpy as np
import pandas as pd

from taste import data, metrics


def test_moments_split_on_gap():
    df = pd.DataFrame({"created_unix": [0, 60, 4000, 4100, 100000]})
    assert data.assign_moments(df, gap_s=1800)["moment"].tolist() == [0, 0, 1, 1, 2]


def test_within_moment_auc_ignores_cross_moment_pairs():
    # Moment 0: fav beats neighbour. Moment 1: fav loses. Across moments the fav of 1 would beat moment 0's other.
    score = np.array([0.9, 0.1, 0.5, 0.8])
    y = np.array([1, 0, 1, 0])
    moment = np.array([0, 0, 1, 1])
    assert metrics.within_moment_auc(score, y, moment) == 0.5


def test_within_moment_auc_perfect_and_ties():
    y, m = np.array([1, 0, 0]), np.array([0, 0, 0])
    assert metrics.within_moment_auc(np.array([3.0, 1.0, 2.0]), y, m) == 1.0
    assert metrics.within_moment_auc(np.array([1.0, 1.0, 1.0]), y, m) == 0.5


def test_top1_rate_and_baseline():
    score = np.array([0.9, 0.1, 0.2, 0.1, 0.9, 0.2])
    y = np.array([1, 0, 0, 1, 0, 0])
    moment = np.array([0, 0, 0, 1, 1, 1])
    rate, base, n = metrics.top1_rate(score, y, moment)
    assert (rate, round(base, 3), n) == (0.5, 0.333, 2)
