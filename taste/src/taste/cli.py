"""taste: learn your taste from Photos favorites using only Apple's own per-photo scores.

    taste evaluate   # cross-validated checks, writes reports/taste-eval.md
    taste train      # fit on everything, save the model and score every photo
    taste score UUID [UUID ...]   # score photos (new ones too, after a fresh export)
"""
from __future__ import annotations

import json
import os
from pathlib import Path

import joblib
import numpy as np
import pandas as pd
import typer
from sklearn.model_selection import GroupKFold

from . import data, metrics
from .models import MODELS, Logistic

ROOT = Path(__file__).resolve().parents[3]
CSV = ROOT / "data" / "apple_scores.csv"
MODEL = ROOT / "data" / "taste_model.joblib"
SCORES = ROOT / "data" / "taste_scores.csv"
REPORT = ROOT / "reports" / "taste-eval.md"

app = typer.Typer(add_completion=False, no_args_is_help=True)


@app.callback()
def _private_files():
    """Everything this process writes (the index, its journal, queues, logs) is readable by this user only."""
    os.umask(0o077)


def _prepare(csv: Path):
    df = data.assign_moments(data.photos(data.load(csv)))
    cols = data.score_columns(df) + data.EXTRA_FEATURES
    return df, cols, data.features(df, cols), df["favorite"].to_numpy(), df["moment"].to_numpy()


def _fmt(d: dict) -> list[str]:
    return [f"{d['auc_vs_library']:.3f}", f"{d['auc_vs_same_moment']:.3f}",
            f"{d['top1_in_moment']:.0%} (random {d['top1_random']:.0%})"]


@app.command()
def evaluate(csv: Path = CSV, folds: int = 5, report: Path = REPORT):
    """Out-of-fold scores (folds split by moment, so near-duplicates never straddle train and test)."""
    df, cols, X, y, moment = _prepare(csv)
    n_mixed = sum(1 for _ in metrics._mixed_moments(moment, y))
    lines = ["# Taste model on Apple's scores", "",
             f"{len(df)} photos (screenshots and unanalysed photos left out), {int(y.sum())} favorites, "
             f"{moment.max() + 1} moments ({n_mixed} with both a favorite and a non-favorite). {len(cols)} features.", "",
             "- **AUC vs library**: a random favorite outscores a random other photo. Easy: favorites differ in subject too.",
             "- **AUC vs same moment**: a favorite outscores a photo from the same moment. This is taste. 0.5 is chance.",
             "- **Top 1 in moment**: the highest-scored photo of a moment (3+ photos) is one you favorited.", ""]

    # 1. Each Apple score on its own (direction picked by the data, so ≥ 0.5).
    rows = []
    for j, c in enumerate(cols):
        a = metrics.within_moment_auc(X[:, j], y, moment)
        rows.append((c, max(a, 1 - a), "higher" if a >= 0.5 else "lower", metrics.global_auc(X[:, j], y)))
    rows.sort(key=lambda r: -r[1])
    lines += ["## Each Apple score alone", "", "| Score | AUC vs same moment | Favorites score | AUC vs library |", "| --- | --- | --- | --- |"]
    lines += [f"| {c} | {a:.3f} | {d} | {g:.3f} |" for c, a, d, g in rows]

    # 2. Models, cross-validated by moment.
    gkf = GroupKFold(n_splits=folds)
    results = {}
    for name, M in MODELS.items():
        oof = np.zeros(len(y))
        for tr, te in gkf.split(X, y, groups=moment):
            oof[te] = M().fit(X[tr], y[tr], moment[tr]).score(X[te])
        results[name] = metrics.summary(oof, y, moment)
        typer.echo(f"{name}: {results[name]}")
    best_single = rows[0]
    lines += ["", f"## Models ({folds}-fold, split by moment)", "",
              "| Model | AUC vs library | AUC vs same moment | Top 1 in moment |", "| --- | --- | --- | --- |",
              f"| best single score ({best_single[0]}) | {'—'} | {best_single[1]:.3f} | — |"]
    lines += [f"| {n} | " + " | ".join(_fmt(r)) + " |" for n, r in results.items()]

    # 3. The real "new photo X" test: train on everything before 2026, score 2026.
    cut = pd.Timestamp("2026-01-01").timestamp()
    tr, te = df["created_unix"].to_numpy() < cut, df["created_unix"].to_numpy() >= cut
    lines += ["", f"## New photos: train before 2026, test on 2026 ({te.sum()} photos, {int(y[te].sum())} favorites)", "",
              "| Model | AUC vs library | AUC vs same moment | Top 1 in moment |", "| --- | --- | --- | --- |"]
    for name, M in MODELS.items():
        s = M().fit(X[tr], y[tr], moment[tr]).score(X[te])
        lines.append(f"| {name} | " + " | ".join(_fmt(metrics.summary(s, y[te], moment[te]))) + " |")

    # 4. What the linear model leans on.
    lr = Logistic().fit(X, y, moment)
    lines += ["", "## What the logistic model weighs (standardised coefficients, all data)", "",
              "| Feature | Weight |", "| --- | --- |"]
    lines += [f"| {c} | {w:+.2f} |" for c, w in lr.coefficients(cols)[:15]]

    report.parent.mkdir(parents=True, exist_ok=True)
    report.write_text("\n".join(lines) + "\n")
    typer.echo(f"wrote {report}")


