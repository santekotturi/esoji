-- Library's index: one SQLite file shared by the Swift app and the Python worker.
-- Keyed by Photos' asset UUID (the part of a PhotoKit localIdentifier before the first "/").
-- Never stores image copies. Every statement is idempotent; both sides run this on open.

PRAGMA journal_mode = WAL;

CREATE TABLE IF NOT EXISTS assets (
  uuid          TEXT PRIMARY KEY,
  created       REAL,            -- unix seconds
  kind          INTEGER,         -- 0 photo, 1 video
  is_screenshot INTEGER DEFAULT 0,
  favorite      INTEGER DEFAULT 0,
  width         INTEGER,
  height        INTEGER,
  duration      REAL,
  lat           REAL,
  lon           REAL,
  burst         TEXT,
  moment        INTEGER,         -- consecutive photos with no gap > 30 min
  aesthetic     REAL,            -- Apple's overall aesthetic score (0..1), from Photos' database (Full Disk Access only)
  scores        TEXT,            -- JSON: Apple's per-photo scores
  labels        TEXT,            -- Apple's scene, activity and meaning words, space separated
  places        TEXT,            -- Apple's place names
  people        TEXT,            -- named people in the photo, "|" separated
  taste         REAL,            -- keeper score: how much it stands out from its own moment, the way your hearts do
  taste_pct     REAL,            -- percentile within the library
  -- beauty, suggest, suggest_pct are added with ALTER TABLE by both apps (older indexes lack them):
  -- beauty = closeness to descriptions of beautiful photos; suggest = beauty + keeper + photo quality, weighted by how
  --   much the hearts can teach (taste/quality.py); NULL for utility photos, which are never suggested
  -- vision_aesthetic (REAL) = Apple Vision's aesthetics score (-1..1) at 512 px, computed by the app on this Mac for
  --   everyone (PhotoQuality.swift); utility (INTEGER) = 1 for receipts, screenshots, documents, whiteboards
  -- file_type (TEXT) = "raw" or the original's type identifier: a RAW and a JPEG of one shot are never duplicates
  -- dup_group (INTEGER) = near-duplicate shots share one id: consecutive, same moment, under a minute apart, Gemma similarity >= 0.95
  -- first_seen (REAL) = when esoji first saw the photo in Photos (unix seconds); NULL for the first full read of a
  --   library and for indexes from before it existed. "New since the last digest" uses it (taste/digest.py).
  updated       REAL
);
CREATE INDEX IF NOT EXISTS assets_created ON assets(created);
CREATE INDEX IF NOT EXISTS assets_moment ON assets(moment);

CREATE VIRTUAL TABLE IF NOT EXISTS assets_fts USING fts5(uuid UNINDEXED, labels, places, people, tokenize = 'porter unicode61');

CREATE TABLE IF NOT EXISTS embeddings (
  uuid  TEXT PRIMARY KEY,
  model TEXT NOT NULL,
  vec   BLOB NOT NULL               -- float16, unit length
);

-- Sets the chat put in the grid ("show").
CREATE TABLE IF NOT EXISTS views (
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  title   TEXT NOT NULL,
  uuids   TEXT NOT NULL,            -- JSON array, in display order
  note    TEXT,
  created REAL NOT NULL
);

-- Proposed changes. Only the app's Apply button turns a plan into a change in Photos.
CREATE TABLE IF NOT EXISTS plans (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  kind     TEXT NOT NULL CHECK (kind IN ('album', 'hearts')),
  title    TEXT NOT NULL,           -- album name, or a label for a hearts batch
  status   TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'applied', 'undone', 'discarded')),
  items    TEXT NOT NULL,           -- JSON [{uuid, confidence, reason}]
  left_out TEXT,                    -- JSON [{reason, count}]
  summary  TEXT,
  created  REAL NOT NULL
);

-- What Apply did, so Undo can restore the exact before-state.
CREATE TABLE IF NOT EXISTS journal (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  plan_id    INTEGER NOT NULL REFERENCES plans(id),
  applied_at REAL NOT NULL,
  undone_at  REAL,
  payload    TEXT NOT NULL          -- JSON {album_id, folder_id, created_album, added, hearts_before}
);

CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);

-- One-sentence captions from a local vision model (taste/captions.py), embedded as text for search.
CREATE TABLE IF NOT EXISTS captions (
  uuid    TEXT PRIMARY KEY,
  model   TEXT NOT NULL,
  caption TEXT NOT NULL,
  vec     BLOB,                     -- EmbeddingGemma 2 document embedding of the caption (float16)
  created REAL NOT NULL
);

-- Text read from photos and screenshots by Apple Vision on this Mac (taste/ocr.py).
CREATE TABLE IF NOT EXISTS ocr (
  uuid    TEXT PRIMARY KEY,
  text    TEXT NOT NULL,            -- recognised lines joined with " · "; empty string = looked, found none
  created REAL NOT NULL
);

