"""Long-running jobs the app starts: embed exported thumbnails, rank taste, answer search requests."""
from __future__ import annotations

import json
import sys
import time
from pathlib import Path

import numpy as np

from . import search as S
from .index import MODEL_TAG, connect, load_vectors, now, to_blob, tx


def embed_watch(thumbs: Path, batch: int = 16, idle_exit_s: float = 30.0) -> None:
    """Embed every <uuid>.jpg that appears in `thumbs`, store it, delete the file.

    The app writes thumbnails in chunks and touches `thumbs/.done` after the last one.
    Exits when .done exists and the folder is empty, or after idle_exit_s with nothing to do.
    Progress lines go to stdout as JSON for the app.
    """
    from concurrent.futures import ThreadPoolExecutor

    from PIL import Image

    from .embed import load_model

    db = connect()
    model = load_model()
    model.encode([Image.new("RGB", (64, 64))], show_progress_bar=False)
    claimed: set[Path] = set()

    def load_next() -> tuple[list[Path], list, list[str]]:
        """The next batch, oldest-written first (the app writes newest photos first), opened and decoded."""
        waiting = []
        for f in thumbs.glob("*.jpg"):
            if f not in claimed:
                try:
                    waiting.append((f.stat().st_mtime, f))
                except FileNotFoundError:
                    pass
        files = [f for _, f in sorted(waiting)[:batch]]
        claimed.update(files)
        imgs, ids = [], []
        for f in files:
            try:
                imgs.append(Image.open(f).convert("RGB")); ids.append(f.stem)
            except Exception:
                f.unlink(missing_ok=True)
        return files, imgs, ids

    # Decoding the next batch on a thread while the GPU embeds this one keeps the GPU busy.
    pool = ThreadPoolExecutor(max_workers=1)
    pending = pool.submit(load_next)
    done_n, idle_since, t0 = 0, time.time(), time.time()
    try:
        while True:
            files, imgs, ids = pending.result()
            pending = pool.submit(load_next)
            if not files:
                if (thumbs / ".done").exists() or time.time() - idle_since > idle_exit_s:
                    break
                time.sleep(0.5)
                continue
            idle_since = time.time()
            if imgs:
                v = np.asarray(model.encode(imgs, convert_to_numpy=True, show_progress_bar=False), dtype=np.float32)
                v /= np.maximum(np.linalg.norm(v, axis=1, keepdims=True), 1e-12)
                if np.isnan(v).any():
                    raise RuntimeError("NaN embeddings")
                with tx(db):
                    db.executemany("INSERT OR REPLACE INTO embeddings(uuid, model, vec) VALUES (?, ?, ?)",
                                   [(u, MODEL_TAG, to_blob(x)) for u, x in zip(ids, v)])
            for f in files:
                f.unlink(missing_ok=True)
                claimed.discard(f)
            done_n += len(ids)
            print(json.dumps({"embedded": done_n, "per_photo_ms": round(1000 * (time.time() - t0) / max(done_n, 1))}), flush=True)
    finally:
        pool.shutdown(wait=True, cancel_futures=True)
    (thumbs / ".done").unlink(missing_ok=True)
    print(json.dumps({"embedded": done_n, "finished": True}), flush=True)


# Beauty: Gemma embeds text and images in one space, so "beautiful" can be described rather than learned.
BEAUTY_POSITIVE = [
    "a breathtaking landscape photograph",
    "beautiful nature scenery, mountains, lake, forest, golden hour light",
    "an award-winning travel photograph",
    "a stunning ocean coastline at sunset",
    "wildflowers in an alpine meadow",
]
BEAUTY_NEGATIVE = [
    "a parked car, truck or camper van",
    "the inside of a vehicle",
    "a cluttered everyday snapshot",
    "a blurry dark photo",
    "a screenshot, receipt or document",
]
# The suggestion score's weights depend on how many hearts the keeper learns from: quality.weights().


def _z(x: np.ndarray) -> np.ndarray:
    x = np.nan_to_num(np.asarray(x, dtype=np.float64), nan=np.nanmedian(x) if np.isfinite(x).any() else 0.0)
    return (x - x.mean()) / (x.std() + 1e-9)