@app.command()
def sample(n: int = 100, csv: Path = CSV, out: Path = ROOT / "data" / "sample_uuids.txt", seed: int = 0):
    """Pick ~n photos from moments holding both favorites and non-favorites (4-12 photos each), for a quick test."""
    df, *_ = _prepare(csv)
    g = df.groupby("moment")["favorite"].agg(["sum", "count"])
    ok = g[(g["sum"] > 0) & (g["sum"] < g["count"]) & g["count"].between(4, 12)].sample(frac=1, random_state=seed)
    picked, total = [], 0
    for m, row in ok.iterrows():
        if total >= n:
            break
        picked.append(m)
        total += int(row["count"])
    sel = df[df["moment"].isin(picked)]
    out.write_text("\n".join(sel["uuid"]) + "\n")
    typer.echo(f"{len(sel)} photos, {int(sel['favorite'].sum())} favorites, {len(picked)} moments -> {out}")


@app.command()
def smalltest(csv: Path = CSV, uuids_file: Path = ROOT / "data" / "sample_uuids.txt",
              thumbs: Path = ROOT / "cache" / "thumbs", report: Path = ROOT / "reports" / "taste-smalltest.md"):
    """Embed the sample with EmbeddingGemma 2 and compare against Apple's scores, holding out one moment at a time."""
    from sklearn.linear_model import LogisticRegression

    from .embed import embed_dir
    from .models import Pairwise

    df, cols, X, y, moment = _prepare(csv)
    wanted = [u for u in uuids_file.read_text().split() if u]
    emb, kept, per = embed_dir(thumbs, wanted)
    np.save(ROOT / "data" / "gemma_sample.npy", emb)
    pos = df.reset_index(drop=True).reset_index().set_index("uuid").loc[kept, "index"].to_numpy()
    Xa, ys, ms = X[pos], y[pos], moment[pos]
    rest = ~np.isin(moment, np.unique(ms))

    scores = {k: np.zeros(len(kept)) for k in ["apple", "gemma-profile", "gemma-pairwise", "gemma+apple"]}
    apple = Logistic().fit(X[rest], y[rest], moment[rest])  # trained on the rest of the library
    scores["apple"] = apple.score(Xa)
    for m in np.unique(ms):
        te, tr = ms == m, ms != m
        E, Y = emb[tr], ys[tr]
        direction = E[Y == 1].mean(0) - E[Y == 0].mean(0)  # liked profile: toward hearts, away from the rest
        scores["gemma-profile"][te] = emb[te] @ direction
        scores["gemma-pairwise"][te] = Pairwise().fit(E, Y, ms[tr]).score(emb[te])
        combo = np.hstack([emb, (Xa - X[rest].mean(0)) / (X[rest].std(0) + 1e-9) * 0.2])
        scores["gemma+apple"][te] = Pairwise().fit(combo[tr], Y, ms[tr]).score(combo[te])

    lines = ["# Small test: EmbeddingGemma 2 vs Apple's scores", "",
             f"{len(kept)} photos, {int(ys.sum())} favorites, {len(np.unique(ms))} moments. Each moment is scored by a model that never saw it.",
             f"Embedding speed: {per * 1000:.0f} ms per photo on this Mac (≈ {per * len(df) / 3600:.1f} h for all {len(df)} photos).", "",
             "| Method | Trained on | AUC vs same moment | Top 1 in moment |", "| --- | --- | --- | --- |"]
    trained = {"apple": f"{rest.sum()} other library photos", "gemma-profile": "other 15 moments, no model",
               "gemma-pairwise": "other 15 moments", "gemma+apple": "other 15 moments"}
    for k, s in scores.items():
        r = metrics.summary(s, ys, ms)
        lines.append(f"| {k} | {trained[k]} | {r['auc_vs_same_moment']:.2f} | {r['top1_in_moment']:.0%} (random {r['top1_random']:.0%}) |")
        typer.echo(f"{k}: {r}")
    report.write_text("\n".join(lines) + "\n")
    typer.echo(f"wrote {report}")


