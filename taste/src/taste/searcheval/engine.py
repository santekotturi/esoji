"""One search engine every contender shares, so the eval compares how well each one *understands* a query.

A plan is a small JSON object a model (or a rule) writes from the user's words:
    text      what the photo should look like, matched visually by EmbeddingGemma 2
    avoid     what it should not look like: a phrase or a list (pushed down, not filtered; see AVOID_*)
    people    named people who must be in it (Photos People)
    labels    Apple scene/activity words that should be present (a boost, since Apple's vocabulary is narrow)
    places    place names that must match (Apple's place words)
    date_from / date_to   ISO dates, inclusive
    kind      "photo" | "video" | "screenshot" | null
    quality   true when the user asks for good / best / beautiful / frame-worthy
    sound     what a video should sound like ("people laughing"), matched against its audio
    words     the user's own content words, for word coverage (filled in by the app's search, not by planners)
    queries   other short ways to say what the photo looks like (the on-device planner's fan-out). Each is matched
              like `text`; a photo keeps its best match (max of z-scores, these weighted ALT_WEIGHT under `text`)
    like      photo ids to find more like (Rocchio: the mean of their vectors, blended with `text`; see LIKE_*)
    exclude   photo ids to leave out (a person removed exactly these)
    within    photo ids to rank among only (refining a set that has no plan of its own), kept in this order when
              nothing else ranks them

Ranking (rank()), after the filters:
    meaning   z-scored similarity of the picture to `text` (for videos: their best 3-second moment)
    captions  z-scored similarity of the photo's caption to `text`, when captioned
    coverage  share of the query's words found in Apple's labels, captions, text in the image, places and people,
              to the power 1.5 (DigUp's fusion; beat reciprocal-rank fusion there, 0.88 vs 0.73 right-first)
    labels    +0.8 when Apple's own words match the plan's labels
    avoid     a hinge: only photos clearly more like the avoided thing than usual (z > AVOID_TAU) lose points, and
              ones that clearly show it aren't strong matches; everything else keeps its score and order
    quality   keeper score and photo quality (photos; quality.py: Vision's score, else Photos'), the good-video score
              (videos). The keeper counts only as far as there are hearts to learn from (quality.strength); receipts,
              documents and other utility photos go to the bottom and are never strong matches for "the best"
Strong matches are the ones that stand out from the rest (fused z >= gate and >= half the top score);
everything after them is "weaker matches". An empty strong set is an honest "nothing found".
"""
from __future__ import annotations

import re
import sqlite3
import time
from collections import defaultdict
from dataclasses import dataclass, field
from functools import lru_cache
from datetime import datetime

import numpy as np

from ..index import load_vectors
from ..search import embed_text

# ---- words ------------------------------------------------------------------------------------

STOP = set("""a an the and or of in on at to for with without from by into onto over under near is are was were be
been my me i we us our you your his her their its it this that these those some any all photo photos picture pictures
pic pics image images shot shots video videos clip clips show find of no not one where when what who which like
just very really get got have has had do does did""".split())


def stem(w: str) -> str:
    w = w.lower().strip("'")
    if w.endswith("'s"):
        w = w[:-2]
    if len(w) > 4 and w.endswith("ies"):
        return w[:-3] + "y"
    if len(w) > 3 and w.endswith("es") and w[-3] in "sxz":
        return w[:-2]
    if len(w) > 3 and w.endswith("s") and not w.endswith("ss"):
        return w[:-1]
    return w


def tokens(text: str | None) -> list[str]:
    return [stem(t) for t in re.findall(r"[\w']+", (text or "").lower()) if len(t) > 1]


def content_words(text: str | None) -> list[str]:
    return list(dict.fromkeys(t for t in tokens(text) if t not in STOP))


def _z(x: np.ndarray) -> np.ndarray:
    x = np.asarray(x, dtype=np.float64)
    ok = np.isfinite(x)
    if not ok.any():
        return np.zeros_like(x)
    x = np.where(ok, x, np.median(x[ok]))
    return (x - x.mean()) / (x.std() + 1e-9)


def _fts(words: list[str] | str) -> str:
    if isinstance(words, str):
        words = [words]
    toks = []
    for w in words:
        toks += [t for t in re.findall(r"[\w']+", (w or "").lower()) if len(t) > 1]
    return " OR ".join(f'"{t}"*' for t in dict.fromkeys(toks))


