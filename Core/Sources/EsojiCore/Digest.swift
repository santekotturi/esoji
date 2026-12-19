import Foundation

/// Daily esoji: the Mac's Morning esoji (taste/digest.py, kind "daily"), its hearts section only. The best photos
/// esoji first saw since the last daily digest that you haven't favorited, one per moment (a second only when it is
/// exceptional), from the stored suggestion score; no text vectors and no model, a ranking over the index.
///
/// Left out on the phone (docs/iphone-app.md › Daily esoji): albums (finished trips need trips.py and Apple's place
/// names), memories (place names for their titles), duplicates (the phone's Duplicates card already lists every group)
/// and the weekly digest. A digest is stored in `digests` as the Mac stores it (UNIQUE kind, period), so its
/// sections JSON holds only "hearts".
///
/// Proposals only: nothing here changes Photos or writes a plan or a feedback row. It reads the index and writes the
/// `digests` table, nothing else (scripts/check-safety.sh, section 11).
public enum Digest {
    static let day = 86400.0
    /// Digests older than this are deleted (digest.KEEP_DAYS).
    public static let keepDays = 120.0
    /// A day's digest may be made from 2 am on that day (digest.PREPARE_HOUR).
    public static let prepareHour = 2

    /// digest.Rules, the fields the hearts section reads.
    public struct Rules: Sendable {
        public var windowFirstDays: Double      // window of the very first digest
        public var windowMaxDays: Double        // never further back than this
        public var heartsCap: Int
        public var heartMinPct: Double          // library percentile of the suggestion score a photo needs
        public var secondPct: Double            // a second photo of the same moment only above this
    }

    /// digest.DAILY.
    public static let daily = Rules(windowFirstDays: 1, windowMaxDays: 7, heartsCap: 12, heartMinPct: 0.60, secondPct: 0.85)

    // MARK: The window

    /// (since, until]: from the end of the last daily digest before this period (or the first window), never more than
    /// windowMaxDays back (digest.window).
    public static func window(_ store: IndexStore, period: String, now: Double, rules: Rules = daily) throws -> (since: Double, until: Double) {
        var prev: Double?
        try store.db.each("SELECT until FROM digests WHERE kind = 'daily' AND period < ? ORDER BY period DESC LIMIT 1", [period]) { c in
            prev = c.double(0)
        }
        let since = prev ?? now - rules.windowFirstDays * day
        return (max(since, now - rules.windowMaxDays * day), now)
    }

    struct Candidate { var uuid: String; var moment: Int?; var dup: Int?; var suggest: Double; var pct: Double }

    // MARK: Hearts

    /// digest.hearts: the best not-yet-favorited photos of the window, best of each near-duplicate group, one per moment
    /// (a second only above secondPct), above heartMinPct, at most heartsCap. Never a photo turned down in "hearts" or
    /// any lens, one already in a hearts plan, or a near-identical shot of a favorite in its moment.
    public static func hearts(_ store: IndexStore, since: Double, until: Double, rules: Rules = daily) throws -> [String] {
        let never = try store.negatives(["hearts"] + store.lensContexts())
        var planned = Set<String>()
        try store.db.each("SELECT json_extract(j.value, '$.uuid') FROM plans, json_each(plans.items) j WHERE plans.kind = 'hearts'") { c in
            if let u = c.string(0) { planned.insert(u) }
        }
        // first_seen: when esoji first saw it (a photo that arrived from iCloud this morning is new today); NULL falls
        // back to when it was taken. The same query as the Python, so rows (and ties) come in the same order.
        var cands: [Candidate] = []
        try store.db.each("""
            SELECT uuid, kind, favorite, is_screenshot, moment, dup_group, suggest, suggest_pct FROM assets
            WHERE COALESCE(first_seen, created) > ? AND COALESCE(first_seen, created) <= ?
            """, [since, until]) { c in
            guard let u = c.string(0), c.int(1) == 0, (c.int(2) ?? 0) == 0, (c.int(3) ?? 0) == 0,
                  let s = c.double(6), (c.double(7) ?? 0) >= rules.heartMinPct, !never.contains(u), !planned.contains(u) else { return }
            cands.append(Candidate(uuid: u, moment: c.int(4), dup: c.int(5), suggest: s, pct: c.double(7) ?? 0))
        }
        let covered = try Suggest.nearFavorites(store, cands.map { ($0.uuid, $0.moment, $0.dup) })
        cands = cands.filter { !covered.contains($0.uuid) }
        let order = Stats.descending(cands.map(\.suggest))
        var perMoment: [Int?: Int] = [:], dups = Set<Int>(), out: [String] = []
        for i in order {
            let x = cands[i]
            if let d = x.dup, dups.contains(d) { continue }
            let n = perMoment[x.moment, default: 0]
            if n >= 2 || (n == 1 && x.pct < rules.secondPct) { continue }
            perMoment[x.moment] = n + 1
            if let d = x.dup { dups.insert(d) }
            out.append(x.uuid)
            if out.count >= rules.heartsCap { break }
        }
        return out
    }