-- Moments inside videos: a short stretch of picture (kind 'frames') or sound (kind 'audio'), embedded by EmbeddingGemma 2.
CREATE TABLE IF NOT EXISTS segments (
  uuid   TEXT NOT NULL,
  kind   TEXT NOT NULL,             -- 'frames' | 'audio'
  t0     REAL NOT NULL,             -- seconds from the start of the clip
  t1     REAL NOT NULL,
  vec    BLOB NOT NULL,             -- float16, unit length
  sharp  REAL,                      -- frames only: Laplacian variance at ~160 px (momentfinder's blur measure)
  luma   REAL,                      -- mean brightness 0..255
  flare  REAL,                      -- share of blown-out pixels
  motion REAL,                      -- mean abs luma change between the segment's two close frames (32x32)
  shake  REAL,                      -- global shift between the two close frames, px at 160 px width
  PRIMARY KEY (uuid, kind, t0)
);

-- One row per indexed video: how good it is, and its best moment.
CREATE TABLE IF NOT EXISTS video_stats (
  uuid      TEXT PRIMARY KEY,
  segments  INTEGER,
  sharp     REAL,                   -- 0..1 share of segments that are not blurry
  steady    REAL,                   -- 0..1 share of segments that are not shaky
  exposure  REAL,                   -- 0..1 share of segments neither dark nor flared
  motion    REAL,                   -- median motion
  peak_t    REAL,                   -- seconds: the most eventful good moment (cover and seek point)
  beauty    REAL,                   -- mean beauty of its segments (same prompts as photos)
  score     REAL,                   -- "good video" score, standardised
  pct       REAL,                   -- percentile among videos
  has_audio INTEGER,
  updated   REAL
);

-- Living albums: a saved search that keeps an album in Photos up to date (new matches are proposed, never added silently).
CREATE TABLE IF NOT EXISTS rules (
  id             INTEGER PRIMARY KEY AUTOINCREMENT,
  title          TEXT NOT NULL,
  plan           TEXT NOT NULL,     -- the search plan JSON (engine.normalize format)
  album_local_id TEXT,              -- PhotoKit album once created
  status         TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'paused', 'deleted')),
  last_checked   REAL,
  created        REAL NOT NULL
);