def _pct(x: np.ndarray) -> np.ndarray:
    return x.argsort().argsort() / max(len(x) - 1, 1)


PAIR_WEIGHT = 3   # one this-or-that pick counts like three hearted moments: it is a direct, like-for-like choice


def keeper_direction(mat: np.ndarray, y: np.ndarray, mom: np.ndarray, extra: list | None = None) -> np.ndarray:
    """Average, over moments with a heart, of (heart - the rest of its moment). The subject cancels out,
    so this learns what makes a keeper stand out from its own moment, not what you like to photograph.
    extra: (winner - loser) differences from this-or-that picks, each counted PAIR_WEIGHT times."""
    diffs = [d for d in (extra or []) for _ in range(PAIR_WEIGHT)]
    for m in np.unique(mom[y == 1]):
        idx = np.flatnonzero(mom == m)
        pos, neg = idx[y[idx] == 1], idx[y[idx] == 0]
        if len(neg):
            diffs.append(mat[pos].mean(0) - mat[neg].mean(0))
    return np.mean(diffs, 0) if diffs else np.full(mat.shape[1], np.nan)    # nothing to learn from: NaN


DUP_SIMILARITY = 0.95   # consecutive shots this alike are the same picture (bursts sit at ~0.99)
DUP_MAX_GAP_S = 60


def group_duplicates(db) -> dict:
    """Give near-identical consecutive shots a shared dup_group, so lists can show the best one of each."""
    rows = db.execute("SELECT uuid, moment, created FROM assets WHERE is_screenshot = 0 ORDER BY created").fetchall()
    ids, mat = load_vectors(db, [r["uuid"] for r in rows])
    pos = {u: i for i, u in enumerate(ids)}
    group, gid, prev = {}, 0, None
    for r in rows:
        u = r["uuid"]
        same = (prev is not None and u in pos and prev["uuid"] in pos and r["moment"] == prev["moment"]
                and (r["created"] or 0) - (prev["created"] or 0) <= DUP_MAX_GAP_S
                and float(mat[pos[u]] @ mat[pos[prev["uuid"]]]) >= DUP_SIMILARITY)
        if not same:
            gid += 1
        group[u] = gid
        prev = r
    with tx(db):
        db.executemany("UPDATE assets SET dup_group = ? WHERE uuid = ?", [(g, u) for u, g in group.items()])
    return {"photos": len(group), "groups": gid}