def _ts(d: str | None, end: bool = False) -> float | None:
    if not d:
        return None
    try:
        t = datetime.fromisoformat(d[:10])
    except ValueError:
        return None
    if end:
        t = t.replace(hour=23, minute=59, second=59)
    return t.timestamp()


def _f16(blob: bytes) -> np.ndarray:
    return np.frombuffer(blob, dtype=np.float16).astype(np.float32)


@dataclass
class Library:
    """Everything searchable, loaded once: ids, vectors and the metadata the engine filters on."""
    db: sqlite3.Connection
    ids: list[str] = field(default_factory=list)
    mat: np.ndarray | None = None
    created: np.ndarray | None = None
    kind: np.ndarray | None = None
    people: list[str] = field(default_factory=list)
    places: list[str] = field(default_factory=list)
    keeper: np.ndarray | None = None
    quality: np.ndarray | None = None      # standardised photo quality (quality.combined)
    utility: np.ndarray | None = None      # receipts, documents, whiteboards (Vision)
    keeper_strength: float = 1.0           # 0..1, how far the keeper score can be trusted (quality.strength)
    favorite: np.ndarray | None = None
    video_score: np.ndarray | None = None  # good-video score (z), NaN for photos and unscored videos
    dup: np.ndarray | None = None
    pos: dict[str, int] = field(default_factory=dict)
    cap: np.ndarray | None = None          # caption text embeddings, aligned with ids
    has_cap: np.ndarray | None = None
    postings: dict[str, np.ndarray] = field(default_factory=dict)   # word -> item positions (labels, captions, ocr, places, people)
    # moments inside videos
    seg_mat: np.ndarray | None = None      # [S,768] frame segments
    seg_item: np.ndarray | None = None     # item position of each segment
    seg_t: np.ndarray | None = None        # start second
    aud_mat: np.ndarray | None = None
    aud_item: np.ndarray | None = None
    aud_t: np.ndarray | None = None
    # text-only items: screenshots (no picture embedding), searchable by the text in them
    shots: list[str] = field(default_factory=list)
    shot_created: np.ndarray | None = None
    shot_postings: dict[str, np.ndarray] = field(default_factory=dict)
    # names the quick understanding step can recognise
    place_names: dict[str, int] = field(default_factory=dict)   # lowercased place name -> photo count
    person_names: dict[str, int] = field(default_factory=dict)
    generic_sim: np.ndarray | None = None  # every item's similarity to a generic "a photo" (cached)
    owner: str | None = None
    pet: str | None = None
    loaded_at: float = 0.0

    @classmethod
    def load(cls, db: sqlite3.Connection, since: float | None = None) -> "Library":
        """since: only items taken after this unix time (the recent-library eval, where captions exist)."""
        t0 = time.perf_counter()
        from .. import quality as Q
        rows = db.execute("SELECT uuid, created, kind, people, places, labels, taste, aesthetic, vision_aesthetic, utility, "
                          "favorite, dup_group FROM assets "
                          "WHERE is_screenshot = 0 AND created >= ?", (since or 0,)).fetchall()
        meta = {r["uuid"]: r for r in rows}
        ids, mat = load_vectors(db, list(meta))
        lib = cls(db=db, ids=ids, mat=mat)
        lib.pos = {u: i for i, u in enumerate(ids)}
        g = lambda k, d=np.nan: np.array([meta[u][k] if meta[u][k] is not None else d for u in ids], dtype=np.float64)
        lib.created, lib.kind, lib.keeper, lib.favorite = g("created", 0), g("kind", 0), g("taste"), g("favorite", 0)
        lib.quality = Q.combined(g("vision_aesthetic"), g("aesthetic"))
        lib.utility = g("utility", 0) > 0
        pairs = db.execute("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'pairs'").fetchone()[0]
        pairs = db.execute("SELECT COUNT(*) FROM pairs").fetchone()[0] if pairs else 0
        lib.keeper_strength = Q.strength(int(((lib.favorite > 0) & (lib.kind == 0)).sum()), pairs)
        lib.dup = g("dup_group", -1)
        lib.people = [meta[u]["people"] or "" for u in ids]
        lib.places = [meta[u]["places"] or "" for u in ids]
        tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}

        caps, ocr = {}, {}
        if "captions" in tables:
            lib.has_cap = np.zeros(len(ids), dtype=bool)
            lib.cap = np.zeros_like(mat)
            for u, vec, text in db.execute("SELECT uuid, vec, caption FROM captions"):
                caps[u] = text
                i = lib.pos.get(u)
                if i is not None and vec is not None:
                    lib.cap[i] = _f16(vec); lib.has_cap[i] = True
        if "ocr" in tables:
            ocr = {u: t for u, t in db.execute("SELECT uuid, text FROM ocr WHERE text != ''")}

        # word postings for coverage
        post = defaultdict(list)
        for i, u in enumerate(ids):
            r = meta[u]
            words = set(tokens(r["labels"])) | set(tokens(caps.get(u))) | set(tokens(ocr.get(u)))
            words |= set(tokens((r["places"] or "").replace("|", " "))) | set(tokens((r["people"] or "").replace("|", " ")))
            for w in words:
                post[w].append(i)
        lib.postings = {w: np.array(v, dtype=np.int64) for w, v in post.items()}

        # screenshots: findable by their text only
        srows = db.execute("SELECT uuid, created FROM assets WHERE is_screenshot = 1 AND created >= ?", (since or 0,)).fetchall()
        sp = defaultdict(list)
        for u, c in srows:
            if u in ocr:
                j = len(lib.shots)
                lib.shots.append(u)
                for w in set(tokens(ocr[u])):
                    sp[w].append(j)
        lib.shot_created = np.array([c for u, c in srows if u in ocr], dtype=np.float64)
        lib.shot_postings = {w: np.array(v, dtype=np.int64) for w, v in sp.items()}

        # good-video scores
        lib.video_score = np.full(len(ids), np.nan)
        if "video_stats" in tables:
            for u, s in db.execute("SELECT uuid, score FROM video_stats WHERE score IS NOT NULL"):
                if (i := lib.pos.get(u)) is not None:
                    lib.video_score[i] = s

        # moments inside videos
        if "segments" in tables:
            for kind, attr in (("frames", "seg"), ("audio", "aud")):
                srows = [r for r in db.execute("SELECT uuid, t0, vec FROM segments WHERE kind = ? ORDER BY uuid, t0", (kind,))
                         if r[0] in lib.pos]
                if srows:
                    setattr(lib, f"{attr}_mat", np.frombuffer(b"".join(r[2] for r in srows), dtype=np.float16)
                            .reshape(len(srows), -1).astype(np.float32))
                    setattr(lib, f"{attr}_item", np.array([lib.pos[r[0]] for r in srows], dtype=np.int64))
                    setattr(lib, f"{attr}_t", np.array([r[1] for r in srows], dtype=np.float64))

        # names for the quick understanding step
        pc, nc, dogs = defaultdict(int), defaultdict(int), defaultdict(int)
        for u in ids:
            r = meta[u]
            for p in (r["places"] or "").split("|"):
                if p:
                    pc[p.lower()] += 1
            for p in (r["people"] or "").split("|"):
                if p:
                    nc[p] += 1
                    if " dog " in f" {(r['labels'] or '').lower()} " or "canine" in (r["labels"] or "").lower():
                        dogs[p] += 1
        lib.place_names = dict(pc)
        lib.person_names = dict(nc)
        pets = [p for p, n in nc.items() if n >= 20 and dogs[p] / n > 0.3]
        lib.pet = max(pets, key=lambda p: nc[p]) if pets else None
        humans = [p for p in nc if p not in pets]
        lib.owner = max(humans, key=lambda p: nc[p]) if humans else None
        lib.loaded_at = time.perf_counter() - t0
        return lib

    def fts_hits(self, column: str, words) -> set[str]:
        q = _fts(words)
        if not q:
            return set()
        return {r[0] for r in self.db.execute(f"SELECT uuid FROM assets_fts WHERE {column} MATCH ?", (q,)).fetchall()}

    def coverage(self, words: list[str], prefix_last: bool = False, shots: bool = False) -> np.ndarray:
        """Share of `words` each item contains (0..1). prefix_last: the last word may be half-typed."""
        post = self.shot_postings if shots else self.postings
        n = len(self.shots) if shots else len(self.ids)
        cov = np.zeros(n)
        if not words:
            return cov
        for k, w in enumerate(words):
            hit = np.zeros(n, dtype=bool)
            if w in post:
                hit[post[w]] = True
            if prefix_last and k == len(words) - 1 and len(w) >= 2:
                for v, p in post.items():
                    if v.startswith(w) and v != w:
                        hit[p] = True
            cov += hit
        return cov / len(words)

    def place_mask(self, names: list[str]) -> np.ndarray:
        """Items with one of the names among their place words, as whole words (case-insensitive): "San Francisco"
        matches "San Francisco" and "South San Francisco", never "Santa Cruz"."""
        pats = [whole(n) for n in names if n and n.strip()]
        return np.array([any(p.search(pl) for p in pats) for pl in self.places], dtype=bool)


