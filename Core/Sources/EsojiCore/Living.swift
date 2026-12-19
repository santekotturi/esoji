import Foundation

/// This or That, and "Not this one": the parts of taste/living.py that learn from what you pick and turn down.
///
/// This or That shows two near-identical shots side by side; your pick becomes a (winner, loser) row in `pairs`, which
/// the keeper direction counts Quality.pairWeight times (Taste.keeperDirection). "Both are good" records both photos as
/// keeper examples (two +1 feedback rows, context "this-or-that"), and "Neither is good" turns both down (context
/// "hearts", Feedback.reject). Nothing here reads or changes Photos.
public enum ThisOrThat {
    /// The feedback context of "Both are good" (living.PAIR_APPROVAL).
    public static let pairApproval = "this-or-that"

    /// Two shots that could be compared: their score gap (the smaller, the more a pick teaches) and their ids.
    public struct Candidate: Sendable, Equatable {
        public let gap: Double
        public let a: String
        public let b: String
    }

    public struct Pair: Sendable, Equatable {
        public let first: String
        public let second: String
        /// Candidate pairs left (living.next_pair's "remaining"), and distinct pairs picked so far ("done").
        public let remaining: Int
        public let done: Int
    }

    /// How many of the closest candidates the next pair is drawn from (living.next_pair: cands[:40]).
    public static let drawFrom = 40

    /// living.next_pair's candidates, in its order: two near-identical shots you haven't compared (same near-duplicate
    /// group), neither a favorite, taken in the last `days`; consecutive by score, closest scores first. The keeper
    /// score, or the suggestion score while there's no keeper yet. A photo in any earlier pick, approved in a pair,
    /// or turned down in context "hearts" (still, by its latest signal) is never shown again. Photos with no
    /// near-duplicate group are left out: they would all be compared with each other.
    public static func candidates(_ store: IndexStore, days: Int = 365,
                                  now: Double = Date().timeIntervalSince1970) throws -> (candidates: [Candidate], done: Int) {
        let since = now - Double(days) * 86400
        var done = Set<String>(), seen = Set<String>()
        for p in try store.pairs() {
            done.insert(p.winner + "\u{0}" + p.loser)
            seen.insert(p.winner); seen.insert(p.loser)
        }
        seen.formUnion(try store.negatives(["hearts"]))
        seen.formUnion(try approvedPhotos(store))
        struct Row { let uuid: String; let taste: Double }
        // Groups in first-seen order (a Python dict).
        var groups: [Int: [Row]] = [:], order: [Int] = []
        try store.db.each("""
            SELECT uuid, dup_group, moment, created, COALESCE(taste, suggest) AS taste FROM assets
            WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0 AND created >= ?
              AND COALESCE(taste, suggest) IS NOT NULL AND dup_group IS NOT NULL
            ORDER BY dup_group, created
            """, [since]) { c in
            guard let u = c.string(0), !seen.contains(u), let t = c.double(4), let g = c.int(1) else { return }
            if groups[g] == nil { order.append(g) }
            groups[g, default: []].append(Row(uuid: u, taste: t))
        }
        var cands: [Candidate] = []
        for g in order {
            let rows = groups[g]!
            guard rows.count >= 2 else { continue }
            // sorted(g, key=taste): stable
            let s = rows.indices.sorted { rows[$0].taste != rows[$1].taste ? rows[$0].taste < rows[$1].taste : $0 < $1 }.map { rows[$0] }
            for (a, b) in zip(s, s.dropFirst()) { cands.append(Candidate(gap: abs(a.taste - b.taste), a: a.uuid, b: b.uuid)) }
        }
        // cands.sort(): tuples (gap, a, b)
        cands.sort { x, y in
            if x.gap != y.gap { return x.gap < y.gap }
            if x.a != y.a { return Py.less(x.a, y.a) }
            return Py.less(x.b, y.b)
        }
        return (cands, done.count)
    }