def rank() -> dict:
    """taste = keeper score; beauty = closeness to descriptions of beautiful photos; suggest = beauty + keeper + photo
    quality (Vision's score, else Photos'), standardised and weighted by how much the hearts can teach
    (quality.weights). Each stored with a percentile.
    Fewer than 5 hearts (and no This or That picks): no keeper score, and suggest is beauty and quality alone, so a new
    library still gets suggestions. Utility photos (receipts, documents, whiteboards) get no suggestion score."""
    from . import quality as Q
    from .search import embed_text

    db = connect()
    rows = db.execute("SELECT uuid, favorite, moment, aesthetic, vision_aesthetic, utility FROM assets "
                      "WHERE is_screenshot = 0 AND kind = 0").fetchall()
    meta = {r["uuid"]: r for r in rows}
    ids, mat = load_vectors(db)
    keep = [i for i, u in enumerate(ids) if u in meta]
    ids, mat = [ids[i] for i in keep], mat[keep]
    if not ids:
        return {"ranked": 0, "duplicate_groups": group_duplicates(db)}     # videos only: they have copies too
    examples = Q.keeper_examples(db)
    y = np.array([u in examples for u in ids])
    mom = np.array([meta[u]["moment"] if meta[u]["moment"] is not None else -1 for u in ids])

    from .living import pair_diffs
    pairs = pair_diffs(db, ids, mat)
    w = Q.weights(int(y.sum()), len(pairs))
    keeper = None
    if w["keeper"] > 0:
        d = keeper_direction(mat, y, mom, pairs)
        keeper = mat @ d if np.all(np.isfinite(d)) else None      # hearts, but none with others in its moment
    if keeper is None:
        w = Q.weights(0)
    pos = np.mean([embed_text(t) for t in BEAUTY_POSITIVE], 0)
    neg = np.mean([embed_text(t) for t in BEAUTY_NEGATIVE], 0)
    beauty = mat @ pos - mat @ neg
    quality = Q.of_rows([meta[u] for u in ids])
    suggest = w["beauty"] * _z(beauty) + w["quality"] * _z(quality) + (w["keeper"] * _z(keeper) if keeper is not None else 0)
    utility = np.array([bool(meta[u]["utility"]) for u in ids])
    sug = np.where(utility, np.nan, suggest)
    sug_pct = Q.percentile(sug)
    kp = _pct(keeper) if keeper is not None else None

    def f(x):
        return float(x) if x is not None and np.isfinite(x) else None

    with tx(db):
        db.execute("UPDATE assets SET taste = NULL, taste_pct = NULL, beauty = NULL, suggest = NULL, suggest_pct = NULL")
        db.executemany("UPDATE assets SET taste = ?, taste_pct = ?, beauty = ?, suggest = ?, suggest_pct = ? WHERE uuid = ?",
                       [(f(keeper[i]) if keeper is not None else None, f(kp[i]) if kp is not None else None,
                         float(beauty[i]), f(sug[i]), f(sug_pct[i]), u) for i, u in enumerate(ids)])
        db.execute("INSERT OR REPLACE INTO meta(k, v) VALUES ('taste_ranked_at', ?)", (str(now()),))
        db.execute("INSERT OR REPLACE INTO meta(k, v) VALUES ('suggest_weights', ?)", (json.dumps(w),))
    dups = group_duplicates(db)
    return {"ranked": len(ids), "hearts": sum(bool(meta[u]["favorite"]) for u in ids), "keeper": keeper is not None, "weights": w,
            "utility": int(utility.sum()), "duplicate_groups": dups}


_lib = None
_lib_count = -1
_lib_at = 0.0
_planners: dict = {}


_lib_gen = -1


def _invalidate():
    global _lib_count
    _lib_count = -1


def _library(db):
    """The search engine's in-memory library, rebuilt when the number of embeddings changes."""
    global _lib, _lib_count
    from .searcheval.engine import Library
    # rebuilt when embeddings, captions, text, video moments or video scores change (checked cheaply by count)
    from .index import privacy_generation
    n = tuple(db.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0] for t in ("embeddings", "captions", "ocr", "segments", "video_stats"))
    gen = privacy_generation(db)
    global _lib_at, _lib_gen
    stale = n != _lib_count and time.time() - _lib_at > 60     # background indexing changes counts constantly
    # removed or cleared data (hidden photos, Full Disk Access turned off) never waits for the throttle
    if _lib is None or _lib_count == -1 or stale or gen != _lib_gen:
        _lib_gen = gen
        _lib, _lib_count, _lib_at = Library.load(db), n, time.time()
    return _lib


def _planner(name: str):
    """Loaded once per process. local = Qwen3.8 27B on this Mac (private, offline; the search eval only, no longer
    offered in the app); assistant = the assistant the person chose (Claude Code or Codex; query text only, through
    cloud.run_assistant, which checks their choice). "claude" is the older name for it. "apple" plans come from the
    app (plan_search)."""
    from .searcheval import planners as P
    name = "assistant" if name == "claude" else name
    if name not in ("local", "assistant"):
        return lambda _query: {}      # "off": instant understanding only
    lib = _lib
    if lib is not None:   # this library's names, not the developer's
        top = sorted(lib.person_names, key=lambda n: -lib.person_names[n])[:10]
        P.set_people(lib.owner, lib.pet, top)
    if name not in _planners:
        if name == "assistant":
            _planners[name] = P.AssistantPlanner()
        else:
            _planners[name] = P.MLXPlanner("mlx-community/Qwen3.8-27B-4bit", "qwen3.8-27b")
    return _planners[name]


