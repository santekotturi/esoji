"""How good is a look-alike list (taste.lookalike)? Grade it, and a random sample of other untagged photos with the
same label as a control, with the local vision model: "is this dog in the photo?". Local only.

    uv run python -m taste.searcheval.lookalike_check --name Biscuit --looks "a golden retriever"
"""
from __future__ import annotations

import argparse
import gc
import json
import os
import random

from ..index import connect
from .judge import THUMBS, export_thumbs, MODEL, parse
from .run import OUT

PROMPT = ("Is there {looks} in this photo? Answer with one digit only: "
          "2 = clearly yes, 1 = maybe or partly visible, 0 = no.")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True, help="the People name taste.lookalike ran for")
    ap.add_argument("--looks", required=True, help='what they look like, e.g. "a golden retriever"')
    ap.add_argument("--label", default="Dog")
    a = ap.parse_args()
    os.environ["HF_HUB_OFFLINE"] = "1"
    db = connect()
    v = db.execute("SELECT uuids FROM views WHERE title LIKE ? ORDER BY id DESC LIMIT 1", (f"{a.name}? Untagged%",)).fetchone()
    if not v:
        print("no look-alike view yet"); return
    picks = json.loads(v[0])
    pool = [r[0] for r in db.execute("SELECT uuid FROM assets WHERE is_screenshot = 0 AND labels LIKE ? "
                                     "AND (people IS NULL OR people NOT LIKE ?)", (f"%{a.label}%", f"%{a.name}%")) if r[0] not in set(picks)]
    random.seed(0)
    control = random.sample(pool, min(50, len(pool)))
    export_thumbs(set(picks) | set(control))

    import mlx.core as mx
    from mlx_vlm import apply_chat_template, generate, load
    from PIL import Image
    model, processor = load(MODEL)
    def grade(u):
        f = THUMBS / f"{u}.jpg"
        if not f.exists():
            return None
        prompt = apply_chat_template(processor, model.config, [{"role": "user", "content": PROMPT.format(looks=a.looks)}], num_images=1, enable_thinking=False)
        return parse(generate(model, processor, prompt, image=[Image.open(f).convert("RGB")], max_tokens=6, temperature=0.0, verbose=False).text)
    try:
        gp = [grade(u) for u in picks]
        gc_ = [grade(u) for u in control]
    finally:
        del model, processor; gc.collect(); mx.clear_cache()
    def share(gs, k=None):
        xs = [g for g in (gs[:k] if k else gs) if g is not None]
        return sum(g == 2 for g in xs) / max(len(xs), 1), sum(g >= 1 for g in xs) / max(len(xs), 1), len(xs)
    out = {"top25": share(gp, 25), "top50": share(gp, 50), "top150": share(gp), "control": share(gc_)}
    (OUT / "lookalike-check.json").write_text(json.dumps(out, indent=1))
    for k, (clear, any_, n) in out.items():
        print(f"{k:8s} clearly them {clear:.0%}, at least maybe {any_:.0%}  (n={n})")


if __name__ == "__main__":
    main()