    /// The next pair to compare: one of the drawFrom closest candidates at random, sides shuffled. nil when there are
    /// none left.
    public static func next<R: RandomNumberGenerator>(_ store: IndexStore, days: Int = 365, now: Double = Date().timeIntervalSince1970,
                                                      using rng: inout R) throws -> Pair? {
        let (cands, done) = try candidates(store, days: days, now: now)
        guard !cands.isEmpty else { return nil }
        let c = cands[Int.random(in: 0..<min(drawFrom, cands.count), using: &rng)]
        let swap = Bool.random(using: &rng)
        return Pair(first: swap ? c.b : c.a, second: swap ? c.a : c.b, remaining: cands.count, done: done)
    }

    public static func next(_ store: IndexStore, days: Int = 365) throws -> Pair? {
        var g = SystemRandomNumberGenerator()
        return try next(store, days: days, using: &g)
    }

    /// Stores a pick (living.record_pair). Returns how many picks there are now.
    @discardableResult
    public static func record(_ store: IndexStore, winner: String, loser: String, now: Double = Date().timeIntervalSince1970) throws -> Int {
        _ = try store.db.run("INSERT INTO pairs(winner, loser, created) VALUES (?, ?, ?)", winner, loser, now)
        return count(store)
    }

    public static func count(_ store: IndexStore) -> Int { store.db.scalarInt("SELECT COUNT(*) FROM pairs") }

    /// "Both are good" (living.approve_pair): both photos become keeper examples (Quality.keeperExamples), with no
    /// winner and no favorite. Two different photos, or nothing is written.
    @discardableResult
    public static func approve(_ store: IndexStore, _ uuids: [String], now: Double = Date().timeIntervalSince1970) throws -> Bool {
        guard uuids.count == 2, uuids[0] != uuids[1] else { return false }
        try store.db.transaction {
            let st = try store.db.statement("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, ?)")
            for u in uuids { try st.run(u, pairApproval, now) }
        }
        return true
    }

    /// Photos approved in a pair (living.approved_pair_photos).
    public static func approvedPhotos(_ store: IndexStore) throws -> Set<String> {
        var out = Set<String>()
        try store.db.each("SELECT DISTINCT uuid FROM feedback WHERE context = ? AND signal = 1", [pairApproval]) { c in
            if let u = c.string(0) { out.insert(u) }
        }
        return out
    }
}

/// What you told esoji by turning a suggestion down (the feedback table, as living.reject writes it).
public enum Feedback {
    /// "Not this one" on a suggestion. context: "lens:<lens>" on Suggested Favorites (as the Mac), "hearts" for This or
    /// That's "Neither is good" (and elsewhere on the Mac), "rule:3". Suggest never shows a photo turned down in any
    /// lens or in "hearts" again, and pushes its look-alikes down in this lens; This or That skips photos turned down
    /// in "hearts".
    public static func reject(_ store: IndexStore, _ uuids: [String], context: String, now: Double = Date().timeIntervalSince1970) throws {
        guard !uuids.isEmpty else { return }
        try store.db.transaction {
            let st = try store.db.statement("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, -1, ?)")
            for u in uuids { try st.run(u, context, now) }
        }
    }

    /// A suggestion the person took: a +1 (living.record_review's kept items; Daily esoji's Favorite, context "hearts").
    public static func keep(_ store: IndexStore, _ uuids: [String], context: String, now: Double = Date().timeIntervalSince1970) throws {
        try undoReject(store, uuids, context: context, now: now)
    }

    /// Takes a "Not this one" back (a +1 after it: the latest signal wins).
    public static func undoReject(_ store: IndexStore, _ uuids: [String], context: String, now: Double = Date().timeIntervalSince1970) throws {
        guard !uuids.isEmpty else { return }
        try store.db.transaction {
            let st = try store.db.statement("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, ?)")
            for u in uuids { try st.run(u, context, now) }
        }
    }
}