def whole(name: str) -> re.Pattern:
    """A place or name as whole words, case-insensitive (no prefix matches)."""
    return re.compile(r"(?<![\w])" + re.escape(name.strip().lower()) + r"(?![\w])", re.IGNORECASE)


def normalize(plan: dict) -> dict:
    """Models bend the format (lists for strings, strings for lists, "null"). Coerce every field."""
    def text(v):
        if isinstance(v, list):
            v = ", ".join(str(x) for x in v if x)
        v = str(v).strip() if v is not None else ""
        return None if v.lower() in ("", "null", "none") else v
    def lst(v):
        if v is None:
            return []
        if isinstance(v, str):
            v = [v] if v.strip() and v.strip().lower() not in ("null", "none") else []
        return [str(x).strip() for x in v if x and str(x).strip()]
    q = plan.get("quality")
    a = plan.get("avoid")
    given = lst(plan.get("avoids"))
    joined = ", ".join(given)        # a saved plan's "avoid" is its "avoids" joined: not one more thing to avoid
    from_a = lst(a) if isinstance(a, list) else ([] if given and text(a) == joined else [text(a)])
    avoids = list(dict.fromkeys(x for x in from_a + given if x))
    return {"text": text(plan.get("text")), "avoid": ", ".join(avoids) or None, "avoids": avoids,
            "people": lst(plan.get("people")),
            "not_people": lst(plan.get("not_people")),
            "labels": lst(plan.get("labels")), "places": lst(plan.get("places")),
            "date_from": text(plan.get("date_from")), "date_to": text(plan.get("date_to")),
            "kind": text(plan.get("kind")), "quality": q is True or str(q).lower() == "true",
            "sound": text(plan.get("sound")), "words": lst(plan.get("words")), "gate_text": text(plan.get("gate_text")),
            "queries": _alternates(lst(plan.get("queries")), text(plan.get("text"))),
            "like": lst(plan.get("like")), "exclude": lst(plan.get("exclude")), "within": lst(plan.get("within")),
            "favorite": plan.get("favorite") is True, "nobody": plan.get("nobody") is True,
            "not_places": lst(plan.get("not_places"))}


