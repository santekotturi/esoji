"""The shared index (schema/index.sql). The Swift app creates and fills assets; Python adds embeddings and taste."""
from __future__ import annotations

import os
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[3]
# The app passes LIBRARY_SCHEMA (a release keeps it in its bundle); the checkout has it at schema/index.sql.
SCHEMA = Path(os.environ.get("LIBRARY_SCHEMA") or ROOT / "schema" / "index.sql")
DEFAULT_INDEX = Path.home() / "Library" / "Application Support" / "Library" / "index.sqlite"
MODEL_TAG = "embeddinggemma-2/448"
# added after the first schema, with their types; see schema/index.sql
ADDED_COLUMNS = {"beauty": "REAL", "suggest": "REAL", "suggest_pct": "REAL", "dup_group": "INTEGER", "file_type": "TEXT",
                 "first_seen": "REAL", "vision_aesthetic": "REAL", "utility": "INTEGER"}


def private_dir(name: str) -> Path:
    """A scratch folder only this user can open (~/Library/Caches/esoji-work/<name>), for the developer tools'
    thumbnails, frames and audio. Never a shared /tmp path."""
    base = Path.home() / "Library" / "Caches" / "esoji-work"
    d = base / name
    d.mkdir(parents=True, exist_ok=True, mode=0o700)
    for x in (base, d):
        x.chmod(0o700)
    return d


def index_path() -> Path:
    return Path(os.environ.get("LIBRARY_INDEX", DEFAULT_INDEX))