-- What you told esoji by accepting or rejecting a suggestion. context: 'rule:3', 'hearts', 'lens:nature', 'plan:12', 'set:4'.
CREATE TABLE IF NOT EXISTS feedback (
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  uuid    TEXT NOT NULL,
  context TEXT NOT NULL,
  signal  INTEGER NOT NULL,         -- +1 kept, -1 rejected
  created REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS feedback_context ON feedback(context);

-- Saved sets (taste/sets.py): photos you chose as a target for Find More Like These and Suggested Hearts. Only the
-- name is here; its photos are feedback rows with context 'set:<id>' (+1 in the set, -1 turned down), so hiding or
-- deleting a photo takes it out of every set (index.prune). Nothing is written to Photos.
CREATE TABLE IF NOT EXISTS sets (
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  name    TEXT NOT NULL,
  created REAL NOT NULL
);

-- This-or-that picks between two near-identical shots: teaches the keeper score your eye.
CREATE TABLE IF NOT EXISTS pairs (
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  winner  TEXT NOT NULL,
  loser   TEXT NOT NULL,
  created REAL NOT NULL
);
-- plans gains rule_id (INTEGER) and search (TEXT, the plan JSON) via ALTER TABLE in both apps.

-- Morning esoji and Weekly esoji (taste/digest.py): what the nightly run found, waiting for the person to review.
-- Proposals only: nothing here changes Photos. Sections are JSON of photo ids and counts (no image data). Prune
-- (index.prune) removes hidden and deleted photos from them; digests older than digest.KEEP_DAYS are deleted.
CREATE TABLE IF NOT EXISTS digests (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  kind     TEXT NOT NULL CHECK (kind IN ('daily', 'weekly')),
  period   TEXT NOT NULL,            -- the local delivery date, YYYY-MM-DD: one digest per kind and period
  since    REAL NOT NULL,            -- photos esoji first saw (or took, see first_seen) after since, up to until
  until    REAL NOT NULL,
  sections TEXT NOT NULL,            -- JSON {hearts: [uuid], albums: [{title, uuids, total, key}], memories: [...], duplicates: [{uuids, keep, kind}]}
  counts   TEXT NOT NULL,            -- JSON {hearts, albums, memories, duplicates}
  created  REAL NOT NULL,
  notified REAL,                     -- when the notification went out (never for an empty digest)
  opened   REAL,                     -- when the person first opened it
  acted    TEXT,                     -- JSON {section: plan id or true}: what the person opened for review
  UNIQUE (kind, period)
);

-- The photos in an album in Photos, as last seen by the app (Python can't read Photos; the app writes this when you open one).
CREATE TABLE IF NOT EXISTS album_members (
  album_id TEXT NOT NULL,           -- PhotoKit local identifier
  uuid     TEXT NOT NULL,
  PRIMARY KEY (album_id, uuid)
);

-- Faces found on this Mac (Apple Vision), for Remove a Person and naming people without Full Disk Access.
-- Only a numeric fingerprint of each face is kept, never an image.
CREATE TABLE IF NOT EXISTS faces (
  uuid TEXT NOT NULL,
  idx  INTEGER NOT NULL,            -- face number within the photo
  x REAL, y REAL, w REAL, h REAL,   -- box in the photo, 0..1, top-left origin
  vec  BLOB NOT NULL,               -- Vision feature print of the face crop (float16, unit length)
  PRIMARY KEY (uuid, idx)
);
CREATE TABLE IF NOT EXISTS faces_scanned (uuid TEXT PRIMARY KEY, n INTEGER NOT NULL);   -- photos checked (n faces)

-- How the search planner understood a query, so the same words give the same results (search box, with search
-- understanding on). Only the understanding is kept; results are ranked fresh against the library each time.
-- "Refine again" replaces it. Local only; cleared with data from Photos' database (it can hold People names).
CREATE TABLE IF NOT EXISTS search_plans (
    query   TEXT NOT NULL,       -- the words, lower-cased with spaces collapsed
    planner TEXT NOT NULL,       -- apple (made by the app, on-device), claude, or local (older)
    plan    TEXT NOT NULL,       -- the planner's JSON
    created REAL NOT NULL,
    PRIMARY KEY (query, planner)
);

-- What Claude sees in place of private things, per chat conversation (taste/handles.py, IndexStore.swift):
-- "S3" for a set of photos (value: the ids, JSON), "PERSON_A" for a People name, "ALBUM_1" for an album id.
-- Lives only on this Mac; a new conversation gets new handles, so they can't be linked across conversations.
CREATE TABLE IF NOT EXISTS chat_handles (
    conv    TEXT NOT NULL,       -- the conversation (the app's key, not Claude's session id)
    handle  TEXT NOT NULL,
    kind    TEXT NOT NULL,       -- set | person | album
    value   TEXT NOT NULL,
    created REAL NOT NULL,
    PRIMARY KEY (conv, handle)
);
CREATE INDEX IF NOT EXISTS chat_handles_value ON chat_handles(conv, kind, value);

-- Every People name esoji has seen, kept only to keep names out of what goes to Claude (aliases, redaction). It
-- doesn't shrink when photos are hidden or Photos' database data is cleared: a name can still sit in an album title
-- or a description you wrote. Filled by a trigger, whichever process writes the names. Erase removes it.
CREATE TABLE IF NOT EXISTS known_names (name TEXT PRIMARY KEY);
-- The triggers add only names not on the list yet, each once, so they never conflict: an upsert's DO UPDATE
-- overrides a trigger's own OR IGNORE, and the v1 triggers failed every update of a photo already indexed.
DROP TRIGGER IF EXISTS known_names_insert;
DROP TRIGGER IF EXISTS known_names_update;
CREATE TRIGGER IF NOT EXISTS known_names_insert_v2 AFTER INSERT ON assets WHEN NEW.people IS NOT NULL AND NEW.people != ''
BEGIN
    INSERT INTO known_names(name) SELECT DISTINCT trim(value) FROM json_each('["' || replace(replace(replace(NEW.people, '\', '\\'), '"', '\"'), '|', '","') || '"]')
        WHERE trim(value) != '' AND trim(value) NOT IN (SELECT name FROM known_names);
END;
CREATE TRIGGER IF NOT EXISTS known_names_update_v2 AFTER UPDATE OF people ON assets WHEN NEW.people IS NOT NULL AND NEW.people != ''
BEGIN
    INSERT INTO known_names(name) SELECT DISTINCT trim(value) FROM json_each('["' || replace(replace(replace(NEW.people, '\', '\\'), '"', '\"'), '|', '","') || '"]')
        WHERE trim(value) != '' AND trim(value) NOT IN (SELECT name FROM known_names);
END;
-- names from before this table existed
INSERT OR IGNORE INTO known_names(name)
    SELECT DISTINCT trim(j.value) FROM assets, json_each('["' || replace(replace(replace(assets.people, '\', '\\'), '"', '\"'), '|', '","') || '"]') AS j
    WHERE assets.people IS NOT NULL AND assets.people != '' AND trim(j.value) != '' AND NOT EXISTS (SELECT 1 FROM known_names);