MAX_ALTERNATES = 4      # besides `text`; more costs an embedding each and drifts from what was asked
ALT_WEIGHT = 0.9        # an alternative phrasing counts a little less than the main one


def _alternates(queries: list[str], main: str | None) -> list[str]:
    """Distinct alternatives in the planner's order, without the main text, capped (plans from before fan-out: [])."""
    seen = {(main or "").lower()}
    out = []
    for q in queries:
        if q.lower() not in seen:
            seen.add(q.lower())
            out.append(q)
    return out[:MAX_ALTERNATES]


def merge(quick: dict, planned: dict | None, query: str) -> dict:
    """A planner's plan, kept honest by the quick understanding of the user's own words:
    word coverage and the strong-match bar use what the user typed (a planner's long rewrite clears any bar),
    the library's exact People and place names fill gaps, and only the user can ask for screenshots."""
    plan = normalize(planned or {"text": query})
    if not plan.get("text") and not plan.get("labels") and not plan.get("people") and not plan.get("places"):
        plan["text"] = query
    plan["words"] = quick.get("words") or []
    plan["gate_text"] = quick.get("text") or query
    for k in ("people", "places"):
        if quick.get(k) and not plan.get(k):
            plan[k] = quick[k]
    if plan.get("kind") == "screenshot" and quick.get("kind") != "screenshot":
        plan["kind"] = None
    if quick.get("kind") == "screenshot":
        plan["kind"] = "screenshot"
    return plan


