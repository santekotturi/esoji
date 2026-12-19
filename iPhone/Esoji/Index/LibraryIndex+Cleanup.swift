import EsojiCore
import Foundation

/// Collections' Utilities on EsojiCore: Duplicates and Similar Shots (Dupes, as the Mac finds them), "Not Duplicates"
/// (a feedback row per photo, context dupes:not-duplicates, as the Mac stores it, so sync can carry it), and Receipts &
/// Documents (assets.utility, from Vision's quality pass). Everything here reads the index or adds feedback rows; it
/// never changes Photos. Ids out are PhotoKit localIdentifiers.
extension LibraryIndex {

    struct CleanupGroup: Sendable, Equatable {
        /// localIdentifiers, oldest first (the Mac's order).
        var ids: [String]
        var keep: String
        var created: Double?
    }

    struct Cleanup: Sendable {
        var duplicates: [CleanupGroup] = []
        var similar: [CleanupGroup] = []
        /// Receipts, documents and whiteboards (not screenshots), newest first.
        var utility: [String] = []
        /// The ranking pass has run (it makes the near-duplicate groups both kinds come from).
        var ranked = false
        /// Vision's quality pass has scored at least one photo (it sets `utility`).
        var qualityChecked = false
    }

    /// One pass over the index for both kinds of groups and the utility photos. Off the main thread (an actor).
    func cleanup() throws -> Cleanup {
        var out = Cleanup()
        out.ranked = rankedAt != nil
        out.qualityChecked = store.db.scalarInt("SELECT COUNT(*) FROM assets WHERE vision_aesthetic IS NOT NULL") > 0
        if out.ranked {
            let both = try Dupes.both(store)
            let map: (Dupes.Group) -> CleanupGroup = { g in
                CleanupGroup(ids: g.uuids.map(self.localIdentifier), keep: self.localIdentifier(g.keep), created: g.created)
            }
            out.duplicates = both.duplicates.map(map)
            out.similar = both.similar.map(map)
        }
        try store.db.each("SELECT uuid FROM assets WHERE utility = 1 AND is_screenshot = 0 ORDER BY created DESC") { c in
            if let u = c.string(0) { out.utility.append(localIdentifier(u)) }
        }
        return out
    }

    /// "Not Duplicates" / "Not Similar": this group isn't offered again. Index rows only; Photos is untouched.
    func dismissGroup(_ localIds: [String]) throws {
        try Dupes.dismiss(store, localIds.map(AssetReader.uuid))
    }

    /// The Duplicates deck's Keep All: the same rows as Not Duplicates, and the rowids it wrote, so the deck's Undo can
    /// take back exactly those rows (and never a dismissal made before). Index rows only; Photos is untouched.
    func dismissGroupUndoably(_ localIds: [String]) throws -> [Int64] {
        let before = store.db.scalarInt("SELECT COALESCE(MAX(rowid), 0) FROM feedback")
        try Dupes.dismiss(store, localIds.map(AssetReader.uuid))
        var rows: [Int64] = []
        try store.db.each("SELECT rowid FROM feedback WHERE rowid > ? AND context = ?", [before, Dupes.dismissed]) { c in
            if let r = c.int(0) { rows.append(Int64(r)) }
        }
        return rows
    }

    /// Undo of Keep All: the rows `dismissGroupUndoably` wrote, and only those (readers check for any row, so a +1 row
    /// can't cancel one as it does for "Not this one").
    func undoDismiss(_ rows: [Int64]) throws {
        guard !rows.isEmpty else { return }
        try store.db.transaction {
            for r in rows { _ = try store.db.run("DELETE FROM feedback WHERE rowid = ? AND context = ?", r, Dupes.dismissed) }
        }
    }
}
