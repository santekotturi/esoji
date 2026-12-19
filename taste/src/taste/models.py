"""Small taste models on Apple's scores, cheapest first."""
from __future__ import annotations

import numpy as np
from sklearn.ensemble import HistGradientBoostingClassifier
from sklearn.linear_model import LogisticRegression
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

NEIGHBOUR_WEIGHT = 1.0  # non-favorites from a moment that has a favorite: the informative negatives
FAR_WEIGHT = 0.2        # every other non-favorite: "not hearted" mostly means "never looked at"


def sample_weights(y: np.ndarray, moment: np.ndarray) -> np.ndarray:
    fav_moments = np.unique(moment[y == 1])
    near = np.isin(moment, fav_moments)
    w = np.where(y == 1, 1.0, np.where(near, NEIGHBOUR_WEIGHT, FAR_WEIGHT))
    # balance classes so 2.5k hearts are not drowned by 30k others
    w[y == 1] *= w[y == 0].sum() / max(w[y == 1].sum(), 1e-9)
    return w


class LikedProfile:
    """'Compare against a model of all liked photos': how typical a photo's scores are of your favorites,
    relative to the rest of the library (Gaussian log-likelihood ratio, shared shrunk covariance)."""

    def fit(self, X, y, moment=None):
        self.scaler = StandardScaler().fit(X)
        Z = self.scaler.transform(X)
        self.mu1, self.mu0 = Z[y == 1].mean(0), Z[y == 0].mean(0)
        cov = np.cov(Z.T) + 0.1 * np.eye(Z.shape[1])
        self.w = np.linalg.solve(cov, self.mu1 - self.mu0)
        return self

    def score(self, X):
        Z = self.scaler.transform(X)
        return Z @ self.w - 0.5 * (self.mu1 + self.mu0) @ self.w


class Logistic:
    def fit(self, X, y, moment):
        self.m = make_pipeline(StandardScaler(), LogisticRegression(C=0.5, max_iter=2000))
        self.m.fit(X, y, logisticregression__sample_weight=sample_weights(y, moment))
        return self

    def score(self, X):
        return self.m.decision_function(X)

    def coefficients(self, cols):
        return sorted(zip(cols, self.m[-1].coef_[0]), key=lambda t: -abs(t[1]))


class Pairwise:
    """Learns from (favorite − same-moment neighbour) differences only: pure 'which of these two'."""

    def fit(self, X, y, moment, max_pairs_per_moment: int = 40, seed: int = 0):
        rng = np.random.default_rng(seed)
        self.scaler = StandardScaler().fit(X)
        Z = self.scaler.transform(X)
        diffs = []
        for m in np.unique(moment[y == 1]):
            idx = np.flatnonzero(moment == m)
            pos, neg = idx[y[idx] == 1], idx[y[idx] == 0]
            if not len(neg):
                continue
            pairs = [(p, n) for p in pos for n in neg]
            if len(pairs) > max_pairs_per_moment:
                pairs = [pairs[i] for i in rng.choice(len(pairs), max_pairs_per_moment, replace=False)]
            diffs += [Z[p] - Z[n] for p, n in pairs]
        D = np.array(diffs)
        Xp, yp = np.vstack([D, -D]), np.r_[np.ones(len(D)), np.zeros(len(D))]
        self.lr = LogisticRegression(C=0.5, max_iter=2000, fit_intercept=False).fit(Xp, yp)
        return self

    def score(self, X):
        return self.scaler.transform(X) @ self.lr.coef_[0]


class Boosted:
    def fit(self, X, y, moment):
        self.m = HistGradientBoostingClassifier(max_iter=300, learning_rate=0.05, max_leaf_nodes=15,
                                                l2_regularization=1.0, random_state=0)
        self.m.fit(X, y, sample_weight=sample_weights(y, moment))
        return self

    def score(self, X):
        return self.m.decision_function(X)


MODELS = {
    "liked-profile": LikedProfile,
    "logistic": Logistic,
    "pairwise": Pairwise,
    "boosted": Boosted,
}