# Tuned on the eval (reports/search-eval); see docs/roadmap.md.
COVERAGE_WEIGHT = 1.0
CAPTION_BLEND = 0.4     # share of a captioned photo's meaning score that comes from its caption
LABEL_WEIGHT = 0.8
SOUND_WEIGHT = 1.0
# Strong match: the picture is clearly closer to the request than to a generic "a photo" (MARGIN_GATE), or at least
# half of the query's words are in the photo's labels, caption or text. Measured 2026-10-31 on 24 queries:
# requests with no true match ("an elephant", "the Eiffel Tower") top out at a margin of 0.06-0.10, real ones reach
# 0.12-0.18. DigUp's per-query z >= 2 doesn't transfer: in a photo library ~2% of photos always clear it.
MARGIN_GATE = 0.10
STRONG_FIRST = True      # list strong matches before weaker ones (False: pure score order; strong is then just a count)
# Avoid ("no vans", "less like the cars"): a hinge on the z-scored similarity to the avoided thing. Photos at most
# AVOID_TAU standard deviations above the usual lose nothing (a plain subtraction lifted everything unlike the avoided
# thing and shuffled the order); beyond it they lose AVOID_WEIGHT per deviation. Ones that clearly show it (the same
# margin over "a photo" as a strong match) also leave the strong group: pushed down, never deleted (recall first).
# "Clearly shows it": over the strong-match margin, or far above the usual (AVOID_CLEAR_Z) and at least a little closer
# to it than to "a photo" (short words like "vans" reach a margin of only ~0.05 even on true matches; measured on the
# synthetic chat index 2026-11-14, where unrelated photos sit below 0).
AVOID_TAU = 1.0
AVOID_WEIGHT = 1.5
AVOID_CLEAR_Z = 2.0
AVOID_MARGIN = 0.03
# More like these: the mean vector of the chosen photos, z-scored, makes up LIKE_WEIGHT of the meaning score
# (the rest is `text`, when there is one). A photo at least as close to that mean as the chosen ones are (and
# LIKE_GATE deviations above the usual) is a strong match.
LIKE_WEIGHT = 0.65
LIKE_GATE = 1.0
COVERAGE_GATE = 0.66     # share of words for 3+ word queries; 1- and 2-word queries need every word
GENERIC = ["a photo", "a picture", "an everyday snapshot", "an image"]
_generic_vec = None


def generic_vec() -> np.ndarray:
    global _generic_vec
    if _generic_vec is None:
        _generic_vec = np.mean([embed_text(t) for t in GENERIC], 0)
    return _generic_vec


@dataclass
class Ranked:
    ids: list[str]
    strong: int                          # how many of ids (from the top) are strong matches
    seek: dict[str, float]               # video uuid -> second of its best moment
    total: int                           # items that passed the filters
    scores: list[float] = field(default_factory=list)
    avoided: int = 0                     # items that clearly look like `avoid`, moved below the strong matches
    unmatched_places: list[str] = field(default_factory=list)   # places no photo has (that filter was skipped)


@lru_cache(maxsize=512)
def _name_pattern(name: str) -> re.Pattern:
    return re.compile(r"(?<!\w)" + re.escape(name.strip().lower()) + r"(?!\w)")


def named(name: str, people: str | None) -> bool:
    """This name is one of the people in a photo ("A Name|Another Name"): the whole name or whole words of it, so
    "Dan" finds "Dan Example" and never "Jordan"."""
    return bool(name and name.strip() and people and _name_pattern(name).search(people.lower()))