@app.command()
def train(csv: Path = CSV, model: str = "logistic"):
    """Fit on all photos, save the model, write a score and in-moment rank for every photo."""
    df, cols, X, y, moment = _prepare(csv)
    m = MODELS[model]().fit(X, y, moment)
    medians = df[cols].apply(pd.to_numeric, errors="coerce").median()
    joblib.dump({"model": m, "name": model, "cols": cols, "medians": medians, "library_scores": np.sort(m.score(X))}, MODEL)
    out = df[["uuid", "favorite", "created_unix", "moment"]].copy()
    out["taste"] = m.score(X)
    out["percentile"] = out["taste"].rank(pct=True)
    out["rank_in_moment"] = out.groupby("moment")["taste"].rank(ascending=False, method="first").astype(int)
    out.to_csv(SCORES, index=False)
    typer.echo(f"{model}: saved {MODEL.name}, scored {len(out)} photos -> {SCORES}")


@app.command()
def score(uuids: list[str], csv: Path = CSV):
    """Score photos by Photos asset id (the part before the first '/'). Re-export first for brand-new photos."""
    bundle = joblib.load(MODEL)
    df = data.assign_moments(data.load(csv))
    cols, med = bundle["cols"], bundle["medians"]
    lib = bundle["library_scores"]
    for u in uuids:
        row = df[df["uuid"] == u.split("/")[0]]
        if row.empty:
            typer.echo(f"{u}: not in export (hidden, deleted, or newer than the last export)")
            continue
        x = row[cols].apply(pd.to_numeric, errors="coerce").fillna(med).to_numpy(dtype=np.float64)
        s = float(bundle["model"].score(x)[0])
        pct = float(np.searchsorted(lib, s)) / len(lib)
        same = df[df["moment"] == row["moment"].iloc[0]]
        xs = same[cols].apply(pd.to_numeric, errors="coerce").fillna(med).to_numpy(dtype=np.float64)
        rank = int((bundle["model"].score(xs) > s).sum()) + 1
        fav = "♥" if row["favorite"].iloc[0] == 1 else " "
        typer.echo(f"{fav} {u}: taste {s:+.2f}, better than {pct:.0%} of your library, #{rank} of {len(same)} in its moment")



# --- Jobs the app runs -------------------------------------------------------------------------

@app.command("embed-watch")
def embed_watch_cmd(thumbs: Path, batch: int = 16):
    """Embed thumbnails as the app exports them into THUMBS, storing vectors in the index."""
    from .worker import embed_watch
    embed_watch(thumbs, batch=batch)


@app.command()
def setup():
    """First run of a distributed build: create the index and download EmbeddingGemma 2 (once)."""
    import json as _json
    from .embed import load_model
    from .index import connect
    connect()
    print(_json.dumps({"setup": "downloading model"}), flush=True)
    m = load_model()
    m.encode(["warm up"], show_progress_bar=False)
    print(_json.dumps({"setup": "done"}), flush=True)


@app.command()
def prune():
    """Remove everything derived from photos that left the index (deleted, hidden, or no longer in reach)."""
    from .index import connect, prune as prune_index
    print(json.dumps({"pruned": prune_index(connect())}))


@app.command()
def rank():
    """Recompute every photo's taste score from the favorites and embeddings in the index."""
    import json as _json
    from .worker import rank as _rank
    typer.echo(_json.dumps(_rank()))


@app.command()
def digest(daily_on: bool = False, daily_at: str = "08:00", weekly_on: bool = False, weekly_day: int = 6,
           weekly_at: str = "18:00", prepare: bool = True, now: float | None = None):
    """Morning and Weekly esoji: compute what's due and print the notifications to post (taste/digest.py).
    weekly_day: Monday 0 ... Sunday 6. --no-prepare only reports the kinds waiting for an up-to-date index."""
    import time
    from .digest import Settings, tick
    from .index import connect

    def hm(s: str) -> tuple[int, int]:
        h, m = s.split(":")
        return int(h), int(m)
    s = Settings(daily_on=daily_on, daily_at=hm(daily_at), weekly_on=weekly_on, weekly_day=weekly_day, weekly_at=hm(weekly_at))
    print(json.dumps(tick(connect(), now if now is not None else time.time(), s, prepare_now=prepare)))


@app.command()
def serve():
    """Answer search requests from the app (JSON lines on stdin/stdout)."""
    from .worker import query_server
    query_server()


@app.command()
def mcp():
    """The MCP tool server Claude talks to."""
    from .mcp_server import main
    main()


if __name__ == "__main__":
    app()