    /// Photos of the window (not screenshots, receipts or videos) that have no suggestion score yet: not indexed, or
    /// not through the ranking pass. A digest made now would miss them for good (the next one starts where this one
    /// ends), so the app waits for them when it can.
    public static func pending(_ store: IndexStore, since: Double, until: Double) -> Int {
        store.db.scalarInt("""
            SELECT COUNT(*) FROM assets WHERE COALESCE(first_seen, created) > ? AND COALESCE(first_seen, created) <= ?
              AND kind = 0 AND COALESCE(is_screenshot, 0) = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0 AND suggest IS NULL
            """, since, until)
    }

    // MARK: Stored digests

    public struct Built: Sendable, Equatable {
        public var period: String
        public var since: Double
        public var until: Double
        public var hearts: [String]
    }

    /// digest.build for kind "daily", hearts only (not stored).
    public static func build(_ store: IndexStore, period: String, now: Double, rules: Rules = daily) throws -> Built {
        let w = try window(store, period: period, now: now, rules: rules)
        return Built(period: period, since: w.since, until: w.until, hearts: try hearts(store, since: w.since, until: w.until, rules: rules))
    }

    public struct Stored: Sendable, Equatable {
        public var id: Int
        public var period: String
        public var since: Double
        public var until: Double
        public var hearts: [String]
        public var created: Double
        public var opened: Double?
    }

    /// The daily digest of this period, if it was made.
    public static func get(_ store: IndexStore, period: String) throws -> Stored? {
        try stored(store, "WHERE kind = 'daily' AND period = ?", [period]).first
    }

    /// The newest daily digest.
    public static func latest(_ store: IndexStore) throws -> Stored? {
        try stored(store, "WHERE kind = 'daily' ORDER BY period DESC LIMIT 1", []).first
    }

    private static func stored(_ store: IndexStore, _ tail: String, _ args: [SQLBindable]) throws -> [Stored] {
        var out: [Stored] = []
        try store.db.each("SELECT id, period, since, until, sections, created, opened FROM digests \(tail)", args) { c in
            guard let id = c.int(0), let period = c.string(1) else { return }
            let sections = c.string(4).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            out.append(Stored(id: id, period: period, since: c.double(2) ?? 0, until: c.double(3) ?? 0,
                              hearts: sections?["hearts"] as? [String] ?? [], created: c.double(5) ?? 0, opened: c.double(6)))
        }
        return out
    }

    /// digest.prepare: the period's digest, made and stored the first time (an empty one too, so the day counts as
    /// done), the stored one after that. Digests older than keepDays go first (digest.tick).
    @discardableResult
    public static func prepare(_ store: IndexStore, period: String, now: Double, rules: Rules = daily) throws -> Stored {
        try store.db.run("DELETE FROM digests WHERE created < ?", now - keepDays * day)
        if let have = try get(store, period: period) { return have }
        let d = try build(store, period: period, now: now, rules: rules)
        try store.db.run("""
            INSERT OR IGNORE INTO digests(kind, period, since, until, sections, counts, created) VALUES ('daily', ?, ?, ?, ?, ?, ?)
            """, period, d.since, d.until, json(d.hearts.isEmpty ? [:] : ["hearts": d.hearts]),
            json(["hearts": d.hearts.count, "albums": 0, "memories": 0, "duplicates": 0]), now)
        guard let made = try get(store, period: period) else { throw SQLError(description: "digest not stored") }
        return made
    }

    /// The period being prepared or shown now: today's local date from prepareHour on, else nil (digest.current_period
    /// for a daily digest at its default 8:00, where the 2 am prepare hour comes first).
    public static func currentPeriod(now: Double, calendar: Calendar = .current) -> String? {
        let d = Date(timeIntervalSince1970: now)
        guard calendar.component(.hour, from: d) >= prepareHour else { return nil }
        return period(of: d, calendar: calendar)
    }

    /// "YYYY-MM-DD" in local time, as the Mac writes `period`.
    public static func period(of date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The person opened it (digests.opened, the first time only).
    public static func markOpened(_ store: IndexStore, id: Int, now: Double = Date().timeIntervalSince1970) throws {
        try store.db.run("UPDATE digests SET opened = ? WHERE id = ? AND opened IS NULL", now, id)
    }

    /// digest.prune_digests for the hearts section (the only one the phone writes): photos no longer in `assets`
    /// leave every digest. Returns how many digests changed.
    @discardableResult
    public static func prune(_ store: IndexStore) throws -> Int {
        var present = Set<String>()
        try store.db.each("SELECT uuid FROM assets") { c in if let u = c.string(0) { present.insert(u) } }
        var changed = 0
        try store.db.transaction {
            for d in try stored(store, "", []) {
                let kept = d.hearts.filter(present.contains)
                guard kept.count != d.hearts.count else { continue }
                // Only hearts: a Mac digest's other sections are left as they are.
                var sections: [String: Any] = [:]
                try store.db.each("SELECT sections FROM digests WHERE id = ?", [d.id]) { c in
                    sections = c.string(0).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
                }
                sections["hearts"] = kept.isEmpty ? nil : kept
                try store.db.run("UPDATE digests SET sections = ?, counts = json_set(counts, '$.hearts', ?) WHERE id = ?",
                                 json(sections), kept.count, d.id)
                changed += 1
            }
        }
        return changed
    }

    private static func json(_ obj: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