def connect(path: Path | None = None) -> sqlite3.Connection:
    p = path or index_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(p, timeout=30, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.executescript(SCHEMA.read_text())
    db.execute("PRAGMA busy_timeout = 30000")
    have = {r[1] for r in db.execute("PRAGMA table_info(assets)")}
    for col, kind in ADDED_COLUMNS.items():
        if col not in have:
            db.execute(f"ALTER TABLE assets ADD COLUMN {col} {kind}")
    return db


@contextmanager
def tx(db: sqlite3.Connection):
    """A write transaction that always ends: COMMIT on success, ROLLBACK on any error. IMMEDIATE takes the write
    lock up front, so a long-lived process (taste serve) can never sit on a half-finished write and block the
    background indexers."""
    db.execute("BEGIN IMMEDIATE")
    try:
        yield db
    except BaseException:
        db.execute("ROLLBACK")
        raise
    db.execute("COMMIT")


def to_blob(v: np.ndarray) -> bytes:
    return np.asarray(v, dtype=np.float16).tobytes()


def load_vectors(db: sqlite3.Connection, uuids: list[str] | None = None) -> tuple[list[str], np.ndarray]:
    """(uuids, [N,768] float32) for every embedded asset, or only the given ones."""
    if uuids is None:
        rows = db.execute("SELECT uuid, vec FROM embeddings").fetchall()
    else:
        rows = []
        for i in range(0, len(uuids), 900):
            chunk = uuids[i:i + 900]
            rows += db.execute(f"SELECT uuid, vec FROM embeddings WHERE uuid IN ({','.join('?' * len(chunk))})", chunk).fetchall()
    if not rows:
        return [], np.zeros((0, 768), dtype=np.float32)
    ids = [r["uuid"] for r in rows]
    mat = np.frombuffer(b"".join(r["vec"] for r in rows), dtype=np.float16).reshape(len(rows), -1).astype(np.float32)
    return ids, mat


def now() -> float:
    return time.time()


# Every table that holds something about one photo, and its photo column. prune() empties them of photos that left
# the index; tests/test_privacy.py fails if a table with a photo column is missing here.
PER_PHOTO = {"embeddings": "uuid", "captions": "uuid", "ocr": "uuid", "segments": "uuid", "video_stats": "uuid",
             "faces": "uuid", "faces_scanned": "uuid", "album_members": "uuid", "feedback": "uuid",
             "assets_fts": "uuid", "pairs": ("winner", "loser")}


def privacy_generation(db: sqlite3.Connection) -> int:
    """Goes up whenever photo data is removed or cleared (prune, clearing Full Disk Access data). Long-running
    processes (the search worker, the chat's tool server) rebuild their in-memory library when it changes, so nothing
    removed from the index lives on in memory."""
    r = db.execute("SELECT v FROM meta WHERE k = 'privacy_generation'").fetchone()
    return int(r[0]) if r and str(r[0]).isdigit() else 0


def bump_privacy_generation(db: sqlite3.Connection) -> None:
    db.execute("INSERT INTO meta(k, v) VALUES ('privacy_generation', '1') "
               "ON CONFLICT(k) DO UPDATE SET v = CAST(CAST(v AS INTEGER) + 1 AS TEXT)")


def prune(db: sqlite3.Connection) -> dict:
    """Remove everything esoji derived from photos that are no longer in `assets` (deleted, hidden, or out of reach
    since Photos access changed): embeddings, captions, text read, video moments, face fingerprints, memberships,
    feedback, and the photo from saved views, proposed plans and Morning/Weekly esoji digests.

    Text esoji generated about those photos goes too: a saved view or proposed plan left with no photos is deleted,
    and cached album descriptions of albums that lost photos are written again next time. What the person wrote or
    approved stays (album and living-album names and descriptions, albums already made): it describes photos that
    are still there, and Erase in Settings removes it. That includes saved sets' names (taste/sets.py): their photos
    are feedback rows, so they leave every set here. The undo journal keeps only photo ids.
    SQLite may keep freed pages until the next VACUUM; Erase removes the whole file."""
    gone: dict[str, int] = {}

    def note(key: str, n: int):
        if n > 0:
            gone[key] = gone.get(key, 0) + n

    with tx(db):
        albums = [r[0] for r in db.execute(
            "SELECT DISTINCT album_id FROM album_members WHERE uuid NOT IN (SELECT uuid FROM assets)")]
        for table, cols in PER_PHOTO.items():
            for col in (cols if isinstance(cols, tuple) else (cols,)):
                note(table, db.execute(f"DELETE FROM {table} WHERE {col} NOT IN (SELECT uuid FROM assets)").rowcount)
        # Generated text about a set that lost any photo can describe that photo: it goes, even if other photos
        # stay. A chat result keeps its remaining photos under a neutral title; an unapproved proposal is removed
        # (a living album proposes again on its next refresh). Albums already applied keep their names (the person
        # approved them; Erase removes them).
        gone_view = "EXISTS (SELECT 1 FROM json_each(views.uuids) WHERE value NOT IN (SELECT uuid FROM assets))"
        note("view text", db.execute(f"UPDATE views SET title = 'Photos from a chat', note = NULL WHERE {gone_view}").rowcount)
        note("proposals", db.execute("""DELETE FROM plans WHERE status = 'proposed' AND EXISTS (SELECT 1 FROM json_each(plans.items)
                                        WHERE json_extract(value, '$.uuid') NOT IN (SELECT uuid FROM assets))""").rowcount)
        note("views", db.execute("""UPDATE views SET uuids = (SELECT json_group_array(value) FROM json_each(views.uuids)
                                                              WHERE value IN (SELECT uuid FROM assets))
                                    WHERE EXISTS (SELECT 1 FROM json_each(views.uuids)
                                                  WHERE value NOT IN (SELECT uuid FROM assets))""").rowcount)
        note("plans", db.execute("""UPDATE plans SET items = (SELECT json_group_array(json(value)) FROM json_each(plans.items)
                                                              WHERE json_extract(value, '$.uuid') IN (SELECT uuid FROM assets))
                                    WHERE EXISTS (SELECT 1 FROM json_each(plans.items)
                                                  WHERE json_extract(value, '$.uuid') NOT IN (SELECT uuid FROM assets))""").rowcount)
        # sets the chat was handed (handles.py): a gone photo becomes null, so "S3.12" never shifts to another photo
        note("chat sets", db.execute("""UPDATE chat_handles SET value = (SELECT json_group_array(
                                             CASE WHEN value IN (SELECT uuid FROM assets) THEN value END) FROM json_each(chat_handles.value))
                                         WHERE kind = 'set' AND EXISTS (SELECT 1 FROM json_each(chat_handles.value)
                                             WHERE value IS NOT NULL AND value NOT IN (SELECT uuid FROM assets))""").rowcount)
        # Morning and Weekly esoji: gone photos leave every stored digest (taste/digest.py)
        from .digest import prune_digests
        note("digests", prune_digests(db))
        if gone:
            # generated text about photos that are gone: empty chat views and empty proposals, stale descriptions
            note("empty views", db.execute("DELETE FROM views WHERE json_array_length(uuids) = 0").rowcount)
            note("empty plans", db.execute("DELETE FROM plans WHERE status = 'proposed' AND json_array_length(items) = 0").rowcount)
            for a in albums:
                note("album descriptions", db.execute("DELETE FROM meta WHERE k LIKE ?", (f"album_suggestion:{a}:%",)).rowcount)
            bump_privacy_generation(db)
    return gone


def forget(db: sqlite3.Connection, uuids: list[str]) -> dict:
    """The app hid or deleted these photos: drop them and everything derived from them."""
    with tx(db):
        db.executemany("DELETE FROM assets WHERE uuid = ?", [(u,) for u in uuids])
    return {"ok": True, "forgotten": len(uuids), "removed": prune(db)}
