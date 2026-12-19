"""Find photos of a named pet or person that Photos didn't tag, by resemblance to the tagged ones.

Score = mean similarity to the 15 most similar tagged photos, minus the same for a sample of other
photos with the same Apple label (so "looks like Biscuit" beats "looks like any dog in a forest").
Writes a view (shown in the app under From Chat) for review; it never tags or changes anything in Photos.

    uv run python -m taste.lookalike --name Biscuit --label Dog
"""
from __future__ import annotations

import argparse
import json

import numpy as np

from .index import connect, load_vectors, now


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True, help="a People name, e.g. your dog's")
    ap.add_argument("--label", default="Dog")
    ap.add_argument("--top", type=int, default=150)
    a = ap.parse_args()
    db = connect()
    rows = db.execute("SELECT uuid, people, labels FROM assets WHERE is_screenshot = 0").fetchall()
    tagged = [r["uuid"] for r in rows if a.name in (r["people"] or "")]
    cands = [r["uuid"] for r in rows if a.name not in (r["people"] or "") and a.label in (r["labels"] or "")]
    ti, T = load_vectors(db, tagged)
    ci, C = load_vectors(db, cands)
    if not len(ti) or not len(ci):
        print("nothing to compare"); return
    sims = C @ T.T                                        # candidates x tagged
    k = min(15, sims.shape[1])
    near_tagged = np.sort(sims, axis=1)[:, -k:].mean(1)
    others = C @ C.T                                      # how alike candidates are to each other (generic look)
    np.fill_diagonal(others, -1)
    near_other = np.sort(others, axis=1)[:, -k:].mean(1)
    score = near_tagged - 0.5 * near_other
    order = np.argsort(-score)
    picks = [ci[i] for i in order[:a.top]]
    # where does the score separate? report the share above a few thresholds
    print(f"{len(ti)} tagged {a.name} photos; {len(ci)} untagged '{a.label}' photos")
    for q in (50, 75, 90):
        print(f"  p{q} resemblance {np.percentile(near_tagged, q):.3f}")
    db.execute("INSERT INTO views(title, uuids, note, created) VALUES (?, ?, ?, ?)",
               (f"{a.name}? Untagged look-alikes", json.dumps(picks),
                f"Photos with a {a.label.lower()} that Photos didn't tag as {a.name}, most {a.name}-like first. Review only.", now()))
    print(f"wrote a view with the top {len(picks)} for review")


if __name__ == "__main__":
    main()
