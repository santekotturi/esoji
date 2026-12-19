"""EmbeddingGemma 2 image embeddings for exported thumbnails (cache/thumbs/<uuid>.jpg)."""
from __future__ import annotations

import time
from pathlib import Path

import numpy as np

MODEL_ID = "google/embeddinggemma-2"
# The exact model files esoji was tested with (a Hugging Face commit). A new revision is a reviewed change here,
# never something a first run picks up on its own.
MODEL_REVISION = "914f7f89142e33e77833254d9c9b90c3cef7303b"


def load_model():
    import torch
    from sentence_transformers import SentenceTransformer

    device = "mps" if torch.backends.mps.is_available() else "cpu"
    kw = dict(device=device, revision=MODEL_REVISION, model_kwargs={"torch_dtype": torch.bfloat16})  # never float16 (NaNs)
    try:
        return SentenceTransformer(MODEL_ID, local_files_only=True, **kw)
    except OSError:
        return SentenceTransformer(MODEL_ID, **kw)


def embed_dir(thumbs: Path, uuids: list[str], batch: int = 8) -> tuple[np.ndarray, list[str], float]:
    """Unit-length [N,768] embeddings for the uuids that have a thumbnail. Returns (emb, uuids kept, seconds/photo)."""
    from PIL import Image

    model = load_model()
    keep = [u for u in uuids if (thumbs / f"{u}.jpg").exists()]
    model.encode([Image.new("RGB", (64, 64))], show_progress_bar=False)  # warm-up
    t0 = time.time()
    out = []
    for i in range(0, len(keep), batch):
        imgs = [Image.open(thumbs / f"{u}.jpg").convert("RGB") for u in keep[i:i + batch]]
        out.append(np.asarray(model.encode(imgs, convert_to_numpy=True, show_progress_bar=False), dtype=np.float32))
    emb = np.vstack(out)
    emb /= np.maximum(np.linalg.norm(emb, axis=1, keepdims=True), 1e-12)
    if np.isnan(emb).any():
        raise RuntimeError("NaN embeddings")
    return emb, keep, (time.time() - t0) / max(len(keep), 1)