def _result(r, plan: dict, t0: float) -> dict:
    return {"uuids": r.ids, "count": len(r.ids), "strong": r.strong, "total": r.total, "seek": r.seek,
            "plan": plan, "seconds": round(time.time() - t0, 3)}


def instant_search(db, text: str, limit: int = 600, prefix: bool = False) -> dict:
    """As-you-type search: quick understanding (rules and the library's own names, no model) and the fused ranking."""
    from .searcheval.engine import rank
    from .searcheval.understand import quick_plan
    t0 = time.time()
    lib = _library(db)
    plan = quick_plan(lib, text)
    return _result(rank(lib, plan, k=limit, captions=True, prefix_last=prefix), plan, t0)


def _query_key(text: str) -> str:
    return " ".join(text.lower().split())


def _known_people(lib, planned: dict) -> dict:
    """The on-device planner doesn't know this library's People: keep only names People has (as rank() matches them),
    so a name it isn't sure about can't empty the results. The plan as remembered is left as it was."""
    names = [n.lower() for n in (getattr(lib, "person_names", None) or {})]
    out = dict(planned)
    for k in ("people", "not_people"):
        if isinstance(out.get(k), list):
            out[k] = [p for p in out[k] if isinstance(p, str) and p.strip() and any(p.strip().lower() in n for n in names)]
    return out


def plan_search(db, text: str, planner: str = "local", limit: int = 600, fresh: bool = False, plan: dict | None = None) -> dict:
    """Understand the query with a planner, then search: people, places, dates, avoid, quality, visual match, captions.
    The user's own words (minus names the quick step recognised) drive word coverage.
    The planner's understanding is remembered per query (search_plans), so searching the same words again gives the
    same results without asking the planner; `fresh` (Refine again) asks it anew and replaces what's remembered.
    planner "apple" is Apple Intelligence's on-device model, which only the app can run: the app sends its `plan`
    (remembered, replacing any earlier one). Without one, a remembered plan is used, else {"need_plan": true}
    asks the app to make one. This process never runs a model for it."""
    from .searcheval.engine import merge, rank
    from .searcheval.understand import quick_plan
    t0 = time.time()
    planner = "assistant" if planner == "claude" else planner     # the older name for the assistant planner
    lib = _library(db)
    key = _query_key(text)
    planned, remembered = None, None
    if planner == "apple" and isinstance(plan, dict) and plan:      # only the app's own on-device plans come in
        planned = plan
    elif not fresh:
        row = db.execute("SELECT plan, created FROM search_plans WHERE query = ? AND planner = ?", (key, planner)).fetchone()
        if row:
            try:
                planned, remembered = json.loads(row[0]), row[1]
            except ValueError:
                planned = None
    if planned is None and planner == "apple":
        return {"need_plan": True}
    new = remembered is None
    if planned is None:
        planned = _planner(planner)(text)
    if new and planned:      # a planner that failed returns nothing: don't remember that
        db.execute("INSERT OR REPLACE INTO search_plans(query, planner, plan, created) VALUES (?, ?, ?, ?)",
                   (key, planner, json.dumps(planned), time.time()))
        db.commit()
    if planner == "apple" and planned:
        planned = _known_people(lib, planned)
    plan = merge(quick_plan(lib, text), planned, text)
    out = _result(rank(lib, plan, k=limit, captions=True), plan, t0)
    out["remembered"] = remembered       # when this understanding was first made, if it was reused
    return out


TITLE_SCHEMA = {"type": "object", "additionalProperties": False, "required": ["title"],
                "properties": {"title": {"type": "string"}}}


