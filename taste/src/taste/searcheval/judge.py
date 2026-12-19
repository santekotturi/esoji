"""Grade search results with a local vision model (MiniCPM-V 4.7, MLX). Photos never leave this Mac.

Pooling (as in TREC): for each query, the top DEPTH results of every contender are graded once:
2 = clearly matches the request, 1 = partly, 0 = no. Grades are cached in reports/search-eval/grades.json,
so the run can be stopped and resumed, and new contenders only add the photos nobody returned before.

    uv run --extra eval python -m taste.searcheval.judge
"""
from __future__ import annotations

import gc
import json
import os
import re
import subprocess
import time
from pathlib import Path

from .planners import ROOT
from .run import OUT, QUERIES, runs_dir
from ..index import private_dir

DEPTH = 20
THUMBS = private_dir("eval") / "thumbs"
GRADES = OUT / "grades.json"
MODEL = "mlx-community/MiniCPM-V-4.7-35B-A3B-4bit"
PROBE = ROOT / "build" / "LibraryProbe.app"

# Optional, from your shell: who's who, e.g. "'me' is the owner, who wears glasses; Biscuit is the dog".
HINT = (f"(In this library: {h}.)\n" if (h := os.environ.get("ESOJI_LIBRARY_HINT", "").strip()) else "")
PROMPT = """You are grading a photo search. The person searched their own photo library for: "{q}"
{hint}Does this photo fit that search? Answer with one digit only:
2 = clearly fits, 1 = partly fits, 0 = does not fit."""


def pool() -> dict[str, set[str]]:
    out: dict[str, set[str]] = {q["id"]: set() for q in QUERIES}
    for f in sorted(runs_dir().glob("*.json")):
        for r in json.loads(f.read_text())["results"]:
            out.setdefault(r["id"], set()).update(r["uuids"][:DEPTH])
    return out


def export_thumbs(uuids: set[str]) -> None:
    """Thumbnails through the signed probe app (it has Photos access). Local files only."""
    THUMBS.mkdir(parents=True, exist_ok=True)
    need = sorted(u for u in uuids if not (THUMBS / f"{u}.jpg").exists())
    if not need:
        return
    lst = THUMBS.parent / "need.txt"
    lst.write_text("\n".join(need) + "\n")
    subprocess.run(["open", "-W", "-n", str(PROBE), "--args", "--out", str(THUMBS.parent),
                    "--export-thumbs", str(THUMBS), "--uuids", str(lst)], check=True)
    print(f"thumbnails: {sum((THUMBS / f'{u}.jpg').exists() for u in need)}/{len(need)} exported", flush=True)


def parse(text: str) -> int | None:
    text = re.sub(r"<think>.*?</think>", "", text or "", flags=re.S)
    m = re.search(r"[012]", text)
    return int(m.group(0)) if m else None


def main():
    os.environ["HF_HUB_OFFLINE"] = "1"
    import mlx.core as mx
    from mlx_vlm import apply_chat_template, generate, load
    from PIL import Image

    grades = json.loads(GRADES.read_text()) if GRADES.exists() else {}
    p = pool()
    export_thumbs(set().union(*p.values()))
    todo = [(q, u) for q in QUERIES for u in sorted(p[q["id"]])
            if f"{q['id']}|{u}" not in grades and (THUMBS / f"{u}.jpg").exists()]
    print(f"grading {len(todo)} (query, photo) pairs; {len(grades)} already graded", flush=True)
    if not todo:
        return
    model, processor = load(MODEL)
    t0, done = time.perf_counter(), 0
    try:
        for q, u in todo:
            msgs = [{"role": "user", "content": PROMPT.format(q=q["q"], hint=HINT)}]
            prompt = apply_chat_template(processor, model.config, msgs, num_images=1, enable_thinking=False)
            img = Image.open(THUMBS / f"{u}.jpg").convert("RGB")
            try:
                text = generate(model, processor, prompt, image=[img], max_tokens=8, temperature=0.0, verbose=False).text
            except Exception as e:  # noqa: BLE001 - one bad image must not end the run
                text = f"ERROR {e}"
            grades[f"{q['id']}|{u}"] = parse(text)
            done += 1
            if done % 50 == 0:
                GRADES.write_text(json.dumps(grades))
                rate = (time.perf_counter() - t0) / done
                print(f"  {done}/{len(todo)}  {rate:.2f}s each, ~{rate * (len(todo) - done) / 60:.0f} min left", flush=True)
    finally:
        GRADES.write_text(json.dumps(grades))
        del model, processor
        gc.collect()
        mx.clear_cache()
    print(f"graded {done} in {(time.perf_counter() - t0) / 60:.1f} min", flush=True)


if __name__ == "__main__":
    main()
