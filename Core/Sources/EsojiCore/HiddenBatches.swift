import Foundation

/// The photos Remove a Person hid, batch by batch, so they can be shown again ("Hidden by esoji", Unhide). esoji's own
/// record in the index, on the phone that hid them: a list of ids and counts, never an image. Hiding moves photos to
/// Photos' Hidden album, which takes them out of `assets` (and their embeddings and faces) at the next library read, so
/// this list is what still knows them. Nothing here hides or shows a photo: that's the phone's PhotoActions, from a tap.
///
/// A table of the phone's own (not in schema/index.sql): the Mac's Remove a Person keeps no such list (its Undo is a
/// toast), and an index made on a Mac opens unchanged. Created on first use.
public enum HiddenBatches {
    public struct Batch: Sendable, Identifiable, Equatable {
        public var id: Int64
        /// PhotoKit localIdentifiers still hidden by this batch (unhidden ones leave the list).
        public var ids: [String]
        public var photos: Int
        public var videos: Int
        public var created: Double
        /// When the last of them was shown again; nil while some are still hidden.
        public var unhidden: Double?
    }

    static func ensure(_ store: IndexStore) throws {
        try store.db.exec("""
            CREATE TABLE IF NOT EXISTS hidden_batches (
              id       INTEGER PRIMARY KEY AUTOINCREMENT,
              ids      TEXT NOT NULL,        -- JSON array of localIdentifiers still hidden
              photos   INTEGER NOT NULL,     -- what was hidden, as the confirmation counted it
              videos   INTEGER NOT NULL,
              created  REAL NOT NULL,
              unhidden REAL                  -- set when none of them is hidden any more
            )
            """)
    }

    /// After Photos hid them: one batch. Returns its id.
    @discardableResult
    public static func record(_ store: IndexStore, ids: [String], photos: Int, videos: Int, at: Double = Date().timeIntervalSince1970) throws -> Int64 {
        try ensure(store)
        return try store.db.run("INSERT INTO hidden_batches(ids, photos, videos, created) VALUES (?, ?, ?, ?)",
                                try json(ids), photos, videos, at)
    }

    /// After Photos showed these again: they leave every batch; a batch left empty is marked unhidden.
    public static func shown(_ store: IndexStore, _ ids: Set<String>, at: Double = Date().timeIntervalSince1970) throws {
        try ensure(store)
        try store.db.transaction {
            for b in try all(store) where b.unhidden == nil && !ids.isDisjoint(with: b.ids) {
                let rest = b.ids.filter { !ids.contains($0) }
                if rest.isEmpty {
                    try store.db.run("UPDATE hidden_batches SET ids = '[]', unhidden = ? WHERE id = ?", at, b.id)
                } else {
                    try store.db.run("UPDATE hidden_batches SET ids = ? WHERE id = ?", try json(rest), b.id)
                }
            }
        }
    }

    /// Every batch, newest first.
    public static func all(_ store: IndexStore) throws -> [Batch] {
        try ensure(store)
        return try store.db.query("SELECT id, ids, photos, videos, created, unhidden FROM hidden_batches ORDER BY id DESC").compactMap { r in
            guard let id = r.int("id"), let s = r.string("ids"), let d = s.data(using: .utf8),
                  let ids = try? JSONDecoder().decode([String].self, from: d) else { return nil }
            return Batch(id: Int64(id), ids: ids, photos: r.int("photos") ?? 0, videos: r.int("videos") ?? 0,
                         created: r.double("created") ?? 0, unhidden: r.double("unhidden"))
        }
    }

    private static func json(_ ids: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
    }
}