def chat_title(request: str) -> dict:
    """A short name for a chat in Recent Chats, from what the person asked (the chosen assistant's fast setting,
    through cloud.run_assistant: only with the assistant on, and the app sends the words with People names already as
    aliases). {"title": None} when the assistant is off or the call fails; the app keeps the first message then."""
    from . import cloud
    words = " ".join(str(request or "").split())[:1500]
    if not words:
        return {"title": None}
    prompt = ("Name this photo-library chat in 2 to 5 words, like a short album or note title: what the person is "
              "looking for, in Title Case, no quotes, no trailing punctuation, no words like Chat or Request. Keep "
              "placeholders such as PERSON_A exactly as written. Reply with the title only.\n\nThe person asked: " + words)
    out = cloud.run_assistant(prompt, purpose="chat title", tier="fast", timeout=60, schema=TITLE_SCHEMA)
    raw = str((out or {}).get("result") or "")
    try:                      # Codex answers in the schema's shape: {"title": "..."}
        j = json.loads(raw)
        if isinstance(j, dict):
            raw = str(j.get("title") or "")
    except ValueError:
        pass
    title = " ".join(raw.split()).strip(" \"'.“”")[:60]
    return {"title": title or None}


def similar(db, uuid: str, limit: int = 300) -> dict:
    """More like this: nearest neighbours by picture (videos: by their moments), one per near-duplicate group,
    skipping the item's own group. Videos find videos, photos find photos."""
    t0 = time.time()
    lib = _library(db)
    i = lib.pos.get(uuid)
    if i is None:
        return {"uuids": [], "count": 0, "error": "not indexed yet"}
    q = lib.mat[i]
    same_kind = lib.kind == lib.kind[i]
    sim = lib.mat @ q
    if lib.kind[i] == 1 and lib.seg_mat is not None:
        # a video's moments vs every other video's moments: best moment-to-moment match
        mine = lib.seg_mat[lib.seg_item == i]
        if len(mine):
            ss = (lib.seg_mat @ mine.T).max(1)
            best = np.full(len(lib.ids), -np.inf)
            order = np.argsort(ss)
            best[lib.seg_item[order]] = ss[order]
            sim = np.where(np.isfinite(best), 0.5 * sim + 0.5 * best, sim)
    sim = np.where(same_kind, sim, -np.inf)
    sim[i] = -np.inf
    order = np.argsort(-sim)
    seen, out = {lib.dup[i]}, []
    for j in order:
        if not np.isfinite(sim[j]):
            break
        d = lib.dup[j]
        if d in seen and d >= 0:
            continue
        seen.add(d); out.append(lib.ids[j])
        if len(out) >= limit:
            break
    strong = int(sum(1 for j in order[:len(out)] if sim[j] >= 0.75))
    return {"uuids": out, "count": len(out), "strong": min(strong, len(out)), "seconds": round(time.time() - t0, 3)}


def best_videos(db, lens: str | None = None, prompt: str | None = None, days: int | None = None, limit: int = 600) -> dict:
    """Good videos first: the good-video score (quality, steadiness, beauty, Apple's video scores), optionally under
    a lens or your own words, and the second of each one's best moment."""
    from .searcheval.engine import rank
    from .suggest import LENSES
    t0 = time.time()
    lib = _library(db)
    plan = {"kind": "video", "quality": True}
    if days:
        plan["date_from"] = time.strftime("%Y-%m-%d", time.localtime(time.time() - days * 86400))
    if prompt:
        plan["text"] = prompt
    elif lens and lens != "everything" and lens in LENSES:
        plan["text"] = LENSES[lens]["like"][0] if LENSES[lens]["like"] else None
    r = rank(lib, plan, k=limit, captions=False)
    seek = dict(r.seek)
    for u, t in db.execute("SELECT uuid, peak_t FROM video_stats WHERE peak_t IS NOT NULL"):
        seek.setdefault(u, t)
    return {"uuids": r.ids, "count": len(r.ids), "strong": len(r.ids), "seek": {u: seek[u] for u in r.ids if u in seek},
            "seconds": round(time.time() - t0, 3)}