def rank(lib: Library, plan: dict, k: int = 600, captions: bool = True, prefix_last: bool = False) -> Ranked:
    """Filters (people, places, dates, kind), then the fused ranking described at the top of this file."""
    plan = normalize(plan)
    if plan.get("kind") == "screenshot":
        return _rank_shots(lib, plan, k, prefix_last)
    n = len(lib.ids)
    mask = np.ones(n, dtype=bool)
    filtered = False
    for name in plan.get("people") or []:
        mask &= np.array([named(name, p) for p in lib.people], dtype=bool); filtered = True
    for name in plan.get("not_people") or []:
        mask &= np.array([not named(name, p) for p in lib.people], dtype=bool)
    if (t := _ts(plan.get("date_from"))) is not None:
        mask &= lib.created >= t; filtered = True
    if (t := _ts(plan.get("date_to"), end=True)) is not None:
        mask &= lib.created <= t; filtered = True
    if plan.get("kind") in ("photo", "video"):
        mask &= lib.kind == (0 if plan["kind"] == "photo" else 1)
    if plan.get("favorite"):
        mask &= lib.favorite > 0; filtered = True
    if plan.get("nobody"):
        mask &= np.array([not p for p in lib.people], dtype=bool)
    if plan.get("not_places"):
        mask &= ~lib.place_mask(resolve_places(lib, plan["not_places"]))
    if plan.get("exclude"):
        gone = set(plan["exclude"])
        mask &= np.array([u not in gone for u in lib.ids], dtype=bool)
    within_pos = None
    if plan.get("within"):
        within_pos = {u: i for i, u in enumerate(plan["within"])}
        mask &= np.array([u in within_pos for u in lib.ids], dtype=bool); filtered = True
    unmatched = []
    if plan.get("places"):
        pm = lib.place_mask(resolve_places(lib, plan["places"]))
        if (mask & pm).any():            # a place the index doesn't know shouldn't empty the result
            mask &= pm; filtered = True
        else:
            unmatched = list(plan["places"])
    idx = np.flatnonzero(mask)
    if len(idx) == 0:
        return Ranked([], 0, {}, 0, unmatched_places=unmatched)

    score = np.zeros(len(idx))
    seek: dict[str, float] = {}
    has_signal = False
    strong_mask = np.zeros(len(idx), dtype=bool)
    if lib.generic_sim is None and (plan.get("text") or plan.get("avoids")):
        lib.generic_sim = lib.mat @ generic_vec()
    if plan.get("text"):
        has_signal = True
        zi, sim, seek = _meaning(lib, idx, embed_text(plan["text"]), captions)
        gsim = sim if not plan.get("gate_text") else lib.mat[idx] @ embed_text(plan["gate_text"])
        strong_mask |= (gsim - lib.generic_sim[idx]) >= MARGIN_GATE
        # fan-out: each alternative phrasing can lift the photos it matches best, and a photo one of them clearly
        # matches is a strong match too (the union; videos seek to the main text's moment). Alternatives are short,
        # so the bar means the same as for the typed words.
        for alt in plan.get("queries") or []:
            za, asim, _ = _meaning(lib, idx, embed_text(alt), captions)
            zi = np.maximum(zi, ALT_WEIGHT * za)
            strong_mask |= (asim - lib.generic_sim[idx]) >= MARGIN_GATE
    liked = [lib.pos[u] for u in plan.get("like") or [] if u in lib.pos]
    if liked:
        # Rocchio: the mean of the chosen photos' vectors stands for "like these"
        c = lib.mat[liked].mean(0)
        c = c / (np.linalg.norm(c) + 1e-9)
        sl = lib.mat[idx] @ c
        zl = _z(sl)
        zi = (1 - LIKE_WEIGHT) * zi + LIKE_WEIGHT * zl if plan.get("text") else zl
        bar = float((lib.mat[liked] @ c).min())
        strong_mask |= ((sl >= bar) & (zl >= LIKE_GATE)) | np.isin(idx, liked)
        has_signal = True
    if plan.get("text") or liked:
        score += zi
    words = plan.get("words") or content_words(plan.get("text"))
    if words and not liked:
        has_signal = True
        cov = lib.coverage(words, prefix_last=prefix_last)[idx]
        strong_mask |= cov >= (COVERAGE_GATE if len(words) >= 3 else 0.999)
        score += COVERAGE_WEIGHT * cov ** 1.5 * (3.0 if not plan.get("text") else 1.0)
    if plan.get("sound") and lib.aud_mat is not None:
        has_signal = True
        sq = embed_text(plan["sound"])
        sa = lib.aud_mat @ sq
        best = np.full(n, -np.inf); best_t = np.zeros(n)
        order = np.argsort(sa)
        best[lib.aud_item[order]] = sa[order]; best_t[lib.aud_item[order]] = lib.aud_t[order]
        bi = best[idx]
        zs = np.where(np.isfinite(bi), _z(np.where(np.isfinite(bi), bi, np.nan)), -1.0)
        score += SOUND_WEIGHT * zs
        strong_mask |= zs > 2.5
        for j in np.flatnonzero(np.isfinite(bi) & (zs > 1.5)):
            seek[lib.ids[idx[j]]] = float(best_t[idx[j]])
    clear_avoid = np.zeros(len(idx), dtype=bool)
    for a in plan.get("avoids") or []:
        asim = lib.mat[idx] @ embed_text(a)
        za = _z(asim)
        score -= AVOID_WEIGHT * np.maximum(0.0, za - AVOID_TAU)
        margin = asim - lib.generic_sim[idx]
        clear_avoid |= (za > AVOID_TAU) & ((margin >= MARGIN_GATE) | ((za >= AVOID_CLEAR_Z) & (margin >= AVOID_MARGIN)))
    if plan.get("labels"):
        has_signal = True
        hits = lib.fts_hits("labels", plan["labels"])
        score += LABEL_WEIGHT * np.array([lib.ids[i] in hits for i in idx], dtype=np.float64)
    not_best = np.zeros(len(idx), dtype=bool)
    if plan.get("quality"):
        has_signal = True
        vids = lib.kind[idx] == 1
        good = np.where(vids, lib.video_score[idx], np.nan)
        if plan.get("kind") == "video":
            score += 1.2 * _z(good)
        else:
            # many hearts: 0.8 keeper + 0.4 quality; few: quality takes over what the keeper can't carry yet
            s = lib.keeper_strength if np.isfinite(lib.keeper[idx]).any() else 0.0
            score += 0.8 * s * _z(lib.keeper[idx]) + (0.4 + 0.4 * (1 - s)) * _z(lib.quality[idx])
            if lib.utility is not None:            # a receipt is never one of "the best"
                not_best = lib.utility[idx].astype(bool)
                score -= 2.0 * not_best
    if not has_signal and within_pos is not None:
        score -= np.array([within_pos[lib.ids[i]] for i in idx], dtype=np.float64) / max(len(within_pos), 1)   # as it was
    elif not has_signal:
        score += lib.created[idx] / 1e10   # nothing to rank by: newest first
    # strong matches first (each group in score order), then the weaker ones
    if not has_signal or (not plan.get("text") and not words and not plan.get("sound") and not liked):
        strong_mask[:] = True        # a pure filter or "best of" ("Yosemite last summer", "my best photos"): everything fits
    strong_mask &= ~clear_avoid      # what clearly shows the avoided thing goes below the strong matches
    strong_mask &= ~not_best
    o = np.lexsort((-score, ~strong_mask)) if STRONG_FIRST else np.argsort(-score)
    order = idx[o]
    s_sorted = score[o]
    strong = int(strong_mask.sum())

    out = [lib.ids[i] for i in order[:k]]
    # screenshots whose text contains every word of the query join the strong matches
    if words and lib.shots and not filtered and plan.get("kind") != "photo" and plan.get("kind") != "video":
        sc = lib.coverage(words, prefix_last=prefix_last, shots=True)
        full = np.flatnonzero(sc >= 0.999)
        if len(full) and len(words) >= 1:
            full = full[np.argsort(-lib.shot_created[full])][:50]
            extra = [lib.shots[j] for j in full]
            out = out[:strong] + extra + out[strong:]
            strong += len(extra)
            out = out[:k]
    return Ranked(out, min(strong, len(out)), {u: seek[u] for u in out if u in seek}, int(len(idx)),
                  [float(x) for x in s_sorted[:k]], int(clear_avoid.sum()), unmatched)


