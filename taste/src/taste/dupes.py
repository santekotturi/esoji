"""Duplicate cleanup, like Merge Duplicates on iOS: groups of the same picture, the one to keep suggested.

RAW files are only ever grouped with other RAW files, never with the JPEG or HEIC of the same shot.

Two tiers:
    duplicates  the same picture saved more than once: both photos or both videos, not two frames of one burst, and
                visually identical (EmbeddingGemma similarity >= 0.999) within a near-duplicate group. Measured on a
                real library: frames of a burst and shots taken a second apart sit at 0.985 to 0.998, and saved
                copies at 0.999 and up, so anything lower is a different picture and belongs in "similar".
    similar     bursts and retakes: the near-duplicate groups (consecutive, same moment, under a minute apart,
                similarity >= 0.95) that aren't exact copies

The suggested keeper: hearted first, then the largest file (for copies) or the best shot (keeper score, the
suggestion score, Apple's aesthetic). The app deletes only after you confirm, and Photos keeps deleted items in
Recently Deleted for 30 days. Before deleting, the app gives the keeper the others' hearts and albums.
"""
from __future__ import annotations

import sqlite3
from collections import defaultdict

import numpy as np

from .index import load_vectors

COPY_SIM = 0.999
DISMISSED = "dupes:not-duplicates"


def _keeper_key(r, exact: bool):
    best = r["suggest"] if r["suggest"] is not None else (r["taste"] if r["taste"] is not None else (r["aesthetic"] or 0))
    pixels = (r["width"] or 0) * (r["height"] or 0)
    return (r["favorite"] or 0, pixels if exact else 0, best, pixels)


def find(db: sqlite3.Connection, kind: str = "duplicates", limit: int = 3000) -> dict:
    """{"groups": [{"uuids": [...], "keep": uuid, "kind": "duplicates"|"similar"}], "counts": {...}}.
    Groups you marked "Not duplicates" are skipped."""
    rows = db.execute("""SELECT uuid, created, width, height, kind, dup_group, favorite, suggest, taste, aesthetic, file_type, burst
                         FROM assets WHERE is_screenshot = 0 ORDER BY created DESC""").fetchall()
    dismissed = {r[0] for r in db.execute("SELECT uuid FROM feedback WHERE context = ?", (DISMISSED,))}
    meta = {r["uuid"]: r for r in rows}
    ids, mat = load_vectors(db, list(meta))
    pos = {u: i for i, u in enumerate(ids)}

    # RAW and non-RAW are kept apart: you shoot RAW + JPEG on purpose, so a RAW is never a "copy" of its JPEG
    # (or a similar shot to delete in its favour). Each format is grouped only with its own kind.
    by_group = defaultdict(list)
    for r in rows:
        if r["dup_group"] is not None and r["uuid"] in pos:
            by_group[(r["dup_group"], r["file_type"] == "raw")].append(r)

    exact_groups, similar_groups = [], []
    for g in by_group.values():
        if len(g) < 2:
            continue
        g = sorted(g, key=lambda r: r["created"] or 0)
        M = mat[[pos[r["uuid"]] for r in g]]
        S = M @ M.T
        # Sets of copies inside this group. A photo joins a set only when it is a copy of every photo already in it:
        # linking pair by pair would let two frames of one burst (or two merely similar shots) end up in the same
        # set through a third photo that is a copy of both.
        def copies(i, j):
            a, b = g[i], g[j]
            # A photo is never a copy of a video, and two frames of one burst are different pictures.
            one_burst = a["burst"] is not None and a["burst"] == b["burst"]
            return a["kind"] == b["kind"] and not one_burst and S[i, j] >= COPY_SIM
        clusters: list[list[int]] = []
        for i in range(len(g)):
            for c in clusters:
                if all(copies(i, j) for j in c):
                    c.append(i)
                    break
            else:
                clusters.append([i])
        sets = {c[0]: [g[i] for i in c] for c in clusters}
        in_exact = set()
        for members in sets.values():
            if len(members) > 1:
                exact_groups.append(members)
                in_exact |= {m["uuid"] for m in members}
        # the whole near-duplicate group is a "similar shots" set when it's more than one exact set
        if len(sets) > 1 and all(r["kind"] == g[0]["kind"] for r in g):
            similar_groups.append(g)

    def pack(groups, exact):
        out = []
        for g in groups:
            us = [r["uuid"] for r in g]
            if all(u in dismissed for u in us):
                continue
            keep = max(g, key=lambda r: _keeper_key(r, exact))["uuid"]
            out.append({"uuids": us, "keep": keep, "kind": "duplicates" if exact else "similar",
                        "created": g[0]["created"]})
        out.sort(key=lambda x: -(x["created"] or 0))
        return out

    dup = pack(exact_groups, True)
    sim = pack(similar_groups, False)
    groups = dup if kind == "duplicates" else sim
    return {"groups": groups[:limit], "counts": {
        "duplicates": len(dup), "duplicate_extras": sum(len(x["uuids"]) - 1 for x in dup),
        "similar": len(sim), "similar_extras": sum(len(x["uuids"]) - 1 for x in sim)}}


def dismiss(db: sqlite3.Connection, uuids: list[str]) -> dict:
    """"Not duplicates": this group won't be offered again."""
    db.executemany("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, strftime('%s','now'))",
                   [(u, DISMISSED) for u in uuids])
    return {"ok": True}


def forget(db: sqlite3.Connection, uuids: list[str]) -> dict:
    """After Photos deleted or hid them: drop them and everything derived from them (index.forget)."""
    from .index import forget as forget_all
    return forget_all(db, uuids)