def living(db, action: str, **kw) -> dict:
    from . import living as L
    L.ensure_columns(db)
    if action == "create":
        rid = L.create_rule(db, kw["title"], kw["plan"], kw.get("album_local_id"))
        if kw.get("plan_id"):
            db.execute("UPDATE plans SET rule_id = ? WHERE id = ?", (rid, kw["plan_id"]))
        return {"rule": rid}
    if action == "set_album":
        db.execute("UPDATE rules SET album_local_id = ? WHERE id = ?", (kw["album_local_id"], kw["rule"]))
        return {"ok": True}
    if action == "refresh":
        lib = _library(db)
        if kw.get("rule"):
            return {"results": [L.refresh(db, lib, kw["rule"])]}
        return {"results": L.refresh_all(db, lib)}
    if action == "review":
        return L.record_review(db, kw["plan_id"], kw.get("kept", []), kw.get("rejected", []))
    if action == "reject":
        return L.reject(db, kw["uuids"], kw["context"])
    if action == "pause":
        db.execute("UPDATE rules SET status = ? WHERE id = ?", (kw.get("status", "paused"), kw["rule"]))
        return {"ok": True}
    if action == "like_album":
        return L.suggest_for_album(db, _library(db), kw["album_id"], kw["title"], kw.get("members"), kw.get("description"))
    if action == "refine":
        return L.refine(db, _library(db), kw["uuids"], kw["text"])
    if action == "album_filters":
        return L.album_filters(db, kw["album_id"], kw.get("add"), kw.get("remove_id"))
    if action == "snapshot_album":
        return L.snapshot_album(db, kw["album_id"], kw["title"], kw["members"])
    if action == "album_context":
        ctx = L.album_context(db, _library(db), kw["album_id"], kw.get("title"))
        lib = _library(db)
        ctx["suggestion"] = L.suggested_description(db, ctx, owner=lib.owner or "the owner", pet=lib.pet or "none")
        return ctx
    if action == "describe_album":
        return L.describe_album(db, kw["album_id"], kw["title"], kw["description"])
    if action == "next_pair":
        return L.next_pair(db)
    if action == "pick":
        return L.record_pair(db, kw["winner"], kw["loser"])
    if action == "approve_pair":
        return L.approve_pair(db, kw["uuids"])
    return {"error": f"unknown living action {action}"}


def query_server() -> None:
    """JSON lines on stdin -> JSON lines on stdout. {"id", "op": "search", ...search kwargs}."""
    db = connect()
    print(json.dumps({"ready": True}), flush=True)
    for line in sys.stdin:
        rid = None
        try:
            req = json.loads(line)
            rid, op = req.pop("id", None), req.pop("op", "search")
            if op == "search":
                res = instant_search(db, **req)
            elif op == "legacy_search":
                res = S.search(db, **req)
            elif op == "similar":
                res = similar(db, **req)
            elif op == "best_videos":
                res = best_videos(db, **req)
            elif op == "people":
                from . import people as P
                action = req.pop("action", "everyone")
                fn = {"everyone": P.everyone, "photos_of": P.photos_of, "candidates": P.candidates, "face_matches": P.face_matches}.get(action)
                res = fn(db, _library(db), **req) if fn else {"error": f"unknown people action {action}"}
            elif op == "suggest_albums":
                from . import albums
                pl = req.pop("planner", "local")
                res = albums.suggest(db, lib=_library(db), planner=_planner(pl) if pl != "off" and req.get("kind") == "prompt" else None, **req)
            elif op == "duplicates":
                from . import dupes
                action = req.pop("action", "find")
                res = getattr(dupes, action)(db, **req) if action in ("find", "dismiss", "forget") else {"error": "bad action"}
            elif op == "living":
                res = living(db, **req)
            elif op == "sets":
                from . import sets
                res = sets.handle(db, lambda: _library(db), **req)
            elif op == "reload":
                _invalidate(); _library(db); res = {"ok": True}
            elif op == "plan_search":
                res = plan_search(db, **req)
            elif op == "chat_title":
                res = chat_title(**req)
            elif op == "suggest":
                from .suggest import suggest
                res = suggest(db, **req)
            elif op == "warm":
                S.embed_text("warm up"); _library(db); res = {"ok": True}
            else:
                res = {"error": f"unknown op {op}"}
            print(json.dumps({"id": rid, **res}, ensure_ascii=False), flush=True)
        except Exception as e:  # keep serving
            # the caller waits on this id: answer it, or the app shows "Searching…" for good
            print(json.dumps({"id": rid, "error": str(e) or type(e).__name__}), flush=True)