def _meaning(lib: Library, idx: np.ndarray, q: np.ndarray, captions: bool) -> tuple[np.ndarray, np.ndarray, dict[str, float]]:
    """How well each of the items `idx` looks like the text vector q: z-scored picture similarity (a video as well as
    its best moment), blended with its caption's. Returns (z, raw similarity, video uuid -> second of that moment)."""
    n = len(lib.ids)
    seek: dict[str, float] = {}
    sim = lib.mat[idx] @ q
    if lib.seg_mat is not None:
        # a video matches as well as its best moment
        ss = lib.seg_mat @ q
        best = np.full(n, -np.inf); best_t = np.zeros(n)
        order = np.argsort(ss)                      # ascending, so the max wins on assignment
        best[lib.seg_item[order]] = ss[order]
        best_t[lib.seg_item[order]] = lib.seg_t[order]
        bi = best[idx]
        sim = np.where(np.isfinite(bi), np.maximum(sim, bi), sim)
        for j in np.flatnonzero(np.isfinite(bi)):
            seek[lib.ids[idx[j]]] = float(best_t[idx[j]])
    zi = _z(sim)
    if captions and lib.cap is not None and lib.has_cap[idx].sum() >= 50:
        # The caption is text, so compare text with text. Blend it into the picture score rather than adding a
        # bonus: only part of the library has captions (the last 6 months so far), and a bonus lifted every
        # captioned photo above better uncaptioned ones (eval 2026-10-31: 0.82 -> 0.72 on the whole library).
        hc = lib.has_cap[idx]
        zc = np.zeros(len(idx))
        zc[hc] = _z(lib.cap[idx][hc] @ q)
        zi = np.where(hc, (1 - CAPTION_BLEND) * zi + CAPTION_BLEND * zc, zi)
    return zi, sim, seek


