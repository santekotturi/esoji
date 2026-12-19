"""embed_watch: every thumbnail embedded once, in the order the app wrote them, files removed after."""
import json
import os

import numpy as np
from PIL import Image

from taste import embed, worker
from taste.index import connect


class FakeModel:
    def __init__(self):
        self.batches = []

    def encode(self, imgs, **_):
        self.batches.append(len(imgs))
        return np.ones((len(imgs), 768), dtype=np.float32)


def test_embeds_all_in_written_order(tmp_path, monkeypatch, capsys):
    db_path = tmp_path / "index.sqlite"
    monkeypatch.setattr(worker, "connect", lambda: connect(db_path))
    model = FakeModel()
    monkeypatch.setattr(embed, "load_model", lambda: model)
    thumbs = tmp_path / "thumbs"
    thumbs.mkdir()
    # written newest photo first; names deliberately not in that order
    names = [f"z{i:02d}" if i % 2 else f"a{i:02d}" for i in range(37)]
    for i, n in enumerate(names):
        p = thumbs / f"{n}.jpg"
        Image.new("RGB", (32, 32), (i, i, i)).save(p)
        os.utime(p, (1000 + i, 1000 + i))
    (thumbs / ".done").touch()

    worker.embed_watch(thumbs, batch=8, idle_exit_s=2)

    assert not list(thumbs.glob("*.jpg")) and not (thumbs / ".done").exists()
    rows = connect(db_path).execute("SELECT uuid FROM embeddings ORDER BY rowid").fetchall()
    assert [r[0] for r in rows] == names
    assert sum(model.batches) - 1 == 37            # minus the warm-up image
    last = [json.loads(l) for l in capsys.readouterr().out.splitlines()][-1]
    assert last == {"embedded": 37, "finished": True}
