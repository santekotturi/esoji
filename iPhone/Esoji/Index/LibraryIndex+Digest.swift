import EsojiCore
import Foundation

/// Daily esoji on EsojiCore's Digest (the Mac's Morning esoji, hearts only): made from the index, stored in its
/// `digests` table as the Mac stores it, and decided in the deck. Reads and writes the index only (digests, and the
/// "hearts" feedback rows a Mac hearts plan's review writes); never Photos. Ids out are localIdentifiers.
extension LibraryIndex {
    struct Daily: Sendable, Equatable {
        var id: Int
        var period: String
        var since: Double
        var until: Double
        /// Every pick the digest made, best first.
        var picks: [String]
        /// Of those, the ones not decided yet: not a favorite now, not turned down (in "hearts" or any lens).
        var open: [String]
        var opened: Bool
    }

    /// Today's digest if it's made (else the newest one, before today's can be: until 2 am), with what's left of it.
    func daily(now: Double = Date().timeIntervalSince1970) throws -> Daily? {
        let stored = try Digest.currentPeriod(now: now).flatMap { try Digest.get(store, period: $0) } ?? Digest.latest(store)
        return try stored.map(describe)
    }

    /// Photos of today's window still without a suggestion score (not indexed or not ranked yet); nil when today's
    /// digest is made, or before 2 am.
    func dailyPending(now: Double = Date().timeIntervalSince1970) throws -> Int? {
        guard let period = Digest.currentPeriod(now: now), try Digest.get(store, period: period) == nil else { return nil }
        let w = try Digest.window(store, period: period, now: now)
        return Digest.pending(store, since: w.since, until: w.until)
    }

    /// Makes today's digest (once; a ranking over the index, no model). Before 2 am there's nothing to make.
    func prepareDaily(now: Double = Date().timeIntervalSince1970) throws -> Daily? {
        guard let period = Digest.currentPeriod(now: now) else { return try daily(now: now) }
        _ = try Digest.prepare(store, period: period, now: now)
        return try daily(now: now)
    }

    func markDailyOpened(_ id: Int) throws { try Digest.markOpened(store, id: id) }

    /// Photos that left the library leave every digest (digest.prune_digests), after a reconcile removed some.
    func pruneDigests() throws { try Digest.prune(store) }

    private func describe(_ d: Digest.Stored) throws -> Daily {
        var favorite = Set<String>()
        try store.db.each("SELECT uuid FROM assets WHERE favorite = 1") { c in if let u = c.string(0) { favorite.insert(u) } }
        var lenses: [String] = []
        try store.db.each("SELECT DISTINCT context FROM feedback WHERE context LIKE 'lens:%'") { c in if let s = c.string(0) { lenses.append(s) } }
        let never = try store.negatives(["hearts"] + lenses)
        let open = d.hearts.filter { !favorite.contains($0) && !never.contains($0) }
        return Daily(id: d.id, period: d.period, since: d.since, until: d.until, picks: d.hearts.map(localIdentifier),
                     open: open.map(localIdentifier), opened: d.opened != nil)
    }

    // MARK: The deck's answers, as the Mac's hearts plan review records them (living.record_review, context "hearts")

    /// Favorite: a +1 in "hearts" (a kept item of a hearts plan). The favorite in Photos is the deck's, from the swipe.
    func keepDailyPick(_ localId: String) throws {
        try Feedback.keep(store, [AssetReader.uuid(localId)], context: "hearts")
    }

    /// Not this one: a -1 in "hearts" (an unticked item): esoji doesn't suggest it again, anywhere. Undo adds the +1.
    func passDailyPick(_ localId: String) throws {
        try Feedback.reject(store, [AssetReader.uuid(localId)], context: "hearts")
    }

    func undoDailyPass(_ localId: String) throws {
        try Feedback.undoReject(store, [AssetReader.uuid(localId)], context: "hearts")
    }
}