def _rank_shots(lib: Library, plan: dict, k: int, prefix_last: bool) -> Ranked:
    words = plan.get("words") or content_words(plan.get("text"))
    if not lib.shots:
        return Ranked([], 0, {}, 0)
    cov = lib.coverage(words, prefix_last=prefix_last, shots=True) if words else np.zeros(len(lib.shots))
    created = lib.shot_created
    m = np.ones(len(lib.shots), dtype=bool)
    if (t := _ts(plan.get("date_from"))) is not None:
        m &= created >= t
    if (t := _ts(plan.get("date_to"), end=True)) is not None:
        m &= created <= t
    idx = np.flatnonzero(m & ((cov > 0) if words else True))
    idx = idx[np.lexsort((-created[idx], -cov[idx]))]
    out = [lib.shots[j] for j in idx[:k]]
    strong = int((cov[idx[:k]] >= 0.999).sum()) if words else len(out)
    return Ranked(out, strong, {}, len(idx))


def resolve_places(lib: Library, names: list[str]) -> list[str]:
    """Map what the user wrote to the library's own place words: "Yosemite" -> "yosemite" (Yosemite National Park, ...).
    Unknown names fall back to the closest known place name."""
    import difflib
    out = []
    known = lib.place_names
    for n in names:
        nl = n.lower().strip()
        if not nl:
            continue
        w = whole(nl)
        if any(w.search(p) for p in known):
            out.append(nl); continue
        close = difflib.get_close_matches(nl, list(known), n=2, cutoff=0.8)
        out += close or [nl]
    return out


def run_plan(lib: Library, plan: dict, k: int = 50, captions: bool = False) -> list[str]:
    """The eval's entry point: ranked ids only."""
    return rank(lib, plan, k, captions=captions).ids


# --- Contenders that need no language model ---------------------------------------------------

def labels_only(lib: Library, q: str, k: int = 50) -> list[str]:
    """Apple's own words: scene labels, places and people, ranked by full-text relevance. Roughly Photos' search."""
    fq = _fts(q)
    if not fq:
        return []
    rows = lib.db.execute("SELECT uuid FROM assets_fts WHERE assets_fts MATCH ? ORDER BY bm25(assets_fts) LIMIT ?", (fq, k * 3)).fetchall()
    return [r[0] for r in rows if r[0] in lib.pos][:k]


def gemma_only(lib: Library, q: str, k: int = 50, captions: bool = False) -> list[str]:
    return rank(lib, {"text": q, "words": ["__none__"]}, k, captions=captions).ids


def instant(lib: Library, q: str, k: int = 50, captions: bool = True) -> list[str]:
    """The app's instant search: quick understanding (no language model) + the full ranking."""
    from .understand import quick_plan
    return rank(lib, quick_plan(lib, q), k, captions=captions).ids


def timed(fn, *a, **kw):
    t0 = time.perf_counter()
    out = fn(*a, **kw)
    return out, time.perf_counter() - t0
